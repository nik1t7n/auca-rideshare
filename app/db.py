"""Database access: one connection pool as the least-privileged role, plain SQL, explicit transactions."""
from __future__ import annotations

import os
from contextlib import contextmanager
from typing import Any, Iterator

import psycopg
from psycopg.rows import dict_row
from psycopg_pool import ConnectionPool

pool = ConnectionPool(
    os.environ["DATABASE_URL"],
    min_size=1,
    max_size=10,
    kwargs={"row_factory": dict_row, "options": "-c timezone=Asia/Bishkek"},
    # Ping a connection before handing it out, so a database restart costs a
    # reconnect instead of a failed request.
    check=ConnectionPool.check_connection,
    open=False,
)


@contextmanager
def tx(user_id: int | None = None) -> Iterator[psycopg.Connection]:
    """One transaction: COMMIT if the block finishes, ROLLBACK if it raises.

    SET LOCAL rideshare.user_id tells the database triggers who is acting, so the
    booking history records the person, not just the database role.
    """
    with pool.connection() as conn:
        with conn.transaction():
            if user_id is not None:
                conn.execute("SELECT set_config('rideshare.user_id', %s, true)", [str(user_id)])
            yield conn


def all_rows(sql: Any, params: Any = None) -> list[dict]:
    with tx() as conn:
        return conn.execute(sql, params).fetchall()


def one_row(sql: Any, params: Any = None) -> dict | None:
    with tx() as conn:
        return conn.execute(sql, params).fetchone()


# Turn database rule violations into messages a person can act on.
# Keyed by the constraint name the database reports, so every rule defined in
# SQL gets a readable message without the app re-checking the rule itself.
FRIENDLY = {
    "bookings_capacity": None,  # the trigger's own message already says how many seats are left
    "bookings_one_active_per_passenger": "You already have a booking on this ride.",
    "bookings_not_own_ride": "You cannot book a ride you are driving.",
    "bookings_ride_open": "This ride is no longer open for booking.",
    "bookings_status_final": "This booking can no longer be changed.",
    "rides_no_driver_overlap": "You already have another ride at that time.",
    "rides_driver_verified": "Your driver profile is waiting for admin verification.",
    "rides_seats_fit_vehicle": None,
    "rides_seats_below_booked": None,
    "rides_time_order": "Arrival must be after departure and within 6 hours.",
    "rides_route_differs": "Origin and destination must be different places.",
    "rides_status_final": "This ride is already closed.",
    "rides_not_departed": "A ride can be completed only after it departs.",
    "rides_already_departed": "The ride has already left; mark it completed instead.",
    "users_email_key": "An account with this e-mail already exists.",
    "users_phone_key": "This phone number is already registered.",
    "users_email_auca": "Use your AUCA e-mail (name@auca.kg).",
    "users_phone_format": "Phone must look like +996700123456.",
    "users_full_name_len": "Full name must be 3 to 80 characters.",
    "password_min_length": None,
    "drivers_verified_kept": "A verified driver cannot be removed.",
    "drivers_license_key": "This licence number is already registered.",
    "drivers_license_format": "Licence number: 6-15 capital letters and digits.",
    "vehicles_plate_key": "This plate is already registered.",
    "vehicles_plate_format": "Plate must look like 01KG123ABC.",
    "payments_booking_key": "This booking is already paid.",
    "payments_completed_only": None,
    "reviews_booking_key": "You already reviewed this trip.",
    "reviews_completed_only": None,
}


def friendly_error(exc: psycopg.Error) -> str:
    name = exc.diag.constraint_name or ""
    if name in FRIENDLY:
        return FRIENDLY[name] or (exc.diag.message_primary or "Not allowed.")
    if isinstance(exc, psycopg.errors.CheckViolation):
        return "Some values are out of the allowed range."
    # Never show raw SQL errors to users: they leak table and column names.
    return "Something went wrong. Please check the form and try again."
