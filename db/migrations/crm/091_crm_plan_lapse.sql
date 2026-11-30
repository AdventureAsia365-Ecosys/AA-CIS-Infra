-- Migration crm-091: AA-1189 slice D6 (S295 pricing audit decision D6, approved) — the CRM remembers when an agency's
-- live CRM plan ended, so the agency API can refuse the CRM (403 crm_not_entitled) once the plan has been over for
-- longer than the grace period.
--
-- Owner: AA-Partner (api/migrations/091_crm_plan_lapse.sql). AA-CIS-Infra db/migrations/crm/ holds the byte copy
-- Migration Apply runs. Key crm-091 (owner main max crm-090 + 1); if the numbers move, renumber: file name, this
-- header, Guard 0 and the registration below, and the tests that name it (git grep '091_' and 'crm-091').
--
-- Why. The CRM projects the agency's CIS crm subscription into crm.tenant_entitlement (crm_entitlement_pull,
-- app/cis/entitlement_feed.py): plan core / pro while the subscription is live (trialing, active, past_due), else free.
-- Today nothing refuses a request once the plan is free: an agency whose CRM plan ended keeps every CRM route (the S295
-- audit found the AA prices page and quotes still open). The CIS snapshot carries no "ended at" for a cancelled or
-- unpaid subscription, so the CRM records the moment its projection saw a live plan become free.
--
-- What:
--   1. crm.tenant_entitlement gains crm_lapsed_at timestamptz NULL: when the projection (the code PR) saw the agency's
--      projected live plan (core / pro, projected_at set) become free. NULL = the plan is live, or the agency never had
--      a projected live plan (an agency seeded without a CIS crm subscription, the L1 console's agencies, a row created
--      on its first projection): such an agency never lapses.
--   2. Trigger tenant_entitlement_lapse_clear (BEFORE INSERT OR UPDATE, crm.tenant_entitlement_clear_lapse()): a row
--      whose plan is not free never keeps a lapse (NEW.crm_lapsed_at := NULL). It keeps any writer consistent, old code
--      and the L1 console included, and needs no CHECK (a rollback of the code leaves no row a CHECK would refuse).
--   3. Register crm-091.
--   No backfill: an agency already on free when this applies starts no clock (it may never have had a live plan).
--
-- Behaviour on apply: none. The column is NULL for every agency; nothing reads it until the code PR, which raises
-- readiness to crm-091. The trigger only clears a value nobody has written yet. The setting rows (grace days, renewal
-- message) are crm-092, shipped with their readers in the code PR.
--
-- Class: contract (an ALTER TABLE of an existing table, a function and a trigger; no '-- migrate:' directive). MIG-4:
-- a migration-only PR, applied on Dev by Infra Migration Apply once every job table is idle (root ADR 0017a), then the
-- code PR. No new table (no DM-7.1 row), no personal data (a timestamp per agency), no crm.erase_subject change: the
-- column lives on the entitlement row, erased with it.
--
-- Rollback (a new forward migration, after the code PR is reverted; the old code never reads the column, so the
-- column and the trigger can also simply stay): DROP TRIGGER tenant_entitlement_lapse_clear ON crm.tenant_entitlement;
-- DROP FUNCTION crm.tenant_entitlement_clear_lapse(); ALTER TABLE crm.tenant_entitlement DROP COLUMN crm_lapsed_at
-- (destructive file).
--
-- Runs as crm_owner (the owner of crm.tenant_entitlement), one BEGIN … COMMIT block, no role DDL. Re-runnable (ADD
-- COLUMN IF NOT EXISTS, CREATE OR REPLACE FUNCTION / TRIGGER).

BEGIN;

SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '1min';

-- ── Guard 0: runs as the owner, after crm-090 ────────────────────────────────────────────────────
DO $$
BEGIN
    IF current_user <> 'crm_owner' THEN
        RAISE EXCEPTION 'crm-091: must run as crm_owner (Migration Apply live-owner switch), runs as %', current_user;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM shared.schema_versions WHERE version = 'crm-090') THEN
        RAISE EXCEPTION 'crm-091: crm-090 lands first';
    END IF;
    IF EXISTS (SELECT 1 FROM shared.schema_versions
                WHERE version = 'crm-091' AND description NOT LIKE 'AA-1189 plan lapse:%') THEN
        RAISE EXCEPTION 'crm-091: the key crm-091 is already held by another migration (not AA-1189): renumber one';
    END IF;
END $$;

-- ── 1. When the agency's live CRM plan ended ─────────────────────────────────────────────────────
ALTER TABLE crm.tenant_entitlement ADD COLUMN IF NOT EXISTS crm_lapsed_at timestamptz;
COMMENT ON COLUMN crm.tenant_entitlement.crm_lapsed_at IS
    'AA-1189 D6 (crm-091): when crm_entitlement_pull saw the agency''s projected live CRM plan (core / pro) become '
    'free; NULL while the plan is live or when the agency never had a projected live plan. The agency API refuses the '
    'CRM (403 crm_not_entitled) once crm.plan.lapse_grace_days have passed since. Cleared by '
    'tenant_entitlement_lapse_clear on any plan but free.';

-- ── 2. A plan that is not free never keeps a lapse ───────────────────────────────────────────────
CREATE OR REPLACE FUNCTION crm.tenant_entitlement_clear_lapse() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    IF NEW.plan IS DISTINCT FROM 'free' THEN
        NEW.crm_lapsed_at := NULL;
    END IF;
    RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION crm.tenant_entitlement_clear_lapse() FROM PUBLIC;
COMMENT ON FUNCTION crm.tenant_entitlement_clear_lapse() IS
    'AA-1189 D6 (crm-091): a crm.tenant_entitlement row whose plan is not free never keeps crm_lapsed_at (set to NULL '
    'on insert and update), whoever writes it. Invoker rights.';
CREATE OR REPLACE TRIGGER tenant_entitlement_lapse_clear
    BEFORE INSERT OR UPDATE ON crm.tenant_entitlement
    FOR EACH ROW EXECUTE FUNCTION crm.tenant_entitlement_clear_lapse();

-- ── Post-check ────────────────────────────────────────────────────────────────────────────────────
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM information_schema.columns
                    WHERE table_schema = 'crm' AND table_name = 'tenant_entitlement' AND column_name = 'crm_lapsed_at') THEN
        RAISE EXCEPTION 'crm-091: crm.tenant_entitlement.crm_lapsed_at is missing';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_trigger
                    WHERE tgname = 'tenant_entitlement_lapse_clear' AND tgrelid = 'crm.tenant_entitlement'::regclass) THEN
        RAISE EXCEPTION 'crm-091: the trigger tenant_entitlement_lapse_clear is missing';
    END IF;
    IF pg_catalog.has_function_privilege('public', 'crm.tenant_entitlement_clear_lapse()', 'EXECUTE') THEN
        RAISE EXCEPTION 'crm-091: crm.tenant_entitlement_clear_lapse() is executable by PUBLIC (SEC-4)';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('crm-091', now(), 'AA-1189 plan lapse: crm.tenant_entitlement.crm_lapsed_at (when the agency''s live CRM plan ended; the agency API refuses the CRM after the grace period) + trigger tenant_entitlement_lapse_clear')
ON CONFLICT (version) DO NOTHING;

COMMIT;
