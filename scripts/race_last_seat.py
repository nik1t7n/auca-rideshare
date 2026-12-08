"""Two passengers try to take the LAST seat at the same moment.

Each passenger has their own connection as the app role (like two browsers).
Passenger A takes the seat and keeps the transaction open for 2 seconds.
Passenger B starts at the same moment, waits on the row lock of the ride,
then sees A's booking and is refused. Without the lock both could succeed.

Run: .venv/bin/python scripts/race_last_seat.py
"""
import os
import threading
import time
from pathlib import Path

import psycopg
from dotenv import load_dotenv

load_dotenv(Path(__file__).resolve().parent.parent / ".env")
APP, OWNER = os.environ["DATABASE_URL"], os.environ["OWNER_DATABASE_URL"]
t0 = time.monotonic()


def log(who, msg):
    print(f"[{time.monotonic() - t0:5.2f}s] {who}: {msg}", flush=True)


# A one-seat ride far in the future, created by the owner just for this demo.
with psycopg.connect(OWNER, autocommit=True) as conn:
    conn.execute("SET search_path = rideshare")
    ride_id = conn.execute("""
        INSERT INTO rides (driver_id, vehicle_id, origin_id, destination_id, depart_at, arrive_at, seats_offered, price_som, notes)
        SELECT 2, vehicle_id, 2, 1, date_trunc('day', now()) + interval '200 days 6 hours',
               date_trunc('day', now()) + interval '200 days 6 hours 30 minutes', 1, 120, 'race demo'
        FROM vehicles WHERE driver_id = 2 LIMIT 1
        RETURNING ride_id""").fetchone()[0]
    a_id, b_id = 30, 31
log("setup", f"ride {ride_id} has 1 seat; passengers {a_id} and {b_id} both want it")

start = threading.Barrier(2)


def passenger(name, user_id, hold, delay):
    with psycopg.connect(APP) as conn:
        start.wait()
        time.sleep(delay)
        try:
            with conn.transaction():
                log(name, "BEGIN; INSERT INTO bookings ...")
                conn.execute("INSERT INTO bookings (ride_id, passenger_id, seats) VALUES (%s, %s, 1)", [ride_id, user_id])
                log(name, "insert done, seat is mine (not committed yet)")
                time.sleep(hold)
            log(name, "COMMIT ok")
        except psycopg.Error as exc:
            log(name, f"ROLLBACK: {exc.diag.message_primary} [{exc.diag.constraint_name}]")


a = threading.Thread(target=passenger, args=("A", a_id, 2.0, 0.0))
b = threading.Thread(target=passenger, args=("B", b_id, 0.0, 0.2))  # B clicks 0.2 s later
a.start(); b.start()
a.join(); b.join()

with psycopg.connect(OWNER, autocommit=True) as conn:
    conn.execute("SET search_path = rideshare")
    rows = conn.execute("SELECT passenger_id, status FROM bookings WHERE ride_id = %s", [ride_id]).fetchall()
    log("result", f"bookings on ride {ride_id}: {rows}")
    left = conn.execute("SELECT seats_left FROM ride_availability WHERE ride_id = %s", [ride_id]).fetchone()[0]
    log("result", f"seats left: {left}")
    # clean up the demo ride
    conn.execute("DELETE FROM bookings WHERE ride_id = %s", [ride_id])
    conn.execute("DELETE FROM rides WHERE ride_id = %s", [ride_id])
