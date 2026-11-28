-- =============================================================================
-- P1 : Concurrency layer - seat holds, idempotent payment webhooks, hold expiry
-- Run after 02_sample_data.sql (needs MySQL 8.0.16+: JSON_TABLE, FOR UPDATE OF).
--
-- Lock order used by every writer (prevents lock-order deadlocks):
--     payment  ->  booking  ->  show_seat
-- sp_hold_seats never locks booking rows (it only reads them), so it can not
-- form a cycle with the other two procedures.
--
-- NOTE: each procedure runs its own transaction (START TRANSACTION implicitly
-- commits anything the caller had open). Call them with autocommit on.
-- =============================================================================
USE bookmyshow;

DROP PROCEDURE IF EXISTS sp_hold_seats;
DROP PROCEDURE IF EXISTS sp_process_payment_webhook;
DROP PROCEDURE IF EXISTS sp_release_expired_holds;
DROP EVENT IF EXISTS ev_release_expired_holds;

DELIMITER $$

-- -----------------------------------------------------------------------------
-- sp_hold_seats : atomically place a timed hold on N seats of a show.
--
-- Strategy: PESSIMISTIC row locks on show_seat (SELECT ... FOR UPDATE).
--   * Hot seats (front-row, premiere night) have very high contention; with
--     optimistic locking most contenders would fail their version check and
--     retry, amplifying load exactly at peak. Row locks queue them instead
--     and each waiter gets a definitive answer after ~1 short transaction.
--   * Locks are point lookups on the PK (show_id, seat_id). Callers send seat
--     ids sorted ascending so overlapping requests lock in the same order and
--     can not deadlock; InnoDB deadlock detection (error 1213 -> client retry)
--     is the safety net if a caller does not.
--   * READ COMMITTED: no gap locks, only the requested seat rows get locked.
--   * Transaction is tiny (no network / payment calls inside).
--
-- p_seat_ids : JSON array of seat_id values, e.g. '[31, 32]'
-- p_result   : HELD | DUPLICATE_REQUEST | SEAT_UNAVAILABLE | INVALID_SEATS | SHOW_NOT_BOOKABLE
-- -----------------------------------------------------------------------------
CREATE PROCEDURE sp_hold_seats(
    IN  p_user_id           BIGINT UNSIGNED,
    IN  p_show_id           BIGINT UNSIGNED,
    IN  p_seat_ids          JSON,
    IN  p_client_request_id VARCHAR(64),
    IN  p_hold_seconds      INT,
    OUT p_booking_id        BIGINT UNSIGNED,
    OUT p_result            VARCHAR(40)
)
proc: BEGIN
    DECLARE v_requested INT DEFAULT 0;
    DECLARE v_locked    INT DEFAULT 0;
    DECLARE v_available INT DEFAULT 0;
    DECLARE v_priced    INT DEFAULT 0;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    SET p_booking_id = NULL;

    -- 1. Idempotent retry: same user + same client_request_id => same booking
    SET p_booking_id = (SELECT booking_id FROM booking
                        WHERE user_id = p_user_id AND client_request_id = p_client_request_id);
    IF p_booking_id IS NOT NULL THEN
        SET p_result = 'DUPLICATE_REQUEST';
        LEAVE proc;
    END IF;

    -- 2. Validate input (array of 1..10 distinct seat ids)
    IF p_seat_ids IS NULL OR JSON_TYPE(p_seat_ids) <> 'ARRAY' THEN
        SET p_result = 'INVALID_SEATS';
        LEAVE proc;
    END IF;

    SET v_requested = (SELECT COUNT(DISTINCT j.seat_id)
                       FROM JSON_TABLE(p_seat_ids, '$[*]' COLUMNS (seat_id INT UNSIGNED PATH '$')) AS j);
    IF v_requested = 0 OR v_requested > 10 OR v_requested <> JSON_LENGTH(p_seat_ids) THEN
        SET p_result = 'INVALID_SEATS';
        LEAVE proc;
    END IF;

    IF NOT EXISTS (SELECT 1 FROM shows
                   WHERE show_id = p_show_id
                     AND status = 'SCHEDULED'
                     AND TIMESTAMP(show_date, start_time) > NOW()) THEN
        SET p_result = 'SHOW_NOT_BOOKABLE';
        LEAVE proc;
    END IF;

    SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
    START TRANSACTION;

    -- 3. Lock exactly the requested seat rows (PK order => deadlock-free)
    SELECT COUNT(*) INTO v_locked
    FROM show_seat ss
    WHERE ss.show_id = p_show_id
      AND ss.seat_id IN (SELECT j.seat_id
                         FROM JSON_TABLE(p_seat_ids, '$[*]' COLUMNS (seat_id INT UNSIGNED PATH '$')) AS j)
    FOR UPDATE OF ss;

    IF v_locked <> v_requested THEN          -- some seat is not part of this show's screen
        ROLLBACK;
        SET p_result = 'INVALID_SEATS';
        LEAVE proc;
    END IF;

    -- 4. Under the lock, check every seat is free (or its old hold has expired)
    SELECT COUNT(*) INTO v_available
    FROM show_seat ss
    LEFT JOIN booking_seat bs ON bs.booking_seat_id = ss.booking_seat_id
    LEFT JOIN booking b       ON b.booking_id = bs.booking_id
    WHERE ss.show_id = p_show_id
      AND ss.seat_id IN (SELECT j.seat_id
                         FROM JSON_TABLE(p_seat_ids, '$[*]' COLUMNS (seat_id INT UNSIGNED PATH '$')) AS j)
      AND (   ss.booking_seat_id IS NULL
           OR b.status IN ('EXPIRED', 'CANCELLED')
           OR (b.status = 'HELD' AND b.hold_expires_at <= NOW(3)));

    IF v_available <> v_requested THEN       -- all-or-nothing
        ROLLBACK;
        SET p_result = 'SEAT_UNAVAILABLE';
        LEAVE proc;
    END IF;

    -- 5. Create the hold
    INSERT INTO booking (user_id, show_id, client_request_id, status, hold_expires_at)
    VALUES (p_user_id, p_show_id, p_client_request_id, 'HELD', NOW(3) + INTERVAL p_hold_seconds SECOND);
    SET p_booking_id = LAST_INSERT_ID();

    INSERT INTO booking_seat (booking_id, seat_id, price)
    SELECT p_booking_id, se.seat_id, sp.price
    FROM JSON_TABLE(p_seat_ids, '$[*]' COLUMNS (seat_id INT UNSIGNED PATH '$')) AS j
    JOIN seat se       ON se.seat_id = j.seat_id
    JOIN show_price sp ON sp.show_id = p_show_id AND sp.seat_category_id = se.seat_category_id;
    SET v_priced = ROW_COUNT();

    IF v_priced <> v_requested THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Price not configured for one or more seat categories';
    END IF;

    -- 6. Take ownership of the (already locked) seat rows
    UPDATE show_seat ss
    JOIN booking_seat bs ON bs.seat_id = ss.seat_id AND bs.booking_id = p_booking_id
    SET ss.booking_seat_id = bs.booking_seat_id,
        ss.version         = ss.version + 1
    WHERE ss.show_id = p_show_id;

    COMMIT;
    SET p_result = 'HELD';
