-- Migration crm-104: AA-1268 — the CRM trash window becomes 30 days for every agency (tech lead decision S310,
-- 10/12/2026, root docs/audits/2026-12-10-S310-crm-retention-review/: default 7 -> 30 days, an owner picks 7 to 30).
-- The two platform settings were approved live the same day on CIS Platform > Settings (CRM tab):
-- crm.agency_defaults.trash_days = 30 and crm.agency_defaults.trash_days_min = 7. This file brings the rest in line:
-- the registry seed, the column default and the agencies that still hold the old default.
--
-- Owner: AA-Partner (api/migrations/104_crm_trash_window_30_days.sql). AA-CIS-Infra db/migrations/crm/ holds the byte
-- copy Migration Apply runs. Key crm-104, right after crm-103; if the number moves, renumber: file name, this header,
-- Guard 0, the registration below and the tests that name it (git grep '104_' and 'crm-104').
--
-- What:
--   1. Settings registry (settings-edit block, read by api/scripts/gen_settings_defaults.py into
--      app/platform_settings/compiled_defaults.json, regenerated in this PR): default_value of
--      crm.agency_defaults.trash_days 7 -> 30 and of crm.agency_defaults.trash_days_min 1 -> 7, so the seed, the
--      compiled fallback and the approved values say the same. Bounds (1 to 30, the column CHECK) do not change.
--   2. crm.tenant_settings.trash_days: column default 7 -> 30 (the app writes the setting's value on every new agency,
--      app/agencies.py; the column default is the backstop of a row written without it). The CHECK stays 1 to 30:
--      the floor of 7 is the admin-editable setting, not a database rule.
--   3. Data, one agency at a time (FORCE row security binds the owner; the agency list is crm.audit_export_tenant,
--      RLS not forced, as crm-080), on the first apply only: an agency still at the old default of 7 days moves to
--      the new default (30, read from the definition step 1 wrote); an agency below the new floor (1 to 6 days)
--      is raised to the floor (7, read from the definition too: the value closest to the window its owner chose; the
--      tech lead's range is 7 to 30, and nothing else clamps a saved value: app/lifecycle/window.py reads the column
--      as it is). Per agency the move runs before the raise, so a raised agency is never moved on to 30. An agency
--      whose owner chose 8 to 30 days keeps it. RAISE NOTICE the counts before and after (aggregates only). A
--      re-run (crm-104 registered) leaves the agencies alone: a raised agency sits at 7, the old default, and must
--      not move again.
--      Items already in the trash keep the purge_after stamped when they were deleted (the trash and the restore
--      check read that stamp); the new window applies to items deleted after this file.
--   4. Register crm-104.
--
-- Behaviour on apply: an agency that held 7 days now keeps a deleted record restorable for 30 days. Running code
-- needs no change: every reader reads the column (app/lifecycle/window.py) or the setting (app/agencies.py,
-- app/lifecycle/policy.py, rules.owner_ranges).
--
-- Class: contract (ALTER of an existing column default, UPDATEs of existing config and agency rows; no '-- migrate:'
-- directive). MIG-4: this migration-only PR (with the compiled defaults the seed-parity test binds to the block), applied
-- on Dev by Infra Migration Apply once every job table is idle (root ADR 0017a). No readiness raise: no code waits for
-- it. No new table (no DM-7.1 row), no personal data, no crm.erase_subject change.
--
-- Rollback (a new forward migration): the column default back to 7, the two definition defaults back to 7 and 1, and
-- the agencies this file moved (the NOTICE count; every agency at 30 that was at 7) back to 7 only if the tech lead
-- reverses the decision. The agencies raised to the floor are not put back below it (the NOTICE count records them).
--
-- Runs as crm_owner (Migration Apply live-owner switch; the crm-064 definition guard allows only the owner), one
-- BEGIN … COMMIT block, no role DDL. Re-runnable (the definition UPDATE touches only rows still to change, the default
-- is set by value, the agency step runs only while crm-104 is not registered, the post-checks re-read the result).

BEGIN;

SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '1min';

