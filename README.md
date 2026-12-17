# AUCA RideShare: Campus Carpooling and Seat Reservations

**Databases (COM-424.1) final project · Nosov Nikita · ID 11040**

AUCA students and staff share car rides to and from campus. Drivers publish trips with free seats, passengers find a trip, book a seat and pay the driver, and everyone rates the ride afterwards. The database itself makes sure a car is never overbooked, a driver is never on two trips at once, and no booking history is ever lost.

Everything runs on **PostgreSQL 18** with plain SQL. Every business rule lives in the database (constraints, triggers, roles), so it holds no matter who writes the data: the web app, `psql` or a script.

![Search with one change](docs/screenshots/01-search-connections.png)

## Contents

- [Run it](#run-it)
- [What the system does](#what-the-system-does)
- [Database design](#database-design) (ER diagram, normalisation, constraints)
- [Where each course topic is used](#where-each-course-topic-is-used)
- [Business rules the database enforces](#business-rules-the-database-enforces)
- [Security: roles and SQL injection](#security-roles-and-sql-injection)
- [Transactions and concurrency](#transactions-and-concurrency)
- [Indexes and performance](#indexes-and-performance)
- [Backup and recovery strategy](#backup-and-recovery-strategy)
- [Project layout](#project-layout)

Detailed write-ups: [design](docs/design.md) · [SQL injection](docs/sql-injection.md) · [transactions](docs/transactions.md) · [performance](docs/performance.md) · [backup](docs/backup.md) · [demo script](docs/demo-script.md)

## Run it

Requirements: PostgreSQL 16+ (tested on 18.6), Python 3.12+, [uv](https://docs.astral.sh/uv/).

```bash
scripts/setup_db.sh          # creates the database, roles, indexes and seed data (about 5 s)
uv sync                      # installs the Python packages
uv run uvicorn app.main:app --port 8000
```

Open http://localhost:8000. Demo accounts (all with password `rideshare-demo`):

| Account | Role |
|---|---|
| `admin@auca.kg` | admin: verifies drivers, reports, SQL injection lab |
| `abdyrakhmanov_b@auca.kg` | verified driver |
| `ismailov_e@auca.kg` | passenger |
| `karimov_e@auca.kg` | applied to drive, waiting for the admin |

`setup_db.sh` writes a `.env` with a random password for the application role on first run; `.env` is never committed.

## What the system does

| Step | Who | Where |
|---|---|---|
| Register with an `@auca.kg` e-mail | anyone | `/register` |
| Apply as a driver with a licence and a car | user | `/drive` |
| Verify or reject a driver application | admin | `/admin` |
| Close rides drivers forgot to mark completed (one bulk update) | admin | `/admin` |
| Publish a ride: from, to, time, seats, price | verified driver | `/drive` |
| Add a car, remove a car (a car with trips is kept as history) | verified driver | `/drive` |
| Search rides by place, day, text; sort; trips with one change | anyone | `/` |
| Book seats, cancel a booking | passenger | `/rides/{id}`, `/me` |
| Mark the trip completed, record payments | driver | `/rides/{id}` |
| Rate the trip | passenger | `/me` |
| Reports and CSV export | admin | `/reports` |
| SQL injection lab | admin, local only | `/security-lab` |

| Booking | The last seat is gone | Driver closes the trip |
|---|---|---|
| ![](docs/screenshots/04-booked.png) | ![](docs/screenshots/05-full-refused.png) | ![](docs/screenshots/07-completed-paid.png) |

| My trips with status history | Driver applications | Reports |
|---|---|---|
| ![](docs/screenshots/09-my-trips-history.png) | ![](docs/screenshots/10-admin-verify.png) | ![](docs/screenshots/11-reports.png) |

## Database design

![ER diagram](docs/erd.png)

Ten tables in third normal form ([source of the diagram](docs/erd.mmd)):

| Table | One row is | Key relationships |
|---|---|---|
| `users` | a person with an AUCA e-mail | |
| `user_credentials` | that person's bcrypt password hash | 1:1 with users, hidden from the app role |
| `drivers` | a driver profile (licence, verification) | 1:1 with users |
| `vehicles` | a car | N:1 drivers |
| `locations` | a place in Bishkek (imported from CSV) | |
| `rides` | one trip at one time | N:1 drivers, vehicles, two locations |
| `bookings` | seats a passenger took on a ride | N:1 rides and users, so users and rides are M:N |
| `booking_status_history` | one status change of a booking | N:1 bookings, append-only |
| `payments` | money paid for a completed booking | 1:1 with bookings |
| `reviews` | a 1-5 rating of a completed booking | 1:1 with bookings |

Why it looks like this (full reasoning in [docs/design.md](docs/design.md)):

- **No derived numbers are stored.** Seats left, driver rating and trip counts are computed by views (`ride_availability`, `driver_stats`, `ride_cards`), so they can never disagree with the bookings.
- **Driver and password are separate tables (1:1).** Most users never drive, so licence columns would be NULL for them; hashes are split off so the application role can be denied access to them entirely.
- **Rides reference `(vehicle_id, driver_id)` as a pair.** A composite foreign key makes it impossible to publish a ride in someone else's car.
- **History is a table, not a column.** A booking's current status is in `bookings`; every change is appended to `booking_status_history` by a trigger, so nothing is overwritten.

## Where each course topic is used

| Lab | Topic | In this project |
|---|---|---|
| 1-2 | Relational model, PostgreSQL setup | the whole system; [`scripts/setup_db.sh`](scripts/setup_db.sh) builds it from scratch |
| 3, 10 | `psql`, viewing structure | setup and demos run in `psql`; `\d rideshare.rides` shows every constraint |
| 4, 12 | `SELECT`, filtering, sorting | ride search: `ILIKE` on place names, date range, `CASE`, sort from a whitelist ([`app/queries.py`](app/queries.py)) |
| 5 | Databases | dedicated `rideshare` database and schema, per-database `timezone` and `search_path` |
| 6 | Types and constraints | enums, `citext`, `numeric`, `timestamptz`, `CHECK`, `NOT NULL`, `UNIQUE`, `EXCLUDE` ([`db/01_schema.sql`](db/01_schema.sql)) |
| 7 | Primary keys | `GENERATED ALWAYS AS IDENTITY` everywhere, shared PK for 1:1 tables |
| 8 | Foreign keys | `ON DELETE CASCADE / RESTRICT / SET NULL` chosen per relation, composite FK |
| 9 | Design and normalisation | 3NF schema, ER diagram, [design notes](docs/design.md) |
| 11 | `INSERT / UPDATE / DELETE`, CSV | every app action inserts or updates; `DELETE` when the admin rejects an application (its cars go by `ON DELETE CASCADE`) and when a driver removes a car that never drove; bulk `UPDATE` closes forgotten rides; places imported with `\copy` from [`locations.csv`](db/seed/locations.csv) |
| 13 | Aggregates | 14 reports: `COUNT / SUM / AVG`, `FILTER`, `GROUP BY`, `HAVING`, `STRING_AGG` ([`app/reports.py`](app/reports.py)) |
| 14 | Joins | `INNER`, `LEFT`, `FULL OUTER`, `users` joined twice in one query (passenger and who changed the status), anti-join |
| 15 | Advanced queries | recursive CTE for trips with a change, window functions (`RANK`, `LAG`, running totals, share of total), subqueries, `INTERSECT` / `EXCEPT` / `UNION ALL`, a pivot with `FILTER`, custom sort with `ORDER BY CASE`, `EXPLAIN ANALYZE` |
| 16 | Transactions, ACID | booking, cancellation, completion and driver sign-up are single transactions; row locks against double booking; savepoints, also in the app when a car with trips is retired instead of deleted ([docs](docs/transactions.md)) |
| 17 | Import/export, backup | CSV export via `COPY ... TO STDOUT`, `pg_dump` with rotation, verified restore ([docs](docs/backup.md)) |
| extra | Users and permissions | three roles with table- and column-level grants |
| extra | Security | SQL injection lab and defence ([docs](docs/sql-injection.md)) |

## Business rules the database enforces

[`scripts/verify_rules.sql`](scripts/verify_rules.sql) tries to break each rule; all 17 attempts fail:

| # | Attempt | Stopped by |
|---|---|---|
| 1 | Book more seats than are left | trigger `bookings_guard` (locks the ride row, counts seats) |
| 2 | Driver publishes two overlapping trips | `EXCLUDE USING gist (driver_id WITH =, tstzrange(depart_at, arrive_at) WITH &&)` |
| 3 | Driver books own ride | trigger `bookings_guard` |
| 4 | Same passenger books the same ride twice | partial unique index on live bookings |
| 5 | Unverified driver publishes a ride | trigger `rides_guard` |
| 6 | Ride in another driver's car | composite foreign key |
| 7 | Review a trip that has not happened | trigger `completed_booking_only` |
| 8 | Reopen a cancelled booking | trigger: final statuses are final |
| 9 | Non-AUCA e-mail | `CHECK (email ~ '@auca\.kg$')` |
| 10 | App reads password hashes | no privilege on `user_credentials` |
| 11 | App deletes a booking | no `DELETE` privilege on bookings |
| 12 | App makes a user admin | column-level `UPDATE` grants |
| 13 | App forges booking history | history written only by a `SECURITY DEFINER` trigger |
| 14 | App drops a table | not the owner |
| 15 | Complete a trip before it departs | trigger `rides_guard` |
| 16 | Cancel a trip that already left | trigger `rides_guard` |
| 17 | App deletes a verified driver | trigger `drivers_guard_delete`: only unanswered applications can go |

```bash
psql -X -d rideshare -f scripts/verify_rules.sql
```

## Security: roles and SQL injection

| Role | Used by | Can |
|---|---|---|
| owner | setup, migrations, backups | everything |
| `rideshare_app` | the web app | `SELECT`, `INSERT`, `UPDATE` of listed columns, `DELETE` only on driver applications and cars; never on trips, bookings, payments or history; no DDL, no password hashes, cannot write history |
| `rideshare_analyst` | reporting | read-only, no password hashes |

The app never builds SQL from user text: every value is a bound parameter, and the only dynamic part (sort order) is picked from a fixed list. The lab at `/security-lab` runs the same search written three ways against real attacks:

| Attack | Level 1: string-built SQL, owner connection | Level 2: string-built SQL, `rideshare_app` | Level 3: parameters (the real app) |
|---|---|---|---|
| `zzz' OR 1=1 --` | all rides leak, filter bypassed | all rides leak | 0 rows |
| `UNION SELECT ... password_hash` | **41 password hashes stolen** | blocked: permission denied | 0 rows |
| `'; DROP TABLE payments CASCADE; --` | **table dropped** | blocked: must be owner | 0 rows |
| `'; UPDATE rides SET price_som = 0; --` | **900 prices zeroed** | **900 prices zeroed** | 0 rows |

Least privilege limits the damage, only parameters remove the hole. The lab rolls every query back, so the demo database stays intact. Full write-up with code and screenshots: [docs/sql-injection.md](docs/sql-injection.md).

| Level 1: hashes stolen | Level 2: blocked by privileges | Level 3: input is just text |
|---|---|---|
| ![](docs/screenshots/12-lab-level1-stolen.png) | ![](docs/screenshots/13-lab-level2-blocked.png) | ![](docs/screenshots/14-lab-level3-safe.png) |

## Transactions and concurrency

Two passengers press "Book" for the last seat at the same moment ([`scripts/race_last_seat.py`](scripts/race_last_seat.py), real output):

```text
[ 0.02s] A: BEGIN; INSERT INTO bookings ...
[ 0.03s] A: insert done, seat is mine (not committed yet)
[ 0.23s] B: BEGIN; INSERT INTO bookings ...        <- B waits on the ride's row lock
[ 2.03s] A: COMMIT ok
[ 2.04s] B: ROLLBACK: Not enough free seats: 0 left [bookings_capacity]
```

Atomic trip completion, rollback after a failed step and savepoints are shown in [docs/transactions.md](docs/transactions.md).

## Indexes and performance

The ride search on **201 300 rides** ([`db/demo/performance.sql`](db/demo/performance.sql), runs in a rolled-back transaction):

| Plan | Execution time |
|---|---|
| partial composite index `rides_search_idx (origin, destination, depart_at) WHERE status = 'scheduled'` | **0.06 ms** |
| without it (falls back to the foreign-key index, then checks 10 570 candidate rows) | 1.81 ms |
| no helpful index (parallel sequential scan of 201 300 rows) | 6.89 ms |

The day filter is written as a range (`depart_at >= day AND depart_at < day + 1`) instead of `depart_at::date = day`, which would hide the column from the index. Details: [docs/performance.md](docs/performance.md).

## Backup and recovery strategy

- `scripts/backup.sh`: daily `pg_dump -Fc` (compressed, restorable table by table), keeps the newest 7.
- `scripts/restore.sh <dump>`: restores into a separate database, never over the live one, and proves the copy is complete by comparing row counts, constraints and triggers.
- Roles are cluster-wide, so they are saved separately with `pg_dumpall --globals-only`.
- For production: continuous WAL archiving with `pg_basebackup` for point-in-time recovery (practised in lab 17).

Details and real output: [docs/backup.md](docs/backup.md).

## Project layout

```text
db/01_schema.sql         tables, types, constraints
db/02_logic.sql          triggers, SECURITY DEFINER functions, views
db/03_roles.sql          roles and grants
db/04_indexes.sql        indexes
db/seed/                 places CSV and seed data (synthetic people, real Bishkek places)
db/demo/                 transactions and performance demos for psql
app/                     FastAPI app: queries.py holds every SQL statement, reports.py the reports
scripts/                 setup, rule checks, race demo, injection demo, backup, restore
docs/                    design notes, ER diagram, write-ups, screenshots, recorded outputs
```
