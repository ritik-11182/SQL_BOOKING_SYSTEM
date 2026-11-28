-- =============================================================================
-- P1 : Sample data
-- Run after 01_schema.sql. Show dates are RELATIVE to CURDATE() so the
-- "next 7 dates" UI and the P2 query always return data whenever this is run.
-- =============================================================================
USE bookmyshow;
SET SQL_SAFE_UPDATES = 0;   -- MySQL Workbench safe-update mode blocks the set-based UPDATE below

-- ---------------------------------------------------------------- location
INSERT INTO city (city_id, name, state) VALUES
    (1, 'Bengaluru', 'Karnataka'),
    (2, 'Mumbai',    'Maharashtra'),
    (3, 'Hyderabad', 'Telangana');

INSERT INTO theatre (theatre_id, city_id, name, address) VALUES
    (1, 1, 'PVR: Orion Mall, Rajajinagar',              'Dr Rajkumar Rd, Rajajinagar, Bengaluru 560055'),
    (2, 1, 'INOX: Garuda Mall, Magrath Road',           'Magrath Rd, Ashok Nagar, Bengaluru 560025'),
    (3, 2, 'PVR ICON: Phoenix Palladium, Lower Parel', 'Senapati Bapat Marg, Lower Parel, Mumbai 400013');

INSERT INTO screen (screen_id, theatre_id, name) VALUES
    (1, 1, 'Audi 1'),
    (2, 1, 'Audi 2'),
    (3, 1, 'IMAX'),
    (4, 2, 'Screen 1'),
    (5, 3, 'Screen 1');

INSERT INTO seat_category (seat_category_id, name) VALUES
    (1, 'Classic'),
    (2, 'Prime'),
    (3, 'Recliner');

-- 3 rows x 5 seats per screen (row A = Classic, B = Prime, C = Recliner)
INSERT INTO seat (screen_id, seat_category_id, row_label, seat_number)
SELECT sc.screen_id, r.seat_category_id, r.row_label, n.seat_number
FROM screen sc
CROSS JOIN (SELECT 'A' AS row_label, 1 AS seat_category_id
            UNION ALL SELECT 'B', 2
            UNION ALL SELECT 'C', 3) AS r
CROSS JOIN (SELECT 1 AS seat_number UNION ALL SELECT 2 UNION ALL SELECT 3
            UNION ALL SELECT 4 UNION ALL SELECT 5) AS n
ORDER BY sc.screen_id, r.row_label, n.seat_number;

-- ---------------------------------------------------------------- catalogue
INSERT INTO movie (movie_id, title, duration_min, certification, release_date) VALUES
    (1, 'Dune: Part Two', 166, 'UA', '2024-03-01'),
    (2, 'Kalki 2898 AD',  181, 'UA', '2024-06-27'),
    (3, 'Inside Out 2',    96, 'U',  '2024-06-14'),
    (4, 'Stree 2',        150, 'UA', '2024-08-15');

INSERT INTO language (language_id, name, iso_code) VALUES
    (1, 'English', 'en'),
    (2, 'Hindi',   'hi'),
    (3, 'Kannada', 'kn'),
    (4, 'Telugu',  'te'),
    (5, 'Tamil',   'ta');

INSERT INTO show_format (format_id, name) VALUES
    (1, '2D'),
    (2, '3D'),
    (3, 'IMAX 2D'),
    (4, 'IMAX 3D'),
    (5, '4DX');

-- ---------------------------------------------------------------- shows
INSERT INTO shows (show_id, movie_id, screen_id, language_id, format_id, show_date, start_time, status) VALUES
    -- Theatre 1 (PVR Orion), TODAY
    ( 1, 1, 3, 1, 3, CURDATE(),                     '10:00:00', 'SCHEDULED'),
    ( 2, 1, 3, 1, 3, CURDATE(),                     '14:00:00', 'SCHEDULED'),
    ( 3, 1, 3, 1, 3, CURDATE(),                     '19:30:00', 'SCHEDULED'),
    ( 4, 2, 1, 2, 2, CURDATE(),                     '09:30:00', 'SCHEDULED'),
    ( 5, 2, 1, 4, 2, CURDATE(),                     '13:45:00', 'SCHEDULED'),
    ( 6, 2, 1, 2, 2, CURDATE(),                     '18:15:00', 'SCHEDULED'),
    ( 7, 3, 2, 1, 1, CURDATE(),                     '11:00:00', 'SCHEDULED'),
    ( 8, 3, 2, 1, 1, CURDATE(),                     '16:20:00', 'SCHEDULED'),
    ( 9, 4, 2, 2, 1, CURDATE(),                     '21:45:00', 'SCHEDULED'),
    (10, 4, 1, 2, 1, CURDATE(),                     '22:30:00', 'CANCELLED'),  -- must NOT appear in P2
    -- Theatre 1, upcoming days
    (11, 1, 3, 1, 3, CURDATE() + INTERVAL 1 DAY,    '12:00:00', 'SCHEDULED'),
    (12, 4, 2, 2, 1, CURDATE() + INTERVAL 1 DAY,    '15:00:00', 'SCHEDULED'),
    (13, 2, 1, 4, 2, CURDATE() + INTERVAL 1 DAY,    '20:00:00', 'SCHEDULED'),
    (14, 3, 2, 1, 1, CURDATE() + INTERVAL 2 DAY,    '10:30:00', 'SCHEDULED'),
    (15, 1, 3, 1, 4, CURDATE() + INTERVAL 6 DAY,    '18:00:00', 'SCHEDULED'),
    (16, 1, 3, 1, 3, CURDATE() + INTERVAL 8 DAY,    '18:00:00', 'SCHEDULED'),  -- outside 7-day window
    -- Other theatres, TODAY (must NOT appear in P2 for theatre 1)
    (17, 4, 4, 2, 1, CURDATE(),                     '19:00:00', 'SCHEDULED'),
    (18, 1, 5, 1, 1, CURDATE(),                     '20:00:00', 'SCHEDULED');

