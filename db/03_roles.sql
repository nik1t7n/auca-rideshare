-- AUCA RideShare: database roles and access rights (least privilege).
-- psql -v app_password=... -v db_name=rideshare -f 03_roles.sql
--
--   owner (you)          creates the schema, runs migrations, backups. Never used by the web app.
--   rideshare_app        the web application. Reads and writes business tables, nothing else:
--                        no DDL, no DELETE, no access to password hashes, cannot write history.
--   rideshare_analyst    read-only reporting role (no password hashes either).
SET search_path = rideshare, public;

SELECT 'CREATE ROLE rideshare_app LOGIN'
WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'rideshare_app') \gexec
ALTER ROLE rideshare_app WITH LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE PASSWORD :'app_password';
ALTER ROLE rideshare_app SET search_path = rideshare, public;
ALTER ROLE rideshare_app SET statement_timeout = '5s';

SELECT 'CREATE ROLE rideshare_analyst NOLOGIN'
WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'rideshare_analyst') \gexec

-- Nobody gets anything by default.
REVOKE ALL ON DATABASE :"db_name" FROM PUBLIC;
REVOKE ALL ON SCHEMA rideshare FROM PUBLIC;
REVOKE ALL ON ALL TABLES IN SCHEMA rideshare FROM PUBLIC;
REVOKE EXECUTE ON ALL FUNCTIONS IN SCHEMA rideshare FROM PUBLIC;

GRANT CONNECT ON DATABASE :"db_name" TO rideshare_app, rideshare_analyst;
GRANT USAGE ON SCHEMA rideshare TO rideshare_app, rideshare_analyst;

-- ---------------------------------------------------------------- application
GRANT SELECT ON users, drivers, vehicles, locations, rides, bookings,
                booking_status_history, payments, reviews,
                ride_availability, driver_stats, ride_cards
      TO rideshare_app;
GRANT INSERT ON drivers, vehicles, rides, bookings, payments, reviews TO rideshare_app;
-- Column-level UPDATE: the app can change only what the product lets people change.
-- DELETE only where removing a row is a real action: an admin rejects an unanswered driver
-- application (its cars go with it by ON DELETE CASCADE) and a driver removes a car that never drove.
-- Trips, bookings, payments, reviews and history can never be deleted by the app.
GRANT DELETE ON drivers, vehicles TO rideshare_app;
GRANT UPDATE (full_name, phone)                       ON users    TO rideshare_app;
GRANT UPDATE (verified_at, verified_by)               ON drivers  TO rideshare_app;
GRANT UPDATE (is_active)                              ON vehicles TO rideshare_app;
GRANT UPDATE (status, seats_offered, price_som, notes) ON rides   TO rideshare_app;
GRANT UPDATE (status, pickup_note)                    ON bookings TO rideshare_app;
GRANT USAGE ON ALL SEQUENCES IN SCHEMA rideshare TO rideshare_app;
GRANT EXECUTE ON FUNCTION register_user(text, text, text, affiliation, text),
                          authenticate(text, text),
                          acting_user()
      TO rideshare_app;
-- Deliberately NOT granted: anything on user_credentials, INSERT on booking_status_history,
-- DELETE on any table, users.role, CREATE on the schema.

-- ---------------------------------------------------------------- analyst
GRANT SELECT ON users, drivers, vehicles, locations, rides, bookings,
                booking_status_history, payments, reviews,
                ride_availability, driver_stats, ride_cards
      TO rideshare_analyst;
