-- Tries to break every business rule. Each block must FAIL with the named constraint.
-- Run: psql -X -d rideshare -f scripts/verify_rules.sql
\set ON_ERROR_STOP off
SET search_path = rideshare, public;
\echo '--- 1. book more seats than the ride has'
BEGIN;
WITH r AS (SELECT ride_id, seats_left FROM ride_cards WHERE status='scheduled' AND depart_at > now() ORDER BY ride_id LIMIT 1)
INSERT INTO bookings (ride_id, passenger_id, seats) SELECT ride_id, 41, 4 FROM r;
ROLLBACK;
\echo '--- 2. driver publishes a second ride that overlaps the first'
BEGIN;
INSERT INTO rides (driver_id, vehicle_id, origin_id, destination_id, depart_at, arrive_at, seats_offered, price_som)
SELECT driver_id, vehicle_id, destination_id, origin_id, depart_at + interval '10 minutes', arrive_at + interval '10 minutes', 1, 100
FROM rides WHERE status='scheduled' AND depart_at > now() ORDER BY ride_id LIMIT 1;
ROLLBACK;
\echo '--- 3. driver books own ride'
BEGIN;
INSERT INTO bookings (ride_id, passenger_id) SELECT ride_id, driver_id FROM rides WHERE status='scheduled' AND depart_at > now() ORDER BY ride_id LIMIT 1;
ROLLBACK;
\echo '--- 4. same passenger books the same ride twice'
BEGIN;
INSERT INTO bookings (ride_id, passenger_id) SELECT ride_id, passenger_id FROM bookings b JOIN rides r USING (ride_id) WHERE b.status='confirmed' AND r.depart_at > now() ORDER BY booking_id LIMIT 1;
ROLLBACK;
\echo '--- 5. unverified driver (user 14) publishes a ride'
BEGIN;
INSERT INTO vehicles (driver_id, plate, make, model, color, seats) VALUES (14, '01KG777ZZZ', 'Toyota', 'Corolla', 'white', 4);
INSERT INTO rides (driver_id, vehicle_id, origin_id, destination_id, depart_at, arrive_at, seats_offered, price_som)
SELECT 14, vehicle_id, 2, 1, now() + interval '3 days', now() + interval '3 days 30 minutes', 2, 100 FROM vehicles WHERE driver_id = 14;
ROLLBACK;
\echo '--- 6. ride uses another driver''s car'
BEGIN;
INSERT INTO rides (driver_id, vehicle_id, origin_id, destination_id, depart_at, arrive_at, seats_offered, price_som)
VALUES (2, (SELECT vehicle_id FROM vehicles WHERE driver_id = 3), 2, 1, now() + interval '30 days', now() + interval '30 days 30 minutes', 1, 100);
ROLLBACK;
\echo '--- 7. review a trip that has not happened'
BEGIN;
INSERT INTO reviews (booking_id, rating) SELECT booking_id, 5 FROM bookings WHERE status = 'confirmed' LIMIT 1;
ROLLBACK;
\echo '--- 8. reopen a cancelled booking'
BEGIN;
UPDATE bookings SET status = 'confirmed' WHERE booking_id = (SELECT min(booking_id) FROM bookings WHERE status = 'cancelled');
ROLLBACK;
\echo '--- 9. non-AUCA e-mail'
BEGIN;
SELECT register_user('someone@gmail.com', 'Some One', NULL, 'student', 'password123');
ROLLBACK;
\echo '--- 10. app role reads password hashes'
BEGIN; SET LOCAL ROLE rideshare_app; SELECT * FROM user_credentials LIMIT 1; ROLLBACK;
\echo '--- 11. app role deletes a booking'
BEGIN; SET LOCAL ROLE rideshare_app; DELETE FROM bookings WHERE booking_id = 1; ROLLBACK;
\echo '--- 12. app role makes itself admin'
BEGIN; SET LOCAL ROLE rideshare_app; UPDATE users SET role = 'admin' WHERE user_id = 41; ROLLBACK;
\echo '--- 13. app role forges booking history'
BEGIN; SET LOCAL ROLE rideshare_app; INSERT INTO booking_status_history (booking_id, new_status) VALUES (1, 'completed'); ROLLBACK;
\echo '--- 14. app role drops a table'
BEGIN; SET LOCAL ROLE rideshare_app; DROP TABLE bookings; ROLLBACK;
\echo '--- 15. driver marks a ride completed before it departs'
BEGIN;
UPDATE rides SET status = 'completed' WHERE ride_id = (SELECT min(ride_id) FROM rides WHERE status = 'scheduled' AND depart_at > now());
ROLLBACK;
\echo '--- 16. driver cancels a ride that has already left'
BEGIN;
UPDATE rides SET status = 'cancelled' WHERE ride_id = (SELECT min(ride_id) FROM rides WHERE status = 'scheduled' AND depart_at <= now());
ROLLBACK;
\echo '--- 17. app role deletes a verified driver (only unanswered applications may go)'
BEGIN; SET LOCAL ROLE rideshare_app; DELETE FROM drivers WHERE user_id = 2; ROLLBACK;
