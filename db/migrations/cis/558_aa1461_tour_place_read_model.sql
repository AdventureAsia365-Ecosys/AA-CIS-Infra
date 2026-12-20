-- Migration 558: AA-1461 (S317) — a stored per-tour place read model for TripPlanner country browse:
-- gold_aa_internal.tour_place_read (kept by CIS) and the contract view catalog.v_tour_place_browse_v1 over it
-- (contract catalog.tour_place_browse.v1, root docs/contracts/catalog.tour_place_browse.v1.json).
--
-- Why. TripPlanner's country page reads the places of every listed tour of a country from catalog.v_tour_place
-- (AA-TripPlanner-Web backend/browse/catalog.py COUNTRY_PLACES_SQL: tour_id = ANY of up to ~80 tours). The view
-- resolves each place on every read (atoms, day text, place card, the place pipeline link, the legacy name match, the
-- destination row, the line stretch): new calls averaged 278 ms (p95 ~745 ms) on Dev for four weekly reviews running
-- (C4.3 W52 finding 1, read target 50 ms), and TripPlanner's per-country cache empties on every catalog change, so
-- content waves miss it five times as often. The places only change when the pipeline writes, so CIS stores them.
--
-- What (exactly the columns COUNTRY_PLACES_SQL reads today):
--   1. gold_aa_internal.tour_place_read: one row per row of catalog.v_tour_place that resolved to a destination
--      (destination_id NOT NULL), keyed (tour_id, ord): ord is the row's place in its tour (day_number NULLS LAST,
--      position, the view's own order; a day may be NULL on the view, so it cannot be a key column). Columns
--      day_number, destination_id, destination_name, lat, lng, activity_types, located_by, precision as the view
--      gives them, plus refreshed_at. No tenant_id: AA catalogue data only (the view serves the AA master tours).
--      Owner cis_owner; cis_app writes it (the refresh job of the CIS code PR: one tour rewritten in one transaction
--      when it differs from the view, never a full rebuild per change); catalog_owner reads it for the view.
--   2. cis_app: USAGE on schema catalog and SELECT on catalog.v_tour_place only (the source of the refresh and of its
--      tour sync check). cis_app already reads every base table of the view; no other catalog view is granted, so the
--      booking-only and tripplanner-only views stay closed to it.
--   3. catalog.v_tour_place_browse_v1 (security_barrier, owner catalog_owner): the nine columns, only for tours that
--      are live now (catalog._live_tour, the rule every catalog view serves), so a tour taken down leaves the read at
--      once even before its rows are removed. SELECT to tripplanner only (the one consumer; Booking and the tenant pool
--      read v_tour_place / v_tour_place_name). Contract v1: columns are only appended; a change of meaning is _v2.
--   4. The first fill, as cis_app (the runtime that keeps it): every live tour's rows from catalog.v_tour_place, so
--      the view answers the same rows as COUNTRY_PLACES_SQL the moment it exists. Re-runnable: the fill replaces all
--      rows in this transaction.
--   5. Register 558.
--
-- Not here: the refresh after publish / new tour graph and its tour sync check (the CIS code PR, after this file is
-- applied), the TripPlanner read (its own PR, after this file is applied and the DB Schema Dump PR merged).
--
-- Behaviour on apply. Nothing reads the new view until the TripPlanner code deploys; until the CIS code deploys
-- nothing rewrites the table (the tour sync check of that PR names any tour that changed meanwhile, and its first job
-- run rewrites them). No other role's reads change.
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): grants on an existing view and schema, a view
-- in the catalog schema under the catalog.* recipe, and a data fill. MIG-4: migration-only PR; applied on Dev by Infra
-- Migration Apply when every job table is idle (root ADR 0017a). DM-7.1: a new table (root PR of this lane adds its
-- retention row: a derived cache, rows replaced per tour). The tripplanner consumer grant is covered by the
-- owners.yaml catalog.* consumer row (CIS 225); the file asserts no other consumer can read the view.
--
-- Guards (RAISE rolls the whole file back): before — 432 registered, catalog._live_tour and catalog.v_tour_place with
-- the columns read here, schema catalog owned by cis_owner. After, as cis_app — the stored rows equal the view's rows
-- for every live tour (an md5 per tour, both ways). After, as cis_owner — the exact view columns and types, owner
-- catalog_owner, security_barrier, tripplanner can read it, booking / aa_app_user / cis_app / crm_app cannot,
-- catalog_owner reads the table and writes nothing there, cis_app reads, inserts and deletes it and reads
-- v_tour_place, catalog_owner has no CREATE on schema catalog any more.
--
-- Recipe. The X1 S22 catalog recipe (as 432 / 557): the table and the schema grant as cis_owner, then GRANT CREATE ON
-- SCHEMA catalog TO catalog_owner; SET LOCAL ROLE catalog_owner; the view DDL and the view grants; SET LOCAL ROLE
-- cis_app for the fill (owners.yaml set_local_roles); SET LOCAL ROLE cis_owner; REVOKE CREATE. DB Migrate runs the
-- file as cis_owner (login db_migrator, a member of catalog_owner and cis_app). Never RESET ROLE, no SECURITY DEFINER,
-- no role DDL, no dynamic SQL. The conftest replay skips this file (catalog recipe over 432's v_tour_place);
-- tests/integration/test_aa1461_migration_558.py applies it the DB Migrate way and rolls back.
--
-- Number. Written with the 558 placeholder; tools/github/mig_number.py gives it the owner main max + 1 at ship.
--
-- Locks. A new table (no contention), one schema GRANT, one view GRANT on catalog.v_tour_place (a catalog row), one
-- CREATE VIEW. The fill reads catalog.v_tour_place once over every live tour (seconds on Dev, ACCESS SHARE only).
-- lock_timeout 5s, statement_timeout 5min. Idempotent (IF NOT EXISTS, re-runnable grants, CREATE OR REPLACE with the
-- same column list, the fill replaces the rows, ON CONFLICT DO NOTHING), one transaction, self-registering. Applied
-- on Dev from the byte-identical copy in AA-CIS-Infra db/migrations/cis/. After apply the DB Schema Dump workflow
-- regenerates docs/architecture/db-schema-reference.md.
--
-- Rollback (a NEW forward migration under the same recipe, after TripPlanner stops reading it): DROP VIEW
-- catalog.v_tour_place_browse_v1; REVOKE SELECT ON catalog.v_tour_place FROM cis_app; REVOKE USAGE ON SCHEMA catalog
-- FROM cis_app; DROP TABLE gold_aa_internal.tour_place_read (a destructive file: DRY RUN first).

BEGIN;
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '5min';

-- ── Preconditions (as the file's role: cis_owner on Dev) ─────────────────────────────────────────────────────────
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM shared.schema_versions WHERE version = '432') THEN
        RAISE EXCEPTION 'migration 558: apply 432 first';
    END IF;
    IF (SELECT pg_get_userbyid(nspowner) FROM pg_namespace WHERE nspname = 'catalog') <> 'cis_owner' THEN
        RAISE EXCEPTION 'migration 558: schema catalog is not owned by cis_owner (apply 245 first)';
    END IF;
    IF to_regclass('catalog._live_tour') IS NULL OR to_regclass('catalog.v_tour_place') IS NULL THEN
        RAISE EXCEPTION 'migration 558: catalog._live_tour or catalog.v_tour_place is missing';
    END IF;
    IF (SELECT count(*) FROM pg_attribute WHERE attrelid = 'catalog.v_tour_place'::regclass AND NOT attisdropped
           AND attname IN ('tour_id', 'day_number', 'position', 'destination_id', 'destination_name', 'lat', 'lng',
                           'activity_types', 'located_by', 'precision')) <> 10 THEN
        RAISE EXCEPTION 'migration 558: catalog.v_tour_place lacks a column this read model stores';
    END IF;
END $$;

-- ── 1. The stored read model (as cis_owner) ──────────────────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS gold_aa_internal.tour_place_read (
    tour_id          uuid             NOT NULL,
    ord              integer          NOT NULL CHECK (ord >= 1),
    day_number       smallint,
    destination_id   uuid             NOT NULL,
    destination_name text,
    lat              double precision,
    lng              double precision,
    activity_types   text[]           NOT NULL DEFAULT ARRAY[]::text[],
    located_by       text,
    precision        text,
    refreshed_at     timestamptz      NOT NULL DEFAULT now(),
    CONSTRAINT tour_place_read_pkey PRIMARY KEY (tour_id, ord)
);
COMMENT ON TABLE gold_aa_internal.tour_place_read IS
    'AA-1461 (558): the rows of catalog.v_tour_place that resolved to a destination, stored per live tour (ord = '
    'the row''s place in its tour: day_number NULLS LAST, position). Kept by the CIS job tour_place_read_refresh: a '
    'tour is rewritten in one transaction when it differs from the view. Served to TripPlanner country browse through '
    'catalog.v_tour_place_browse_v1 (contract catalog.tour_place_browse.v1). Derived data, no tenant: AA catalogue only.';

GRANT SELECT, INSERT, DELETE ON gold_aa_internal.tour_place_read TO cis_app;
GRANT SELECT ON gold_aa_internal.tour_place_read TO catalog_owner;

-- ── 2. cis_app reads the source view (the refresh and its tour sync check) ───────────────────────────────────────
GRANT USAGE ON SCHEMA catalog TO cis_app;

GRANT CREATE ON SCHEMA catalog TO catalog_owner;
SET LOCAL ROLE catalog_owner;

GRANT SELECT ON catalog.v_tour_place TO cis_app;

-- ── 3. The contract view: the nine columns of live tours ─────────────────────────────────────────────────────────
CREATE OR REPLACE VIEW catalog.v_tour_place_browse_v1 WITH (security_barrier = true) AS
SELECT r.tour_id,
       r.day_number,
       r.destination_id,
       r.destination_name,
       r.lat,
       r.lng,
       r.activity_types,
       r.located_by,
       r.precision
  FROM gold_aa_internal.tour_place_read r
 WHERE EXISTS (SELECT 1 FROM catalog._live_tour l WHERE l.tour_id = r.tour_id);

COMMENT ON VIEW catalog.v_tour_place_browse_v1 IS
    'AA-1461 (558): per live tour, its places that resolved to a destination (the columns TripPlanner country '
    'browse reads), stored by CIS (gold_aa_internal.tour_place_read) instead of resolved on each read. Read keyed by '
    'tour_id. TripPlanner only. Contract catalog.tour_place_browse.v1: columns are only appended.';

GRANT SELECT ON catalog.v_tour_place_browse_v1 TO tripplanner;

-- ── 4. The first fill, as the runtime that keeps it ──────────────────────────────────────────────────────────────
SET LOCAL ROLE cis_app;
-- the catalog readers' setting (CIS 225: '' = no tenant), so the tenant policy on the base tables never raises
SELECT set_config('app.tenant_id', '', true);

DELETE FROM gold_aa_internal.tour_place_read;
INSERT INTO gold_aa_internal.tour_place_read
       (tour_id, ord, day_number, destination_id, destination_name, lat, lng, activity_types, located_by, precision)
SELECT p.tour_id,
       row_number() OVER (PARTITION BY p.tour_id ORDER BY p.day_number NULLS LAST, p.position)::int,
       p.day_number, p.destination_id, p.destination_name, p.lat, p.lng,
       COALESCE(p.activity_types, ARRAY[]::text[]), p.located_by, p.precision
  FROM catalog.v_tour_place p
 WHERE p.destination_id IS NOT NULL;

-- ── Closing check as cis_app: the stored rows are the view's rows, tour by tour ──────────────────────────────────
DO $$
DECLARE
    n_diff int;
    n_rows bigint;
BEGIN
    WITH v AS (
        SELECT p.tour_id,
               md5(string_agg(ROW(p.day_number, p.destination_id, p.destination_name, p.lat, p.lng,
                                  COALESCE(p.activity_types, ARRAY[]::text[]), p.located_by, p.precision)::text,
                              E'\n' ORDER BY p.day_number NULLS LAST, p.position)) AS h
          FROM catalog.v_tour_place p WHERE p.destination_id IS NOT NULL GROUP BY p.tour_id),
    s AS (
        SELECT r.tour_id,
               md5(string_agg(ROW(r.day_number, r.destination_id, r.destination_name, r.lat, r.lng, r.activity_types,
                                  r.located_by, r.precision)::text, E'\n' ORDER BY r.ord)) AS h
          FROM gold_aa_internal.tour_place_read r GROUP BY r.tour_id)
    SELECT count(*) INTO n_diff FROM v FULL JOIN s ON s.tour_id = v.tour_id WHERE v.h IS DISTINCT FROM s.h;
    IF n_diff <> 0 THEN
        RAISE EXCEPTION 'migration 558: % tour(s) differ between tour_place_read and catalog.v_tour_place', n_diff;
    END IF;
    SELECT count(*) INTO n_rows FROM gold_aa_internal.tour_place_read;
    RAISE NOTICE 'migration 558: tour_place_read filled with % row(s) of % tour(s)', n_rows,
        (SELECT count(DISTINCT tour_id) FROM gold_aa_internal.tour_place_read);
END $$;

SET LOCAL ROLE cis_owner;
REVOKE CREATE ON SCHEMA catalog FROM catalog_owner;

-- ── Closing check as cis_owner: columns, owner, barrier, exact grants ────────────────────────────────────────────
DO $$
DECLARE
    v constant text := 'catalog.v_tour_place_browse_v1';
    t constant text := 'gold_aa_internal.tour_place_read';
    r text;
    cols text;
BEGIN
    IF (SELECT pg_get_userbyid(relowner) FROM pg_class WHERE oid = v::regclass) <> 'catalog_owner' THEN
        RAISE EXCEPTION 'migration 558: % is not catalog_owner''s', v;
    END IF;
    IF (SELECT pg_get_userbyid(relowner) FROM pg_class WHERE oid = t::regclass) <> 'cis_owner' THEN
        RAISE EXCEPTION 'migration 558: % is not cis_owner''s', t;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_class WHERE oid = v::regclass AND 'security_barrier=true' = ANY(reloptions)) THEN
        RAISE EXCEPTION 'migration 558: % is not security_barrier', v;
    END IF;
    IF NOT pg_catalog.has_table_privilege('tripplanner', v, 'SELECT') THEN
        RAISE EXCEPTION 'migration 558: tripplanner cannot read %', v;
    END IF;
    FOREACH r IN ARRAY ARRAY['booking', 'aa_app_user', 'cis_app', 'crm_app'] LOOP
        IF EXISTS (SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = r)
           AND pg_catalog.has_table_privilege(r, v, 'SELECT') THEN
            RAISE EXCEPTION 'migration 558: % can read % (tripplanner only)', r, v;
        END IF;
    END LOOP;
    FOREACH r IN ARRAY ARRAY['tripplanner', 'booking', 'aa_app_user', 'crm_app'] LOOP
        IF EXISTS (SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = r)
           AND pg_catalog.has_table_privilege(r, t, 'SELECT') THEN
            RAISE EXCEPTION 'migration 558: % can read % (only through the view)', r, t;
        END IF;
    END LOOP;
    SELECT string_agg(a.attname || ' ' || format_type(a.atttypid, a.atttypmod), ', ' ORDER BY a.attnum) INTO cols
      FROM pg_attribute a WHERE a.attrelid = v::regclass AND a.attnum > 0 AND NOT a.attisdropped;
    IF cols IS DISTINCT FROM
       'tour_id uuid, day_number smallint, destination_id uuid, destination_name text, lat double precision, '
       'lng double precision, activity_types text[], located_by text, precision text' THEN
        RAISE EXCEPTION 'migration 558: % columns are %', v, cols;
    END IF;
    IF NOT pg_catalog.has_table_privilege('cis_app', t, 'SELECT, INSERT, DELETE')
       OR NOT pg_catalog.has_table_privilege('cis_app', 'catalog.v_tour_place', 'SELECT') THEN
        RAISE EXCEPTION 'migration 558: cis_app cannot keep % from catalog.v_tour_place', t;
    END IF;
    IF NOT pg_catalog.has_table_privilege('catalog_owner', t, 'SELECT')
       OR pg_catalog.has_table_privilege('catalog_owner', t, 'INSERT, UPDATE, DELETE, TRUNCATE') THEN
        RAISE EXCEPTION 'migration 558: catalog_owner must read % and write nothing there', t;
    END IF;
    IF pg_catalog.has_schema_privilege('catalog_owner', 'catalog', 'CREATE') THEN
        RAISE EXCEPTION 'migration 558: catalog_owner still has CREATE on schema catalog';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('558', now(), 'AA-1461: gold_aa_internal.tour_place_read (per-tour places that resolved to a destination, '
                           'kept by CIS) and catalog.v_tour_place_browse_v1 over it (SELECT to tripplanner only); '
                           'cis_app reads catalog.v_tour_place')
ON CONFLICT (version) DO NOTHING;

COMMIT;
