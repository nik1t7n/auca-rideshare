"""Every SQL statement the app runs, in one place. All values go in as parameters (%(name)s)."""
from psycopg import sql

# ------------------------------------------------------------------ accounts
REGISTER = "SELECT register_user(%(email)s, %(full_name)s, %(phone)s, %(affiliation)s, %(password)s) AS user_id"
AUTHENTICATE = "SELECT authenticate(%(email)s, %(password)s) AS user_id"
CURRENT_USER = """
SELECT u.user_id, u.full_name, u.email, u.role, u.affiliation,
       d.user_id IS NOT NULL      AS is_driver,
       d.verified_at IS NOT NULL  AS driver_verified
FROM users u
LEFT JOIN drivers d ON d.user_id = u.user_id
WHERE u.user_id = %(user_id)s
"""

# ------------------------------------------------------------------ places
LOCATIONS = "SELECT location_id, name, district, kind FROM locations ORDER BY kind, name"

# ------------------------------------------------------------------ search
# Sorting is chosen from a fixed list: column names cannot be query parameters,
# so they are never taken from the request text (see docs/sql-injection.md).
SORTS = {
    "time": sql.SQL("depart_at"),
    "price": sql.SQL("price_som, depart_at"),
    "rating": sql.SQL("avg_rating DESC NULLS LAST, depart_at"),
    "seats": sql.SQL("seats_left DESC, depart_at"),
}

SEARCH_RIDES = sql.SQL("""
SELECT *
FROM ride_cards
WHERE status = 'scheduled'
  AND depart_at > now()
  AND (%(origin)s::int IS NULL OR origin_id = %(origin)s)
  AND (%(destination)s::int IS NULL OR destination_id = %(destination)s)
  AND (%(day)s::date IS NULL OR (depart_at >= %(day)s::date AND depart_at < %(day)s::date + 1))
  AND (%(q)s::text IS NULL OR origin ILIKE '%%' || %(q)s || '%%' OR destination ILIKE '%%' || %(q)s || '%%')
ORDER BY {order}
LIMIT 60
""")

# Trips with one change: leg 1 arrives where leg 2 starts, 10-90 minutes before it leaves.
# Recursive CTE so the same query also finds 3-leg routes if the cap is raised.
CONNECTING_TRIPS = """
WITH RECURSIVE open_rides AS (
    SELECT c.* FROM ride_cards c
    WHERE c.status = 'scheduled' AND c.depart_at > now() AND c.seats_left > 0
),
route AS (
    SELECT ARRAY[r.ride_id] AS ride_ids, r.destination_id AS at_place, r.arrive_at,
           r.price_som::numeric AS total_price, 1 AS legs, ARRAY[r.origin_id, r.destination_id] AS places
    FROM open_rides r
    WHERE r.origin_id = %(origin)s
      AND (%(day)s::date IS NULL OR (r.depart_at >= %(day)s::date AND r.depart_at < %(day)s::date + 1))
  UNION ALL
    SELECT route.ride_ids || n.ride_id, n.destination_id, n.arrive_at,
           route.total_price + n.price_som, route.legs + 1, route.places || n.destination_id
    FROM route
    JOIN open_rides n
      ON n.origin_id = route.at_place
     AND n.depart_at BETWEEN route.arrive_at + interval '10 minutes'
                         AND route.arrive_at + interval '90 minutes'
     AND NOT n.destination_id = ANY (route.places)
    WHERE route.legs < 2 AND route.at_place <> %(destination)s
)
SELECT route.ride_ids, route.total_price, route.legs,
       (SELECT json_agg(json_build_object(
                  'ride_id', c.ride_id, 'origin', c.origin, 'destination', c.destination,
                  'depart_at', to_char(c.depart_at, 'DD Mon HH24:MI'),
                  'arrive_at', to_char(c.arrive_at, 'HH24:MI'), 'driver', c.driver_name)
               ORDER BY c.depart_at)
        FROM ride_cards c WHERE c.ride_id = ANY (route.ride_ids)) AS legs_detail
FROM route
WHERE route.at_place = %(destination)s AND route.legs = 2
ORDER BY route.arrive_at
LIMIT 10
"""

# ------------------------------------------------------------------ one ride
RIDE = "SELECT * FROM ride_cards WHERE ride_id = %(ride_id)s"
RIDE_PASSENGERS = """
SELECT b.booking_id, b.seats, b.status, b.pickup_note, b.created_at,
       u.full_name, u.phone, u.email,
       p.amount_som, p.method AS paid_by,
       rv.rating
FROM bookings b
JOIN users u          ON u.user_id = b.passenger_id
LEFT JOIN payments p  ON p.booking_id = b.booking_id
LEFT JOIN reviews rv  ON rv.booking_id = b.booking_id
WHERE b.ride_id = %(ride_id)s
ORDER BY b.created_at
"""
MY_BOOKING_ON_RIDE = """
SELECT booking_id, status, seats FROM bookings
WHERE ride_id = %(ride_id)s AND passenger_id = %(user_id)s AND status IN ('confirmed', 'completed')
"""
BOOK = """
INSERT INTO bookings (ride_id, passenger_id, seats, pickup_note)
VALUES (%(ride_id)s, %(user_id)s, %(seats)s, nullif(%(note)s, ''))
RETURNING booking_id
"""
SET_RIDE_STATUS = """
UPDATE rides SET status = %(status)s
WHERE ride_id = %(ride_id)s AND driver_id = %(user_id)s AND status = 'scheduled'
RETURNING ride_id
"""

