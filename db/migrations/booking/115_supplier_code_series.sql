-- Migration bk-115: AA-1489 — test suppliers get their own code series (TEST-000001 ...), real suppliers are numbered
-- without gaps from SUP-000001 (tech lead 30/12/2026).
--
-- Owner: AA-Booking (key bk-NNN). AA-CIS-Infra Migration Sync copies it byte for byte to db/migrations/booking/ and
-- Migration Apply applies it on Dev as bk_owner once every job table is idle (root ADR 0017a). Never run it from a
-- laptop.
--
-- Depends on bk-008 (suppliers), bk-064 (their triggers), bk-065 (sale exceptions) and bk-100 (hidden suppliers).
--
-- What it does (docs/implementation-notes/AA-1489-supplier-codes-migration.md):
--   1. booking.is_test_supplier_name(text): the one rule of what a test supplier is WHEN ITS CODE IS MADE: the company
--      name starts with SYNTHETIC or ZZ, case-insensitive. Afterwards the code itself says it: a rename changes nothing.
--   2. booking.supplier_test_code_seq and trigger suppliers_code: a new supplier without a code gets TEST- or SUP- plus
--      its own series; the application role never changes a code. The column default of bk-008 goes (a default cannot
--      read the name, and it would use up a SUP- number for every test supplier).
--   3. suppliers.former_code: the code a supplier had before this renumbering (NULL for one created later).
--   4. The renumbering, once: a test supplier keeps its digits (SUP-000019 -> TEST-000019), so a run book or an address
--      made from the old number still reads; the others become SUP-000001, SUP-000002, ... in their present order.
--      Selected by rule, no company is named here. Only the code moves: ids, links, status, writers, updated_at stay
--      (the undo of a DMC list import compares updated_at). The table's user triggers are off for these statements only.
--   5. Finding keys N3:supplier:<code> of the sale exceptions not revoked follow: an old key would cover another supplier.
-- Not rewritten (history): audit rows, supplier_import_changes, notifications, the snapshots of sent orders and quotes,
-- revoked sale exceptions.
--
-- Class: contract (root ADR 0017 d3: a new trigger and column on an existing table, rows changed). MIG-4: a
-- migration-only PR. No code needs it to start, so readiness is not raised.
-- DM-6.1: no personal data (former_code is a code). DM-7.1: no new table.
-- Locks: ACCESS EXCLUSIVE on booking.suppliers and SHARE ROW EXCLUSIVE on booking.trip_plan_operable_overrides for a
-- few hundred rows; lock_timeout 5s.
-- Re-runnable (the Integration Tests replay every file): steps 4 and 5 run only while bk-115 is not registered.
-- Undo (a later bk- file), for the rows with a former_code, triggers off as below: code -> a temporary code, then
-- code = former_code (first move away the suppliers created since, former_code NULL, that hold one of those codes); the
-- same mapping backwards on the finding keys; restart both sequences after the highest code; DROP TRIGGER suppliers_code;
-- put back the bk-008 default.

BEGIN;

SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '1min';

DO $$
BEGIN
    IF current_user <> 'bk_owner' THEN
        RAISE EXCEPTION 'bk-115: expected to run as bk_owner (live owner of schema booking), running as %', current_user;
    END IF;
    IF to_regclass('booking.supplier_code_seq') IS NULL
       OR to_regclass('booking.trip_plan_operable_overrides') IS NULL
       OR to_regclass('booking.supplier_import_batches') IS NULL THEN
        RAISE EXCEPTION 'bk-115: needs bk-008 (suppliers), bk-065 (sale exceptions) and bk-100 (hidden suppliers) first';
    END IF;
    IF EXISTS (SELECT 1 FROM shared.schema_versions
                WHERE version = 'bk-115' AND description NOT LIKE 'AA-1489: supplier code series%') THEN
        RAISE EXCEPTION 'bk-115: the key bk-115 is already held by another migration: renumber one';
    END IF;
END $$;

-- ── 1. What a test supplier is ───────────────────────────────────────────────────────────────────────────────────

CREATE OR REPLACE FUNCTION booking.is_test_supplier_name(p_name text) RETURNS boolean
    LANGUAGE sql IMMUTABLE
    SET search_path = pg_catalog
