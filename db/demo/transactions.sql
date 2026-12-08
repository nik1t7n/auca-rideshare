-- Transactions demo (lab 16) on the real schema. Run: psql -X -d rideshare -f db/demo/transactions.sql
-- Every block ends in ROLLBACK, so the database is unchanged afterwards.
SET search_path = rideshare, public;
\pset footer off

\echo '=== 1. Atomic trip completion: ride and all its bookings change together'
BEGIN;
SELECT ride_id, status, seats_booked FROM ride_cards
WHERE status = 'scheduled' AND seats_booked > 0 AND depart_at <= now()   -- already left, so it may be completed
ORDER BY depart_at DESC LIMIT 1 \gset
SELECT booking_id, status FROM bookings WHERE ride_id = :ride_id ORDER BY booking_id;
UPDATE rides SET status = 'completed' WHERE ride_id = :ride_id;
-- the AFTER UPDATE trigger completed the bookings inside the same transaction:
SELECT booking_id, status FROM bookings WHERE ride_id = :ride_id ORDER BY booking_id;
ROLLBACK;
SELECT booking_id, status FROM bookings WHERE ride_id = :ride_id ORDER BY booking_id;

\echo '=== 2. A failure in the middle undoes everything before it'
BEGIN;
INSERT INTO bookings (ride_id, passenger_id, seats)
SELECT ride_id, 41, 1 FROM ride_cards WHERE status = 'scheduled' AND depart_at > now() AND seats_left >= 1 AND driver_id <> 41
  AND NOT EXISTS (SELECT 1 FROM bookings b WHERE b.ride_id = ride_cards.ride_id AND b.passenger_id = 41)
ORDER BY depart_at LIMIT 1 RETURNING booking_id AS new_booking, ride_id \gset
\echo 'step 1 inserted booking' :new_booking
-- second step breaks a rule (more seats than any car has):
INSERT INTO bookings (ride_id, passenger_id, seats)
SELECT ride_id, 40, 4 FROM ride_cards WHERE status = 'scheduled' AND depart_at > now() AND seats_left < 4 AND driver_id <> 40
ORDER BY depart_at LIMIT 1;
COMMIT;   -- PostgreSQL turns this into ROLLBACK because the transaction failed
SELECT count(*) AS step1_booking_still_exists FROM bookings WHERE booking_id = :new_booking;

\echo '=== 3. SAVEPOINT: keep the good part, undo only the failed step'
BEGIN;
SELECT ride_id AS r1 FROM ride_cards WHERE status = 'scheduled' AND depart_at > now() AND seats_left >= 2 AND driver_id <> 41
  AND NOT EXISTS (SELECT 1 FROM bookings b WHERE b.ride_id = ride_cards.ride_id AND b.passenger_id = 41)
ORDER BY depart_at LIMIT 1 \gset
INSERT INTO bookings (ride_id, passenger_id, seats) VALUES (:r1, 41, 1) RETURNING booking_id, ride_id;
SAVEPOINT before_second_booking;
INSERT INTO bookings (ride_id, passenger_id, seats) VALUES (:r1, 41, 1);   -- duplicate: fails
ROLLBACK TO SAVEPOINT before_second_booking;
SELECT booking_id, ride_id, status FROM bookings WHERE passenger_id = 41 AND ride_id = :r1;
RELEASE SAVEPOINT before_second_booking;
ROLLBACK;

\echo '=== 4. Isolation: what another session sees before COMMIT (READ COMMITTED)'
\echo '    see docs/transactions.md for the two-connection race (scripts/race_last_seat.py)'
SHOW default_transaction_isolation;
