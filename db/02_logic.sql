-- AUCA RideShare: rules that need more than a CHECK, plus views.
SET search_path = rideshare, public;

-- Who is acting right now. The web app runs SET LOCAL rideshare.user_id = <id>
-- inside each transaction, so triggers can record the person, not just the DB role.
CREATE FUNCTION acting_user() RETURNS integer
LANGUAGE sql STABLE AS $$
    SELECT nullif(current_setting('rideshare.user_id', true), '')::integer
$$;

-- ================================================================ accounts
-- Registration and login are the only way to touch password hashes.
-- SECURITY DEFINER: they run with the owner's rights, the app role cannot read hashes.
CREATE FUNCTION register_user(p_email text, p_full_name text, p_phone text,
                              p_affiliation affiliation, p_password text)
RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER SET search_path = rideshare, public AS $$
DECLARE
    v_id integer;
BEGIN
    IF length(p_password) < 8 THEN
        RAISE EXCEPTION 'Password must be at least 8 characters'
            USING ERRCODE = 'check_violation', CONSTRAINT = 'password_min_length';
    END IF;
    INSERT INTO users (email, full_name, phone, affiliation)
    VALUES (lower(btrim(p_email)), btrim(p_full_name), nullif(btrim(p_phone), ''), p_affiliation)
    RETURNING user_id INTO v_id;
    INSERT INTO user_credentials (user_id, password_hash)
    VALUES (v_id, crypt(p_password, gen_salt('bf', 10)));
    RETURN v_id;
END $$;

CREATE FUNCTION authenticate(p_email text, p_password text) RETURNS integer
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = rideshare, public AS $$
    SELECT u.user_id
    FROM users u
    JOIN user_credentials c USING (user_id)
    WHERE u.email = lower(btrim(p_email))
      AND c.password_hash = crypt(p_password, c.password_hash)
$$;

-- ================================================================ rides
CREATE FUNCTION rides_guard() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    v_verified  timestamptz;
    v_seats     smallint;
    v_active    boolean;
    v_booked    integer;
BEGIN
    IF TG_OP = 'INSERT' OR NEW.vehicle_id <> OLD.vehicle_id OR NEW.seats_offered <> OLD.seats_offered THEN
        SELECT d.verified_at INTO v_verified FROM drivers d WHERE d.user_id = NEW.driver_id;
        IF v_verified IS NULL THEN
            RAISE EXCEPTION 'Driver % is not verified yet', NEW.driver_id
                USING ERRCODE = 'check_violation', CONSTRAINT = 'rides_driver_verified';
        END IF;
        SELECT v.seats, v.is_active INTO v_seats, v_active FROM vehicles v WHERE v.vehicle_id = NEW.vehicle_id;
        IF NOT v_active THEN
            RAISE EXCEPTION 'Vehicle % is not active', NEW.vehicle_id
                USING ERRCODE = 'check_violation', CONSTRAINT = 'rides_vehicle_active';
        END IF;
        IF NEW.seats_offered > v_seats THEN
            RAISE EXCEPTION 'Vehicle has only % passenger seats', v_seats
                USING ERRCODE = 'check_violation', CONSTRAINT = 'rides_seats_fit_vehicle';
        END IF;
    END IF;

    IF TG_OP = 'UPDATE' THEN
        IF OLD.status <> 'scheduled' AND NEW.status <> OLD.status THEN
            RAISE EXCEPTION 'Ride % is already %', OLD.ride_id, OLD.status
                USING ERRCODE = 'check_violation', CONSTRAINT = 'rides_status_final';
        END IF;
        IF NEW.status = 'completed' AND OLD.status = 'scheduled' AND NEW.depart_at > now() THEN
            RAISE EXCEPTION 'Ride % has not departed yet', OLD.ride_id
                USING ERRCODE = 'check_violation', CONSTRAINT = 'rides_not_departed';
        END IF;
        IF NEW.status = 'cancelled' AND OLD.status = 'scheduled' AND NEW.depart_at <= now() THEN
            RAISE EXCEPTION 'Ride % has already departed; mark it completed instead', OLD.ride_id
                USING ERRCODE = 'check_violation', CONSTRAINT = 'rides_already_departed';
        END IF;
        IF NEW.seats_offered < OLD.seats_offered THEN
            SELECT coalesce(sum(seats), 0) INTO v_booked
            FROM bookings WHERE ride_id = NEW.ride_id AND status = 'confirmed';
            IF NEW.seats_offered < v_booked THEN
                RAISE EXCEPTION '% seats are already booked', v_booked
                    USING ERRCODE = 'check_violation', CONSTRAINT = 'rides_seats_below_booked';
            END IF;
        END IF;
    END IF;
    RETURN NEW;
