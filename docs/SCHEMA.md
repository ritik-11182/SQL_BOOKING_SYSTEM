# BookMyShow ticketing backend: schema and locking design

This document covers **P1** (entities, tables, normalization, sample rows, concurrency strategy) and **P2** (shows at a theatre on a date). All SQL is in [`/sql`](../sql) and runs directly on **MySQL 8.0.16+**.

| File | Purpose |
|---|---|
| [`01_schema.sql`](../sql/01_schema.sql) | **P1** DDL: 15 tables, keys, FKs, CHECKs, indexes |
| [`02_sample_data.sql`](../sql/02_sample_data.sql) | **P1** sample rows (dates are relative to `CURDATE()`) |
| [`03_booking_procedures.sql`](../sql/03_booking_procedures.sql) | **P1** locking: seat hold, idempotent webhook, hold-expiry timer |
| [`04_p2_shows_by_theatre_date.sql`](../sql/04_p2_shows_by_theatre_date.sql) | **P2** query, plus the 7-date strip and seat-availability queries |
| [`05_concurrency_demo.sql`](../sql/05_concurrency_demo.sql) | Step-by-step race scenarios and invariant checks |
| [`tests/load_test.py`](../tests/load_test.py) | Multi-threaded load and concurrency test |

---

## 1. Entities and relationships

```mermaid
erDiagram
    CITY ||--o{ THEATRE : has
    THEATRE ||--o{ SCREEN : has
    SCREEN ||--o{ SEAT : contains
    SEAT_CATEGORY ||--o{ SEAT : classifies
    MOVIE ||--o{ SHOWS : "screened as"
    SCREEN ||--o{ SHOWS : hosts
    LANGUAGE ||--o{ SHOWS : "audio in"
    SHOW_FORMAT ||--o{ SHOWS : "projected in"
    SHOWS ||--o{ SHOW_PRICE : "priced by"
    SEAT_CATEGORY ||--o{ SHOW_PRICE : "priced for"
    SHOWS ||--o{ SHOW_SEAT : "inventory of"
    SEAT ||--o{ SHOW_SEAT : "instance of"
    APP_USER ||--o{ BOOKING : makes
    SHOWS ||--o{ BOOKING : "booked for"
    BOOKING ||--|{ BOOKING_SEAT : requests
    SEAT ||--o{ BOOKING_SEAT : "requested seat"
    BOOKING_SEAT |o--o| SHOW_SEAT : "currently owns"
    BOOKING ||--o{ PAYMENT : "paid by"
    PAYMENT ||--o{ PAYMENT_WEBHOOK_EVENT : "notified by"
```

| Entity | What it represents |
|---|---|
| `city` | A city where theatres operate |
| `theatre` | A cinema complex, e.g. *PVR: Orion Mall* |
| `screen` | An auditorium inside a theatre (*Audi 1*, *IMAX*) |
| `seat_category` | Classic, Prime or Recliner |
| `seat` | A physical seat in a screen (row and number) |
| `movie` | A film in the catalogue |
| `language` | Audio language of a show |
| `show_format` | 2D, 3D, IMAX 2D, IMAX 3D, 4DX |
| `shows` | One screening: movie + screen + language + format + date + start time (`show` is a reserved word in MySQL) |
| `show_price` | Ticket price for a seat category in a show |
| `app_user` | A customer |
| `booking` | A user's order for a show. It starts as a timed **hold** and becomes **confirmed** after payment |
| `booking_seat` | The seats requested by a booking, with the price at the time of booking |
| `show_seat` | **The locking table.** One row per (show, seat), pointing to the booking line that owns it now |
| `payment` | A payment-gateway order for a booking |
| `payment_webhook_event` | Every webhook received. Used to de-duplicate webhooks so each is processed once |

---

## 2. Tables, attributes and example rows

Legend: **PK** primary key · **UK** unique key · **FK** foreign key

### 2.1 `city`
| Column | Type | Constraints |
|---|---|---|
| city_id | INT UNSIGNED | **PK**, auto-increment |
| name | VARCHAR(100) | NOT NULL, UK(name, state) |
| state | VARCHAR(100) | NOT NULL |

| city_id | name | state |
|---|---|---|
| 1 | Bengaluru | Karnataka |
| 2 | Mumbai | Maharashtra |
| 3 | Hyderabad | Telangana |