END proc $$

-- -----------------------------------------------------------------------------
-- sp_process_payment_webhook : exactly-once effect for at-least-once webhooks.
--
--  1. INSERT the event into payment_webhook_event. UNIQUE(gateway, event_id)
--     makes a replay fail with 1062 -> we return DUPLICATE_IGNORED. Concurrent
--     duplicates block on the unique-key lock and then get 1062 as well.
--  2. Lock payment row; only a payment in CREATED state can transition
--     (state-machine guard => a second, different event for the same order
--     is a no-op: ALREADY_FINAL).
--  3. Lock booking, lock the seats it still owns. Confirm only if it still
--     owns ALL of them; otherwise the hold was lost -> refund.
--  Event insert + state changes commit atomically, so a crash mid-way lets the
--  gateway's retry re-process cleanly.
--
-- p_result : BOOKING_CONFIRMED | PAYMENT_FAILED | REFUND_INITIATED |
--            AMOUNT_MISMATCH_REFUND | ALREADY_FINAL | UNKNOWN_ORDER |
--            IGNORED_EVENT_TYPE | DUPLICATE_IGNORED
-- -----------------------------------------------------------------------------
CREATE PROCEDURE sp_process_payment_webhook(
    IN  p_gateway          VARCHAR(30),
    IN  p_gateway_event_id VARCHAR(64),
    IN  p_gateway_order_id VARCHAR(64),
    IN  p_event_type       VARCHAR(40),
    IN  p_amount           DECIMAL(10, 2),
    IN  p_payload          JSON,
    OUT p_result           VARCHAR(40)
)
proc: BEGIN
    DECLARE v_duplicate      TINYINT DEFAULT 0;
    DECLARE v_event_id       BIGINT UNSIGNED;
    DECLARE v_payment_id     BIGINT UNSIGNED;
    DECLARE v_booking_id     BIGINT UNSIGNED;
    DECLARE v_payment_status VARCHAR(20);
    DECLARE v_payment_amount DECIMAL(10, 2);
    DECLARE v_booking_status VARCHAR(20);
    DECLARE v_expected       INT DEFAULT 0;
    DECLARE v_owned          INT DEFAULT 0;

    DECLARE CONTINUE HANDLER FOR 1062 SET v_duplicate = 1;   -- duplicate event id
    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
    START TRANSACTION;

    -- 1. De-duplicate
    INSERT INTO payment_webhook_event (gateway, gateway_event_id, gateway_order_id, event_type, payload)
    VALUES (p_gateway, p_gateway_event_id, p_gateway_order_id, p_event_type, COALESCE(p_payload, JSON_OBJECT()));

    IF v_duplicate = 1 THEN
        ROLLBACK;
        SET p_result = 'DUPLICATE_IGNORED';
        LEAVE proc;
    END IF;
    SET v_event_id = LAST_INSERT_ID();

    -- 2. Lock the payment
    SELECT payment_id, booking_id, status, amount
      INTO v_payment_id, v_booking_id, v_payment_status, v_payment_amount
    FROM payment
    WHERE gateway = p_gateway AND gateway_order_id = p_gateway_order_id
    FOR UPDATE;

    IF v_payment_id IS NULL THEN
        SET p_result = 'UNKNOWN_ORDER';
    ELSEIF v_payment_status <> 'CREATED' THEN
        SET p_result = 'ALREADY_FINAL';
    ELSEIF p_event_type = 'payment.failed' THEN
        -- Booking stays HELD until expiry so the user can retry payment.
        UPDATE payment SET status = 'FAILED' WHERE payment_id = v_payment_id;
        SET p_result = 'PAYMENT_FAILED';
    ELSEIF p_event_type <> 'payment.captured' THEN
        SET p_result = 'IGNORED_EVENT_TYPE';
    ELSEIF p_amount IS NULL OR p_amount <> v_payment_amount THEN
        UPDATE payment SET status = 'REFUND_PENDING' WHERE payment_id = v_payment_id;
        SET p_result = 'AMOUNT_MISMATCH_REFUND';
    ELSE
        -- 3. Lock booking, then the seats it still owns
        SELECT status INTO v_booking_status
        FROM booking WHERE booking_id = v_booking_id
        FOR UPDATE;

        SELECT COUNT(*) INTO v_expected
        FROM booking_seat WHERE booking_id = v_booking_id;

        SELECT COUNT(*) INTO v_owned
        FROM show_seat ss
        JOIN booking_seat bs ON bs.booking_seat_id = ss.booking_seat_id
        WHERE bs.booking_id = v_booking_id
        FOR UPDATE OF ss;

        IF v_booking_status = 'HELD' AND v_owned = v_expected THEN
            -- Still owns every seat (even if the timer just ran out and nobody
            -- took the seats yet) => confirm.
            UPDATE booking SET status = 'CONFIRMED', confirmed_at = NOW(3)
            WHERE booking_id = v_booking_id;
            UPDATE payment SET status = 'SUCCESS' WHERE payment_id = v_payment_id;
            SET p_result = 'BOOKING_CONFIRMED';
        ELSE
            -- Hold lost (seat re-sold after expiry) or booking already settled
            -- by another payment => money must go back.
            IF v_booking_status = 'HELD' THEN
                UPDATE show_seat ss
                JOIN booking_seat bs ON bs.booking_seat_id = ss.booking_seat_id
                SET ss.booking_seat_id = NULL, ss.version = ss.version + 1
                WHERE bs.booking_id = v_booking_id;
                UPDATE booking SET status = 'EXPIRED' WHERE booking_id = v_booking_id;
            END IF;
            UPDATE payment SET status = 'REFUND_PENDING' WHERE payment_id = v_payment_id;
            SET p_result = 'REFUND_INITIATED';
        END IF;
    END IF;

    UPDATE payment_webhook_event
    SET processing_result = p_result, processed_at = NOW(3)
    WHERE webhook_event_id = v_event_id;

    COMMIT;
