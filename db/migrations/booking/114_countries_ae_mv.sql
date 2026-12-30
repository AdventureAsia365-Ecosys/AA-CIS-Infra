-- Migration bk-114: AA-1489 — the United Arab Emirates and the Maldives join Booking's country list, so a supplier
-- (and a hotel or a service) there can be recorded. The DMC list import refuses a country outside this list.
--
-- Owner: AA-Booking (key bk-NNN). AA-CIS-Infra Migration Sync copies it byte for byte to db/migrations/booking/ and
-- Migration Apply applies it on Dev as bk_owner once every job table is idle (root ADR 0017a). Never run it from a
-- laptop.
--
-- Depends on bk-005 (booking.countries) only. Same pattern as bk-031.
-- Names are CIS's shared.countries.name (CIS migration 279), because Booking matches CIS country names to this table by
-- name (app/catalog/destinations.py). active = true: a country that is not active cannot be used for a supplier.
-- The two countries therefore also appear in the other pickers that read GET /booking/countries. No tour, price or
-- country profile is created.
--
-- Class: contract (root ADR 0017 d3: rows of an existing table). MIG-4: a migration-only PR. No code needs it to start
-- (until it is applied the import reports the two countries as not in the list), so readiness is not raised.
-- DM-6.1: no personal data. DM-7.1: no new table.
-- Locks: ROW EXCLUSIVE on booking.countries for two inserts; lock_timeout 5s.
-- Re-runnable (the Integration Tests replay every file): ON CONFLICT DO NOTHING (an existing row keeps its name and
-- active flag).
-- Undo (a later bk- file): DELETE the two rows, only while nothing references them.

BEGIN;

SET LOCAL lock_timeout = '5s';

DO $$
BEGIN
    IF current_user <> 'bk_owner' THEN
        RAISE EXCEPTION 'bk-114: expected to run as bk_owner (live owner of schema booking), running as %', current_user;
    END IF;
    IF to_regclass('booking.countries') IS NULL THEN
        RAISE EXCEPTION 'bk-114: needs bk-005 (booking.countries) first';
    END IF;
END $$;

INSERT INTO booking.countries (iso2, name, active) VALUES
    ('AE', 'United Arab Emirates', true),
    ('MV', 'Maldives', true)
ON CONFLICT (iso2) DO NOTHING;

-- Post-check: the two rows are there.
DO $$
BEGIN
    IF (SELECT count(*) FROM booking.countries WHERE iso2 IN ('AE', 'MV')) <> 2 THEN
        RAISE EXCEPTION 'bk-114: booking.countries is missing AE or MV';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('bk-114', now(), 'AA-1489: booking.countries gains AE United Arab Emirates and MV Maldives (active), so suppliers there can be recorded')
ON CONFLICT (version) DO NOTHING;

COMMIT;
