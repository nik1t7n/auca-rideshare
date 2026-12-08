# Indexes and performance

## The query that matters

The home page searches open rides by origin, destination and day. It runs on every visit, so it is the query worth indexing:

```sql
SELECT * FROM ride_cards
WHERE status = 'scheduled' AND depart_at > now()
  AND origin_id = $1 AND destination_id = $2
  AND depart_at >= $3::date AND depart_at < $3::date + 1
ORDER BY depart_at;
```

## The index

```sql
CREATE INDEX rides_search_idx ON rides (origin_id, destination_id, depart_at)
WHERE status = 'scheduled';
```

- **Composite, equality columns first.** `origin_id` and `destination_id` are compared with `=`, `depart_at` with a range, so the index walks straight to one route and reads one time slice of it, already in `ORDER BY` order.
- **Partial.** Completed and cancelled rides are never searched, so they are left out. The index stays small as history grows.
- **The seats-left count** comes from `bookings_ride_confirmed_idx (ride_id) INCLUDE (seats) WHERE status = 'confirmed'`, which the view reads with an index-only scan (no table access).

## Measurement

[`db/demo/performance.sql`](../db/demo/performance.sql) adds 200 400 rides (12 drivers, hourly, two years ahead) to the 900 real ones, runs `ANALYZE`, and times the same search three ways with `EXPLAIN (ANALYZE, BUFFERS)`. Everything happens in one transaction that is rolled back. Real output: [`performance_output.txt`](performance_output.txt).

| Plan on 201 300 rides | How rides are found | Execution time |
|---|---|---|
| with `rides_search_idx` | Index Scan, reads exactly the 1 matching row | **0.060 ms** |
| without it | Bitmap scan on the foreign-key index `rides_destination_idx`, 10 570 candidates, then filter | 1.809 ms |
| without any helpful index | Parallel Seq Scan, removes 201 300 rows by filter | 6.885 ms |

The right index makes the search about 30 times faster than the next best plan and over 100 times faster than a full scan, and the gap grows with the table.

## Writing the filter so the index can be used

The first version filtered by day with `depart_at::date = $3`. A function or cast on the column hides it from a B-tree index on `depart_at`, so PostgreSQL had to read every row of the route. Rewritten as a half-open range on the raw column, the condition becomes part of the `Index Cond`:

```text
Index Cond: ((origin_id = 8) AND (destination_id = 13) AND (depart_at > now())
             AND (depart_at >= (CURRENT_DATE + 100)) AND (depart_at < (CURRENT_DATE + 101)))
```

## Other indexes and why

| Index | Serves |
|---|---|
| foreign-key indexes `vehicles (driver_id)`, `rides (vehicle_id)`, `rides (destination_id)`, `booking_status_history (booking_id)` | joins, and fast `RESTRICT` checks when a parent row changes (`payments` and `reviews` are covered by their `UNIQUE (booking_id)`) |
| `bookings_passenger_idx` | "My trips" page |
| `rides_driver_status_idx` | driver's dashboard ("my rides" by status) |
| `payments_paid_at_idx` | weekly revenue report |
| GIN trigram on `locations.name` | `ILIKE '%text%'` place search |
| `EXCLUDE USING gist` on driver time ranges | the no-overlap rule (the constraint builds its own GiST index) |

Indexes are not free: each one slows every insert and update of its table. That is why there is no index on columns that are only displayed, and why the search index is partial.
