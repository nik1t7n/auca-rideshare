-- AUCA RideShare: schema
-- PostgreSQL 18. Run as the database owner (see scripts/setup_db.sh).
-- Every business rule that can live in the database lives here, so the data stays
-- correct no matter which client writes it (the web app, psql, a script).

CREATE EXTENSION IF NOT EXISTS citext;      -- case-insensitive e-mail
CREATE EXTENSION IF NOT EXISTS btree_gist;  -- "=" inside an exclusion constraint
CREATE EXTENSION IF NOT EXISTS pgcrypto;    -- bcrypt password hashes
CREATE EXTENSION IF NOT EXISTS pg_trgm;     -- fast ILIKE search on place names

CREATE SCHEMA IF NOT EXISTS rideshare;
SET search_path = rideshare, public;

-- ---------------------------------------------------------------- types
CREATE TYPE affiliation    AS ENUM ('student', 'staff');
CREATE TYPE user_role      AS ENUM ('member', 'admin');
CREATE TYPE location_kind  AS ENUM ('campus', 'residential', 'landmark', 'transport');
CREATE TYPE ride_status    AS ENUM ('scheduled', 'completed', 'cancelled');
CREATE TYPE booking_status AS ENUM ('confirmed', 'cancelled', 'completed', 'no_show');
CREATE TYPE payment_method AS ENUM ('cash', 'card', 'mobile');

-- ---------------------------------------------------------------- people
CREATE TABLE users (
    user_id     integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    email       citext      NOT NULL,
    full_name   text        NOT NULL,
    phone       text,
    affiliation affiliation NOT NULL,
    role        user_role   NOT NULL DEFAULT 'member',
    created_at  timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT users_email_key       UNIQUE (email),
    CONSTRAINT users_phone_key       UNIQUE (phone),
    CONSTRAINT users_email_auca      CHECK (email ~ '^[a-z0-9._-]+@auca\.kg$'),
    CONSTRAINT users_full_name_len   CHECK (length(btrim(full_name)) BETWEEN 3 AND 80),
    CONSTRAINT users_phone_format    CHECK (phone ~ '^\+996[0-9]{9}$')
);
COMMENT ON TABLE users IS 'Everyone who uses the service: AUCA students and staff.';

-- Password hashes live in their own table so the application role can be denied
-- any access to them (see 03_roles.sql). Login goes through SECURITY DEFINER functions.
CREATE TABLE user_credentials (
    user_id       integer PRIMARY KEY REFERENCES users (user_id) ON DELETE CASCADE,
    password_hash text        NOT NULL,
    updated_at    timestamptz NOT NULL DEFAULT now()
);

-- One-to-one with users: only some users drive.
CREATE TABLE drivers (
    user_id         integer PRIMARY KEY REFERENCES users (user_id) ON DELETE CASCADE,
    license_number  text        NOT NULL,
    license_expires date        NOT NULL,
    applied_at      timestamptz NOT NULL DEFAULT now(),
    verified_at     timestamptz,
    verified_by     integer REFERENCES users (user_id) ON DELETE SET NULL,
    CONSTRAINT drivers_license_key    UNIQUE (license_number),
    CONSTRAINT drivers_license_format CHECK (license_number ~ '^[A-Z0-9]{6,15}$'),
    CONSTRAINT drivers_verifier_needs_date CHECK (verified_by IS NULL OR verified_at IS NOT NULL)
);

-- One-to-many: a driver can own several cars.
CREATE TABLE vehicles (
    vehicle_id integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    driver_id  integer  NOT NULL REFERENCES drivers (user_id) ON DELETE CASCADE,
    plate      text     NOT NULL,
    make       text     NOT NULL,
    model      text     NOT NULL,
    color      text     NOT NULL,
    seats      smallint NOT NULL,           -- passenger seats, driver not counted
    is_active  boolean  NOT NULL DEFAULT true,
    CONSTRAINT vehicles_plate_key      UNIQUE (plate),
    CONSTRAINT vehicles_plate_format   CHECK (plate ~ '^[0-9]{2}KG[0-9]{3}[A-Z]{3}$'),
    CONSTRAINT vehicles_seats_range    CHECK (seats BETWEEN 1 AND 7),
    -- lets rides reference (vehicle, driver) as a pair: a driver can only use own car
    CONSTRAINT vehicles_vehicle_driver_key UNIQUE (vehicle_id, driver_id)
);

-- ---------------------------------------------------------------- places
CREATE TABLE locations (
    location_id integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    name        text          NOT NULL,
    district    text          NOT NULL,
    kind        location_kind NOT NULL,
    lat         numeric(8, 5) NOT NULL,
    lon         numeric(8, 5) NOT NULL,
    CONSTRAINT locations_name_key UNIQUE (name),
    CONSTRAINT locations_lat_range CHECK (lat BETWEEN 39 AND 44),
    CONSTRAINT locations_lon_range CHECK (lon BETWEEN 69 AND 81)
);

