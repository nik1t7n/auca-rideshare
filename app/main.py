"""AUCA RideShare web app (FastAPI + server-rendered pages, plain SQL)."""
from __future__ import annotations

import io
import os
from datetime import date
from pathlib import Path

from dotenv import load_dotenv

load_dotenv(Path(__file__).resolve().parent.parent / ".env")

import psycopg  # noqa: E402
from fastapi import FastAPI, Form, HTTPException, Request  # noqa: E402
from fastapi.responses import HTMLResponse, RedirectResponse, StreamingResponse  # noqa: E402
from fastapi.staticfiles import StaticFiles  # noqa: E402
from fastapi.templating import Jinja2Templates  # noqa: E402
from starlette.middleware.sessions import SessionMiddleware  # noqa: E402

from . import queries as Q  # noqa: E402
from . import security_lab  # noqa: E402
from .db import all_rows, friendly_error, one_row, pool, tx  # noqa: E402
from .reports import BY_KEY, REPORTS  # noqa: E402

BASE = Path(__file__).resolve().parent
LAB_ENABLED = os.environ.get("ENABLE_INJECTION_LAB") == "1"

app = FastAPI(title="AUCA RideShare")
app.add_middleware(SessionMiddleware, secret_key=os.environ["SESSION_SECRET"], same_site="lax", https_only=False)
app.mount("/static", StaticFiles(directory=BASE / "static"), name="static")
templates = Jinja2Templates(directory=BASE / "templates")
templates.env.globals["LAB_ENABLED"] = LAB_ENABLED


@app.on_event("startup")
def _open_pool() -> None:
    pool.open(wait=True)


@app.on_event("shutdown")
def _close_pool() -> None:
    pool.close()


# ------------------------------------------------------------------ helpers
def current_user(request: Request) -> dict | None:
    uid = request.session.get("user_id")
    return one_row(Q.CURRENT_USER, {"user_id": uid}) if uid else None


def require_user(request: Request) -> dict:
    user = current_user(request)
    if not user:
        raise HTTPException(status_code=303, headers={"Location": "/login"})
    return user


def require_admin(request: Request) -> dict:
    user = require_user(request)
    if user["role"] != "admin":
        raise HTTPException(status_code=403, detail="Admins only")
    return user


def flash(request: Request, message: str, kind: str = "ok") -> None:
    request.session.setdefault("flash", []).append({"kind": kind, "text": message})


def render(request: Request, name: str, **ctx) -> HTMLResponse:
    ctx.setdefault("user", current_user(request))
    ctx["flashes"] = request.session.pop("flash", [])
    return templates.TemplateResponse(request, name, ctx)


def back(url: str) -> RedirectResponse:
    return RedirectResponse(url, status_code=303)


def to_int(value: str | None) -> int | None:
    return int(value) if value and value.isdigit() else None


# ------------------------------------------------------------------ accounts
@app.get("/register", response_class=HTMLResponse)
def register_page(request: Request):
    return render(request, "register.html", form={})


@app.post("/register")
def register(request: Request, email: str = Form(...), full_name: str = Form(...), phone: str = Form(""),
             affiliation: str = Form(...), password: str = Form(...)):
    form = {"email": email, "full_name": full_name, "phone": phone, "affiliation": affiliation}
    try:
        with tx() as conn:
            row = conn.execute(Q.REGISTER, {**form, "password": password}).fetchone()
    except psycopg.Error as exc:
        flash(request, friendly_error(exc), "error")
        return render(request, "register.html", form=form)
    request.session["user_id"] = row["user_id"]
    flash(request, "Welcome to AUCA RideShare!")
    return back("/")


@app.get("/login", response_class=HTMLResponse)
def login_page(request: Request):
    return render(request, "login.html")


@app.post("/login")
def login(request: Request, email: str = Form(...), password: str = Form(...)):
    row = one_row(Q.AUTHENTICATE, {"email": email, "password": password})
    if not row or not row["user_id"]:
        flash(request, "Wrong e-mail or password.", "error")
        return back("/login")
    request.session.clear()
    request.session["user_id"] = row["user_id"]
    return back("/")


