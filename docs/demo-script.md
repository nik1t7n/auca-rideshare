# Defence script

The instructor's format: pitch 3 min, project presentation, demo of the working program 3 min, Q&A 4 min.

Bring to the defence: the repository link (in the course sheet) and the Oracle certificate for at least 19 hours of courses, without which the project is not accepted.

## Before the session

```bash
scripts/setup_db.sh                       # fresh data, about 5 s
uv run uvicorn app.main:app --port 8000   # leave running
```

Open three browser windows, each already logged in: `admin@auca.kg`, `abdyrakhmanov_b@auca.kg` (driver), `ismailov_e@auca.kg` (passenger). Password for all: `rideshare-demo`. Keep a terminal open in the project folder.

## 1. Pitch (3 min)

- **Problem.** AUCA is far from most districts of Bishkek. Students and staff drive to campus with empty seats, others pay for a taxi or spend an hour on marshrutkas. Groups in messengers lose offers in the chat and nobody knows how many seats are left.
- **Solution.** AUCA RideShare: only people with an `@auca.kg` e-mail, drivers verified by an admin, rides between known places in Bishkek, exact seat counts, payment and rating after the trip.
- **Why a database project.** The hard parts are data rules: no overbooking when two people press "Book" together, no driver on two trips at once, no review without a finished trip. All of them are enforced by PostgreSQL itself.

## 2. Slides (3 min)

1. ER diagram: 10 tables in 3NF, why `bookings` is the heart (M:N between people and rides).
2. Rules in the database: exclusion constraint, row lock, partial unique index, triggers.
3. Security: three roles, SQL injection lab results table.
4. Numbers: 0.06 ms search on 201 300 rides, verified restore.

## 3. Live demo (3 min)

| Step | Window | What to say |
|---|---|---|
| Search Asanbay to AUCA, show "with one change" | passenger | recursive CTE finds trips with a transfer |
| Book the last seat | passenger | seats left is computed by a view, not stored |
| Try to book again on a full ride | another passenger | refused by the trigger, the message comes from the database |
| Terminal: `uv run python scripts/race_last_seat.py` | terminal | two connections, B waits on the row lock and is refused |
| Driver opens the ride, marks it completed | driver | one transaction: the ride and all bookings change together |
| Passenger pays and leaves a review | passenger | amount is taken from the ride, not from the form |
| "My trips": status history | passenger | written by a trigger, the app cannot forge it |
| Admin: verify the waiting driver | admin | until then the database refuses their rides |
| Driver: remove the car that has trips | driver | `DELETE` is refused by `RESTRICT`, a savepoint undoes it, the car is retired instead |
| Reports page, download one CSV | admin | window functions, `COPY TO STDOUT` |
| Security lab: `zzz' UNION SELECT ...` on levels 1, 2, 3 | admin | level 1 leaks 41 hashes, level 2 blocks it but still loses prices, level 3 is safe |

## 4. Questions to be ready for

**Why not store seats left in the rides table?** Two writers could make it wrong. The view computes it from bookings through an index-only scan, so it is always exact and still fast.

**What if two people book the last seat at the same moment?** The trigger locks the ride row with `FOR UPDATE` before counting. The second transaction waits, then sees the committed booking and fails with "0 left". Shown live with `race_last_seat.py`.

**Why not SERIALIZABLE?** It also works, but the app would have to retry on serialization errors. The row lock gives a normal business error and locks only one ride.

**How do you stop a driver from being on two rides at once?** `EXCLUDE USING gist (driver_id WITH =, tstzrange(depart_at, arrive_at) WITH &&)`. It needs the `btree_gist` extension because `driver_id` is a plain integer.

**Is the schema in 3NF? Any exceptions?** Yes. The one deliberate redundancy is `rides.driver_id` (derivable from the vehicle). It is needed by the exclusion constraint and kept consistent by the composite foreign key `(vehicle_id, driver_id)`.

**How is SQL injection prevented?** Parameters for every value, a whitelist for the sort order, a least-privileged role, passwords hidden behind `SECURITY DEFINER` functions, no raw errors shown. The lab proves that privileges alone are not enough: level 2 still loses all prices.

**Where are passwords?** In `user_credentials`, as bcrypt hashes. The app role cannot read that table at all; it calls `authenticate(email, password)`, which returns only a user id.

**What happens if the server dies?** Daily `pg_dump` with 7 copies, restore tested by a script that compares counts, constraints and triggers. For production: WAL archiving and point-in-time recovery.

**Why that index and not separate ones?** Equality columns first, the range column last, partial on `scheduled`: one index scan returns the rows already sorted. Without it the same search on 201 300 rides is 30 times slower.

**Where do you use DELETE?** Only where removing a row is a real action: the admin rejects an unanswered driver application (its cars go by `ON DELETE CASCADE`) and a driver removes a car that never drove. Trips, bookings, payments and history are never deleted, only cancelled, and the app role has no `DELETE` on them.

**Why no ORM?** The course is about SQL: every statement is visible and parameterised in `app/queries.py` and `app/reports.py`.
