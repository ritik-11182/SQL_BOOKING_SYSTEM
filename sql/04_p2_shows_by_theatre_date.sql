-- =============================================================================
-- P2 : List all shows on a given date at a given theatre, with show timings
-- Run after 02_sample_data.sql. Change the two parameters below as needed.
-- =============================================================================
USE bookmyshow;

SET @theatre_id = 1;            -- PVR: Orion Mall, Rajajinagar
SET @show_date  = CURDATE();    -- any of the next 7 dates, e.g. '2026-11-29'

-- -----------------------------------------------------------------------------
-- P2 (main answer) : one row per show with its timing
-- Access path: screen (uq_screen_theatre_name: theatre_id = ?)  ->
--              shows  (uq_show_screen_slot: screen_id = ? AND show_date = ?,
--                      already ordered by start_time) -> PK lookups on
--              movie / language / show_format.
-- -----------------------------------------------------------------------------
SELECT
    m.title                                                    AS movie,
    m.certification,
    l.name                                                     AS language,
    f.name                                                     AS format,
    sc.name                                                    AS screen,
    s.show_id,
    s.show_date,
    TIME_FORMAT(s.start_time, '%h:%i %p')                      AS show_time,
    DATE_FORMAT(TIMESTAMP(s.show_date, s.start_time)
                + INTERVAL m.duration_min MINUTE, '%h:%i %p')  AS ends_at
FROM screen sc
JOIN shows s        ON s.screen_id   = sc.screen_id
JOIN movie m        ON m.movie_id    = s.movie_id
JOIN language l     ON l.language_id = s.language_id
JOIN show_format f  ON f.format_id   = s.format_id
WHERE sc.theatre_id = @theatre_id
  AND s.show_date   = @show_date
  AND s.status      = 'SCHEDULED'
ORDER BY m.title, l.name, f.name, s.start_time;

-- -----------------------------------------------------------------------------
-- P2 (UI shape) : one row per movie + language/format, timings collapsed,
-- exactly like the BookMyShow theatre page.
-- -----------------------------------------------------------------------------
SELECT
    m.title                                               AS movie,
    m.certification,
    CONCAT(l.name, ' - ', f.name)                         AS language_format,
    GROUP_CONCAT(TIME_FORMAT(s.start_time, '%h:%i %p')
                 ORDER BY s.start_time SEPARATOR '  |  ') AS show_timings,
    COUNT(*)                                              AS shows_count
FROM screen sc
JOIN shows s        ON s.screen_id   = sc.screen_id
JOIN movie m        ON m.movie_id    = s.movie_id
JOIN language l     ON l.language_id = s.language_id
JOIN show_format f  ON f.format_id   = s.format_id
WHERE sc.theatre_id = @theatre_id
  AND s.show_date   = @show_date
  AND s.status      = 'SCHEDULED'
GROUP BY m.movie_id, m.title, m.certification, l.language_id, l.name, f.format_id, f.name
ORDER BY m.title, language_format;

-- -----------------------------------------------------------------------------
-- Supporting query : the 7-date strip at the top of the theatre page
-- -----------------------------------------------------------------------------
WITH RECURSIVE next_7_days AS (
    SELECT CURDATE() AS show_date
    UNION ALL
    SELECT show_date + INTERVAL 1 DAY FROM next_7_days
    WHERE show_date < CURDATE() + INTERVAL 6 DAY
)
SELECT
    d.show_date,
    DATE_FORMAT(d.show_date, '%a')     AS day_name,
    DATE_FORMAT(d.show_date, '%d %b')  AS label,
    EXISTS (SELECT 1
            FROM screen sc
            JOIN shows s ON s.screen_id = sc.screen_id
            WHERE sc.theatre_id = @theatre_id
              AND s.show_date   = d.show_date
              AND s.status      = 'SCHEDULED') AS has_shows
FROM next_7_days d
ORDER BY d.show_date;

-- -----------------------------------------------------------------------------
-- Supporting query : live seat availability per show (for "Fast filling" tags)
-- -----------------------------------------------------------------------------
SELECT
    s.show_id,
    m.title                                AS movie,
    TIME_FORMAT(s.start_time, '%h:%i %p')  AS show_time,
    COUNT(*)                               AS total_seats,
    SUM(CASE
            WHEN ss.booking_seat_id IS NULL                            THEN 1
            WHEN b.status = 'CONFIRMED'                                THEN 0
            WHEN b.status = 'HELD' AND b.hold_expires_at > NOW(3)      THEN 0
            ELSE 1
        END)                               AS available_seats
FROM screen sc
JOIN shows s               ON s.screen_id = sc.screen_id
JOIN movie m               ON m.movie_id  = s.movie_id
JOIN show_seat ss          ON ss.show_id  = s.show_id
LEFT JOIN booking_seat bs  ON bs.booking_seat_id = ss.booking_seat_id
LEFT JOIN booking b        ON b.booking_id = bs.booking_id
WHERE sc.theatre_id = @theatre_id
  AND s.show_date   = @show_date
  AND s.status      = 'SCHEDULED'
GROUP BY s.show_id, m.title, s.start_time
ORDER BY m.title, s.start_time;

-- Verify the index plan
EXPLAIN
SELECT m.title, s.start_time
FROM screen sc
JOIN shows s ON s.screen_id = sc.screen_id
JOIN movie m ON m.movie_id  = s.movie_id
WHERE sc.theatre_id = @theatre_id AND s.show_date = @show_date AND s.status = 'SCHEDULED';