AS $$ SELECT coalesce(btrim(p_name) ~* '^(synthetic|zz)', false) $$;

COMMENT ON FUNCTION booking.is_test_supplier_name(text) IS
    'bk-115 (AA-1489): the name marks a test supplier (starts with SYNTHETIC or ZZ, case-insensitive). Read once, when '
    'the supplier gets its code; after that the TEST- code is the mark.';

GRANT EXECUTE ON FUNCTION booking.is_test_supplier_name(text) TO booking;

-- ── 2. Two series ────────────────────────────────────────────────────────────────────────────────────────────────

CREATE SEQUENCE IF NOT EXISTS booking.supplier_test_code_seq;
GRANT USAGE ON SEQUENCE booking.supplier_test_code_seq TO booking;

COMMENT ON SEQUENCE booking.supplier_test_code_seq IS
    'bk-115 (AA-1489): numbers of the test suppliers (TEST-000001); real suppliers use supplier_code_seq (SUP-000001).';

ALTER TABLE booking.suppliers ADD COLUMN IF NOT EXISTS former_code text;

COMMENT ON COLUMN booking.suppliers.code IS
    'bk-115 (AA-1489): made by trigger suppliers_code. SUP-000001 for a real supplier, TEST-000001 for a test supplier '
    '(booking.is_test_supplier_name at creation). Never changed by the application.';
COMMENT ON COLUMN booking.suppliers.former_code IS
    'bk-115 (AA-1489): the code before the renumbering of bk-115 (NULL: created later). An old document or audit row '
    'names this one; another supplier may hold the same text as its code today.';

CREATE UNIQUE INDEX IF NOT EXISTS suppliers_former_code_uq
    ON booking.suppliers (former_code) WHERE former_code IS NOT NULL;

CREATE OR REPLACE FUNCTION booking.suppliers_code() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path = pg_catalog
AS $$
BEGIN
    IF TG_OP = 'INSERT' THEN
        IF NEW.code IS NULL THEN
            IF booking.is_test_supplier_name(NEW.company_name) THEN
                NEW.code := 'TEST-' || lpad(nextval('booking.supplier_test_code_seq')::text, 6, '0');
            ELSE
                NEW.code := 'SUP-' || lpad(nextval('booking.supplier_code_seq')::text, 6, '0');
            END IF;
        END IF;
        RETURN NEW;
    END IF;
    IF (NEW.code, NEW.former_code) IS DISTINCT FROM (OLD.code, OLD.former_code)
       AND NOT pg_has_role(current_user, 'bk_owner', 'USAGE') THEN
        RAISE EXCEPTION 'supplier %: its code never changes', OLD.code USING ERRCODE = 'check_violation';
    END IF;
    RETURN NEW;
END $$;

COMMENT ON FUNCTION booking.suppliers_code() IS
    'bk-115 (AA-1489): gives a new supplier without a code the next TEST- or SUP- code by its name; for the application '
    'role code and former_code never change (members of bk_owner, i.e. migrations, are exempt).';

GRANT EXECUTE ON FUNCTION booking.suppliers_code() TO booking;

CREATE OR REPLACE TRIGGER suppliers_code
    BEFORE INSERT OR UPDATE ON booking.suppliers
    FOR EACH ROW EXECUTE FUNCTION booking.suppliers_code();

ALTER TABLE booking.suppliers ALTER COLUMN code DROP DEFAULT;

-- ── 3. Renumber what exists, once ────────────────────────────────────────────────────────────────────────────────

DO $$
DECLARE
    v_total  integer;
    v_test   integer;
    v_real   integer;
    v_next   bigint;