# ------------------------------------------------------------------ my trips
MY_BOOKINGS = """
SELECT b.booking_id, b.seats, b.status, b.created_at,
       c.ride_id, c.origin, c.destination, c.depart_at, c.driver_name, c.car, c.plate, c.price_som,
       b.seats * c.price_som AS total_som,
       rv.rating,
       (SELECT string_agg(h.new_status::text, ' → ' ORDER BY h.changed_at, h.history_id)
        FROM booking_status_history h WHERE h.booking_id = b.booking_id) AS history
FROM bookings b
JOIN ride_cards c    ON c.ride_id = b.ride_id
LEFT JOIN reviews rv ON rv.booking_id = b.booking_id
WHERE b.passenger_id = %(user_id)s
ORDER BY c.depart_at DESC
LIMIT 40
"""
CANCEL_BOOKING = """
UPDATE bookings SET status = 'cancelled'
WHERE booking_id = %(booking_id)s AND passenger_id = %(user_id)s AND status = 'confirmed'
RETURNING booking_id
"""
REVIEW = """
INSERT INTO reviews (booking_id, rating, comment)
SELECT b.booking_id, %(rating)s, nullif(%(comment)s, '')
FROM bookings b
WHERE b.booking_id = %(booking_id)s AND b.passenger_id = %(user_id)s
RETURNING review_id
"""
MY_RIDES = """
SELECT c.*,
       (SELECT count(*) FROM bookings b WHERE b.ride_id = c.ride_id AND b.status = 'completed') AS completed_bookings,
       (SELECT coalesce(sum(p.amount_som), 0) FROM payments p JOIN bookings b USING (booking_id)
        WHERE b.ride_id = c.ride_id) AS collected_som
FROM ride_cards c
WHERE c.driver_id = %(user_id)s
ORDER BY (c.status = 'scheduled') DESC,
         CASE WHEN c.status = 'scheduled' THEN c.depart_at END ASC,
         c.depart_at DESC
LIMIT 30
"""
# The driver records that a passenger paid. Amount comes from the database, not the form.
RECORD_PAYMENT = """
INSERT INTO payments (booking_id, amount_som, method)
SELECT b.booking_id, b.seats * r.price_som, %(method)s
FROM bookings b
JOIN rides r ON r.ride_id = b.ride_id
WHERE b.booking_id = %(booking_id)s AND r.driver_id = %(user_id)s
RETURNING payment_id, amount_som
"""

# ------------------------------------------------------------------ driver
APPLY_DRIVER = """
INSERT INTO drivers (user_id, license_number, license_expires)
VALUES (%(user_id)s, upper(%(license)s), %(expires)s)
"""
ADD_VEHICLE = """
INSERT INTO vehicles (driver_id, plate, make, model, color, seats)
VALUES (%(user_id)s, upper(replace(%(plate)s, ' ', '')), %(make)s, %(model)s, %(color)s, %(seats)s)
RETURNING vehicle_id
"""
MY_VEHICLES = "SELECT * FROM vehicles WHERE driver_id = %(user_id)s AND is_active ORDER BY vehicle_id"
PUBLISH_RIDE = """
INSERT INTO rides (driver_id, vehicle_id, origin_id, destination_id, depart_at, arrive_at,
                   seats_offered, price_som, notes)
VALUES (%(user_id)s, %(vehicle_id)s, %(origin)s, %(destination)s,
        %(depart)s::timestamptz, %(depart)s::timestamptz + make_interval(mins => %(minutes)s),
        %(seats)s, %(price)s, nullif(%(notes)s, ''))
RETURNING ride_id
"""

# ------------------------------------------------------------------ admin
PENDING_DRIVERS = """
SELECT d.user_id, u.full_name, u.email, u.affiliation, d.license_number, d.license_expires, d.applied_at,
       (SELECT string_agg(v.make || ' ' || v.model || ' ' || v.plate, ', ') FROM vehicles v WHERE v.driver_id = d.user_id) AS cars
FROM drivers d JOIN users u USING (user_id)
WHERE d.verified_at IS NULL
ORDER BY d.applied_at
"""
# Admin rejects an application: one DELETE, and ON DELETE CASCADE removes the applicant's cars.
# The trigger drivers_guard_delete refuses it for a verified driver.
REJECT_DRIVER = "DELETE FROM drivers WHERE user_id = %(driver_id)s AND verified_at IS NULL RETURNING user_id"

# Drivers sometimes forget to press "completed". One bulk UPDATE closes every ride that arrived
# more than a day ago; the status trigger completes their bookings in the same transaction.
STALE_RIDES = "SELECT count(*) AS n FROM rides WHERE status = 'scheduled' AND arrive_at < now() - interval '1 day'"
CLOSE_FINISHED_RIDES = """
UPDATE rides SET status = 'completed'
WHERE status = 'scheduled' AND arrive_at < now() - interval '1 day'
RETURNING ride_id
"""

# A car that never drove is deleted. A car with trips is history (rides point at it with
# ON DELETE RESTRICT), so it is only retired, and not while it still has upcoming rides.
DELETE_VEHICLE = "DELETE FROM vehicles WHERE vehicle_id = %(vehicle_id)s AND driver_id = %(user_id)s RETURNING vehicle_id"
RETIRE_VEHICLE = """
UPDATE vehicles v SET is_active = false
WHERE v.vehicle_id = %(vehicle_id)s AND v.driver_id = %(user_id)s
  AND NOT EXISTS (SELECT 1 FROM rides r WHERE r.vehicle_id = v.vehicle_id AND r.status = 'scheduled')
RETURNING vehicle_id
"""

VERIFY_DRIVER = """
UPDATE drivers SET verified_at = now(), verified_by = %(admin_id)s
WHERE user_id = %(driver_id)s AND verified_at IS NULL
RETURNING user_id
"""
