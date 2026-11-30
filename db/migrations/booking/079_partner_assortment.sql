-- Migration bk-079: AA-1189 slice D2 (S299; S295 pricing audit decision D2) — the per-agency assortment: which AA tours
-- an agency sees and sells. Default every tour; allow or deny by country or by tour, an allow-list mode, each change
-- approved by a second person (or the business owner herself, flagged, per D4), and the contract view CIS reads so the
-- Content studio shows the same assortment (contract booking.assortment.v1).
--
-- Owner: AA-Booking (key bk-NNN). AA-CIS-Infra Migration Sync copies it byte for byte to
-- db/migrations/booking/079_partner_assortment.sql and Migration Apply applies it on Dev as bk_owner once every job
-- table is idle (root ADR 0017a). Never run it from a laptop.
--
-- Why: ADR 0019 b15 (one net per tour per season, tier discounts) gave AA no way to choose which tours an agency may
-- sell; the business owner asked to choose actively per agency (S295 R1 + R2, decision D2: default all, allow / deny
-- by country or tour, maker-checker, root ADR 0019 b15 amended S299). Booking already owns the agency's commercial
-- terms (tier, rate cards, the B2B tariff), so the assortment is Booking data with ONE rule (app.b2b.assortment):
-- Booking filters its products, tariff and quotes with it, and CIS reads the same rows through a contract view to
-- filter the Content studio (no cross-schema write, no copy).
--
-- What:
--   1. booking.partner_assortment_rules: append-only rule rows of one partner. scope 'mode' (effect 'all' = every
--      tour unless denied, the default without a row; 'allow_list' = only the allowed countries / tours), scope
--      'country' (country_code ISO 3166-1 alpha-2) or 'trip_plan' (one tour) with effect 'allow', 'deny' or
--      'inherit' ('inherit' removes the rule of that scope: back to the level above). In force once approved; per
--      partner and scope key the approved row created last wins. Rule order: a tour rule beats a country rule, a
--      country rule beats the mode.
--   2. booking.partner_price_approvals.partner_assortment_rule_id (FK, unique) and the entity type
--      'partner_assortment_rule' (CHECK partner_price_approvals_entity_chk replaced, one more branch). The bk-043 /
--      bk-078 maker-checker function reads the rule's maker too (same rules: the maker cannot approve unless the
--      approval is flagged owner_self_approved, which the bk-078 guard checks against the CIS business-owner marker).
--   3. booking.v_tenant_assortment_v1 (security_barrier; contract booking.assortment.v1, root docs/contracts): the
--      rules in force of every partner that is restricted (allow-list mode, or at least one allow / deny rule), one
--      row per rule (tenant_id, mode, scope, country_code, source_system, source_id, effect, approved_at); an
--      allow-list partner with no rule has one row with scope NULL. A tenant with no row sees every tour. SELECT to
--      booking and to cis_app (USAGE on schema booking repeated, held since bk-017); mirrored in AA-CIS-Infra
--      db/owners.yaml booking.consumer_grants (expected_from bk-079). No staff identity, note or price.
--
-- Class: contract (root ADR 0017 d3: a replaced CHECK and trigger function on an existing table, a new cross-owner
-- grant). Migration-only PR first (MIG-4); the Booking code PR raises readiness to bk-079. The running code never names
-- the new table or column, and its approval INSERTs leave partner_assortment_rule_id NULL, which the new CHECK accepts.
-- The CIS reader is fail soft on 42P01 / 42501 (view not there or no grant: no restriction), so CIS may ship before.
-- DM-6.1: no personal data (ids, codes, the staff cis_user_id of the maker like bk-043; note conf:commercial).
-- DM-7.1: one new table, row in root docs/architecture/data-standards/02-data-management.md Part B §7 (kept, append-only
-- commercial terms, with the bk-043 partner price tables), merged before the Infra copy.
-- Locks: ACCESS EXCLUSIVE, briefly, on partner_price_approvals (a few rows; the CHECK validates them); SHARE ROW
-- EXCLUSIVE on b2b_partners and trip_plans for the new FKs; lock_timeout 5s.
-- Re-runnable (the Integration Tests replay every file): IF NOT EXISTS, DROP CONSTRAINT IF EXISTS + ADD, CREATE OR
-- REPLACE FUNCTION / VIEW, repeatable grants.
-- Number: owner main max (bk-078) + 1. If it moves, renumber: file name, this header, the guard, the checks, the
-- registration, the tests that name it and CONTEXT.md (git grep '079_' and 'bk-079').
-- Undo (a later bk- file, after the code and the CIS reader are reverted): REVOKE SELECT ON
-- booking.v_tenant_assortment_v1 FROM cis_app, DROP VIEW; DELETE the partner_assortment_rule approvals (DRY RUN), put
-- back the bk-043 entity CHECK and the bk-078 function body, DROP COLUMN partner_assortment_rule_id; DROP TABLE
-- booking.partner_assortment_rules (every agency sees every tour again).

