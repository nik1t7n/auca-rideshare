-- AUCA RideShare: indexes beyond the ones PRIMARY KEY / UNIQUE / EXCLUDE create.
-- Each one serves a query the app really runs; see docs/performance.md for EXPLAIN ANALYZE.
SET search_path = rideshare, public;

-- Ride search: "from X to Y on day D", only open rides.
CREATE INDEX rides_search_idx
    ON rides (origin_id, destination_id, depart_at)
    WHERE status = 'scheduled';

-- Foreign keys PostgreSQL does not index on its own.
CREATE INDEX vehicles_driver_idx   ON vehicles (driver_id);
CREATE INDEX rides_vehicle_idx     ON rides (vehicle_id);
CREATE INDEX rides_destination_idx ON rides (destination_id);
CREATE INDEX history_booking_idx   ON booking_status_history (booking_id);

-- Seat counting in the booking trigger and the availability view.
CREATE INDEX bookings_ride_confirmed_idx
    ON bookings (ride_id)
    INCLUDE (seats)
    WHERE status = 'confirmed';

-- "My bookings" page.
CREATE INDEX bookings_passenger_idx ON bookings (passenger_id, created_at DESC);

-- Monthly revenue report.
CREATE INDEX payments_paid_at_idx ON payments (paid_at);

-- Place autocomplete with ILIKE '%text%'.
CREATE INDEX locations_name_trgm_idx ON locations USING gin (name gin_trgm_ops);

-- Driver rating and trip count on every ride card.
CREATE INDEX rides_driver_status_idx ON rides (driver_id, status);