END proc $$

-- -----------------------------------------------------------------------------
-- sp_release_expired_holds : timer that returns expired holds to inventory.
-- (sp_hold_seats already reclaims expired holds lazily, so correctness never
-- depends on this job; it keeps seat maps accurate and bookings tidy.)
-- A grace period gives in-flight payment webhooks a chance to land first.
-- -----------------------------------------------------------------------------
CREATE PROCEDURE sp_release_expired_holds(
    IN  p_grace_seconds INT,
    OUT p_released      INT
)
BEGIN
    DECLARE v_cutoff DATETIME(3);
    DECLARE v_locked INT DEFAULT 0;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    SET v_cutoff = NOW(3) - INTERVAL p_grace_seconds SECOND;

    SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
    START TRANSACTION;

    -- booking rows first (same lock order as the webhook procedure)
    SELECT COUNT(*) INTO v_locked
    FROM booking
    WHERE status = 'HELD' AND hold_expires_at < v_cutoff
    FOR UPDATE;

    UPDATE show_seat ss
    JOIN booking_seat bs ON bs.booking_seat_id = ss.booking_seat_id
    JOIN booking b       ON b.booking_id = bs.booking_id
    SET ss.booking_seat_id = NULL,
        ss.version         = ss.version + 1
    WHERE b.status = 'HELD' AND b.hold_expires_at < v_cutoff;

    UPDATE booking
    SET status = 'EXPIRED'
    WHERE status = 'HELD' AND hold_expires_at < v_cutoff;
    SET p_released = ROW_COUNT();

    COMMIT;
END $$

DELIMITER ;

-- Run the sweeper every 30 seconds (requires: SET GLOBAL event_scheduler = ON;)
CREATE EVENT ev_release_expired_holds
    ON SCHEDULE EVERY 30 SECOND
    DO CALL sp_release_expired_holds(30, @released_holds);
