"""
Load and concurrency test for the BookMyShow schema.

Phase 1 - seat storm : T threads start together (barrier) and fire hold
                       requests at a handful of hot seats of one show.
                       Asserts that no seat is ever held by two bookings.
Phase 2 - webhook storm : the same payment webhook is delivered W times
                          concurrently (plus some new event ids for the same order).
                          Asserts exactly one BOOKING_CONFIRMED.

Usage:
    pip install pymysql
    python tests/load_test.py --password root --threads 100 --requests 2000

Exit code 0 = all invariants hold, 1 = violation found.
"""
import argparse
import json
import random
import statistics
import sys
import threading
import time
import uuid
from collections import Counter

import pymysql

RETRYABLE = {1205, 1213}  # lock wait timeout, deadlock
PREFIX = "lt-"


def connect(a):
    return pymysql.connect(host=a.host, port=a.port, user=a.user, password=a.password,
                           database=a.database, autocommit=True)


def with_retry(fn, attempts=3):
    for i in range(attempts):
        try:
            return fn()
        except pymysql.err.OperationalError as e:
            if e.args[0] in RETRYABLE and i < attempts - 1:
                time.sleep(0.01 * (i + 1))
                continue
            raise


def hold(conn, user_id, show_id, seats, req_id, hold_seconds):
    def _call():
        with conn.cursor() as cur:
            cur.execute("CALL sp_hold_seats(%s, %s, %s, %s, %s, @bid, @res)",
                        (user_id, show_id, json.dumps(seats), req_id, hold_seconds))
            cur.execute("SELECT @bid, @res")
            return cur.fetchone()
    return with_retry(_call)


def webhook(conn, event_id, order_id, amount):
    def _call():
        with conn.cursor() as cur:
            cur.execute("CALL sp_process_payment_webhook('RAZORPAY', %s, %s, 'payment.captured', %s, %s, @r)",
                        (event_id, order_id, amount, json.dumps({"order_id": order_id, "amount": str(amount)})))
            cur.execute("SELECT @r")
            return cur.fetchone()[0]
    return with_retry(_call)


def reset(conn):
    """Remove rows created by previous runs of this script."""
    like = PREFIX + "%"
    with conn.cursor() as cur:
        cur.execute("""UPDATE show_seat ss
                       JOIN booking_seat bs ON bs.booking_seat_id = ss.booking_seat_id
                       JOIN booking b ON b.booking_id = bs.booking_id
                       SET ss.booking_seat_id = NULL
                       WHERE b.client_request_id LIKE %s""", (like,))
        cur.execute("DELETE FROM payment_webhook_event WHERE gateway_order_id LIKE %s", (like,))
        cur.execute("""DELETE p FROM payment p JOIN booking b ON b.booking_id = p.booking_id
                       WHERE b.client_request_id LIKE %s""", (like,))
        cur.execute("""DELETE bs FROM booking_seat bs JOIN booking b ON b.booking_id = bs.booking_id
                       WHERE b.client_request_id LIKE %s""", (like,))
        cur.execute("DELETE FROM booking WHERE client_request_id LIKE %s", (like,))


def pct(values, p):
    if not values:
        return 0.0
    values = sorted(values)
    return values[min(len(values) - 1, int(round(p / 100.0 * (len(values) - 1))))]


