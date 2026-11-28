-- =============================================================================
-- BookMyShow-style ticketing backend  |  P1 : Schema (DDL)
-- Target : MySQL 8.0.16+ (InnoDB, utf8mb4).  Run this file first.
--
-- Normal forms : every table below is in BCNF (see docs/SCHEMA.md for the
--                functional-dependency analysis of each table).
-- Concurrency  : one lockable inventory row per (show, seat) -> show_seat.
--                A seat can only ever point to ONE booking line at a time,
--                so a double-booked seat is physically unrepresentable.
-- =============================================================================

DROP DATABASE IF EXISTS bookmyshow;
CREATE DATABASE bookmyshow
    DEFAULT CHARACTER SET utf8mb4
    DEFAULT COLLATE utf8mb4_0900_ai_ci;
USE bookmyshow;

-- -----------------------------------------------------------------------------
-- 1. Location & venue
-- -----------------------------------------------------------------------------
CREATE TABLE city (
    city_id     INT UNSIGNED  NOT NULL AUTO_INCREMENT,
    name        VARCHAR(100)  NOT NULL,
    state       VARCHAR(100)  NOT NULL,
    PRIMARY KEY (city_id),
    UNIQUE KEY uq_city_name_state (name, state)
) ENGINE = InnoDB;

CREATE TABLE theatre (
    theatre_id  INT UNSIGNED  NOT NULL AUTO_INCREMENT,
    city_id     INT UNSIGNED  NOT NULL,
    name        VARCHAR(150)  NOT NULL,
    address     VARCHAR(255)  NOT NULL,
    created_at  DATETIME      NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (theatre_id),
    UNIQUE KEY uq_theatre_city_name (city_id, name),
    CONSTRAINT fk_theatre_city FOREIGN KEY (city_id) REFERENCES city (city_id)
) ENGINE = InnoDB;

CREATE TABLE screen (
    screen_id   INT UNSIGNED  NOT NULL AUTO_INCREMENT,
    theatre_id  INT UNSIGNED  NOT NULL,
    name        VARCHAR(50)   NOT NULL,              -- 'Audi 1', 'IMAX'
    PRIMARY KEY (screen_id),
    UNIQUE KEY uq_screen_theatre_name (theatre_id, name),   -- also serves P2 join
    CONSTRAINT fk_screen_theatre FOREIGN KEY (theatre_id) REFERENCES theatre (theatre_id)
) ENGINE = InnoDB;

CREATE TABLE seat_category (
    seat_category_id TINYINT UNSIGNED NOT NULL AUTO_INCREMENT,
    name             VARCHAR(30)      NOT NULL,      -- 'Classic', 'Prime', 'Recliner'
    PRIMARY KEY (seat_category_id),
    UNIQUE KEY uq_seat_category_name (name)
) ENGINE = InnoDB;

-- Physical seat in a screen. Category is a property of the individual seat
-- (rows can mix e.g. wheelchair / couple seats), so there is no
-- (screen_id, row_label) -> category dependency.
CREATE TABLE seat (
    seat_id          INT UNSIGNED      NOT NULL AUTO_INCREMENT,
    screen_id        INT UNSIGNED      NOT NULL,
    seat_category_id TINYINT UNSIGNED  NOT NULL,
    row_label        VARCHAR(3)        NOT NULL,     -- 'A'
    seat_number      SMALLINT UNSIGNED NOT NULL,     -- 12
    PRIMARY KEY (seat_id),
    UNIQUE KEY uq_seat_position (screen_id, row_label, seat_number),
    KEY idx_seat_category (seat_category_id),
    CONSTRAINT chk_seat_number_positive CHECK (seat_number > 0),
    CONSTRAINT fk_seat_screen   FOREIGN KEY (screen_id)        REFERENCES screen (screen_id),
    CONSTRAINT fk_seat_category FOREIGN KEY (seat_category_id) REFERENCES seat_category (seat_category_id)
) ENGINE = InnoDB;

