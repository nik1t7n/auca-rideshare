-- AUCA RideShare: starting data so the reports have history to show.
-- Synthetic people (no real students), real Bishkek places.
-- Everything goes through the same constraints and triggers as the app,
-- so a broken rule would stop the seed. Run from the repository root as the owner.
SET search_path = rideshare, public;
SET TIME ZONE 'Asia/Bishkek';

BEGIN;

-- ---------------------------------------------------------------- places (CSV import, lab 11/17)
\copy locations (name, district, kind, lat, lon) FROM 'db/seed/locations.csv' WITH (FORMAT csv, HEADER true)

-- ---------------------------------------------------------------- people
-- user 1: admin, users 2..13: drivers, users 14..41: passengers. Demo password for all: rideshare-demo
SELECT register_user('admin@auca.kg', 'RideShare Admin', '+996700000001', 'staff', 'rideshare-demo');
UPDATE users SET role = 'admin' WHERE email = 'admin@auca.kg';

WITH lasts AS (
    SELECT n, last FROM unnest(ARRAY[
        'Abdyrakhmanov','Bakirova','Toktogulov','Sydykova','Asanov','Mamytova','Kadyrov','Isakova',
        'Omurbekov','Zhumabaeva','Temirov','Usenova','Karimov','Satybaldieva','Alymkulov','Ibraimova',
        'Nurlanov','Osmonova','Kasymov','Tashieva','Ermekov','Dzhumalieva','Beishenov','Aitmatova',
        'Sultanov','Kurmanova','Turdubaev','Abdieva','Ismailov','Zhakypova','Mukashev','Orozova',
        'Tologonov','Shamshieva','Chynybaev','Akmatova','Baktygulov','Esenova','Rysbekov','Moldobaeva'
    ]) WITH ORDINALITY AS t(last, n)
), people AS (
    SELECT n, last,
           CASE WHEN last LIKE '%a'
                THEN (ARRAY['Aizada','Nurzhan','Aigerim','Begimai','Kanykei','Meerim','Elnura','Aidana','Saikal','Zhibek'])[1 + n % 10]
                ELSE (ARRAY['Azamat','Bakyt','Daniyar','Emir','Ilyas','Kanat','Nurbek','Tilek','Ulan','Erlan'])[1 + n % 10]
           END AS first
    FROM lasts
)
SELECT count(*) AS users_created FROM (SELECT register_user(
           lower(last) || '_' || lower(left(first, 1)) || '@auca.kg',
           first || ' ' || last,
           '+996700' || lpad((100000 + n)::text, 6, '0'),
           (CASE WHEN n % 6 = 0 THEN 'staff' ELSE 'student' END)::affiliation,
           'rideshare-demo')
FROM people
ORDER BY n) AS created;

-- ---------------------------------------------------------------- drivers and cars
INSERT INTO drivers (user_id, license_number, license_expires, applied_at, verified_at, verified_by)
SELECT u, 'AB' || lpad((4200000 + u * 137)::text, 7, '0'),
       current_date + (365 + u * 40),
       now() - interval '120 days', now() - interval '110 days', 1
FROM generate_series(2, 13) AS u;

-- user 14 has applied but is still waiting for the admin (shown in the demo)
INSERT INTO drivers (user_id, license_number, license_expires)
VALUES (14, 'AC5550142', current_date + 900);

INSERT INTO vehicles (driver_id, plate, make, model, color, seats)
SELECT d,
       lpad((1 + d % 9)::text, 2, '0') || 'KG' || lpad((100 + d * 61 % 900)::text, 3, '0')
           || chr(65 + d % 26) || chr(65 + (d * 3) % 26) || chr(65 + (d * 7) % 26),
       c.make, c.model, c.color, c.seats
FROM generate_series(2, 13) AS d
JOIN LATERAL (
    SELECT * FROM (VALUES
        (2,  'Toyota',    'Camry',   'white',  4), (3,  'Honda',     'Fit',     'silver', 3),
        (4,  'Hyundai',   'Sonata',  'black',  4), (5,  'Kia',       'K5',      'grey',   4),
        (6,  'Lexus',     'RX 350',  'black',  4), (7,  'Toyota',    'Prius',   'blue',   4),
        (8,  'Subaru',    'Outback', 'green',  4), (9,  'Honda',     'Odyssey', 'white',  6),
        (10, 'Mercedes',  'E 200',   'silver', 4), (11, 'Chevrolet', 'Cobalt',  'white',  4),
        (12, 'Toyota',    'Alphard', 'black',  6), (13, 'Hyundai',   'Elantra', 'red',    4)
    ) AS v(driver, make, model, color, seats)
    WHERE v.driver = d
) AS c ON true;

-- the waiting applicant sent a car with the application, as the app's form requires
INSERT INTO vehicles (driver_id, plate, make, model, color, seats)
VALUES (14, '01KG514KRM', 'Toyota', 'Corolla', 'grey', 4);

-- ---------------------------------------------------------------- rides: 60 days back, 14 ahead
-- One trip per driver per day, so the no-overlap exclusion constraint holds by construction:
-- morning (home -> campus), evening (campus -> home or city) or late morning (campus -> city).
-- Late-morning trips leave campus soon after the morning ones arrive, so the
-- "with one change" search finds real connections (home -> campus -> city).
WITH campus AS (SELECT location_id FROM locations WHERE kind = 'campus'),
     homes  AS (SELECT array_agg(location_id ORDER BY location_id) AS ids FROM locations WHERE kind = 'residential'),
     far    AS (SELECT array_agg(location_id ORDER BY location_id) AS ids FROM locations WHERE kind IN ('landmark', 'transport')),
     plan AS (
        SELECT d, k, (current_date + k)::timestamp AS day,
               CASE WHEN (d + k + 600) % 3 = 0 THEN 'midday'
                    WHEN (d + k) % 2 = 0       THEN 'morning'
                    ELSE 'evening' END AS slot,
               k % 7 = 0 AS to_city
        FROM generate_series(2, 13) AS d, generate_series(-60, 14) AS k
     )