def seat_storm(a, seats):
    hot = seats[:a.hot_seats]
    per_thread = max(1, a.requests // a.threads)
    barrier = threading.Barrier(a.threads)
    results, lock = [], threading.Lock()
    errors = []

    def worker(tid):
        conn = connect(a)
        rnd = random.Random(tid)
        local = []
        try:
            barrier.wait()
            for _ in range(per_thread):
                wanted = sorted(rnd.sample(hot, rnd.randint(1, min(3, len(hot)))))
                user_id = rnd.randint(1, 3)
                t0 = time.perf_counter()
                bid, res = hold(conn, user_id, a.show_id, wanted, PREFIX + str(uuid.uuid4()), a.hold_seconds)
                local.append((res, bid, wanted, (time.perf_counter() - t0) * 1000))
        except Exception as e:  # noqa: BLE001
            errors.append(repr(e))
        finally:
            conn.close()
            with lock:
                results.extend(local)

    threads = [threading.Thread(target=worker, args=(i,)) for i in range(a.threads)]
    t0 = time.perf_counter()
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    elapsed = time.perf_counter() - t0
    return results, errors, elapsed


def webhook_storm(a, booking_id):
    conn = connect(a)
    order_id = PREFIX + "order-" + uuid.uuid4().hex[:12]
    with conn.cursor() as cur:
        cur.execute("""INSERT INTO payment (booking_id, gateway, gateway_order_id, amount)
                       SELECT %s, 'RAZORPAY', %s, SUM(price) FROM booking_seat WHERE booking_id = %s""",
                    (booking_id, order_id, booking_id))
        cur.execute("SELECT amount FROM payment WHERE gateway_order_id = %s", (order_id,))
        amount = cur.fetchone()[0]
    conn.close()

    same_event = PREFIX + "evt-" + uuid.uuid4().hex[:12]
    events = [same_event] * a.webhooks + [PREFIX + "evt-" + uuid.uuid4().hex[:12] for _ in range(a.webhooks // 5)]
    random.shuffle(events)
    barrier = threading.Barrier(len(events))
    outcomes, lock = Counter(), threading.Lock()

    def worker(ev):
        c = connect(a)
        try:
            barrier.wait()
            r = webhook(c, ev, order_id, amount)
            with lock:
                outcomes[r] += 1
        finally:
            c.close()

    threads = [threading.Thread(target=worker, args=(ev,)) for ev in events]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    return order_id, outcomes


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--port", type=int, default=3306)
    ap.add_argument("--user", default="root")
    ap.add_argument("--password", default="root")
    ap.add_argument("--database", default="bookmyshow")
    ap.add_argument("--show-id", type=int, default=15, help="show to hammer (15 = today+6, untouched by samples)")
    ap.add_argument("--threads", type=int, default=50)
    ap.add_argument("--requests", type=int, default=1000)
    ap.add_argument("--hot-seats", type=int, default=6)
    ap.add_argument("--hold-seconds", type=int, default=600)
    ap.add_argument("--webhooks", type=int, default=50)
    a = ap.parse_args()

    conn = connect(a)
    reset(conn)
    with conn.cursor() as cur:
        cur.execute("SELECT seat_id FROM show_seat WHERE show_id = %s AND booking_seat_id IS NULL ORDER BY seat_id",
                    (a.show_id,))
        seats = [r[0] for r in cur.fetchall()]
    if len(seats) < a.hot_seats:
        sys.exit(f"show {a.show_id} has only {len(seats)} free seats")

    failures = []

    # ---------------------------------------------------------------- phase 1
    results, errors, elapsed = seat_storm(a, seats)
    counts = Counter(r[0] for r in results)
    lat = [r[3] for r in results]
    print(f"\n=== Phase 1: seat storm  ({a.threads} threads, {len(results)} requests, {a.hot_seats} hot seats)")
    print(f"elapsed {elapsed:.2f}s | throughput {len(results) / elapsed:.0f} req/s")
    print(f"latency ms  p50={pct(lat, 50):.1f}  p95={pct(lat, 95):.1f}  p99={pct(lat, 99):.1f}  "
          f"max={max(lat) if lat else 0:.1f}  mean={statistics.mean(lat) if lat else 0:.1f}")
    print("outcomes:", dict(counts))
    if errors:
        failures.append(f"{len(errors)} worker errors, first: {errors[0]}")

    held = [r for r in results if r[0] == "HELD"]
    seat_owner = Counter(s for r in held for s in r[2])
    dup = {s: n for s, n in seat_owner.items() if n > 1}
    if dup:
        failures.append(f"client view: seats held twice {dup}")

    with conn.cursor() as cur:
        cur.execute("""SELECT bs.seat_id, COUNT(*) FROM booking b
                       JOIN booking_seat bs ON bs.booking_id = b.booking_id
                       WHERE b.show_id = %s AND b.status IN ('HELD', 'CONFIRMED') AND b.hold_expires_at > NOW(3)
                         AND b.client_request_id LIKE %s
                       GROUP BY bs.seat_id HAVING COUNT(*) > 1""", (a.show_id, PREFIX + "%"))
        rows = cur.fetchall()
        if rows:
            failures.append(f"DB view: seats in >1 live booking {rows}")
        cur.execute("""SELECT b.booking_id FROM booking b
                       JOIN booking_seat bs ON bs.booking_id = b.booking_id
                       LEFT JOIN show_seat ss ON ss.show_id = b.show_id AND ss.booking_seat_id = bs.booking_seat_id
                       WHERE b.show_id = %s AND b.status = 'HELD' AND b.client_request_id LIKE %s
                         AND ss.seat_id IS NULL""", (a.show_id, PREFIX + "%"))
        rows = cur.fetchall()
        if rows:
            failures.append(f"DB view: live holds missing seat ownership {rows[:5]}")
    print(f"distinct seats held: {len(seat_owner)} / {a.hot_seats} hot seats, double-held: {len(dup)}")

    # ---------------------------------------------------------------- phase 2
    if held:
        booking_id = held[0][1]
        order_id, outcomes = webhook_storm(a, booking_id)
        print(f"\n=== Phase 2: webhook storm  (booking {booking_id}, {sum(outcomes.values())} deliveries)")
        print("outcomes:", dict(outcomes))
        if outcomes.get("BOOKING_CONFIRMED", 0) != 1:
            failures.append(f"expected exactly 1 BOOKING_CONFIRMED, got {outcomes.get('BOOKING_CONFIRMED', 0)}")
        with conn.cursor() as cur:
            cur.execute("SELECT status FROM booking WHERE booking_id = %s", (booking_id,))
            b_status = cur.fetchone()[0]
            cur.execute("SELECT status FROM payment WHERE gateway_order_id = %s", (order_id,))
            p_status = cur.fetchone()[0]
        print(f"booking={b_status} payment={p_status}")
        if (b_status, p_status) != ("CONFIRMED", "SUCCESS"):
            failures.append(f"unexpected final state booking={b_status} payment={p_status}")
    else:
        failures.append("no hold succeeded - nothing to test in phase 2")

    conn.close()
    print("\nRESULT:", "PASS" if not failures else "FAIL")
    for f in failures:
        print("  -", f)
    sys.exit(1 if failures else 0)


if __name__ == "__main__":
    main()