END $$;

CREATE TRIGGER rides_guard
BEFORE INSERT OR UPDATE ON rides
FOR EACH ROW EXECUTE FUNCTION rides_guard();

-- When a ride is cancelled or completed, its live bookings follow in the same transaction.
CREATE FUNCTION rides_status_cascade() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.status = 'cancelled' THEN
        UPDATE bookings SET status = 'cancelled'
        WHERE ride_id = NEW.ride_id AND status = 'confirmed';
    ELSIF NEW.status = 'completed' THEN
        UPDATE bookings SET status = 'completed'
        WHERE ride_id = NEW.ride_id AND status = 'confirmed';
    END IF;
    RETURN NULL;
END $$;

CREATE TRIGGER rides_status_cascade
AFTER UPDATE OF status ON rides
FOR EACH ROW WHEN (NEW.status IS DISTINCT FROM OLD.status)
EXECUTE FUNCTION rides_status_cascade();

-- ================================================================ bookings
-- The seat rule. The ride row is locked FOR UPDATE first, so two people booking the
-- last seat at the same moment are serialised: the second one waits, then sees the
-- first booking and is refused. This holds for every client, not only the web app.
CREATE FUNCTION bookings_guard() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    r        rides%ROWTYPE;
    v_taken  integer;
BEGIN
    SELECT * INTO r FROM rides WHERE ride_id = NEW.ride_id FOR UPDATE;

    IF TG_OP = 'UPDATE' THEN
        IF OLD.status <> 'confirmed' AND NEW.status <> OLD.status THEN
            RAISE EXCEPTION 'Booking % is already %', OLD.booking_id, OLD.status
                USING ERRCODE = 'check_violation', CONSTRAINT = 'bookings_status_final';
        END IF;
        IF NEW.ride_id <> OLD.ride_id OR NEW.passenger_id <> OLD.passenger_id THEN
            RAISE EXCEPTION 'A booking cannot be moved to another ride or person'
                USING ERRCODE = 'check_violation', CONSTRAINT = 'bookings_immutable_keys';
        END IF;
        NEW.updated_at := now();
    END IF;

    IF TG_OP = 'INSERT' THEN
        IF NEW.passenger_id = r.driver_id THEN
            RAISE EXCEPTION 'Drivers cannot book their own ride'
                USING ERRCODE = 'check_violation', CONSTRAINT = 'bookings_not_own_ride';
        END IF;
        IF r.status <> 'scheduled' THEN
            RAISE EXCEPTION 'Ride % is %', r.ride_id, r.status
                USING ERRCODE = 'check_violation', CONSTRAINT = 'bookings_ride_open';
        END IF;
        -- Historical data is loaded by the seed script with rideshare.allow_past = on.
        IF r.depart_at <= now() AND current_setting('rideshare.allow_past', true) IS DISTINCT FROM 'on' THEN
            RAISE EXCEPTION 'Ride % has already departed', r.ride_id
                USING ERRCODE = 'check_violation', CONSTRAINT = 'bookings_ride_open';
        END IF;
    END IF;

    IF NEW.status = 'confirmed' THEN
        SELECT coalesce(sum(seats), 0) INTO v_taken
        FROM bookings
        WHERE ride_id = NEW.ride_id AND status = 'confirmed' AND booking_id <> NEW.booking_id;
        IF v_taken + NEW.seats > r.seats_offered THEN
            RAISE EXCEPTION 'Not enough free seats: % left', r.seats_offered - v_taken
                USING ERRCODE = 'check_violation', CONSTRAINT = 'bookings_capacity';
        END IF;
    END IF;
    RETURN NEW;
END $$;

CREATE TRIGGER bookings_guard
BEFORE INSERT OR UPDATE ON bookings
FOR EACH ROW EXECUTE FUNCTION bookings_guard();