-- -----------------------------------------------------------------------------
-- 2. Catalogue
-- -----------------------------------------------------------------------------
CREATE TABLE movie (
    movie_id      INT UNSIGNED      NOT NULL AUTO_INCREMENT,
    title         VARCHAR(200)      NOT NULL,
    duration_min  SMALLINT UNSIGNED NOT NULL,
    certification ENUM('U', 'UA', 'A', 'S') NOT NULL,
    release_date  DATE              NOT NULL,
    PRIMARY KEY (movie_id),
    KEY idx_movie_title (title),
    CONSTRAINT chk_movie_duration CHECK (duration_min BETWEEN 1 AND 600)
) ENGINE = InnoDB;

CREATE TABLE language (
    language_id TINYINT UNSIGNED NOT NULL AUTO_INCREMENT,
    name        VARCHAR(50)      NOT NULL,           -- 'Hindi'
    iso_code    CHAR(2)          NOT NULL,           -- 'hi'
    PRIMARY KEY (language_id),
    UNIQUE KEY uq_language_name (name),
    UNIQUE KEY uq_language_iso (iso_code)
) ENGINE = InnoDB;

CREATE TABLE show_format (
    format_id TINYINT UNSIGNED NOT NULL AUTO_INCREMENT,
    name      VARCHAR(30)      NOT NULL,             -- '2D', 'IMAX 3D', '4DX'
    PRIMARY KEY (format_id),
    UNIQUE KEY uq_show_format_name (name)
) ENGINE = InnoDB;

-- -----------------------------------------------------------------------------
-- 3. Scheduling & pricing
-- -----------------------------------------------------------------------------
-- `show` is a reserved word in MySQL, hence `shows`.
-- end time is NOT stored: it is derivable from movie.duration_min (3NF).
CREATE TABLE shows (
    show_id     BIGINT UNSIGNED  NOT NULL AUTO_INCREMENT,
    movie_id    INT UNSIGNED     NOT NULL,
    screen_id   INT UNSIGNED     NOT NULL,
    language_id TINYINT UNSIGNED NOT NULL,
    format_id   TINYINT UNSIGNED NOT NULL,
    show_date   DATE             NOT NULL,
    start_time  TIME             NOT NULL,
    status      ENUM('SCHEDULED', 'CANCELLED') NOT NULL DEFAULT 'SCHEDULED',
    created_at  DATETIME         NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (show_id),
    -- A screen cannot start two shows at the same moment. Also the access path
    -- for P2: (screen_id = ? AND show_date = ?) ORDER BY start_time.
    UNIQUE KEY uq_show_screen_slot (screen_id, show_date, start_time),
    KEY idx_show_movie_date (movie_id, show_date),   -- "where is movie X playing"
    KEY idx_show_language (language_id),
    KEY idx_show_format (format_id),
    CONSTRAINT fk_show_movie    FOREIGN KEY (movie_id)    REFERENCES movie (movie_id),
    CONSTRAINT fk_show_screen   FOREIGN KEY (screen_id)   REFERENCES screen (screen_id),
    CONSTRAINT fk_show_language FOREIGN KEY (language_id) REFERENCES language (language_id),
    CONSTRAINT fk_show_format   FOREIGN KEY (format_id)   REFERENCES show_format (format_id)
) ENGINE = InnoDB;

-- Price depends on (show, seat category) -- never on the individual seat.
CREATE TABLE show_price (
    show_id          BIGINT UNSIGNED  NOT NULL,
    seat_category_id TINYINT UNSIGNED NOT NULL,
    price            DECIMAL(8, 2)    NOT NULL,
    PRIMARY KEY (show_id, seat_category_id),
    KEY idx_show_price_category (seat_category_id),
    CONSTRAINT chk_show_price_positive CHECK (price > 0),
    CONSTRAINT fk_show_price_show     FOREIGN KEY (show_id)          REFERENCES shows (show_id),
    CONSTRAINT fk_show_price_category FOREIGN KEY (seat_category_id) REFERENCES seat_category (seat_category_id)
) ENGINE = InnoDB;

