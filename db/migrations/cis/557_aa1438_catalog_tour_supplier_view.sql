-- Migration 557: AA-1438 (S317) — the contract view catalog.v_tour_supplier_v1: the AA supplier CIS links to each
-- live tour, for AA-Booking's operating-DMC suggestion (contract catalog.tour_supplier.v1, root
-- docs/contracts/catalog.tour_supplier.v1.json).
--
-- Why. CIS knows the supplier of most live tours (silver_aa_internal.raw_tours.supplier_id, CIS 478: the id of the
-- AA supplier in booking.v_supply_suppliers, contract supply.supplier.v1, linked in the content workspace), but
-- Booking has an operating DMC on almost none of its trip plans, so almost no tour can be sold. Booking may read CIS
-- only through catalog contract views (contracts rule 1: never the producer's tables), and no catalog view carries
-- the link today.
--
-- What:
--   1. Column-level SELECT for catalog_owner on silver_aa_internal.raw_tour_revision (tour_id, fields, created_at):
--      enough to date the last change of a tour's supplier link, nothing of its content (no before / after values,
--      no actor, no reason: reason is pii:free_text). The table has no row level security.
--   2. catalog.v_tour_supplier_v1 (security_barrier, owner catalog_owner): one row per live tour (catalog._live_tour,
--      the rule every catalog view serves): source_system 'cis', source_id (the catalog key of catalog.v_tour),
--      supplier_id (raw_tours.supplier_id of the live tour's own source row; NULL = not linked yet) and updated_at
--      (the latest staff revision of that row that touched supplier_id, else the row's ingest time: when the value
--      the view shows was last set). The live row is joined by tour_id, not by raw_tours.source_key: source_key is
--      the same on every source version of a key, while the link the content workspace sets and counts (the
--      "linked" figure of the unlinked-tours report) is the one on the active row, the row _live_tour serves.
--      Commercial data: SELECT to booking only (never tripplanner, aa_app_user, cis_app or crm_app; agencies never
--      see a DMC). Contract v1: columns are only appended; a change of meaning is a _v2 view.
--   3. Register 557.
--
-- Not here: no Booking change (Booking reads the view in its own PR, after this file is applied on Dev, and maps the
-- id to its own supplier and its hidden / real DMC list itself); no change to raw_tours or any other view.
--
-- Behaviour on apply. Nothing reads the view until the Booking code deploys; the column grant only adds what
-- catalog_owner can read. No other role's reads change.
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): a column GRANT on an existing table and a
-- view in the catalog schema under the catalog.* recipe (role switch, GRANT / REVOKE CREATE). MIG-4: migration-only
-- PR; applied on Dev by Infra Migration Apply when every job table is idle (root ADR 0017a). DM-7.1: a view, no new
-- table. The booking consumer grant is covered by the owners.yaml catalog.* consumer row (CIS 225); the file itself
-- asserts that no other consumer can read the view.
--
-- Guards (RAISE rolls the whole file back): before — 258 and 478 registered, catalog._live_tour with tour_id and
-- source_id, raw_tours.supplier_id and raw_tour_revision present, schema catalog owned by cis_owner. After, as
-- catalog_owner — the view answers. After, as cis_owner — the exact columns and types, owner catalog_owner,
-- security_barrier, booking can read it, tripplanner / aa_app_user / cis_app / crm_app cannot, catalog_owner reads
-- exactly the three granted columns of raw_tour_revision and writes nothing there, and has no CREATE on schema
-- catalog any more.
--
-- Recipe. The X1 S22 catalog recipe (as 365 / 403 / 404): the column grant as cis_owner, then GRANT CREATE ON SCHEMA
-- catalog TO catalog_owner; SET LOCAL ROLE catalog_owner; the view DDL; SET LOCAL ROLE cis_owner; REVOKE CREATE. DB
-- Migrate runs the file as cis_owner (login db_migrator). Never RESET ROLE, no SECURITY DEFINER, no role DDL, no
-- dynamic SQL. The conftest replay skips this file (catalog recipe over 253's _live_tour);
-- tests/integration/test_aa1438_migration_557.py applies it the DB Migrate way and rolls back.
--
-- Number. Written with the 557 placeholder; tools/github/mig_number.py gives it the owner main max + 1 at ship.
--
-- Locks. One column GRANT (a catalog row, no table lock beyond the grant's), one CREATE VIEW, one GRANT.
-- lock_timeout 5s, statement_timeout 1min. Idempotent (re-runnable grants, CREATE OR REPLACE with the same column
-- list, ON CONFLICT DO NOTHING), one transaction, self-registering. Applied on Dev from the byte-identical copy in
-- AA-CIS-Infra db/migrations/cis/. After apply the DB Schema Dump workflow regenerates
-- docs/architecture/db-schema-reference.md.
--
-- Rollback (a NEW forward migration under the same recipe, after Booking stops reading it): DROP VIEW
-- catalog.v_tour_supplier_v1; REVOKE SELECT (tour_id, fields, created_at) ON silver_aa_internal.raw_tour_revision
-- FROM catalog_owner.

BEGIN;
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '1min';

-- ── Preconditions (as the file's role: cis_owner on Dev) ─────────────────────────────────────────────────────────
DO $$
BEGIN
    IF (SELECT count(*) FROM shared.schema_versions WHERE version IN ('258', '478')) <> 2 THEN
        RAISE EXCEPTION 'migration 557: apply 258 and 478 first';
    END IF;
    IF (SELECT pg_get_userbyid(nspowner) FROM pg_namespace WHERE nspname = 'catalog') <> 'cis_owner' THEN
        RAISE EXCEPTION 'migration 557: schema catalog is not owned by cis_owner (apply 245 first)';
    END IF;
    IF to_regclass('catalog._live_tour') IS NULL
       OR (SELECT count(*) FROM pg_attribute WHERE attrelid = 'catalog._live_tour'::regclass
              AND attname IN ('source_id', 'tour_id') AND NOT attisdropped) <> 2 THEN
        RAISE EXCEPTION 'migration 557: catalog._live_tour with source_id and tour_id is missing';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_attribute WHERE attrelid = 'silver_aa_internal.raw_tours'::regclass
                      AND attname = 'supplier_id' AND NOT attisdropped)
       OR to_regclass('silver_aa_internal.raw_tour_revision') IS NULL THEN
        RAISE EXCEPTION 'migration 557: raw_tours.supplier_id or raw_tour_revision is missing';
    END IF;
END $$;

-- ── 1. catalog_owner may date a supplier-link change (three columns, no values) ──────────────────────────────────
GRANT SELECT (tour_id, fields, created_at) ON silver_aa_internal.raw_tour_revision TO catalog_owner;

GRANT CREATE ON SCHEMA catalog TO catalog_owner;
SET LOCAL ROLE catalog_owner;

-- ── 2. The view: one row per live tour, its linked AA supplier or NULL ───────────────────────────────────────────
CREATE OR REPLACE VIEW catalog.v_tour_supplier_v1 WITH (security_barrier = true) AS
SELECT 'cis'::text AS source_system,
       l.source_id,
       r.supplier_id,
       GREATEST(r.ingest_at, sl.changed_at) AS updated_at
  FROM catalog._live_tour l
  JOIN silver_aa_internal.raw_tours r ON r.tour_id = l.tour_id
  LEFT JOIN LATERAL (
      SELECT max(v.created_at) AS changed_at
        FROM silver_aa_internal.raw_tour_revision v
       WHERE v.tour_id = r.tour_id AND v.fields @> ARRAY['supplier_id']::text[]
  ) sl ON true;

COMMENT ON VIEW catalog.v_tour_supplier_v1 IS
    'AA-1438 (557): per live tour (catalog key of catalog.tour.v1), the AA supplier CIS links to it '
    '(raw_tours.supplier_id of the live source row = booking.v_supply_suppliers.id; NULL = not linked yet) and '
    'updated_at, when that value was last set. For the AA-Booking operating-DMC suggestion. Commercial data: Booking '
    'only. Contract catalog.tour_supplier.v1: columns are only appended.';

GRANT SELECT ON catalog.v_tour_supplier_v1 TO booking;

-- ── Closing check as catalog_owner: the view answers ─────────────────────────────────────────────────────────────
DO $$
BEGIN
    RAISE NOTICE 'migration 557: as catalog_owner, % live tour(s), % with a linked supplier',
        (SELECT count(*) FROM catalog.v_tour_supplier_v1),
        (SELECT count(*) FROM catalog.v_tour_supplier_v1 WHERE supplier_id IS NOT NULL);
END $$;

SET LOCAL ROLE cis_owner;
REVOKE CREATE ON SCHEMA catalog FROM catalog_owner;

-- ── Closing check as cis_owner: columns, owner, barrier, exact grants ────────────────────────────────────────────
DO $$
DECLARE
    v constant text := 'catalog.v_tour_supplier_v1';
    t constant text := 'silver_aa_internal.raw_tour_revision';
    r text;
    cols text;
BEGIN
    IF (SELECT pg_get_userbyid(relowner) FROM pg_class WHERE oid = v::regclass) <> 'catalog_owner' THEN
        RAISE EXCEPTION 'migration 557: % is not catalog_owner''s', v;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_class WHERE oid = v::regclass AND 'security_barrier=true' = ANY(reloptions)) THEN
        RAISE EXCEPTION 'migration 557: % is not security_barrier', v;
    END IF;
    IF NOT pg_catalog.has_table_privilege('booking', v, 'SELECT') THEN
        RAISE EXCEPTION 'migration 557: booking cannot read %', v;
    END IF;
    FOREACH r IN ARRAY ARRAY['tripplanner', 'aa_app_user', 'cis_app', 'crm_app'] LOOP
        IF EXISTS (SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = r)
           AND pg_catalog.has_table_privilege(r, v, 'SELECT') THEN
            RAISE EXCEPTION 'migration 557: % can read % (booking only)', r, v;
        END IF;
    END LOOP;
    SELECT string_agg(a.attname || ' ' || format_type(a.atttypid, a.atttypmod), ', ' ORDER BY a.attnum) INTO cols
      FROM pg_attribute a WHERE a.attrelid = v::regclass AND a.attnum > 0 AND NOT a.attisdropped;
    IF cols IS DISTINCT FROM
       'source_system text, source_id text, supplier_id uuid, updated_at timestamp with time zone' THEN
        RAISE EXCEPTION 'migration 557: % columns are %', v, cols;
    END IF;
    SELECT string_agg(a.attname, ',' ORDER BY a.attname) INTO cols
      FROM pg_attribute a
     WHERE a.attrelid = t::regclass AND a.attnum > 0 AND NOT a.attisdropped
       AND pg_catalog.has_column_privilege('catalog_owner', t, a.attname, 'SELECT');
    IF cols IS DISTINCT FROM 'created_at,fields,tour_id' THEN
        RAISE EXCEPTION 'migration 557: catalog_owner reads columns % of %', cols, t;
    END IF;
    IF pg_catalog.has_table_privilege('catalog_owner', t, 'INSERT, UPDATE, DELETE, TRUNCATE')
       OR pg_catalog.has_any_column_privilege('catalog_owner', t, 'INSERT, UPDATE') THEN
        RAISE EXCEPTION 'migration 557: catalog_owner can write %', t;
    END IF;
    IF pg_catalog.has_schema_privilege('catalog_owner', 'catalog', 'CREATE') THEN
        RAISE EXCEPTION 'migration 557: catalog_owner still has CREATE on schema catalog';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('557', now(), 'AA-1438: catalog.v_tour_supplier_v1 (the AA supplier linked to each live tour, for the '
                           'Booking operating-DMC suggestion; SELECT to booking only)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