-- ── Guard 0: runs as the owner, after crm-103 ────────────────────────────────────────────────────
DO $$
BEGIN
    IF current_user <> 'crm_owner' THEN
        RAISE EXCEPTION 'crm-104: must run as crm_owner (Migration Apply live-owner switch), runs as %', current_user;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM shared.schema_versions WHERE version = 'crm-103') THEN
        RAISE EXCEPTION 'crm-104: crm-103 lands first';
    END IF;
    IF EXISTS (SELECT 1 FROM shared.schema_versions
                WHERE version = 'crm-104' AND description NOT LIKE 'CRM trash window 30 days:%') THEN
        RAISE EXCEPTION 'crm-104: the key crm-104 is already held by another migration: renumber one';
    END IF;
    IF to_regclass('crm.audit_export_tenant') IS NULL OR to_regclass('crm.setting_definition') IS NULL THEN
        RAISE EXCEPTION 'crm-104: crm.audit_export_tenant or crm.setting_definition is missing';
    END IF;
END $$;

-- ── 1. The registry defaults ─────────────────────────────────────────────────────────────────────
-- settings-edit:begin (api/scripts/gen_settings_defaults.py reads the JSON array of the dollar-quoted block)
CREATE TEMP TABLE IF NOT EXISTS m104_edit (key text PRIMARY KEY, doc jsonb NOT NULL) ON COMMIT DROP;
INSERT INTO m104_edit (key, doc)
SELECT e.doc ->> 'key', e.doc
  FROM jsonb_array_elements($edit$[
{"key": "crm.agency_defaults.trash_days", "default_value": 30},
{"key": "crm.agency_defaults.trash_days_min", "default_value": 7}
]$edit$::jsonb) AS e (doc)
ON CONFLICT (key) DO UPDATE SET doc = EXCLUDED.doc;
-- settings-edit:end

UPDATE crm.setting_definition AS d
   SET default_value = e.doc -> 'default_value'
  FROM m104_edit AS e
 WHERE d.key = e.key
   AND d.default_value IS DISTINCT FROM e.doc -> 'default_value';

-- ── 2. The column default ────────────────────────────────────────────────────────────────────────
ALTER TABLE crm.tenant_settings ALTER COLUMN trash_days SET DEFAULT 30;
COMMENT ON COLUMN crm.tenant_settings.trash_days IS 'AA-942 (crm-010, design §3.5, Fix E3): days a deleted object stays restorable before crm_lifecycle purges it (1-30 in the database; the owner picks inside crm.agency_defaults.trash_days_min/_max). AA-1268 (crm-104): default 30, the agencies at the old default of 7 moved to 30, the agencies below the floor of 7 raised to 7.';

-- ── 3. The agencies at the old default or below the floor (first apply only) ────────────────────
DO $$
DECLARE
    c_old_default CONSTANT smallint := 7;  -- the crm-010 column default and the crm-064 seed this file replaces
    v_new         smallint;
    v_floor       smallint;
    v_tenant      uuid;
    v_rows        int;
    v_agencies    int := 0;
    v_at_old      int := 0;
    v_below       int := 0;
    v_other       int := 0;
    v_moved       int := 0;
    v_raised      int := 0;
    v_left_old    int := 0;
    v_left_below  int := 0;
    v_expect_old  int;