-- -----------------------------------------------------------------------------
-- 4. Users, bookings & seat inventory
-- -----------------------------------------------------------------------------
CREATE TABLE app_user (
    user_id    BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
    full_name  VARCHAR(120)    NOT NULL,
    email      VARCHAR(255)    NOT NULL,
    phone      VARCHAR(15)     NOT NULL,
    created_at DATETIME        NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (user_id),
    UNIQUE KEY uq_user_email (email),
    UNIQUE KEY uq_user_phone (phone)
) ENGINE = InnoDB;

-- A booking starts life as a timed HOLD and becomes CONFIRMED only after a
-- successful payment webhook. Total amount is NOT stored (derivable from
-- booking_seat.price).
CREATE TABLE booking (
    booking_id        BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
    user_id           BIGINT UNSIGNED NOT NULL,
    show_id           BIGINT UNSIGNED NOT NULL,
    client_request_id VARCHAR(64)     NOT NULL,      -- idempotency key sent by the app
    status            ENUM('HELD', 'CONFIRMED', 'EXPIRED', 'CANCELLED') NOT NULL DEFAULT 'HELD',
    hold_expires_at   DATETIME(3)     NOT NULL,
    created_at        DATETIME(3)     NOT NULL DEFAULT CURRENT_TIMESTAMP(3),
    confirmed_at      DATETIME(3)     NULL,
    updated_at        DATETIME(3)     NOT NULL DEFAULT CURRENT_TIMESTAMP(3) ON UPDATE CURRENT_TIMESTAMP(3),
    PRIMARY KEY (booking_id),
    UNIQUE KEY uq_booking_user_request (user_id, client_request_id),  -- retry-safe "hold" API
    KEY idx_booking_status_expiry (status, hold_expires_at),          -- expiry sweeper
    KEY idx_booking_show (show_id),
    CONSTRAINT fk_booking_user FOREIGN KEY (user_id) REFERENCES app_user (user_id),
    CONSTRAINT fk_booking_show FOREIGN KEY (show_id) REFERENCES shows (show_id)
) ENGINE = InnoDB;

-- The seats a booking asked for, with the price snapshot at booking time.
-- Immutable once written: it records what the user tried to buy even if a
-- seat is later lost because the hold expired.
CREATE TABLE booking_seat (
    booking_seat_id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
    booking_id      BIGINT UNSIGNED NOT NULL,
    seat_id         INT UNSIGNED    NOT NULL,
    price           DECIMAL(8, 2)   NOT NULL,
    PRIMARY KEY (booking_seat_id),
    UNIQUE KEY uq_booking_seat (booking_id, seat_id),
    UNIQUE KEY uq_booking_seat_claim (booking_seat_id, seat_id),     -- target of show_seat composite FK
    KEY idx_booking_seat_seat (seat_id),
    CONSTRAINT chk_booking_seat_price CHECK (price > 0),
    CONSTRAINT fk_booking_seat_booking FOREIGN KEY (booking_id) REFERENCES booking (booking_id),
    CONSTRAINT fk_booking_seat_seat    FOREIGN KEY (seat_id)    REFERENCES seat (seat_id)
) ENGINE = InnoDB;