BEGIN;

SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '1min';

DO $$
BEGIN
    IF current_user <> 'bk_owner' THEN
        RAISE EXCEPTION 'bk-079: expected to run as bk_owner (live owner of schema booking), running as %', current_user;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'cis_app') THEN
        RAISE EXCEPTION 'bk-079: role cis_app is missing (AA-CIS-Infra roles/001, rl-001)';
    END IF;
    IF to_regclass('booking.partner_price_approvals') IS NULL OR to_regclass('booking.b2b_partners') IS NULL
       OR to_regclass('booking.trip_plans') IS NULL THEN
        RAISE EXCEPTION 'bk-079: needs bk-009, bk-019, bk-043 and bk-078 first';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'booking'
                    AND table_name = 'partner_price_approvals' AND column_name = 'owner_self_approved') THEN
        RAISE EXCEPTION 'bk-079: needs bk-078 (partner_price_approvals.owner_self_approved) first';
    END IF;
    IF EXISTS (SELECT 1 FROM shared.schema_versions
                WHERE version = 'bk-079' AND description NOT LIKE 'AA-1189 D2%') THEN
        RAISE EXCEPTION 'bk-079: the key bk-079 is already held by another migration (not AA-1189 D2): renumber one';
    END IF;
END $$;

-- ── 1. The rule rows (append-only) ──────────────────────────────────────────────────────────────────────────────

CREATE TABLE IF NOT EXISTS booking.partner_assortment_rules (
    id            UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    partner_id    UUID NOT NULL REFERENCES booking.b2b_partners (id),
    scope         TEXT NOT NULL,
    country_code  CHAR(2),
    trip_plan_id  UUID REFERENCES booking.trip_plans (id),
    effect        TEXT NOT NULL,
    note          TEXT,
    created_by    TEXT,
    created_at    TIMESTAMPTZ NOT NULL DEFAULT now(),

    CONSTRAINT partner_assortment_rules_shape_chk CHECK (
        (scope = 'mode' AND country_code IS NULL AND trip_plan_id IS NULL AND effect IN ('all', 'allow_list'))
        OR (scope = 'country' AND country_code IS NOT NULL AND trip_plan_id IS NULL
            AND effect IN ('allow', 'deny', 'inherit'))
        OR (scope = 'trip_plan' AND trip_plan_id IS NOT NULL AND country_code IS NULL
            AND effect IN ('allow', 'deny', 'inherit'))),
    CONSTRAINT partner_assortment_rules_country_chk CHECK (country_code IS NULL OR country_code ~ '^[A-Z]{2}$'),
    CONSTRAINT partner_assortment_rules_note_chk CHECK (note IS NULL OR length(note) <= 500),
    CONSTRAINT partner_assortment_rules_by_chk CHECK (
        created_by IS NULL OR length(btrim(created_by)) BETWEEN 1 AND 128)
);
CREATE INDEX IF NOT EXISTS partner_assortment_rules_partner_idx
    ON booking.partner_assortment_rules (partner_id, scope, created_at DESC);
COMMENT ON TABLE booking.partner_assortment_rules IS
    'bk-079 (AA-1189 D2, root ADR 0019 b15 amended S299): the per-agency assortment, append-only rule rows of one '
    'B2B partner. scope mode (all | allow_list), country (ISO-2) or trip_plan (one tour), effect allow | deny | '
    'inherit (inherit removes the rule of that scope). In force once approved (partner_price_approvals); per partner '
    'and scope key the approved row created last wins. A tour rule beats a country rule, a country rule the mode; no '
    'row = every tour. Read by app.b2b.assortment and, through booking.v_tenant_assortment_v1, by CIS.';
COMMENT ON COLUMN booking.partner_assortment_rules.scope IS
    'conf:commercial; bk-079: mode (the default for tours no rule names), country or trip_plan.';
COMMENT ON COLUMN booking.partner_assortment_rules.country_code IS
    'conf:commercial; bk-079: ISO 3166-1 alpha-2 of a country rule (the tour''s catalog country, catalog.v_country).';