-- Price matrix: base by category + surcharge by format
INSERT INTO show_price (show_id, seat_category_id, price)
SELECT s.show_id,
       c.seat_category_id,
       CASE c.seat_category_id WHEN 1 THEN 200 WHEN 2 THEN 300 ELSE 500 END
     + CASE s.format_id        WHEN 3 THEN 150 WHEN 4 THEN 200 WHEN 2 THEN 50 WHEN 5 THEN 250 ELSE 0 END
FROM shows s
CROSS JOIN seat_category c;

-- Seat inventory: one lockable row per (show, seat) for every scheduled show
INSERT INTO show_seat (show_id, seat_id)
SELECT s.show_id, se.seat_id
FROM shows s
JOIN seat se ON se.screen_id = s.screen_id
WHERE s.status = 'SCHEDULED';

-- ---------------------------------------------------------------- users
INSERT INTO app_user (user_id, full_name, email, phone) VALUES
    (1, 'Aarav Sharma', 'aarav.sharma@example.com', '+919800000001'),
    (2, 'Diya Iyer',    'diya.iyer@example.com',    '+919800000002'),
    (3, 'Kabir Khan',   'kabir.khan@example.com',   '+919800000003');

-- ---------------------------------------------------------------- bookings
-- 1 : CONFIRMED (paid) - show 3, seats C1, C2 (Recliner)
-- 2 : HELD, live hold   - show 11, seats B3, B4 (expires in 15 min)
-- 3 : HELD, hold already EXPIRED - show 11, seat A1 (lazily reclaimable)
INSERT INTO booking (booking_id, user_id, show_id, client_request_id, status, hold_expires_at, created_at, confirmed_at) VALUES
    (1, 1,  3, '6f1c2a9e-0d4b-4a51-9c39-0a0d1f6b1a01', 'CONFIRMED', NOW(3) - INTERVAL 60 MINUTE, NOW(3) - INTERVAL 70 MINUTE, NOW(3) - INTERVAL 66 MINUTE),
    (2, 2, 11, '0b7e4f6d-8c2a-4e13-a7b1-5e3c2d9f0a02', 'HELD',      NOW(3) + INTERVAL 15 MINUTE, NOW(3),                     NULL),
    (3, 3, 11, 'c4d8e2f1-3a6b-4c7d-9e0f-1a2b3c4d5e03', 'HELD',      NOW(3) - INTERVAL 5 MINUTE,  NOW(3) - INTERVAL 15 MINUTE, NULL);

INSERT INTO booking_seat (booking_id, seat_id, price)
SELECT b.booking_id, se.seat_id, sp.price
FROM booking b
JOIN shows s       ON s.show_id = b.show_id
JOIN seat se       ON se.screen_id = s.screen_id
JOIN show_price sp ON sp.show_id = s.show_id AND sp.seat_category_id = se.seat_category_id
JOIN (SELECT 1 AS booking_id, 'C' AS row_label, 1 AS seat_number
      UNION ALL SELECT 1, 'C', 2
      UNION ALL SELECT 2, 'B', 3
      UNION ALL SELECT 2, 'B', 4
      UNION ALL SELECT 3, 'A', 1) AS wanted
  ON wanted.booking_id = b.booking_id
 AND wanted.row_label  = se.row_label
 AND wanted.seat_number = se.seat_number
ORDER BY b.booking_id, se.seat_id;

-- Point each show_seat at its owning booking line
UPDATE show_seat ss
JOIN booking_seat bs ON bs.seat_id = ss.seat_id
JOIN booking b       ON b.booking_id = bs.booking_id AND b.show_id = ss.show_id
SET ss.booking_seat_id = bs.booking_seat_id,
    ss.version         = ss.version + 1;

-- ---------------------------------------------------------------- payments
INSERT INTO payment (payment_id, booking_id, gateway, gateway_order_id, amount, status) VALUES
    (1, 1, 'RAZORPAY', 'order_P1A2B3C4D5', (SELECT SUM(price) FROM booking_seat WHERE booking_id = 1), 'SUCCESS'),
    (2, 2, 'RAZORPAY', 'order_Q9X8Y7Z6W5', (SELECT SUM(price) FROM booking_seat WHERE booking_id = 2), 'CREATED');

INSERT INTO payment_webhook_event
    (gateway, gateway_event_id, gateway_order_id, event_type, payload, processing_result, received_at, processed_at)
VALUES
    ('RAZORPAY', 'evt_000000000001', 'order_P1A2B3C4D5', 'payment.captured',
     JSON_OBJECT('order_id', 'order_P1A2B3C4D5', 'amount', 1300.00, 'currency', 'INR', 'status', 'captured'),
     'BOOKING_CONFIRMED', NOW(3) - INTERVAL 66 MINUTE, NOW(3) - INTERVAL 66 MINUTE);