@app.post("/logout")
def logout(request: Request):
    request.session.clear()
    return back("/")


# ------------------------------------------------------------------ search
@app.get("/", response_class=HTMLResponse)
def home(request: Request, origin: str | None = None, destination: str | None = None,
         day: str | None = None, q: str | None = None, sort: str = "time"):
    params = {
        "origin": to_int(origin),
        "destination": to_int(destination),
        "day": day or None,
        "q": (q or "").strip() or None,
    }
    order = Q.SORTS.get(sort, Q.SORTS["time"])
    rides = all_rows(Q.SEARCH_RIDES.format(order=order), params)
    connections = []
    if params["origin"] and params["destination"]:
        connections = all_rows(Q.CONNECTING_TRIPS, params)
    return render(request, "index.html", rides=rides, connections=connections,
                  locations=all_rows(Q.LOCATIONS), args={**params, "sort": sort, "q": q or ""},
                  sorts=list(Q.SORTS))


# ------------------------------------------------------------------ a ride
@app.get("/rides/{ride_id}", response_class=HTMLResponse)
def ride_page(request: Request, ride_id: int):
    user = current_user(request)
    ride = one_row(Q.RIDE, {"ride_id": ride_id})
    if not ride:
        raise HTTPException(404)
    passengers = mine = None
    if user and user["user_id"] == ride["driver_id"]:
        passengers = all_rows(Q.RIDE_PASSENGERS, {"ride_id": ride_id})
    elif user:
        mine = one_row(Q.MY_BOOKING_ON_RIDE, {"ride_id": ride_id, "user_id": user["user_id"]})
    now = one_row("SELECT now() AS now")["now"]
    return render(request, "ride.html", user=user, ride=ride, passengers=passengers, mine=mine, now=now)


@app.post("/rides/{ride_id}/book")
def book(request: Request, ride_id: int, seats: int = Form(1), note: str = Form("")):
    user = require_user(request)
    try:
        # One transaction: the trigger locks the ride row, counts free seats and inserts,
        # so two people can never take the same last seat.
        with tx(user["user_id"]) as conn:
            conn.execute(Q.BOOK, {"ride_id": ride_id, "user_id": user["user_id"], "seats": seats, "note": note})
        flash(request, f"Booked {seats} seat(s). Have a good trip!")
    except psycopg.Error as exc:
        flash(request, friendly_error(exc), "error")
    return back(f"/rides/{ride_id}")


@app.post("/rides/{ride_id}/status")
def ride_status(request: Request, ride_id: int, status: str = Form(...)):
    user = require_user(request)
    if status not in ("completed", "cancelled"):
        raise HTTPException(400)
    try:
        with tx(user["user_id"]) as conn:
            # The AFTER UPDATE trigger moves every confirmed booking to the same status
            # inside this transaction: either all change or none.
            row = conn.execute(Q.SET_RIDE_STATUS, {"ride_id": ride_id, "user_id": user["user_id"], "status": status}).fetchone()
        flash(request, f"Ride marked {status}." if row else "Only the driver of an open ride can do that.",
              "ok" if row else "error")
    except psycopg.Error as exc:
        flash(request, friendly_error(exc), "error")
    return back(f"/rides/{ride_id}")


@app.post("/bookings/{booking_id}/pay")
def record_payment(request: Request, booking_id: int, ride_id: int = Form(...), method: str = Form(...)):
    user = require_user(request)
    try:
        with tx(user["user_id"]) as conn:
            row = conn.execute(Q.RECORD_PAYMENT, {"booking_id": booking_id, "user_id": user["user_id"], "method": method}).fetchone()
        flash(request, f"Payment of {row['amount_som']} som recorded." if row else "Not your passenger.",
              "ok" if row else "error")
    except psycopg.Error as exc:
        flash(request, friendly_error(exc), "error")
    return back(f"/rides/{ride_id}")


# ------------------------------------------------------------------ my trips
@app.get("/me", response_class=HTMLResponse)
def my_trips(request: Request):
    user = require_user(request)
    p = {"user_id": user["user_id"]}
    return render(request, "me.html", user=user, bookings=all_rows(Q.MY_BOOKINGS, p),
                  rides=all_rows(Q.MY_RIDES, p) if user["is_driver"] else [],
                  vehicles=all_rows(Q.MY_VEHICLES, p) if user["is_driver"] else [])