BEGIN
    IF EXISTS (SELECT 1 FROM shared.schema_versions WHERE version = 'crm-104') THEN
        RAISE NOTICE 'crm-104: already registered, the agency windows are left as they are';
        RETURN;
    END IF;

    SELECT (d.default_value #>> '{}')::smallint INTO v_new
      FROM crm.setting_definition d WHERE d.key = 'crm.agency_defaults.trash_days';
    SELECT (d.default_value #>> '{}')::smallint INTO v_floor
      FROM crm.setting_definition d WHERE d.key = 'crm.agency_defaults.trash_days_min';
    IF v_new IS NULL OR v_floor IS NULL OR NOT (v_floor <= v_new AND v_floor >= 1 AND v_new BETWEEN 1 AND 30) THEN
        RAISE EXCEPTION 'crm-104: the trash window definitions are missing or inconsistent (default %, floor %)',
            v_new, v_floor;
    END IF;

    -- Count first (read only).
    FOR v_tenant IN SELECT t.tenant_id FROM crm.audit_export_tenant t ORDER BY t.tenant_id LOOP
        PERFORM set_config('app.tenant_id', v_tenant::text, true);
        SELECT count(*) INTO v_rows FROM crm.tenant_settings s;
        v_agencies := v_agencies + v_rows;
        SELECT v_at_old + count(*) FILTER (WHERE s.trash_days = c_old_default),
               v_below + count(*) FILTER (WHERE s.trash_days < v_floor AND s.trash_days <> c_old_default),
               v_other + count(*) FILTER (WHERE s.trash_days <> c_old_default AND s.trash_days >= v_floor)
          INTO v_at_old, v_below, v_other
          FROM crm.tenant_settings s;
    END LOOP;
    RAISE NOTICE 'crm-104 before: agency settings rows %, at the old default of % days %, below the floor of % days % (raised to the floor), another window inside the range % (kept)',
        v_agencies, c_old_default, v_at_old, v_floor, v_below, v_other;

    -- Per agency, the move first, then the raise: a row raised to a floor equal to the old default is not moved on
    -- to the new default.
    FOR v_tenant IN SELECT t.tenant_id FROM crm.audit_export_tenant t ORDER BY t.tenant_id LOOP
        PERFORM set_config('app.tenant_id', v_tenant::text, true);
        UPDATE crm.tenant_settings s SET trash_days = v_new WHERE s.trash_days = c_old_default;
        GET DIAGNOSTICS v_rows = ROW_COUNT;
        v_moved := v_moved + v_rows;
        UPDATE crm.tenant_settings s SET trash_days = v_floor WHERE s.trash_days < v_floor;
        GET DIAGNOSTICS v_rows = ROW_COUNT;
        v_raised := v_raised + v_rows;
    END LOOP;

    -- Post-check: no agency below the floor; at the old default only the agencies raised to a floor equal to it.
    FOR v_tenant IN SELECT t.tenant_id FROM crm.audit_export_tenant t ORDER BY t.tenant_id LOOP
        PERFORM set_config('app.tenant_id', v_tenant::text, true);
        SELECT v_left_old + count(*) FILTER (WHERE s.trash_days = c_old_default),
               v_left_below + count(*) FILTER (WHERE s.trash_days < v_floor)
          INTO v_left_old, v_left_below
          FROM crm.tenant_settings s;
    END LOOP;
    PERFORM set_config('app.tenant_id', '', true);
    IF v_left_below > 0 THEN
        RAISE EXCEPTION 'crm-104: % agencies are still below the floor of % days', v_left_below, v_floor;
    END IF;
    -- (PL/pgSQL reads an IF condition up to the first THEN, so the expected count is computed first.)
    v_expect_old := CASE WHEN v_floor = c_old_default THEN v_raised ELSE 0 END;
    IF v_left_old <> v_expect_old THEN
        RAISE EXCEPTION 'crm-104: % agencies are at the old default of % days, % raised to the floor', v_left_old,
            c_old_default, v_raised;
    END IF;
    RAISE NOTICE 'crm-104 done: % agencies moved from % to % days, % raised to the floor of % days', v_moved,
        c_old_default, v_new, v_raised, v_floor;
END $$;

-- ── Post-check: the registry and the column say 30 ───────────────────────────────────────────────
DO $$
DECLARE
    missing text;
BEGIN
    SELECT string_agg(e.key, ', ' ORDER BY e.key) INTO missing
      FROM m104_edit AS e
     WHERE NOT EXISTS (SELECT 1 FROM crm.setting_definition AS d
                        WHERE d.key = e.key AND d.default_value = e.doc -> 'default_value');
    IF missing IS NOT NULL THEN
        RAISE EXCEPTION 'crm-104: no definition or not edited: %', missing;
    END IF;
    IF (SELECT pg_get_expr(a.adbin, a.adrelid) FROM pg_attrdef a
          JOIN pg_attribute c ON c.attrelid = a.adrelid AND c.attnum = a.adnum
         WHERE a.adrelid = 'crm.tenant_settings'::regclass AND c.attname = 'trash_days') IS DISTINCT FROM '30' THEN
        RAISE EXCEPTION 'crm-104: the trash_days column default is not 30';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('crm-104', now(), 'CRM trash window 30 days: registry defaults 30 / floor 7, column default 30, agencies at 7 moved to 30, below 7 raised to 7 (AA-1268)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