### 2.2 `theatre`
| Column | Type | Constraints |
|---|---|---|
| theatre_id | INT UNSIGNED | **PK** |
| city_id | INT UNSIGNED | **FK** → city, UK(city_id, name) |
| name | VARCHAR(150) | NOT NULL |
| address | VARCHAR(255) | NOT NULL |
| created_at | DATETIME | default now |

| theatre_id | city_id | name | address |
|---|---|---|---|
| 1 | 1 | PVR: Orion Mall, Rajajinagar | Dr Rajkumar Rd, Rajajinagar, Bengaluru 560055 |
| 2 | 1 | INOX: Garuda Mall, Magrath Road | Magrath Rd, Ashok Nagar, Bengaluru 560025 |
| 3 | 2 | PVR ICON: Phoenix Palladium, Lower Parel | Senapati Bapat Marg, Lower Parel, Mumbai 400013 |

### 2.3 `screen`
| Column | Type | Constraints |
|---|---|---|
| screen_id | INT UNSIGNED | **PK** |
| theatre_id | INT UNSIGNED | **FK** → theatre, UK(theatre_id, name) |
| name | VARCHAR(50) | NOT NULL |

| screen_id | theatre_id | name |
|---|---|---|
| 1 | 1 | Audi 1 |
| 2 | 1 | Audi 2 |
| 3 | 1 | IMAX |
| 4 | 2 | Screen 1 |

### 2.4 `seat_category`
| Column | Type | Constraints |
|---|---|---|
| seat_category_id | TINYINT UNSIGNED | **PK** |
| name | VARCHAR(30) | **UK** |

| seat_category_id | name |
|---|---|
| 1 | Classic |
| 2 | Prime |
| 3 | Recliner |

### 2.5 `seat`
| Column | Type | Constraints |
|---|---|---|
| seat_id | INT UNSIGNED | **PK** |
| screen_id | INT UNSIGNED | **FK** → screen |
| seat_category_id | TINYINT UNSIGNED | **FK** → seat_category |
| row_label | VARCHAR(3) | NOT NULL |
| seat_number | SMALLINT UNSIGNED | CHECK > 0; **UK(screen_id, row_label, seat_number)** |

| seat_id | screen_id | seat_category_id | row_label | seat_number |
|---|---|---|---|---|
| 31 | 3 | 1 | A | 1 |
| 38 | 3 | 2 | B | 3 |
| 41 | 3 | 3 | C | 1 |

### 2.6 `movie`
| Column | Type | Constraints |
|---|---|---|
| movie_id | INT UNSIGNED | **PK** |
| title | VARCHAR(200) | NOT NULL, indexed |
| duration_min | SMALLINT UNSIGNED | CHECK 1–600 |
| certification | ENUM('U','UA','A','S') | NOT NULL |
| release_date | DATE | NOT NULL |

| movie_id | title | duration_min | certification | release_date |
|---|---|---|---|---|
| 1 | Dune: Part Two | 166 | UA | 2024-03-01 |
| 2 | Kalki 2898 AD | 181 | UA | 2024-06-27 |
| 3 | Inside Out 2 | 96 | U | 2024-06-14 |
| 4 | Stree 2 | 150 | UA | 2024-08-15 |

### 2.7 `language` and 2.8 `show_format`
| language_id (PK) | name (UK) | iso_code (UK) |
|---|---|---|
| 1 | English | en |
| 2 | Hindi | hi |
| 4 | Telugu | te |

| format_id (PK) | name (UK) |
|---|---|
| 1 | 2D |
| 2 | 3D |
| 3 | IMAX 2D |
| 4 | IMAX 3D |

### 2.9 `shows`
| Column | Type | Constraints |
|---|---|---|
| show_id | BIGINT UNSIGNED | **PK** |
| movie_id | INT UNSIGNED | **FK** → movie, IDX(movie_id, show_date) |
| screen_id | INT UNSIGNED | **FK** → screen |
| language_id | TINYINT UNSIGNED | **FK** → language |
| format_id | TINYINT UNSIGNED | **FK** → show_format |
| show_date | DATE | NOT NULL |
| start_time | TIME | NOT NULL; **UK(screen_id, show_date, start_time)** |
| status | ENUM('SCHEDULED','CANCELLED') | default SCHEDULED |
| created_at | DATETIME | default now |

| show_id | movie_id | screen_id | language_id | format_id | show_date | start_time | status |
|---|---|---|---|---|---|---|---|
| 1 | 1 | 3 | 1 | 3 | *today* | 10:00:00 | SCHEDULED |
| 4 | 2 | 1 | 2 | 2 | *today* | 09:30:00 | SCHEDULED |
| 10 | 4 | 1 | 2 | 1 | *today* | 22:30:00 | CANCELLED |
| 11 | 1 | 3 | 1 | 3 | *today + 1* | 12:00:00 | SCHEDULED |

