-- Index demo (labs 15, 17): the app's ride search on 200 000 extra rides, with and without its index.
-- Everything happens in one transaction that is rolled back: the database is unchanged afterwards.
-- The day filter is written as a range (depart_at >= day AND < day + 1), not depart_at::date = day,
-- so the index can use it; a cast on the column would hide it from the index.
-- Run: psql -X -d rideshare -f db/demo/performance.sql
SET search_path = rideshare, public;
\timing on
BEGIN;
SET LOCAL rideshare.allow_past = 'on';

-- 12 drivers x ~16 700 hourly rides over the next two years (no driver overlaps).
INSERT INTO rides (driver_id, vehicle_id, origin_id, destination_id, depart_at, arrive_at, seats_offered, price_som)
SELECT v.driver_id, v.vehicle_id,
       1 + (h * 7 + v.driver_id) % 19,
       1 + (h * 7 + v.driver_id + 1 + h % 17) % 19,
       date_trunc('hour', now()) + make_interval(days => 30, hours => h),
       date_trunc('hour', now()) + make_interval(days => 30, hours => h, mins => 40),
       least(v.seats, 3), 100
FROM vehicles v, generate_series(1, 16700) AS h
WHERE v.driver_id BETWEEN 2 AND 13;
ANALYZE rides;
SELECT count(*) AS rides_now FROM rides;
SELECT origin_id AS o, destination_id AS d FROM rides WHERE depart_at::date = current_date + 100 ORDER BY ride_id LIMIT 1 \gset
\echo 'searching route' :o '->' :d

\echo '--- search WITH rides_search_idx'
EXPLAIN (ANALYZE, COSTS OFF, SUMMARY ON)
SELECT ride_id, depart_at, seats_left FROM ride_cards
WHERE status = 'scheduled' AND depart_at > now()
  AND origin_id = :o AND destination_id = :d
  AND depart_at >= current_date + 100 AND depart_at < current_date + 101
ORDER BY depart_at LIMIT 60;

DROP INDEX rides_search_idx;
\echo '--- the same search WITHOUT the index'
EXPLAIN (ANALYZE, COSTS OFF, SUMMARY ON)
SELECT ride_id, depart_at, seats_left FROM ride_cards
WHERE status = 'scheduled' AND depart_at > now()
  AND origin_id = :o AND destination_id = :d
  AND depart_at >= current_date + 100 AND depart_at < current_date + 101
ORDER BY depart_at LIMIT 60;

DROP INDEX rides_destination_idx;
\echo '--- the same search WITHOUT any helpful index (full table scan)'
EXPLAIN (ANALYZE, COSTS OFF, SUMMARY ON)
SELECT ride_id, depart_at, seats_left FROM ride_cards
WHERE status = 'scheduled' AND depart_at > now()
  AND origin_id = :o AND destination_id = :d
  AND depart_at >= current_date + 100 AND depart_at < current_date + 101
ORDER BY depart_at LIMIT 60;

ROLLBACK;
