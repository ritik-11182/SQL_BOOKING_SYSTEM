-- =============================================================================
-- Concurrency walkthrough + invariant checks
-- Run after 03_booking_procedures.sql. Every step is deterministic: it relies
-- on show 11 (tomorrow 12:00, IMAX screen) created by 02_sample_data.sql.
-- =============================================================================
USE bookmyshow;

SET @show_id = 11;
SET @seat_A1 = (SELECT seat_id FROM seat WHERE screen_id = 3 AND row_label = 'A' AND seat_number = 1);
SET @seat_A2 = (SELECT seat_id FROM seat WHERE screen_id = 3 AND row_label = 'A' AND seat_number = 2);

-- -----------------------------------------------------------------------------
-- Step 1 : User 1 holds A1 + A2. A1 is still pointed at by booking 3 whose hold
--          EXPIRED, so it is reclaimed lazily (no need to wait for the sweeper).
-- -----------------------------------------------------------------------------
CALL sp_hold_seats(1, @show_id, JSON_ARRAY(@seat_A1, @seat_A2), 'demo-req-0001', 600, @b1, @r1);
SELECT 'step 1: hold A1+A2' AS step, @b1 AS booking_id, @r1 AS result;          -- HELD

-- Step 2 : network retry of the same request => same booking, no new hold
CALL sp_hold_seats(1, @show_id, JSON_ARRAY(@seat_A1, @seat_A2), 'demo-req-0001', 600, @b2, @r2);
SELECT 'step 2: client retry' AS step, @b2 AS booking_id, @r2 AS result;        -- DUPLICATE_REQUEST, same id

-- Step 3 : another user wants A2 => all-or-nothing rejection
CALL sp_hold_seats(3, @show_id, JSON_ARRAY(@seat_A2), 'demo-req-0002', 600, @b3, @r3);
SELECT 'step 3: competing hold' AS step, @b3 AS booking_id, @r3 AS result;      -- SEAT_UNAVAILABLE

-- -----------------------------------------------------------------------------
-- Step 4 : payment for step-1 booking; the gateway delivers the webhook twice
-- -----------------------------------------------------------------------------
INSERT INTO payment (booking_id, gateway, gateway_order_id, amount)
SELECT @b1, 'RAZORPAY', 'order_demo_0001', SUM(price) FROM booking_seat WHERE booking_id = @b1;
SET @amt1 = (SELECT amount FROM payment WHERE gateway_order_id = 'order_demo_0001');

CALL sp_process_payment_webhook('RAZORPAY', 'evt_demo_0001', 'order_demo_0001', 'payment.captured', @amt1,
                                JSON_OBJECT('order_id', 'order_demo_0001', 'amount', @amt1), @w1);
CALL sp_process_payment_webhook('RAZORPAY', 'evt_demo_0001', 'order_demo_0001', 'payment.captured', @amt1,
                                JSON_OBJECT('order_id', 'order_demo_0001', 'amount', @amt1), @w2);
-- gateway retries with a NEW event id for the same order (state-machine guard)
CALL sp_process_payment_webhook('RAZORPAY', 'evt_demo_0002', 'order_demo_0001', 'payment.captured', @amt1,
                                JSON_OBJECT('order_id', 'order_demo_0001', 'amount', @amt1), @w3);
SELECT 'step 4: webhook x3' AS step, @w1 AS first_delivery, @w2 AS replay, @w3 AS new_event_same_order;
-- BOOKING_CONFIRMED | DUPLICATE_IGNORED | ALREADY_FINAL

-- -----------------------------------------------------------------------------
-- Step 5 : late payment for booking 3 (its hold expired and A1 was re-sold in
--          step 1) => must NOT confirm; refund instead.
-- -----------------------------------------------------------------------------
INSERT INTO payment (booking_id, gateway, gateway_order_id, amount)
SELECT 3, 'RAZORPAY', 'order_demo_late_03', SUM(price) FROM booking_seat WHERE booking_id = 3;
SET @amt3 = (SELECT amount FROM payment WHERE gateway_order_id = 'order_demo_late_03');
CALL sp_process_payment_webhook('RAZORPAY', 'evt_demo_0003', 'order_demo_late_03', 'payment.captured', @amt3,
                                JSON_OBJECT('order_id', 'order_demo_late_03', 'amount', @amt3), @w4);
