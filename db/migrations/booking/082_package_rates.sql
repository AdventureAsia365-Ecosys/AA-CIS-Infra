-- Migration bk-082: AA-1360 (S303; Jira PR-33 pipeline step 0, gap analysis §2.2 slice 4) — the DMC package rate:
-- a ground handler (DMC) prices a whole tour as one package (net per person sharing a twin room, a single supplement,
-- a child and an infant net, by season and validity), with no day-by-day breakdown into hotels and services.
--
-- Owner: AA-Booking (key bk-NNN). AA-CIS-Infra Migration Sync copies it byte for byte to
-- db/migrations/booking/082_package_rates.sql and Migration Apply applies it on Dev as bk_owner once every job table
-- is idle (root ADR 0017a). Never run it from a laptop.
--
-- Why: 840 of the 893 tours sit at "Add hotels & services" because their DMC sells them as one package. A hand price
-- (bk-054) can stand in, but it names no supplier, makes no quote part and so nothing to ask a supplier for (AA-1357).
-- A package is therefore modelled as what every other bookable thing already is: a service of the DMC with net rates
-- in a published supplier contract (maker-checker, seasons, validity, the rate-sheet import, the "rate in force" rule).
-- The tour gets that service as its package component; the quote prices it as one part routed to the DMC.
--
-- What:
--   1. booking.services: service_type 'package' (CHECK replaced). A package service is one DMC's package for one CIS
--      tour: source_system 'cis', source_id = the tour key, unit person (new CHECK services_package_chk), at most one
--      per supplier and tour (new partial unique index services_package_tour_uq).
--   2. booking.supplier_rates: pax_type 'single_supplement' (CHECK replaced): the extra per traveller in a single
--      room, on a per-person service rate, with no age band. The adult rate of a package is the net per person
--      sharing a twin room; child and infant rates keep their bk-060 meaning. Every existing lookup asks one pax type
--      (app.supply.rates.RateAsk), so a single supplement never becomes an adult price.
--   3. The supply feed to CIS (supply.service.v1) leaves package services out: they are a price anchor, not content.
--      booking.supply_outbox() writes no outbox row for one, and booking.v_supply_services no longer lists them
--      (same columns, one WHERE).
--
-- Class: contract (root ADR 0017 d3): replaced CHECKs, a replaced trigger function and a replaced view. Migration-only
-- PR first (MIG-4); the code PR raises readiness to bk-082. The running code never writes a package service or a
-- single supplement rate, so nothing changes until the code PR.
-- DM-6.1: no personal data (codes, nets conf:commercial as before). DM-7.1: no new table.
-- Locks: ACCESS EXCLUSIVE, briefly, on booking.services and booking.supplier_rates (the replaced CHECKs validate the
-- existing rows: a few hundred); the index is built on a small table (services, ~hundreds of rows). lock_timeout 5s.
-- Re-runnable (the Integration Tests replay every file): DROP CONSTRAINT IF EXISTS + ADD, CREATE UNIQUE INDEX IF NOT
-- EXISTS, CREATE OR REPLACE FUNCTION / VIEW, ON CONFLICT DO NOTHING.
-- Number: reserved for AA-1360 by the S303 coordinator (bk-080 on main; bk-081 is AA-1357's). If it moves, renumber:
-- file name, this header, the guard, the post-check, the registration, the tests that name it and CONTEXT.md
-- (git grep '083_' and 'bk-082').
-- Undo (a later bk- file, after the code is reverted and no package service or single supplement rate is left):
-- restore the bk-010 services_type_chk and the bk-060 supplier_rates_pax_type_chk, DROP CONSTRAINT services_package_chk,
-- DROP INDEX services_package_tour_uq, restore the bk-023 supply_outbox() and v_supply_services.

BEGIN;

SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '1min';

DO $$
BEGIN
    IF current_user <> 'bk_owner' THEN
        RAISE EXCEPTION 'bk-082: expected to run as bk_owner (live owner of schema booking), running as %', current_user;
    END IF;
    IF to_regclass('booking.services') IS NULL OR to_regclass('booking.supplier_rates') IS NULL
       OR to_regclass('booking.v_supply_services') IS NULL THEN
        RAISE EXCEPTION 'bk-082: needs bk-010 (services, rates), bk-023 (supply feed) and bk-060 (pax types) first';
    END IF;
    IF EXISTS (SELECT 1 FROM shared.schema_versions
                WHERE version = 'bk-082' AND description NOT LIKE 'AA-1360:%') THEN
        RAISE EXCEPTION 'bk-082: the key bk-082 is already held by another migration (not AA-1360): renumber one';
    END IF;
END $$;

-- ── 1. Package services ──────────────────────────────────────────────────────────────────────────────────────────

ALTER TABLE booking.services DROP CONSTRAINT IF EXISTS services_type_chk;
ALTER TABLE booking.services ADD CONSTRAINT services_type_chk CHECK (
    service_type IN ('activity', 'transfer', 'guide', 'entrance', 'meal', 'package'));

ALTER TABLE booking.services DROP CONSTRAINT IF EXISTS services_package_chk;
ALTER TABLE booking.services ADD CONSTRAINT services_package_chk CHECK (
    service_type <> 'package' OR (source_system = 'cis' AND source_id IS NOT NULL AND unit = 'person'));

CREATE UNIQUE INDEX IF NOT EXISTS services_package_tour_uq
    ON booking.services (supplier_id, source_id) WHERE service_type = 'package';

COMMENT ON CONSTRAINT services_package_chk ON booking.services IS
    'bk-082 (AA-1360): a package service is one DMC''s package for one CIS tour (source_id = the tour key), priced per person.';
COMMENT ON INDEX booking.services_package_tour_uq IS
    'bk-082 (AA-1360): at most one package service per supplier (DMC) and tour.';

-- ── 2. The single supplement rate ────────────────────────────────────────────────────────────────────────────────

ALTER TABLE booking.supplier_rates DROP CONSTRAINT IF EXISTS supplier_rates_pax_type_chk;
ALTER TABLE booking.supplier_rates ADD CONSTRAINT supplier_rates_pax_type_chk CHECK (
    pax_type IN ('adult', 'child', 'infant', 'single_supplement')
    AND (pax_type = 'adult' OR unit = 'person')
    AND (pax_type <> 'single_supplement' OR (service_id IS NOT NULL AND age_min IS NULL AND age_max IS NULL))
    AND (age_min IS NULL OR age_min BETWEEN 0 AND 17)
    AND (age_max IS NULL OR age_max BETWEEN 0 AND 17)
    AND (age_min IS NULL OR age_max IS NULL OR age_max >= age_min)
    AND (pax_type <> 'adult' OR (age_min IS NULL AND age_max IS NULL)));

COMMENT ON COLUMN booking.supplier_rates.pax_type IS
    'bk-060 (AA-1145, B4): who the rate prices: adult (every rate before bk-060), child or infant (per-person rates only). bk-082 (AA-1360): single_supplement = the extra per traveller in a single room of a per-person service (a DMC package); the package adult rate is the net per person sharing a twin room.';

-- ── 3. The supply feed to CIS leaves package services out ────────────────────────────────────────────────────────

CREATE OR REPLACE FUNCTION booking.supply_outbox() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path = pg_catalog
AS $$
BEGIN
    IF TG_TABLE_NAME = 'services' THEN  -- nested: a hotels row has no service_type (no short circuit in plpgsql)
        IF NEW.service_type = 'package' THEN
            RETURN NULL;  -- bk-082: a DMC package is a price anchor, not supply content for CIS
        END IF;
    END IF;
    IF TG_OP = 'INSERT' OR NEW.supply_version <> OLD.supply_version THEN
        INSERT INTO booking.outbox (stream, event_type, entity_type, entity_id, supply_version)
        VALUES ('supply',
                CASE WHEN NEW.status = 'inactive' THEN 'supply.deactivate' ELSE 'supply.upsert' END,
                CASE TG_TABLE_NAME WHEN 'hotels' THEN 'hotel' WHEN 'services' THEN 'service' END,
                NEW.id, NEW.supply_version);
    END IF;
    RETURN NULL;
END $$;

COMMENT ON FUNCTION booking.supply_outbox() IS
    'bk-023 (AA-835): one booking.outbox row (stream supply) per inserted hotel / service and per new supply_version: supply.deactivate while inactive, supply.upsert while active. bk-082 (AA-1360): none for a package service.';

CREATE OR REPLACE VIEW booking.v_supply_services WITH (security_barrier = true) AS
SELECT s.id,
       s.supply_version,
       s.service_type,
       s.title AS working_title,
       s.unit,
       s.destination_id,
       s.country_code::text AS country_code,
       s.duration_minutes,
       s.max_group_size,
       s.inclusions,
       s.status,
       coalesce((SELECT jsonb_agg(jsonb_build_object(
                            'media_id', m.id, 'usage_rights', m.usage_rights, 'content_type', m.content_type,
                            'width', m.width, 'height', m.height, 'sha256', m.sha256)
                        ORDER BY m.created_at, m.id)
                   FROM booking.entity_media m
                  WHERE m.entity_type = 'service' AND m.entity_id = s.id AND m.status = 'active'), '[]'::jsonb) AS media
  FROM booking.services s
 WHERE s.service_type <> 'package';

REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON booking.v_supply_services FROM booking;

COMMENT ON VIEW booking.v_supply_services IS
    'bk-023 (AA-835): supply.service.v1 facts per service (+ id, supply_version; working_title = the internal title, writer input only) and active photos (ids only) as JSON. No supplier, rate, internal note, source ref or audit column. Read by the CIS runtime (cis_app). bk-082 (AA-1360): package services (DMC price anchors) are not listed.';

-- ── 4. Post-check ────────────────────────────────────────────────────────────────────────────────────────────────

DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_constraint
                    WHERE conname = 'services_type_chk' AND conrelid = 'booking.services'::regclass
                      AND pg_get_constraintdef(oid) LIKE '%package%') THEN
        RAISE EXCEPTION 'bk-082: services_type_chk does not allow package';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_constraint
                    WHERE conname = 'supplier_rates_pax_type_chk' AND conrelid = 'booking.supplier_rates'::regclass
                      AND pg_get_constraintdef(oid) LIKE '%single_supplement%') THEN
        RAISE EXCEPTION 'bk-082: supplier_rates_pax_type_chk does not allow single_supplement';
    END IF;
    IF to_regclass('booking.services_package_tour_uq') IS NULL THEN
        RAISE EXCEPTION 'bk-082: index services_package_tour_uq is missing';
    END IF;
END
$$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('bk-082', now(), 'AA-1360: DMC package rates (service type package, single supplement rate, kept out of the CIS supply feed)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