-- ---------------------------------------------------------------- rides
CREATE TABLE rides (
    ride_id        integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    driver_id      integer       NOT NULL REFERENCES drivers (user_id) ON DELETE RESTRICT,
    vehicle_id     integer       NOT NULL,
    origin_id      integer       NOT NULL REFERENCES locations (location_id) ON DELETE RESTRICT,
    destination_id integer       NOT NULL REFERENCES locations (location_id) ON DELETE RESTRICT,
    depart_at      timestamptz   NOT NULL,
    arrive_at      timestamptz   NOT NULL,
    seats_offered  smallint      NOT NULL,
    price_som      numeric(8, 2) NOT NULL,
    status         ride_status   NOT NULL DEFAULT 'scheduled',
    notes          text,
    created_at     timestamptz   NOT NULL DEFAULT now(),
    CONSTRAINT rides_vehicle_of_driver_fkey FOREIGN KEY (vehicle_id, driver_id)
        REFERENCES vehicles (vehicle_id, driver_id) ON DELETE RESTRICT,
    CONSTRAINT rides_route_differs  CHECK (origin_id <> destination_id),
    CONSTRAINT rides_time_order     CHECK (arrive_at > depart_at AND arrive_at <= depart_at + interval '6 hours'),
    CONSTRAINT rides_seats_range    CHECK (seats_offered BETWEEN 1 AND 7),
    CONSTRAINT rides_price_range    CHECK (price_som BETWEEN 0 AND 5000),
    CONSTRAINT rides_notes_len      CHECK (length(notes) <= 300),
    -- A driver cannot be on two trips at once: no two active rides of the same
    -- driver may have overlapping [depart, arrive) time ranges.
    CONSTRAINT rides_no_driver_overlap EXCLUDE USING gist (
        driver_id WITH =,
        tstzrange(depart_at, arrive_at) WITH &&
    ) WHERE (status <> 'cancelled')
);

-- ---------------------------------------------------------------- bookings
CREATE TABLE bookings (
    booking_id   integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    ride_id      integer        NOT NULL REFERENCES rides (ride_id) ON DELETE RESTRICT,
    passenger_id integer        NOT NULL REFERENCES users (user_id) ON DELETE RESTRICT,
    seats        smallint       NOT NULL DEFAULT 1,
    status       booking_status NOT NULL DEFAULT 'confirmed',
    pickup_note  text,
    created_at   timestamptz    NOT NULL DEFAULT now(),
    updated_at   timestamptz    NOT NULL DEFAULT now(),
    CONSTRAINT bookings_seats_range CHECK (seats BETWEEN 1 AND 4),
    CONSTRAINT bookings_note_len    CHECK (length(pickup_note) <= 200)
);
-- One live booking per passenger per ride. A cancelled booking does not block re-booking.
CREATE UNIQUE INDEX bookings_one_active_per_passenger
    ON bookings (ride_id, passenger_id)
    WHERE status IN ('confirmed', 'completed');

-- Every status change of a booking is kept; rows are only ever added (by a trigger).
CREATE TABLE booking_status_history (
    history_id  bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    booking_id  integer        NOT NULL REFERENCES bookings (booking_id) ON DELETE CASCADE,
    old_status  booking_status,
    new_status  booking_status NOT NULL,
    changed_by  integer REFERENCES users (user_id) ON DELETE SET NULL,
    changed_at  timestamptz    NOT NULL DEFAULT now()
);

-- ---------------------------------------------------------------- money and feedback
CREATE TABLE payments (
    payment_id integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    booking_id integer        NOT NULL REFERENCES bookings (booking_id) ON DELETE RESTRICT,
    amount_som numeric(8, 2)  NOT NULL,
    method     payment_method NOT NULL,
    paid_at    timestamptz    NOT NULL DEFAULT now(),
    CONSTRAINT payments_booking_key   UNIQUE (booking_id),
    CONSTRAINT payments_amount_positive CHECK (amount_som > 0)
);

CREATE TABLE reviews (
    review_id  integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    booking_id integer     NOT NULL REFERENCES bookings (booking_id) ON DELETE CASCADE,
    rating     smallint    NOT NULL,
    comment    text,
    created_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT reviews_booking_key  UNIQUE (booking_id),
    CONSTRAINT reviews_rating_range CHECK (rating BETWEEN 1 AND 5),
    CONSTRAINT reviews_comment_len  CHECK (length(comment) <= 500)
);
