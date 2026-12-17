# Database design

## From requirements to tables

The service answers four questions: *who* travels (people, drivers, cars), *where* (places), *when and how many seats* (rides and bookings), and *what happened afterwards* (status history, payments, reviews).

| Requirement | Entity | Why a separate table |
|---|---|---|
| Only AUCA people can join | `users` | the e-mail domain is a `CHECK` constraint |
| Passwords must be protected | `user_credentials` | the app role gets no access at all; login goes through `SECURITY DEFINER` functions |
| Some users drive, and an admin verifies them | `drivers` | licence data exists only for drivers (no NULL columns for everyone else) |
| A driver may own several cars | `vehicles` | 1:N, seat count belongs to the car |
| Rides go between known places | `locations` | place names are stored once; rides refer to them by id |
| A trip at a given time with N seats | `rides` | one row per trip |
| A passenger takes seats on a trip | `bookings` | resolves the M:N between users and rides and carries its own data (seats, status, note) |
| Status changes must not be lost | `booking_status_history` | append-only log, written by a trigger |
| Payment and rating after the trip | `payments`, `reviews` | 1:1 with a booking, exist only for completed trips |

## Normalisation

**1NF.** Every column holds one value: no comma-separated passengers in a ride, no list of phones in a user. Repeating data (the passengers of a ride) is a separate table, `bookings`.

**2NF.** Every table has a single-column surrogate key (`GENERATED ALWAYS AS IDENTITY`), so no column can depend on only part of a key. The natural candidate keys are still enforced with `UNIQUE`: `users.email`, `vehicles.plate`, `drivers.license_number`, `locations.name`, one live booking per `(ride, passenger)`.

**3NF.** No column depends on another non-key column:

- A ride stores `origin_id`, not the place name and district: those depend on the place, not on the ride.
- A ride stores `vehicle_id`, not the car model or seat count.
- A booking does not store the price; the amount is `seats × rides.price_som`, computed when the payment is recorded and then kept in `payments` as the historical fact.
- Seats left, average rating and trip count are not stored at all: views compute them, so they cannot drift out of sync.

A deliberate exception is `rides.driver_id`, which could be derived from `vehicle_id`. Keeping it lets the exclusion constraint on driver time ranges work directly on the table; the composite foreign key `(vehicle_id, driver_id) → vehicles` guarantees the two never disagree.

## Keys and delete behaviour

| Foreign key | `ON DELETE` | Reason |
|---|---|---|
| `user_credentials`, `drivers` → `users` | `CASCADE` | they are parts of the user |
| `vehicles` → `drivers` | `CASCADE` | a car without its driver profile means nothing |
| `drivers.verified_by` → `users` | `SET NULL` | removing an admin must not remove the drivers they verified |
| `rides` → `drivers`, `vehicles`, `locations` | `RESTRICT` | trips are history: a car or place in use cannot vanish |
| `bookings` → `rides`, `users` | `RESTRICT` | same: nobody's trip history disappears |
| `payments` → `bookings` | `RESTRICT` | money records are never deleted indirectly |
| `reviews`, `booking_status_history` → `bookings` | `CASCADE` | they only describe the booking |

Trips, bookings, payments, reviews and history are never deleted: the app role has no `DELETE` on them, and rides and bookings are cancelled instead, which keeps the history. The app deletes in two places only: an admin rejects an unanswered driver application (its cars go with it by `CASCADE`, and a trigger refuses to delete a verified driver), and a driver removes a car that never drove. A car with trips is protected by `RESTRICT`, so the app retires it (`is_active = false`) instead.

## Constraints that carry business rules

| Rule | How |
|---|---|
| A driver is never on two trips at once | `EXCLUDE USING gist (driver_id WITH =, tstzrange(depart_at, arrive_at) WITH &&) WHERE (status <> 'cancelled')` |
| A ride is in the driver's own car | composite FK `(vehicle_id, driver_id)` |
| Seats offered fit the car, booked seats fit the ride | triggers `rides_guard`, `bookings_guard` |
| No overbooking under concurrency | `bookings_guard` locks the ride row `FOR UPDATE` before counting |
| One live booking per passenger per ride, re-booking after cancel allowed | partial unique index `WHERE status IN ('confirmed', 'completed')` |
| Finished statuses are final; trips complete only after they depart | triggers |
| Payment and review only for completed trips | trigger `completed_booking_only` |
| Values in range | `CHECK` on e-mail, phone, plate, licence, seats, price, rating, text lengths, coordinates |

Triggers raise errors with a `CONSTRAINT` name (for example `bookings_capacity`). The app maps those names to readable messages (`app/db.py`), so every rule is written once, in SQL.

## Alternatives considered

- **Store `seats_left` in `rides` and update it on each booking.** Rejected: two writers can make it wrong, and it duplicates what `SUM(bookings.seats)` already says. The view costs one index-only scan per ride (`bookings_ride_confirmed_idx` includes `seats`).
- **Check overlaps and capacity only in the application.** Rejected: any other client (psql, a script, a second app instance) could break them, and the check-then-insert race needs a lock anyway.
- **An ORM.** Rejected for this project: the course is about SQL, so every statement is visible in `app/queries.py` and `app/reports.py`.
- **`SERIALIZABLE` isolation for bookings.** Works too, but makes clients retry on serialization failures. A row lock on the ride gives the same guarantee for this case with simpler code.