### 2.10 `show_price`
| Column | Type | Constraints |
|---|---|---|
| show_id | BIGINT UNSIGNED | **PK**(show_id, seat_category_id), **FK** → shows |
| seat_category_id | TINYINT UNSIGNED | **FK** → seat_category |
| price | DECIMAL(8,2) | CHECK > 0 |

| show_id | seat_category_id | price |
|---|---|---|
| 3 | 1 | 350.00 |
| 3 | 2 | 450.00 |
| 3 | 3 | 650.00 |

### 2.11 `app_user`
| Column | Type | Constraints |
|---|---|---|
| user_id | BIGINT UNSIGNED | **PK** |
| full_name | VARCHAR(120) | NOT NULL |
| email | VARCHAR(255) | **UK** |
| phone | VARCHAR(15) | **UK** |
| created_at | DATETIME | default now |

| user_id | full_name | email | phone |
|---|---|---|---|
| 1 | Aarav Sharma | aarav.sharma@example.com | +919800000001 |
| 2 | Diya Iyer | diya.iyer@example.com | +919800000002 |

### 2.12 `booking`
| Column | Type | Constraints |
|---|---|---|
| booking_id | BIGINT UNSIGNED | **PK** |
| user_id | BIGINT UNSIGNED | **FK** → app_user |
| show_id | BIGINT UNSIGNED | **FK** → shows |
| client_request_id | VARCHAR(64) | **UK(user_id, client_request_id)**, so retried hold requests are safe |
| status | ENUM('HELD','CONFIRMED','EXPIRED','CANCELLED') | default HELD; IDX(status, hold_expires_at) |
| hold_expires_at | DATETIME(3) | NOT NULL |
| created_at / confirmed_at / updated_at | DATETIME(3) | audit |

| booking_id | user_id | show_id | status | hold_expires_at |
|---|---|---|---|---|
| 1 | 1 | 3 | CONFIRMED | now − 60 min |
| 2 | 2 | 11 | HELD | now + 15 min (live hold) |
| 3 | 3 | 11 | HELD | now − 5 min (expired; the seat can be taken) |

### 2.13 `booking_seat`
| Column | Type | Constraints |
|---|---|---|
| booking_seat_id | BIGINT UNSIGNED | **PK** |
| booking_id | BIGINT UNSIGNED | **FK** → booking, **UK(booking_id, seat_id)** |
| seat_id | INT UNSIGNED | **FK** → seat |
| price | DECIMAL(8,2) | price at the time of booking |

| booking_seat_id | booking_id | seat_id | price |
|---|---|---|---|
| 1 | 1 | 41 (C1) | 650.00 |
| 2 | 1 | 42 (C2) | 650.00 |
| 3 | 2 | 38 (B3) | 450.00 |
| 4 | 2 | 39 (B4) | 450.00 |
| 5 | 3 | 31 (A1) | 350.00 |

### 2.14 `show_seat` (the locking table)
| Column | Type | Constraints |
|---|---|---|
| show_id | BIGINT UNSIGNED | **PK**(show_id, seat_id), **FK** → shows |
| seat_id | INT UNSIGNED | **FK** → seat |
| booking_seat_id | BIGINT UNSIGNED NULL | **UK**; composite **FK**(booking_seat_id, seat_id) → booking_seat |
| version | INT UNSIGNED | increases on every change of owner |
| updated_at | DATETIME(3) | auto |

| show_id | seat_id | booking_seat_id | version | Seat state |
|---|---|---|---|---|
| 3 | 41 | 1 | 1 | BOOKED (booking 1 confirmed) |
| 11 | 38 | 3 | 1 | HELD (booking 2, live) |
| 11 | 31 | 5 | 1 | Free: booking 3's hold expired |
| 11 | 33 | NULL | 0 | Free |

### 2.15 `payment`
| Column | Type | Constraints |
|---|---|---|
| payment_id | BIGINT UNSIGNED | **PK** |
| booking_id | BIGINT UNSIGNED | **FK** → booking |
| gateway | VARCHAR(30) | **UK(gateway, gateway_order_id)** |
| gateway_order_id | VARCHAR(64) | |
| amount | DECIMAL(10,2) | CHECK > 0 |
| currency | CHAR(3) | default INR |
| status | ENUM('CREATED','SUCCESS','FAILED','REFUND_PENDING','REFUNDED') | |