COMMENT ON COLUMN booking.partner_assortment_rules.trip_plan_id IS
    'conf:commercial; bk-079: the trip plan (one AA tour) of a tour rule.';
COMMENT ON COLUMN booking.partner_assortment_rules.effect IS
    'conf:commercial; bk-079: mode all | allow_list; country / trip_plan allow | deny | inherit.';
COMMENT ON COLUMN booking.partner_assortment_rules.note IS 'conf:commercial; bk-079: why the change (staff note).';
COMMENT ON COLUMN booking.partner_assortment_rules.created_by IS 'bk-079: staff cis_user_id (the maker).';

-- ── 2. Approvals: one more entity type on the bk-043 table ──────────────────────────────────────────────────────

ALTER TABLE booking.partner_price_approvals
    ADD COLUMN IF NOT EXISTS partner_assortment_rule_id UUID REFERENCES booking.partner_assortment_rules (id);
CREATE UNIQUE INDEX IF NOT EXISTS partner_price_approvals_assortment_uq
    ON booking.partner_price_approvals (partner_assortment_rule_id);
COMMENT ON COLUMN booking.partner_price_approvals.partner_assortment_rule_id IS
    'bk-079 (AA-1189 D2): the approved assortment rule (entity_type partner_assortment_rule).';

ALTER TABLE booking.partner_price_approvals DROP CONSTRAINT IF EXISTS partner_price_approvals_entity_chk;
ALTER TABLE booking.partner_price_approvals ADD CONSTRAINT partner_price_approvals_entity_chk CHECK (
    (entity_type = 'partner_tier_discount' AND partner_tier_discount_id IS NOT NULL
        AND partner_rate_card_id IS NULL AND partner_assortment_rule_id IS NULL)
    OR (entity_type = 'partner_rate_card' AND partner_rate_card_id IS NOT NULL
        AND partner_tier_discount_id IS NULL AND partner_assortment_rule_id IS NULL)
    OR (entity_type = 'partner_assortment_rule' AND partner_assortment_rule_id IS NOT NULL
        AND partner_tier_discount_id IS NULL AND partner_rate_card_id IS NULL));

CREATE OR REPLACE FUNCTION booking.partner_price_maker_checker() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path = pg_catalog
AS $$
DECLARE
    v_maker TEXT;
BEGIN
    IF NEW.entity_type = 'partner_tier_discount' THEN
        SELECT d.created_by INTO v_maker FROM booking.partner_tier_discounts d WHERE d.id = NEW.partner_tier_discount_id;
    ELSIF NEW.entity_type = 'partner_rate_card' THEN
        SELECT c.created_by INTO v_maker FROM booking.partner_rate_cards c WHERE c.id = NEW.partner_rate_card_id;
    ELSE
        SELECT r.created_by INTO v_maker
        FROM booking.partner_assortment_rules r WHERE r.id = NEW.partner_assortment_rule_id;
    END IF;
    IF coalesce(NEW.owner_self_approved, false) THEN
        IF v_maker IS NULL OR v_maker IS DISTINCT FROM NEW.approved_by THEN
            RAISE EXCEPTION 'a % approval is flagged owner_self_approved but its approver did not create the row',
                NEW.entity_type USING ERRCODE = 'check_violation';
        END IF;
    ELSIF v_maker IS NOT NULL AND v_maker = NEW.approved_by THEN
        RAISE EXCEPTION 'the creator of a % row cannot approve it (maker-checker)', NEW.entity_type
            USING ERRCODE = 'check_violation';
    END IF;
    RETURN NEW;
END $$;
COMMENT ON FUNCTION booking.partner_price_maker_checker() IS
    'bk-043 + bk-078 + bk-079 (AA-1189 D2 / D4): refuses a partner_price_approvals row whose approver created the '
    'approved tier discount / rate card / assortment rule, unless it is flagged owner_self_approved (then the approver '
    'must be the creator; partner_price_approvals_owner_self_approval checks the business-owner marker).';

-- ── 3. The contract view for CIS (booking.assortment.v1) ───────────────────────────────────────────────────────