-- History is written by the owner (SECURITY DEFINER): the app role can read it but not forge it.
CREATE FUNCTION bookings_log_status() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = rideshare, public AS $$
BEGIN
    INSERT INTO booking_status_history (booking_id, old_status, new_status, changed_by)
    VALUES (NEW.booking_id,
            CASE WHEN TG_OP = 'UPDATE' THEN OLD.status END,
            NEW.status,
            acting_user());
    RETURN NULL;
END $$;

CREATE TRIGGER bookings_log_insert
AFTER INSERT ON bookings
FOR EACH ROW EXECUTE FUNCTION bookings_log_status();

CREATE TRIGGER bookings_log_update
AFTER UPDATE OF status ON bookings
FOR EACH ROW WHEN (NEW.status IS DISTINCT FROM OLD.status)
EXECUTE FUNCTION bookings_log_status();

-- ================================================================ payments and reviews
CREATE FUNCTION completed_booking_only() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    v_status booking_status;
BEGIN
    SELECT status INTO v_status FROM bookings WHERE booking_id = NEW.booking_id;
    IF v_status IS DISTINCT FROM 'completed' THEN
        RAISE EXCEPTION 'Only a completed trip can have a %', TG_ARGV[0]
            USING ERRCODE = 'check_violation', CONSTRAINT = TG_TABLE_NAME || '_completed_only';
    END IF;
    RETURN NEW;
END $$;

CREATE TRIGGER payments_completed_only
BEFORE INSERT ON payments
FOR EACH ROW EXECUTE FUNCTION completed_booking_only('payment');

CREATE TRIGGER reviews_completed_only
BEFORE INSERT ON reviews
FOR EACH ROW EXECUTE FUNCTION completed_booking_only('review');

-- ================================================================ drivers
-- Only an application nobody has answered yet may be deleted (the admin rejects it).
-- A verified driver stays forever: other people's trips and reviews point at them.
CREATE FUNCTION drivers_guard_delete() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF OLD.verified_at IS NOT NULL THEN
        RAISE EXCEPTION 'Driver % is verified and cannot be deleted', OLD.user_id
            USING ERRCODE = 'check_violation', CONSTRAINT = 'drivers_verified_kept';
    END IF;
    RETURN OLD;
END $$;

CREATE TRIGGER drivers_guard_delete
BEFORE DELETE ON drivers
FOR EACH ROW EXECUTE FUNCTION drivers_guard_delete();

-- ================================================================ views
-- Seats left on each ride. Computed per ride with LATERAL, so a filter on rides
-- (search by place and day) is applied first and only matching rides are counted.
CREATE VIEW ride_availability AS
SELECT r.ride_id,
       r.seats_offered,
       x.seats_booked,
       r.seats_offered - x.seats_booked AS seats_left
FROM rides r
CROSS JOIN LATERAL (
    SELECT coalesce(sum(b.seats), 0)::integer AS seats_booked
    FROM bookings b
    WHERE b.ride_id = r.ride_id AND b.status = 'confirmed'
) x;

-- Average rating and completed trips per driver (used by reports and ride cards).
CREATE VIEW driver_stats AS
SELECT d.user_id AS driver_id,
       (SELECT count(*) FROM rides r WHERE r.driver_id = d.user_id AND r.status = 'completed') AS trips_completed,
       (SELECT round(avg(rv.rating), 2)
        FROM reviews rv JOIN bookings b ON b.booking_id = rv.booking_id JOIN rides r ON r.ride_id = b.ride_id
        WHERE r.driver_id = d.user_id) AS avg_rating
FROM drivers d;

-- Everything the ride list needs in one row.
CREATE VIEW ride_cards AS
SELECT r.ride_id, r.status, r.depart_at, r.arrive_at, r.price_som, r.notes,
       r.origin_id, o.name AS origin, r.destination_id, dst.name AS destination,
       r.driver_id, u.full_name AS driver_name,
       v.make || ' ' || v.model AS car, v.color, v.plate,
       a.seats_offered, a.seats_booked, a.seats_left,
       ds.avg_rating, ds.trips_completed
FROM rides r
JOIN locations o         ON o.location_id = r.origin_id
JOIN locations dst       ON dst.location_id = r.destination_id
JOIN users u             ON u.user_id = r.driver_id
JOIN vehicles v          ON v.vehicle_id = r.vehicle_id
JOIN ride_availability a ON a.ride_id = r.ride_id
JOIN driver_stats ds     ON ds.driver_id = r.driver_id;