| payment_id | booking_id | gateway | gateway_order_id | amount | status |
|---|---|---|---|---|---|
| 1 | 1 | RAZORPAY | order_P1A2B3C4D5 | 1300.00 | SUCCESS |
| 2 | 2 | RAZORPAY | order_Q9X8Y7Z6W5 | 900.00 | CREATED |

### 2.16 `payment_webhook_event`
| Column | Type | Constraints |
|---|---|---|
| webhook_event_id | BIGINT UNSIGNED | **PK** |
| gateway | VARCHAR(30) | **UK(gateway, gateway_event_id)**, which makes webhooks idempotent |
| gateway_event_id | VARCHAR(64) | |
| gateway_order_id | VARCHAR(64) | IDX(gateway, gateway_order_id) |
| event_type | VARCHAR(40) | payment.captured / payment.failed |
| payload | JSON | raw body |
| processing_result | VARCHAR(40) | BOOKING_CONFIRMED, REFUND_INITIATED, … |
| received_at / processed_at | DATETIME(3) | |

| webhook_event_id | gateway | gateway_event_id | gateway_order_id | event_type | processing_result |
|---|---|---|---|---|---|
| 1 | RAZORPAY | evt_000000000001 | order_P1A2B3C4D5 | payment.captured | BOOKING_CONFIRMED |

---

## 3. Normalization (1NF → BCNF)

* **1NF:** every column holds one atomic value. There are no repeating groups such as `seat1, seat2` or comma-separated show times. A booking's seats are rows in `booking_seat`, and timings are rows in `shows`. `payload` is stored as an opaque JSON document for audit only; queries never filter on its contents.
* **2NF:** no non-key column depends on only part of a composite key.
  * `show_price(show_id, seat_category_id) → price`: price depends on both columns.
  * `show_seat(show_id, seat_id) → booking_seat_id, version`.
  * Seat category is a property of **each seat**, not of `(screen, row)`. Rows can mix wheelchair or couple seats, so `seat` has no partial dependency on `(screen_id, row_label)`.
* **3NF:** no transitive dependencies.
  * `shows` does **not** store `theatre_id` (screen → theatre) or `end_time` (start time + movie duration).
  * `booking` does **not** store a total (it is the sum of `booking_seat.price`).
  * `theatre` stores `city_id`, not the city or state name.
* **BCNF:** in every table, the left side of every functional dependency is a candidate key:

| Table | Candidate keys (all determinants) |
|---|---|
| city | `city_id`, `(name, state)` |
| theatre | `theatre_id`, `(city_id, name)` |
| screen | `screen_id`, `(theatre_id, name)` |
| seat | `seat_id`, `(screen_id, row_label, seat_number)` |
| seat_category / language / show_format | surrogate id, `name` (and `iso_code` for language) |
| movie | `movie_id` (titles are not unique because of remakes) |
| shows | `show_id`, `(screen_id, show_date, start_time)` |
| show_price | `(show_id, seat_category_id)` |
| app_user | `user_id`, `email`, `phone` |
| booking | `booking_id`, `(user_id, client_request_id)` |
| booking_seat | `booking_seat_id`, `(booking_id, seat_id)` |
| show_seat | `(show_id, seat_id)`, `booking_seat_id` (unique when not NULL) |
| payment | `payment_id`, `(gateway, gateway_order_id)` |
| payment_webhook_event | `webhook_event_id`, `(gateway, gateway_event_id)` |

> [!NOTE]
> **Why `show_seat` points to `booking_seat_id` and not `booking_id`.** If `show_seat` stored `booking_id`, then `booking_id → show_id` would hold. That is a dependency whose left side is not a key, so the table would be in 3NF but **not BCNF**. Pointing to the booking *line* fixes this. `booking_seat_id` is unique, so it is a candidate key of `show_seat`, and every determinant is a key.

`booking_seat.price` is the price **at booking time**. It is a separate fact from the current `show_price`, which can change later, so it is not redundant.

---

## 4. Concurrency design: no double-booked seats, no lost holds

### 4.1 Seat lifecycle
```mermaid
stateDiagram-v2
    [*] --> AVAILABLE
    AVAILABLE --> HELD : sp_hold_seats (row lock)
    HELD --> BOOKED : payment.captured webhook
    HELD --> AVAILABLE : hold expires (sweeper or taken by the next hold)
    HELD --> HELD : payment.failed (user may retry until expiry)
    BOOKED --> [*]
```
A seat's state is computed from `show_seat.booking_seat_id` and the owning `booking.status` / `hold_expires_at`. It is never stored twice, so the two can never disagree.