@app.post("/bookings/{booking_id}/cancel")
def cancel_booking(request: Request, booking_id: int):
    user = require_user(request)
    with tx(user["user_id"]) as conn:
        row = conn.execute(Q.CANCEL_BOOKING, {"booking_id": booking_id, "user_id": user["user_id"]}).fetchone()
    flash(request, "Booking cancelled." if row else "This booking cannot be cancelled.", "ok" if row else "error")
    return back("/me")


@app.post("/bookings/{booking_id}/review")
def review(request: Request, booking_id: int, rating: int = Form(...), comment: str = Form("")):
    user = require_user(request)
    try:
        with tx(user["user_id"]) as conn:
            row = conn.execute(Q.REVIEW, {"booking_id": booking_id, "user_id": user["user_id"],
                                          "rating": rating, "comment": comment}).fetchone()
        flash(request, "Thanks for the review!" if row else "Not your booking.", "ok" if row else "error")
    except psycopg.Error as exc:
        flash(request, friendly_error(exc), "error")
    return back("/me")


# ------------------------------------------------------------------ driving
@app.get("/drive", response_class=HTMLResponse)
def drive_page(request: Request):
    user = require_user(request)
    vehicles = all_rows(Q.MY_VEHICLES, {"user_id": user["user_id"]}) if user["is_driver"] else []
    return render(request, "drive.html", user=user, vehicles=vehicles, locations=all_rows(Q.LOCATIONS),
                  today=date.today().isoformat())


@app.post("/drive/apply")
def apply_driver(request: Request, license: str = Form(...), expires: str = Form(...), plate: str = Form(...),
                 make: str = Form(...), model: str = Form(...), color: str = Form(...), seats: int = Form(...)):
    user = require_user(request)
    try:
        # Driver profile and first car are saved together or not at all.
        with tx(user["user_id"]) as conn:
            conn.execute(Q.APPLY_DRIVER, {"user_id": user["user_id"], "license": license.strip(), "expires": expires})
            conn.execute(Q.ADD_VEHICLE, {"user_id": user["user_id"], "plate": plate, "make": make.strip(),
                                         "model": model.strip(), "color": color.strip(), "seats": seats})
        flash(request, "Application sent. An admin will verify your licence.")
    except psycopg.Error as exc:
        flash(request, friendly_error(exc), "error")
    return back("/drive")


@app.post("/drive/vehicle")
def add_vehicle(request: Request, plate: str = Form(...), make: str = Form(...), model: str = Form(...),
                color: str = Form(...), seats: int = Form(...)):
    user = require_user(request)
    try:
        with tx(user["user_id"]) as conn:
            conn.execute(Q.ADD_VEHICLE, {"user_id": user["user_id"], "plate": plate, "make": make.strip(),
                                         "model": model.strip(), "color": color.strip(), "seats": seats})
        flash(request, "Car added.")
    except psycopg.Error as exc:
        flash(request, friendly_error(exc), "error")
    return back("/drive")


@app.post("/drive/publish")
def publish_ride(request: Request, vehicle_id: int = Form(...), origin: int = Form(...), destination: int = Form(...),
                 depart: str = Form(...), minutes: int = Form(...), seats: int = Form(...),
                 price: float = Form(...), notes: str = Form("")):
    user = require_user(request)
    try:
        with tx(user["user_id"]) as conn:
            row = conn.execute(Q.PUBLISH_RIDE, {"user_id": user["user_id"], "vehicle_id": vehicle_id, "origin": origin,
                                                "destination": destination, "depart": depart, "minutes": minutes,
                                                "seats": seats, "price": price, "notes": notes}).fetchone()
        flash(request, "Ride published.")
        return back(f"/rides/{row['ride_id']}")
    except psycopg.Error as exc:
        flash(request, friendly_error(exc), "error")
        return back("/drive")


