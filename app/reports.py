"""Admin reports. Each one is a single SQL query shown next to its result on /reports."""

REPORTS = [
    {
        "key": "overview",
        "title": "Overview",
        "skills": "aggregates, FILTER, subqueries",
        "sql": """
SELECT (SELECT count(*) FROM users)                                    AS users,
       (SELECT count(*) FROM drivers WHERE verified_at IS NOT NULL)    AS drivers,
       count(*) FILTER (WHERE status = 'completed')                    AS rides_done,
       count(*) FILTER (WHERE status = 'scheduled')                    AS rides_upcoming,
       count(*) FILTER (WHERE status = 'cancelled')                    AS rides_cancelled,
       (SELECT count(*) FROM bookings WHERE status = 'completed')      AS trips_taken,
       (SELECT coalesce(sum(amount_som), 0) FROM payments)             AS revenue_som,
       (SELECT round(avg(rating), 2) FROM reviews)                     AS avg_rating
FROM rides
""",
    },
    {
        "key": "popular_routes",
        "title": "Popular routes",
        "skills": "JOIN, GROUP BY, HAVING, AVG, STRING_AGG",
        "sql": """
SELECT o.name AS origin, d.name AS destination,
       count(DISTINCT r.ride_id)                                        AS rides,
       count(b.booking_id) FILTER (WHERE b.status = 'completed')        AS passengers,
       round(avg(r.price_som), 0)                                       AS avg_price,
       string_agg(DISTINCT split_part(u.full_name, ' ', 1), ', ')       AS drivers
FROM rides r
JOIN locations o  ON o.location_id = r.origin_id
JOIN locations d  ON d.location_id = r.destination_id
JOIN users u      ON u.user_id = r.driver_id
LEFT JOIN bookings b ON b.ride_id = r.ride_id
WHERE r.status = 'completed'
GROUP BY o.name, d.name
HAVING count(DISTINCT r.ride_id) >= 5
ORDER BY passengers DESC, rides DESC
LIMIT 10
""",
    },
    {
        "key": "driver_leaderboard",
        "title": "Driver leaderboard",
        "skills": "window functions: RANK, share of total with SUM() OVER ()",
        "sql": """
WITH per_driver AS (
    SELECT r.driver_id,
           count(DISTINCT r.ride_id) FILTER (WHERE r.status = 'completed') AS trips,
           coalesce(sum(p.amount_som), 0)                                   AS earned_som,
           round(avg(rv.rating), 2)                                         AS rating,
           count(rv.review_id)                                              AS reviews
    FROM rides r
    LEFT JOIN bookings b ON b.ride_id = r.ride_id
    LEFT JOIN payments p ON p.booking_id = b.booking_id
    LEFT JOIN reviews rv ON rv.booking_id = b.booking_id
    GROUP BY r.driver_id
)
SELECT rank() OVER (ORDER BY rating DESC NULLS LAST, trips DESC) AS place,
       u.full_name AS driver, trips, rating, reviews, earned_som,
       round(100.0 * earned_som / sum(earned_som) OVER (), 1)   AS share_of_revenue_pct
FROM per_driver JOIN users u ON u.user_id = per_driver.driver_id
ORDER BY place
""",
    },
    {
        "key": "weekly_revenue",
        "title": "Revenue by week",
        "skills": "date_trunc, LAG, running total",
        "sql": """
WITH weekly AS (
    SELECT date_trunc('week', paid_at)::date AS week, count(*) AS payments, sum(amount_som) AS revenue_som
    FROM payments
    GROUP BY 1
)
SELECT week, payments, revenue_som,
       revenue_som - lag(revenue_som) OVER (ORDER BY week)      AS change_vs_prev_week,
       sum(revenue_som) OVER (ORDER BY week)                    AS running_total_som
FROM weekly
ORDER BY week
""",
    },
    {
        "key": "occupancy",
        "title": "How full the cars were",
        "skills": "CASE buckets over a subquery",
        "sql": """
SELECT CASE WHEN used = 0              THEN '1. empty'
            WHEN used < seats_offered / 2.0 THEN '2. less than half'
            WHEN used < seats_offered  THEN '3. half or more'
            ELSE                            '4. full' END AS occupancy,
       count(*) AS rides,
       round(100.0 * count(*) / sum(count(*)) OVER (), 1) AS pct
FROM (
    SELECT r.ride_id, r.seats_offered,
           coalesce(sum(b.seats) FILTER (WHERE b.status = 'completed'), 0) AS used
    FROM rides r LEFT JOIN bookings b ON b.ride_id = r.ride_id
    WHERE r.status = 'completed'
    GROUP BY r.ride_id
) t
GROUP BY 1
ORDER BY 1
""",
    },
    {
        "key": "reliability",
        "title": "Cancellations and no-shows by passenger",
        "skills": "conditional aggregates, HAVING, ratio",
        "sql": """
SELECT u.full_name AS passenger,
       count(*)                                             AS bookings,
       count(*) FILTER (WHERE b.status = 'cancelled')       AS cancelled,
       count(*) FILTER (WHERE b.status = 'no_show')         AS no_show,
       round(100.0 * count(*) FILTER (WHERE b.status IN ('cancelled', 'no_show')) / count(*), 1) AS unreliable_pct
FROM bookings b JOIN users u ON u.user_id = b.passenger_id
GROUP BY u.full_name
HAVING count(*) FILTER (WHERE b.status IN ('cancelled', 'no_show')) > 0
ORDER BY unreliable_pct DESC, bookings DESC
LIMIT 10
""",
    },
    {
        "key": "frequent_riders",
        "title": "Passengers who ride more than average",
        "skills": "subquery in HAVING",
        "sql": """
SELECT u.full_name AS passenger, u.affiliation, count(*) AS trips
FROM bookings b JOIN users u ON u.user_id = b.passenger_id
WHERE b.status = 'completed'
GROUP BY u.user_id
HAVING count(*) > (
    SELECT avg(trips) FROM (
        SELECT count(*) AS trips FROM bookings WHERE status = 'completed' GROUP BY passenger_id
    ) per_passenger
)
ORDER BY trips DESC
""",
    },
    {
        "key": "peak_hours",
        "title": "Departures by hour",
        "skills": "EXTRACT, GROUP BY",
        "sql": """
SELECT extract(hour FROM depart_at)::int AS hour,
       count(*) AS rides,
       sum(seats_offered) AS seats_offered
FROM rides
WHERE status <> 'cancelled'
GROUP BY 1
ORDER BY 1
""",
    },
    {
        "key": "places_balance",
        "title": "Departures and arrivals per place",
        "skills": "FULL OUTER JOIN of two aggregates",
        "sql": """
SELECT coalesce(dep.name, arr.name) AS place,
       coalesce(dep.departures, 0)  AS departures,
       coalesce(arr.arrivals, 0)    AS arrivals
FROM (SELECT l.name, count(*) AS departures FROM rides r JOIN locations l ON l.location_id = r.origin_id GROUP BY l.name) dep
FULL OUTER JOIN
     (SELECT l.name, count(*) AS arrivals FROM rides r JOIN locations l ON l.location_id = r.destination_id GROUP BY l.name) arr
  ON arr.name = dep.name
ORDER BY departures + arrivals DESC
""",
    },
    {
        "key": "inactive",
        "title": "Unused: places nobody travels to and users who never booked",
        "skills": "LEFT JOIN ... IS NULL, NOT EXISTS",
        "sql": """
SELECT 'place' AS kind, l.name
FROM locations l
LEFT JOIN rides r ON r.origin_id = l.location_id OR r.destination_id = l.location_id
WHERE r.ride_id IS NULL
UNION ALL
SELECT 'user', u.full_name
FROM users u
WHERE NOT EXISTS (SELECT 1 FROM bookings b WHERE b.passenger_id = u.user_id)
  AND NOT EXISTS (SELECT 1 FROM drivers d WHERE d.user_id = u.user_id)
  AND u.role = 'member'
ORDER BY 1, 2
""",
    },
    {
        "key": "week_pattern",
        "title": "Rides by time of day and weekday",
        "skills": "pivot with FILTER, CASE buckets, custom sort order",
        "sql": """
SELECT slot,
       count(*) FILTER (WHERE dow = 1) AS mon, count(*) FILTER (WHERE dow = 2) AS tue,
       count(*) FILTER (WHERE dow = 3) AS wed, count(*) FILTER (WHERE dow = 4) AS thu,
       count(*) FILTER (WHERE dow = 5) AS fri, count(*) FILTER (WHERE dow = 6) AS sat,
       count(*) FILTER (WHERE dow = 7) AS sun, count(*) AS total
FROM (SELECT extract(isodow FROM depart_at)::int AS dow,
             CASE WHEN extract(hour FROM depart_at) < 9  THEN 'morning'
                  WHEN extract(hour FROM depart_at) < 16 THEN 'midday'
                  ELSE 'evening' END AS slot
      FROM rides WHERE status <> 'cancelled') r
GROUP BY slot
ORDER BY CASE slot WHEN 'morning' THEN 1 WHEN 'midday' THEN 2 ELSE 3 END
""",
    },
    {
        "key": "drivers_and_riders",
        "title": "Who drives, who rides, who does both",
        "skills": "INTERSECT, EXCEPT, UNION ALL",
        "sql": """
SELECT 'drives and rides' AS people_who, count(*) AS people
FROM (SELECT driver_id FROM rides INTERSECT SELECT passenger_id FROM bookings) x
UNION ALL
SELECT 'only drive', count(*)
FROM (SELECT driver_id FROM rides EXCEPT SELECT passenger_id FROM bookings) x
UNION ALL
SELECT 'only ride', count(*)
FROM (SELECT passenger_id FROM bookings EXCEPT SELECT driver_id FROM rides) x
""",
    },
    {
        "key": "payment_methods",
        "title": "Payment methods",
        "skills": "GROUP BY with percentage of total",
        "sql": """
SELECT method, count(*) AS payments, sum(amount_som) AS total_som,
       round(100.0 * count(*) / sum(count(*)) OVER (), 1) AS pct
FROM payments
GROUP BY method
ORDER BY payments DESC
""",
    },
    {
        "key": "audit",
        "title": "Latest booking status changes",
        "skills": "audit history written by a trigger",
        "sql": """
SELECT h.changed_at, h.booking_id, u.full_name AS passenger,
       coalesce(h.old_status::text, '(new)') AS from_status, h.new_status AS to_status,
       coalesce(actor.full_name, 'system') AS changed_by
FROM booking_status_history h
JOIN bookings b ON b.booking_id = h.booking_id
JOIN users u    ON u.user_id = b.passenger_id
LEFT JOIN users actor ON actor.user_id = h.changed_by
ORDER BY h.changed_at DESC, h.history_id DESC
LIMIT 15
""",
    },
]

BY_KEY = {r["key"]: r for r in REPORTS}