INSERT INTO rides (driver_id, vehicle_id, origin_id, destination_id, depart_at, arrive_at,
                   seats_offered, price_som, created_at)
SELECT p.d, v.vehicle_id,
       CASE WHEN p.slot = 'morning' THEN h.ids[1 + (p.d * 3 + p.k + 600) % array_length(h.ids, 1)]
            ELSE c.location_id END,
       CASE WHEN p.slot = 'morning' THEN c.location_id
            WHEN p.slot = 'midday' OR p.to_city THEN f.ids[1 + (p.d + p.k + 600) % array_length(f.ids, 1)]
            ELSE h.ids[1 + (p.d * 3 + p.k + 600) % array_length(h.ids, 1)] END,
       t.depart,
       t.depart + make_interval(mins => 25 + ((p.d * 7 + p.k + 600) % 4) * 10),
       least(v.seats, 2 + (p.d + p.k + 600) % 3),
       CASE WHEN p.slot = 'midday' OR (p.slot = 'evening' AND p.to_city) THEN 250
            ELSE 80 + ((p.d * 13 + p.k * 7 + 900) % 9) * 15 END,
       t.depart - interval '2 days'
FROM plan p
JOIN vehicles v ON v.driver_id = p.d
CROSS JOIN campus c CROSS JOIN homes h CROSS JOIN far f
CROSS JOIN LATERAL (
    SELECT (p.day + CASE p.slot
                WHEN 'morning' THEN interval '7 hours 30 minutes' + make_interval(mins => (p.d % 4) * 15)
                WHEN 'midday'  THEN interval '9 hours'            + make_interval(mins => (p.d % 4) * 20)
                ELSE                interval '17 hours'           + make_interval(mins => (p.d % 5) * 20)
            END)::timestamptz AS depart
) t;

-- ---------------------------------------------------------------- bookings
SET LOCAL rideshare.allow_past = 'on';   -- this transaction only

INSERT INTO bookings (ride_id, passenger_id, seats, created_at, updated_at)
SELECT r.ride_id,
       14 + ((r.ride_id * 5 + i * 11) % 28),
       1,
       r.depart_at - make_interval(hours => i * 3 + 5),
       r.depart_at - make_interval(hours => i * 3 + 5)
FROM rides r
CROSS JOIN LATERAL generate_series(1,
    CASE WHEN r.depart_at > now()
         THEN least(r.seats_offered - 1, (r.ride_id * 7) % (r.seats_offered + 1))
         ELSE least(r.seats_offered, (r.ride_id * 7) % (r.seats_offered + 2)) END) AS i;

-- some passengers cancel, some do not show up
UPDATE bookings b SET status = 'cancelled'
FROM rides r WHERE r.ride_id = b.ride_id AND r.depart_at < now() - interval '3 hours' AND b.booking_id % 10 = 3;
UPDATE bookings b SET status = 'no_show'
FROM rides r WHERE r.ride_id = b.ride_id AND r.depart_at < now() - interval '3 hours' AND b.status = 'confirmed' AND b.booking_id % 23 = 0;

-- past rides: a few cancelled by the driver before departure (the seed cancels them as of
-- their creation time, which the departure rule allows only for the seed), the rest completed.
-- Rides that left during the last 3 hours stay 'scheduled': drivers close them in the app.
ALTER TABLE rides DISABLE TRIGGER rides_guard;
UPDATE rides SET status = 'cancelled' WHERE depart_at < now() - interval '3 hours' AND ride_id % 19 = 0;
ALTER TABLE rides ENABLE TRIGGER rides_guard;
UPDATE rides SET status = 'completed' WHERE depart_at < now() - interval '3 hours' AND status = 'scheduled';

-- ---------------------------------------------------------------- money and ratings
INSERT INTO payments (booking_id, amount_som, method, paid_at)
SELECT b.booking_id, b.seats * r.price_som,
       (ARRAY['cash', 'card', 'mobile'])[1 + b.booking_id % 3]::payment_method,
       r.arrive_at
FROM bookings b JOIN rides r USING (ride_id)
WHERE b.status = 'completed' AND r.price_som > 0;

INSERT INTO reviews (booking_id, rating, comment, created_at)
SELECT b.booking_id,
       greatest(1, 5 - (r.driver_id % 4 = 0)::int - (b.booking_id % 6 = 0)::int
                     - 2 * (r.driver_id % 7 = 0 AND b.booking_id % 3 = 0)::int),
       (ARRAY['On time, thanks!', 'Comfortable ride', 'Friendly driver', NULL,
              'A bit late but fine', 'Great music', NULL, 'Would ride again'])[1 + b.booking_id % 8],
       r.arrive_at + interval '3 hours'
FROM bookings b JOIN rides r USING (ride_id)
WHERE b.status = 'completed' AND b.booking_id % 10 < 7;

-- history timestamps follow the story instead of "now"
UPDATE booking_status_history h
SET changed_at = CASE WHEN h.old_status IS NULL THEN b.created_at ELSE r.arrive_at END
FROM bookings b JOIN rides r USING (ride_id)
WHERE h.booking_id = b.booking_id;

COMMIT;

ANALYZE;