-- *** The concurrency-control table ***
-- One row per (show, seat), created when the show is scheduled. This is the row
-- that is locked (SELECT ... FOR UPDATE) when seats are held.
--   booking_seat_id IS NULL                    -> seat free
--   booking_seat_id -> booking HELD (live)     -> seat on hold
--   booking_seat_id -> booking HELD (expired)  -> free (lazily reclaimable)
--   booking_seat_id -> booking CONFIRMED       -> sold
-- A single column can hold a single owner => no double booking, by construction.
-- UNIQUE(booking_seat_id): a booking line can own at most one show-seat.
-- Composite FK guarantees the owning booking line is for this very seat.
CREATE TABLE show_seat (
    show_id         BIGINT UNSIGNED NOT NULL,
    seat_id         INT UNSIGNED    NOT NULL,
    booking_seat_id BIGINT UNSIGNED NULL,
    version         INT UNSIGNED    NOT NULL DEFAULT 0,   -- bumped on every ownership change (optimistic-lock token / audit)
    updated_at      DATETIME(3)     NOT NULL DEFAULT CURRENT_TIMESTAMP(3) ON UPDATE CURRENT_TIMESTAMP(3),
    PRIMARY KEY (show_id, seat_id),
    UNIQUE KEY uq_show_seat_owner (booking_seat_id),
    KEY idx_show_seat_owner_seat (booking_seat_id, seat_id),
    KEY idx_show_seat_seat (seat_id),
    CONSTRAINT fk_show_seat_show  FOREIGN KEY (show_id) REFERENCES shows (show_id),
    CONSTRAINT fk_show_seat_seat  FOREIGN KEY (seat_id) REFERENCES seat (seat_id),
    CONSTRAINT fk_show_seat_owner FOREIGN KEY (booking_seat_id, seat_id)
        REFERENCES booking_seat (booking_seat_id, seat_id)
) ENGINE = InnoDB;

-- -----------------------------------------------------------------------------
-- 5. Payments & idempotent webhooks
-- -----------------------------------------------------------------------------
CREATE TABLE payment (
    payment_id       BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
    booking_id       BIGINT UNSIGNED NOT NULL,
    gateway          VARCHAR(30)     NOT NULL,       -- 'RAZORPAY', 'STRIPE'
    gateway_order_id VARCHAR(64)     NOT NULL,
    amount           DECIMAL(10, 2)  NOT NULL,
    currency         CHAR(3)         NOT NULL DEFAULT 'INR',
    status           ENUM('CREATED', 'SUCCESS', 'FAILED', 'REFUND_PENDING', 'REFUNDED') NOT NULL DEFAULT 'CREATED',
    created_at       DATETIME(3)     NOT NULL DEFAULT CURRENT_TIMESTAMP(3),
    updated_at       DATETIME(3)     NOT NULL DEFAULT CURRENT_TIMESTAMP(3) ON UPDATE CURRENT_TIMESTAMP(3),
    PRIMARY KEY (payment_id),
    UNIQUE KEY uq_payment_gateway_order (gateway, gateway_order_id),
    KEY idx_payment_booking (booking_id),
    CONSTRAINT chk_payment_amount CHECK (amount > 0),
    CONSTRAINT fk_payment_booking FOREIGN KEY (booking_id) REFERENCES booking (booking_id)
) ENGINE = InnoDB;

-- Inbox / de-duplication table. The UNIQUE(gateway, gateway_event_id) key is
-- the idempotency guarantee: a replayed webhook can never be processed twice.
CREATE TABLE payment_webhook_event (
    webhook_event_id  BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
    gateway           VARCHAR(30)     NOT NULL,
    gateway_event_id  VARCHAR(64)     NOT NULL,
    gateway_order_id  VARCHAR(64)     NOT NULL,
    event_type        VARCHAR(40)     NOT NULL,      -- 'payment.captured', 'payment.failed'
    payload           JSON            NOT NULL,
    processing_result VARCHAR(40)     NULL,
    received_at       DATETIME(3)     NOT NULL DEFAULT CURRENT_TIMESTAMP(3),
    processed_at      DATETIME(3)     NULL,
    PRIMARY KEY (webhook_event_id),
    UNIQUE KEY uq_webhook_gateway_event (gateway, gateway_event_id),
    KEY idx_webhook_order (gateway, gateway_order_id)
) ENGINE = InnoDB;