SELECT 'step 5: late webhook' AS step, @w4 AS result;                           -- REFUND_INITIATED

-- Step 6 : run the hold-expiry timer by hand (normally ev_release_expired_holds)
CALL sp_release_expired_holds(0, @released);
SELECT 'step 6: sweeper' AS step, @released AS holds_released;

-- -----------------------------------------------------------------------------
-- Seat map for the show
-- -----------------------------------------------------------------------------
SELECT se.row_label, se.seat_number, c.name AS category, sp.price,
       CASE
           WHEN ss.booking_seat_id IS NULL                       THEN 'AVAILABLE'
           WHEN b.status = 'CONFIRMED'                           THEN 'BOOKED'
           WHEN b.status = 'HELD' AND b.hold_expires_at > NOW(3) THEN 'HELD'
           ELSE 'AVAILABLE'
       END AS seat_status,
       b.booking_id
FROM show_seat ss
JOIN seat se              ON se.seat_id = ss.seat_id
JOIN seat_category c      ON c.seat_category_id = se.seat_category_id
JOIN show_price sp        ON sp.show_id = ss.show_id AND sp.seat_category_id = se.seat_category_id
LEFT JOIN booking_seat bs ON bs.booking_seat_id = ss.booking_seat_id
LEFT JOIN booking b       ON b.booking_id = bs.booking_id
WHERE ss.show_id = @show_id
ORDER BY se.row_label, se.seat_number;

-- -----------------------------------------------------------------------------
-- Invariants - every query below MUST return zero rows
-- -----------------------------------------------------------------------------
-- I1: no seat confirmed twice for the same show
SELECT 'I1 double-booked seat' AS violation, b.show_id, bs.seat_id, COUNT(*) AS bookings
FROM booking b
JOIN booking_seat bs ON bs.booking_id = b.booking_id
WHERE b.status = 'CONFIRMED'
GROUP BY b.show_id, bs.seat_id
HAVING COUNT(*) > 1;

-- I2: every CONFIRMED booking still owns all of its seats
SELECT 'I2 confirmed booking lost a seat' AS violation, b.booking_id, bs.seat_id
FROM booking b
JOIN booking_seat bs   ON bs.booking_id = b.booking_id
LEFT JOIN show_seat ss ON ss.show_id = b.show_id AND ss.booking_seat_id = bs.booking_seat_id
WHERE b.status = 'CONFIRMED' AND ss.seat_id IS NULL;

-- I3: a SUCCESS payment always belongs to a CONFIRMED booking ...
SELECT 'I3 paid but not confirmed' AS violation, p.payment_id, b.booking_id, b.status AS booking_status
FROM payment p JOIN booking b ON b.booking_id = p.booking_id
WHERE p.status = 'SUCCESS' AND b.status <> 'CONFIRMED';

-- ... and no booking is charged successfully twice
SELECT 'I3b booking with >1 successful payment' AS violation, booking_id, COUNT(*) AS n
FROM payment WHERE status = 'SUCCESS'
GROUP BY booking_id HAVING COUNT(*) > 1;

-- I4: a seat row only points at a booking line of the same show
SELECT 'I4 cross-show ownership' AS violation, ss.show_id, ss.seat_id, b.show_id AS booking_show
FROM show_seat ss
JOIN booking_seat bs ON bs.booking_seat_id = ss.booking_seat_id
JOIN booking b       ON b.booking_id = bs.booking_id
WHERE b.show_id <> ss.show_id;

-- -----------------------------------------------------------------------------
-- Manual two-session race (open two mysql consoles):
--   Session A:  SET TRANSACTION ISOLATION LEVEL READ COMMITTED; START TRANSACTION;
--               SELECT * FROM show_seat WHERE show_id = 11 AND seat_id = <C3> FOR UPDATE;
--   Session B:  CALL sp_hold_seats(2, 11, JSON_ARRAY(<C3>), 'race-b', 600, @b, @r);   -- blocks
--   Session A:  COMMIT;                     -- B unblocks and gets HELD
--   Session A:  CALL sp_hold_seats(3, 11, JSON_ARRAY(<C3>), 'race-a', 600, @b, @r);
--               SELECT @r;                  -- SEAT_UNAVAILABLE
-- -----------------------------------------------------------------------------