### 4.2 Why double-booking cannot happen
1. **One owner per seat per show, by construction.** `show_seat` has exactly one row per (show, seat), and that row has **one** `booking_seat_id` column. Two owners at once cannot be stored.
2. **Each booking line owns at most one seat.** `UNIQUE(booking_seat_id)` enforces this, and the composite FK `(booking_seat_id, seat_id)` ensures the line is for that exact seat.
3. **Holds are all-or-nothing and serialized.** [`sp_hold_seats`](../sql/03_booking_procedures.sql) runs these steps:
   * `SELECT … FOR UPDATE OF ss` locks **only the requested** `show_seat` rows. It uses **READ COMMITTED**, so there are no gap locks. The API sends seat IDs sorted ascending, so overlapping requests lock rows in the same order and cannot deadlock. InnoDB deadlock detection plus a client retry (error 1213) is the safety net.
   * Under the lock, it checks that every seat is free or that its previous hold has expired.
   * It inserts `booking` and `booking_seat` rows, points the seats to them, and commits.

   No network calls happen inside the transaction, so it stays short (a few ms).
4. **A booking is confirmed only if it still owns every seat.** The webhook locks the booking, then the seats it still owns. If `owned = requested`, it confirms; otherwise it refunds. A seat that was taken after the hold expired is never sold twice.

### 4.3 Pessimistic vs optimistic locking
| | Pessimistic (`FOR UPDATE`), **chosen for holds** | Optimistic (`version` column) |
|---|---|---|
| Hot seats (premiere, front row) | Contenders wait in a queue, and each gets a definite answer after one short transaction | Most contenders fail the version check and retry, which adds load during the peak |
| Low contention | Small locking cost | Cheapest: no locks |
| Deadlock risk | Removed by a fixed lock order (PK order; payment → booking → show_seat) | None |
| Where we use it | `sp_hold_seats`, webhook confirmation, sweeper | `show_seat.version` is increased on every owner change. An API that lets users edit a hold (e.g. swap a seat) can do `UPDATE … WHERE version = ?` without holding locks during user think-time |

### 4.4 Timed holds: no lost holds, no stuck seats
* `booking.hold_expires_at` (default 10 minutes) is the **timer**.
* **Lazy reclaim:** `sp_hold_seats` treats a seat whose hold has expired as free. This keeps the system correct even if the sweeper is down.
* **Sweeper:** `ev_release_expired_holds` (a MySQL EVENT, every 30 s) calls `sp_release_expired_holds`. It locks the expired bookings first and keeps a **grace period** so webhooks already in flight can arrive. Then it releases the seats and marks the bookings `EXPIRED`.
* **Late payment:** if a capture arrives after the seat was taken by someone else, the procedure returns `REFUND_INITIATED` and the payment becomes `REFUND_PENDING`. The user is never charged without getting a ticket.
* **Client retries** of the hold API reuse `client_request_id`. `UK(user_id, client_request_id)` returns the existing hold instead of creating a second one, so repeated retries don't lock up extra seats.

### 4.5 Redis in front of MySQL (for burst traffic)
At high scale, Redis sits in front of the database and turns away hopeless requests early:
```
SET hold:{show_id}:{seat_id} {booking_token} NX PX 600000   -- per seat; take all requested or release them (Lua script)
```
* If `NX` fails, the seat is already held, so the API returns *seat unavailable* **without touching MySQL**. This absorbs most of the load on hot seats.
* If `NX` succeeds, the API calls `sp_hold_seats`. **MySQL remains the source of truth**: if Redis is flushed or a key expires early, the row lock and ownership check still prevent double booking. The Redis TTL matches `hold_expires_at`.
* Seat maps can be cached in Redis per show and invalidated when `show_seat.version` changes.

### 4.6 Idempotent payment webhooks
Gateways deliver webhooks **at least once**. [`sp_process_payment_webhook`](../sql/03_booking_procedures.sql) makes each one take effect **exactly once**:
1. `INSERT` into `payment_webhook_event`. `UK(gateway, gateway_event_id)` makes a replay fail with error 1062, so the procedure returns `DUPLICATE_IGNORED` with HTTP 200. Concurrent duplicates wait on the unique-key lock and then fail the same way.
2. Lock the `payment` row. Only a payment in `CREATED` can change state, so a *different* event for the same order returns `ALREADY_FINAL`.
3. Check the amount, lock the booking and its seats, then confirm or refund.
4. The event row and all state changes commit **in one transaction**. If the process crashes midway, everything rolls back, the gateway retries, and the retry is processed cleanly.

