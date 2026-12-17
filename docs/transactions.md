# Transactions and concurrency

## Where the app uses transactions

Every request that changes data runs in one transaction (`tx()` in [`app/db.py`](../app/db.py)): it commits only if the whole block succeeds and rolls back on any error.

| Action | What changes together |
|---|---|
| Book a ride | the booking row and its first history row |
| Cancel a booking | the status and a history row |
| Driver completes or cancels a ride | the ride and every confirmed booking on it (trigger `rides_status_cascade`), plus history rows |
| Pay for a trip | the payment, with the amount read from the ride inside the same transaction |
| Apply to drive | the driver profile and the first vehicle: no driver without a car |

`SET LOCAL rideshare.user_id` at the start of each transaction tells the history trigger which person acted, and the setting disappears with the transaction.

## The last seat: two passengers at once

The capacity rule is "booked seats never exceed seats offered". Checking it with a plain `SELECT SUM(...)` then `INSERT` has a race: two transactions both read "1 seat left" and both insert. The trigger `bookings_guard` prevents this by locking the ride row first:

```sql
SELECT * INTO r FROM rides WHERE ride_id = NEW.ride_id FOR UPDATE;   -- the second booker waits here
...
SELECT coalesce(sum(seats), 0) INTO v_taken
FROM   bookings WHERE ride_id = NEW.ride_id AND status = 'confirmed' ...;
IF v_taken + NEW.seats > r.seats_offered THEN
    RAISE EXCEPTION 'Not enough free seats: % left', r.seats_offered - v_taken
        USING ERRCODE = 'check_violation', CONSTRAINT = 'bookings_capacity';
END IF;
```

[`scripts/race_last_seat.py`](../scripts/race_last_seat.py) opens two real connections. A books the last seat and holds its transaction open for 2 seconds; B tries the same seat. Real output ([`race_output.txt`](race_output.txt)):

```text
[ 0.01s] setup: ride 907 has 1 seat; passengers 30 and 31 both want it
[ 0.02s] A: BEGIN; INSERT INTO bookings ...
[ 0.03s] A: insert done, seat is mine (not committed yet)
[ 0.23s] B: BEGIN; INSERT INTO bookings ...
[ 2.03s] A: COMMIT ok
[ 2.04s] B: ROLLBACK: Not enough free seats: 0 left [bookings_capacity]
[ 2.04s] result: bookings on ride 907: [(30, 'confirmed')]
[ 2.05s] result: seats left: 0
```

B is blocked for 1.8 s on the row lock, then reads the committed state and is refused. The seat is sold exactly once.

### Why a row lock and not SERIALIZABLE

Both prevent the overbooking. `SERIALIZABLE` would abort B with a serialization failure that the app must catch and retry; the row lock makes B wait and then gives it a normal business error ("0 left"). The lock is held only on one ride row for the length of one short transaction, so other rides are not affected. The default level stays `READ COMMITTED`.

## Demo script: atomicity, rollback, savepoints

[`db/demo/transactions.sql`](../db/demo/transactions.sql) runs on the real data and ends every block with `ROLLBACK`. Real output in [`transactions_output.txt`](transactions_output.txt).

**1. Atomic completion.** The driver marks a departed ride completed; inside the same transaction its two bookings become `completed` too. After `ROLLBACK` both the ride and the bookings are back to `confirmed`.

**2. A failed step undoes the earlier ones.** Step 1 inserts booking 1517. Step 2 asks for 4 seats on a full ride and fails with `Not enough free seats: 0 left`. `COMMIT` turns into `ROLLBACK`, and the count of booking 1522 is 0: nothing half-done stays in the database.

**3. Savepoint.** The app uses one too: removing a car first tries `DELETE`; if trips still point at the car, `ON DELETE RESTRICT` refuses, the savepoint undoes only that step, and the same transaction retires the car instead.

In the demo script: A passenger books a ride, a `SAVEPOINT` is set, a duplicate booking on the same ride fails on `bookings_one_active_per_passenger`, and `ROLLBACK TO SAVEPOINT` removes only that step. The first booking is still there and the transaction can continue.

## ACID in this project

| Property | Where it shows |
|---|---|
| Atomicity | ride completion with its bookings; driver sign-up with its car; demo blocks 1 and 2 |
| Consistency | constraints and triggers reject every state that breaks a rule (17 attempts in [`verify_output.txt`](verify_output.txt)) |
| Isolation | the last-seat race: B never sees A's uncommitted booking and waits for the lock |
| Durability | committed data survives restarts; the backup and restore check in [backup.md](backup.md) |