BEGIN
    IF EXISTS (SELECT 1 FROM shared.schema_versions WHERE version = 'bk-115') THEN
        RETURN;
    END IF;

    -- Off: set_updated_at (the DMC list undo compares updated_at), suppliers_writers (a code is not data somebody
    -- wrote) and the guards of a person's edit. Foreign keys are not user triggers: they stay on.
    ALTER TABLE booking.suppliers DISABLE TRIGGER USER;

    -- Through a code nobody has: a new SUP- code may be the old one of another supplier.
    UPDATE booking.suppliers SET former_code = code, code = 'MOVING-' || id::text WHERE code ~ '^SUP-[0-9]+$';
    GET DIAGNOSTICS v_total = ROW_COUNT;

    UPDATE booking.suppliers SET code = 'TEST-' || substr(former_code, 5)
     WHERE code LIKE 'MOVING-%' AND booking.is_test_supplier_name(company_name);
    GET DIAGNOSTICS v_test = ROW_COUNT;

    UPDATE booking.suppliers s SET code = 'SUP-' || lpad(n.rank::text, 6, '0')
      FROM (SELECT id, row_number() OVER (ORDER BY substr(former_code, 5)::bigint, former_code) AS rank
              FROM booking.suppliers WHERE code LIKE 'MOVING-%') n
     WHERE s.id = n.id;
    GET DIAGNOSTICS v_real = ROW_COUNT;

    ALTER TABLE booking.suppliers ENABLE TRIGGER USER;

    -- ALTER SEQUENCE ... RESTART rolls back with the transaction; setval would not.
    EXECUTE format('ALTER SEQUENCE booking.supplier_code_seq RESTART WITH %s', v_real + 1);
    SELECT coalesce(max(substr(code, 6)::bigint), 0) + 1 INTO v_next
      FROM booking.suppliers WHERE code ~ '^TEST-[0-9]+$';
    EXECUTE format('ALTER SEQUENCE booking.supplier_test_code_seq RESTART WITH %s', v_next);

    -- The sale exceptions in force name the supplier by its code.
    ALTER TABLE booking.trip_plan_operable_overrides DISABLE TRIGGER USER;
    UPDATE booking.trip_plan_operable_overrides o
       SET findings = (SELECT array_agg(coalesce('N3:supplier:' || s.code, f.key) ORDER BY f.n)
                         FROM unnest(o.findings) WITH ORDINALITY AS f (key, n)
                         LEFT JOIN booking.suppliers s ON f.key = 'N3:supplier:' || s.former_code)
     WHERE o.revoked_at IS NULL
       AND EXISTS (SELECT 1 FROM unnest(o.findings) AS f (key) WHERE f.key LIKE 'N3:supplier:%');
    ALTER TABLE booking.trip_plan_operable_overrides ENABLE TRIGGER USER;

    IF v_total <> v_test + v_real OR EXISTS (SELECT 1 FROM booking.suppliers WHERE code LIKE 'MOVING-%') THEN
        RAISE EXCEPTION 'bk-115: % suppliers to renumber, % test and % real got a code', v_total, v_test, v_real;
    END IF;
    IF (SELECT count(*) FROM booking.suppliers WHERE code ~ '^SUP-[0-9]+$') <> v_real
       OR (SELECT coalesce(max(substr(code, 5)::bigint), 0) FROM booking.suppliers WHERE code ~ '^SUP-[0-9]+$') <> v_real
    THEN
        RAISE EXCEPTION 'bk-115: the SUP- series is not continuous from 1 to %', v_real;
    END IF;
    RAISE NOTICE 'bk-115: % suppliers renumbered: % test (TEST-), % real (SUP-000001 on)', v_total, v_test, v_real;
END $$;

-- ── 4. Post-check ────────────────────────────────────────────────────────────────────────────────────────────────

DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_trigger
                WHERE tgrelid IN ('booking.suppliers'::regclass, 'booking.trip_plan_operable_overrides'::regclass)
                  AND NOT tgisinternal AND tgenabled <> 'O') THEN
        RAISE EXCEPTION 'bk-115: a trigger of booking.suppliers or booking.trip_plan_operable_overrides is still off';
    END IF;
    IF NOT has_sequence_privilege('booking', 'booking.supplier_test_code_seq', 'USAGE')
       OR NOT has_sequence_privilege('booking', 'booking.supplier_code_seq', 'USAGE') THEN
        RAISE EXCEPTION 'bk-115: role booking needs USAGE on both supplier code sequences';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('bk-115', now(), 'AA-1489: supplier code series: TEST- codes for test suppliers (is_test_supplier_name, supplier_test_code_seq, trigger suppliers_code), real suppliers renumbered from SUP-000001, suppliers.former_code keeps the old code')
ON CONFLICT (version) DO NOTHING;

COMMIT;