CREATE OR REPLACE VIEW booking.v_tenant_assortment_v1 WITH (security_barrier = true) AS
WITH in_force AS (
    SELECT DISTINCT ON (r.partner_id, r.scope, coalesce(r.country_code, ''), coalesce(r.trip_plan_id::text, ''))
           r.id, r.partner_id, r.scope, r.country_code, r.trip_plan_id, r.effect, a.approved_at
      FROM booking.partner_assortment_rules r
      JOIN booking.partner_price_approvals a ON a.partner_assortment_rule_id = r.id
     ORDER BY r.partner_id, r.scope, coalesce(r.country_code, ''), coalesce(r.trip_plan_id::text, ''),
              r.created_at DESC, r.id DESC
), modes AS (
    SELECT f.partner_id, f.effect AS mode, f.approved_at FROM in_force f WHERE f.scope = 'mode'
), rules AS (
    SELECT f.* FROM in_force f WHERE f.scope <> 'mode' AND f.effect <> 'inherit'
)
SELECT p.tenant_id,
       coalesce(m.mode, 'all') AS mode,
       r.scope,
       r.country_code::text AS country_code,
       tp.source_system,
       tp.source_id,
       r.effect,
       coalesce(r.approved_at, m.approved_at) AS approved_at
  FROM booking.b2b_partners p
  LEFT JOIN modes m ON m.partner_id = p.id
  LEFT JOIN rules r ON r.partner_id = p.id
  LEFT JOIN booking.trip_plans tp ON tp.id = r.trip_plan_id
 WHERE r.id IS NOT NULL OR m.mode = 'allow_list';
COMMENT ON VIEW booking.v_tenant_assortment_v1 IS
    'bk-079 (AA-1189 D2), contract booking.assortment.v1: the per-agency assortment rules in force of every '
    'restricted B2B partner (allow-list mode or at least one allow / deny rule), one row per rule; an allow-list '
    'partner with no rule has one row with scope NULL. A tenant with no row sees every tour. Rule: a tour rule '
    '(source_id) beats a country rule (country_code), a country rule beats the mode. SELECT to cis_app (the Content '
    'studio filters its catalog with it). No staff identity, note or price. Columns append-only.';

REVOKE INSERT, UPDATE, DELETE ON booking.v_tenant_assortment_v1 FROM booking;
GRANT SELECT ON booking.v_tenant_assortment_v1 TO booking;
GRANT USAGE ON SCHEMA booking TO cis_app;
GRANT SELECT ON booking.v_tenant_assortment_v1 TO cis_app;

-- ── Grants (the rule table is append-only for the app) ──────────────────────────────────────────────────────────

GRANT SELECT, INSERT ON booking.partner_assortment_rules TO booking;
REVOKE UPDATE, DELETE, TRUNCATE ON booking.partner_assortment_rules FROM booking;

-- ── Post-checks ─────────────────────────────────────────────────────────────────────────────────────────────────

DO $$
BEGIN
    IF has_table_privilege('booking', 'booking.partner_assortment_rules', 'UPDATE')
       OR has_table_privilege('booking', 'booking.partner_assortment_rules', 'DELETE')
       OR NOT has_table_privilege('booking', 'booking.partner_assortment_rules', 'INSERT')
       OR NOT has_column_privilege('booking', 'booking.partner_price_approvals', 'partner_assortment_rule_id', 'INSERT')
       OR has_table_privilege('booking', 'booking.partner_price_approvals', 'UPDATE')
       OR has_table_privilege('booking', 'booking.partner_price_approvals', 'DELETE') THEN
        RAISE EXCEPTION 'bk-079: role booking grants differ from this file';
    END IF;
    IF NOT has_table_privilege('cis_app', 'booking.v_tenant_assortment_v1', 'SELECT')
       OR has_table_privilege('cis_app', 'booking.v_tenant_assortment_v1', 'INSERT')
       OR has_table_privilege('cis_app', 'booking.partner_assortment_rules', 'SELECT') THEN
        RAISE EXCEPTION 'bk-079: cis_app grants differ from this file (the view only, read only)';
    END IF;
    IF (SELECT count(*) FROM information_schema.columns
         WHERE table_schema = 'booking' AND table_name = 'v_tenant_assortment_v1') <> 8 THEN
        RAISE EXCEPTION 'bk-079: booking.v_tenant_assortment_v1 does not have exactly the eight contract columns';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_trigger t
                    WHERE t.tgrelid = 'booking.partner_price_approvals'::regclass
                      AND t.tgname = 'partner_price_approvals_maker_checker' AND NOT t.tgisinternal
                      AND t.tgenabled = 'O') THEN
        RAISE EXCEPTION 'bk-079: the partner_price_approvals maker-checker trigger is missing or disabled';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('bk-079', now(), 'AA-1189 D2: per-agency assortment (partner_assortment_rules: mode all | allow_list, allow / deny by country or tour, approved through partner_price_approvals maker-checker) and the CIS contract view booking.v_tenant_assortment_v1 (booking.assortment.v1)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