### 4.7 Handling bursts with a queue
For on-sale events (for example, tickets opening at 12:00 for a blockbuster):
* **Webhooks:** the HTTP handler only checks the signature, puts the event on a queue (Kafka, SQS or a Redis stream) and returns 200. Workers call `sp_process_payment_webhook`. Because the procedure is idempotent, redelivery from the queue is safe.
* **Hold requests:** a virtual waiting room lets N users per second into the seat map. Hold requests can also be partitioned by `show_id`, so contention stays inside one partition and the database sees steady traffic instead of a spike.

### 4.8 Indexes and query optimization
| Query | Index used |
|---|---|
| P2: shows at a theatre on a date | `screen.uq_screen_theatre_name (theatre_id, …)` → `shows.uq_show_screen_slot (screen_id, show_date, start_time)`. This is an index range per screen, already sorted by time, followed by PK lookups |
| Where is movie X playing | `shows.idx_show_movie_date (movie_id, show_date)` |
| Hold: lock requested seats | `show_seat` PK `(show_id, seat_id)`: point lookups only |
| Webhook: seats a booking owns | `booking_seat.uq_booking_seat (booking_id, …)` → `show_seat.uq_show_seat_owner` |
| Sweeper | `booking.idx_booking_status_expiry (status, hold_expires_at)` |
| Webhook de-duplication / order lookup | `uq_webhook_gateway_event`, `uq_payment_gateway_order` |

We deliberately did not copy `theatre_id` into `shows`. A theatre has only a few screens, so the nested-loop join over the screen index is as fast as a copied column would be, and it keeps 3NF. Past ~10⁸ shows, partition `shows` and `show_seat` by `show_date` range.

---

## 5. P2: all shows at a theatre on a given date

```sql
SET @theatre_id = 1;
SET @show_date  = CURDATE();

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
```

Output for theatre 1 on the sample data, today. Show 10 is cancelled and shows 17 and 18 are at other theatres, so they are excluded:

| movie | cert | language | format | screen | show_id | show_time | ends_at |
|---|---|---|---|---|---|---|---|
| Dune: Part Two | UA | English | IMAX 2D | IMAX | 1 | 10:00 AM | 12:46 PM |
| Dune: Part Two | UA | English | IMAX 2D | IMAX | 2 | 02:00 PM | 04:46 PM |
| Dune: Part Two | UA | English | IMAX 2D | IMAX | 3 | 07:30 PM | 10:16 PM |
| Inside Out 2 | U | English | 2D | Audi 2 | 7 | 11:00 AM | 12:36 PM |
| Inside Out 2 | U | English | 2D | Audi 2 | 8 | 04:20 PM | 05:56 PM |
| Kalki 2898 AD | UA | Hindi | 3D | Audi 1 | 4 | 09:30 AM | 12:31 PM |
| Kalki 2898 AD | UA | Hindi | 3D | Audi 1 | 6 | 06:15 PM | 09:16 PM |
| Kalki 2898 AD | UA | Telugu | 3D | Audi 1 | 5 | 01:45 PM | 04:46 PM |
| Stree 2 | UA | Hindi | 2D | Audi 2 | 9 | 09:45 PM | 12:15 AM |

**Same data in the shape of the UI** (one row per movie and language/format, with timings combined via `GROUP_CONCAT`; see `04_p2_shows_by_theatre_date.sql`):

| movie | certification | language_format | show_timings |
|---|---|---|---|
| Dune: Part Two | UA | English - IMAX 2D | 10:00 AM \| 02:00 PM \| 07:30 PM |
| Inside Out 2 | U | English - 2D | 11:00 AM \| 04:20 PM |
| Kalki 2898 AD | UA | Hindi - 3D | 09:30 AM \| 06:15 PM |
| Kalki 2898 AD | UA | Telugu - 3D | 01:45 PM |
| Stree 2 | UA | Hindi - 2D | 09:45 PM |

The same file also contains:
* the **7-date strip** (a recursive CTE with a `has_shows` flag per date: today, +1, +2 and +6 have shows; +8 is outside the window);
* **live seat availability** per show.