@app.post("/drive/vehicle/{vehicle_id}/remove")
def remove_vehicle(request: Request, vehicle_id: int):
    user = require_user(request)
    params = {"vehicle_id": vehicle_id, "user_id": user["user_id"]}
    with tx(user["user_id"]) as conn:
        try:
            # Savepoint: if the foreign key refuses the DELETE, only this step is undone
            # and the same transaction goes on to retire the car instead.
            with conn.transaction():
                deleted = conn.execute(Q.DELETE_VEHICLE, params).fetchone()
            message = ("Car removed.", "ok") if deleted else ("Car not found.", "error")
        except (psycopg.errors.RestrictViolation, psycopg.errors.ForeignKeyViolation):
            # ON DELETE RESTRICT reports RestrictViolation; NO ACTION would report ForeignKeyViolation.
            retired = conn.execute(Q.RETIRE_VEHICLE, params).fetchone()
            message = (("This car has past trips, so it stays in the history and is hidden from your list.", "ok")
                       if retired else ("This car has upcoming rides. Cancel them first.", "error"))
    flash(request, *message)
    return back("/drive")


# ------------------------------------------------------------------ admin
@app.get("/admin", response_class=HTMLResponse)
def admin_page(request: Request):
    user = require_admin(request)
    return render(request, "admin.html", user=user, pending=all_rows(Q.PENDING_DRIVERS),
                  stale=one_row(Q.STALE_RIDES)["n"])


@app.post("/admin/drivers/{driver_id}/verify")
def verify_driver(request: Request, driver_id: int):
    user = require_admin(request)
    with tx(user["user_id"]) as conn:
        row = conn.execute(Q.VERIFY_DRIVER, {"driver_id": driver_id, "admin_id": user["user_id"]}).fetchone()
    flash(request, "Driver verified." if row else "Already verified.", "ok" if row else "error")
    return back("/admin")


@app.post("/admin/drivers/{driver_id}/reject")
def reject_driver(request: Request, driver_id: int):
    user = require_admin(request)
    try:
        with tx(user["user_id"]) as conn:
            row = conn.execute(Q.REJECT_DRIVER, {"driver_id": driver_id}).fetchone()
        flash(request, "Application rejected and removed." if row else "Application not found.", "ok" if row else "error")
    except psycopg.Error as exc:
        flash(request, friendly_error(exc), "error")
    return back("/admin")


@app.post("/admin/rides/close-finished")
def close_finished_rides(request: Request):
    user = require_admin(request)
    with tx(user["user_id"]) as conn:
        closed = conn.execute(Q.CLOSE_FINISHED_RIDES).fetchall()
    flash(request, f"Closed {len(closed)} finished rides." if closed else "No rides to close.")
    return back("/admin")


@app.get("/reports", response_class=HTMLResponse)
def reports_page(request: Request):
    user = require_admin(request)
    results = []
    with tx() as conn:
        for rep in REPORTS:
            cur = conn.execute(rep["sql"])
            results.append({**rep, "columns": [c.name for c in cur.description], "rows": cur.fetchall()})
    return render(request, "reports.html", user=user, reports=results)


@app.get("/reports/{key}.csv")
def report_csv(request: Request, key: str):
    """Export a report as CSV with COPY ... TO STDOUT (the key is checked against a fixed list)."""
    require_admin(request)
    rep = BY_KEY.get(key)
    if not rep:
        raise HTTPException(404)
    buf = io.BytesIO()
    with tx() as conn:
        with conn.cursor().copy(f"COPY ({rep['sql'].strip()}) TO STDOUT WITH (FORMAT csv, HEADER true)") as copy:
            for chunk in copy:
                buf.write(chunk)
    buf.seek(0)
    return StreamingResponse(buf, media_type="text/csv",
                             headers={"Content-Disposition": f'attachment; filename="{key}.csv"'})


# ------------------------------------------------------------------ SQL injection lab
@app.get("/security-lab", response_class=HTMLResponse)
def lab_page(request: Request, q: str | None = None, level: int = 2):
    if not LAB_ENABLED:
        raise HTTPException(404)
    user = require_admin(request)
    result = security_lab.run(level, q) if q is not None else None
    return render(request, "lab.html", user=user, result=result, payloads=security_lab.PAYLOADS,
                  level=level, q=q or "")
