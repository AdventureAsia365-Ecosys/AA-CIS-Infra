-- Migration bk-078: AA-1189 slices D3 + D4 (S299; S295 pricing audit decisions D3 option A and D4) — a quote line
-- names the price list version it was priced from, and the business owner may approve her own partner tier discount
-- or rate card, flagged.
--
-- Owner: AA-Booking (key bk-NNN). AA-CIS-Infra Migration Sync copies it byte for byte to
-- db/migrations/booking/078_hand_price_agency_owner_self.sql and Migration Apply applies it on Dev as bk_owner once
-- every job table is idle (root ADR 0017a). Never run it from a laptop.
--
-- Why: D3 option A makes a published b2b price list version the agency price of a tour that has no component cost
-- basis (no booking.trip_plan_components row): today such a tour cannot be quoted at all. Contract booking.b2b.v1 1.9
-- already specifies QuoteLine.price_version_id and provisional (a line priced from a provisional version is always
-- on request); the stored line must keep both, so the hold and the trip case can tell which list priced it. D4: with
-- three people the strict maker != checker of booking.partner_price_approvals (bk-043 trigger) blocks the business
-- owner's own tier discounts and rate cards; the AA-1158 rule (bk-064) lets her approve her own work, flagged and
-- checked against the CIS marker, and lists it in the audit log's Business-owner self-approvals tab.
--
-- What:
--   1. booking.b2b_quote_lines: price_version_id (FK booking.price_list_versions, NULL = priced from the components or
--      a hotel / service line) and provisional (default false). CHECK b2b_quote_lines_version_chk: a version only on a
--      trip_plan line; provisional only with a version; a provisional line is never available (on_request or
--      sold_out). Partial index on price_version_id (the version's impact read). Existing rows keep NULL / false.
--   2. booking.partner_price_approvals.owner_self_approved (default false). booking.partner_price_maker_checker()
--      (bk-043 body): the approver of a row they created is refused unless the row is flagged; a flagged row whose
--      approver did not create the row is refused too (the flag = a self-approval, nothing else). New trigger
--      partner_price_approvals_owner_self_approval = booking.owner_self_approval_guard('approved_by',
--      'owner_self_approved', 'final') (bk-064): a flagged row needs the approver to carry the CIS business-owner
--      marker. Role booking keeps INSERT, SELECT only (no UPDATE: an approval never changes).
--   3. Pricing policy parameter owner_self_approval_partner_prices_allowed version 1 = true (section security,
--      approver group admin, like the bk-064 switches): the Dev-phase switch of D4, to turn off at prod or at the
--      first paying tenant. The API needs it AND owner_self_approval_allowed on.
--
-- Class: contract (root ADR 0017 d3: new columns with a CHECK, a replaced trigger function, a new trigger, a seed).
-- Migration-only PR first (MIG-4); the code PR raises readiness to bk-078. The running code never names the new
-- columns: its INSERTs take the defaults (NULL, false, false), which every new CHECK and trigger accepts, so nothing
-- changes for it.
-- DM-6.1: no personal data (ids, flags; the policy value conf:commercial). DM-7.1: no new table.
-- Locks: ACCESS EXCLUSIVE, briefly, on b2b_quote_lines (a few hundred rows; the CHECK validates them) and
-- partner_price_approvals (a few rows); SHARE ROW EXCLUSIVE on price_list_versions for the FK; lock_timeout 5s.
-- Never reads shared.v_staff_booking_grant itself (bk_owner has no SELECT on it): the post-checks read the catalog.
-- Re-runnable (the Integration Tests replay every file): ADD COLUMN IF NOT EXISTS, DROP CONSTRAINT IF EXISTS + ADD,
-- CREATE OR REPLACE FUNCTION / TRIGGER, CREATE INDEX IF NOT EXISTS, ON CONFLICT DO NOTHING.
-- Number: owner main max + 1 (bk-077 on main). If it moves, renumber: file name, this header, the checks, the
-- registration, the seed ids (…b78000…) and the tests that name it (git grep '078_' and 'bk-078').
-- Undo (a later bk- file, after the code is reverted): DROP TRIGGER partner_price_approvals_owner_self_approval, put
-- back the bk-043 body of partner_price_maker_checker() (it RAISEs while a flagged approval exists: delete those
-- rows first, DRY RUN), DROP COLUMN owner_self_approved, DROP CONSTRAINT b2b_quote_lines_version_chk, DROP COLUMN
-- price_version_id, provisional (quotes lose which version priced them), DELETE the seed:bk-078 policy events, then
-- the version.

BEGIN;

SET LOCAL lock_timeout = '5s';

DO $$
BEGIN
    IF to_regclass('booking.b2b_quote_lines') IS NULL OR to_regclass('booking.partner_price_approvals') IS NULL
       OR to_regclass('booking.price_list_versions') IS NULL OR to_regclass('booking.pricing_policy') IS NULL
       OR to_regprocedure('booking.owner_self_approval_guard()') IS NULL THEN
        RAISE EXCEPTION 'bk-078: needs bk-019, bk-043, bk-050, bk-054 and bk-064 first';
    END IF;
    IF EXISTS (SELECT 1 FROM shared.schema_versions
                WHERE version = 'bk-078' AND description NOT LIKE 'AA-1189 %') THEN
        RAISE EXCEPTION 'bk-078: the key bk-078 is already held by another migration (not AA-1189): renumber one';
    END IF;
END $$;

-- ── 1. A quote line names the price list version that priced it ─────────────────────────────────────────────────

ALTER TABLE booking.b2b_quote_lines
    ADD COLUMN IF NOT EXISTS price_version_id uuid REFERENCES booking.price_list_versions (id),
    ADD COLUMN IF NOT EXISTS provisional boolean NOT NULL DEFAULT false;

ALTER TABLE booking.b2b_quote_lines DROP CONSTRAINT IF EXISTS b2b_quote_lines_version_chk;
ALTER TABLE booking.b2b_quote_lines ADD CONSTRAINT b2b_quote_lines_version_chk CHECK (
    (price_version_id IS NULL OR component_kind = 'trip_plan')
    AND (NOT provisional OR (price_version_id IS NOT NULL AND availability <> 'available')));

CREATE INDEX IF NOT EXISTS b2b_quote_lines_price_version_idx
    ON booking.b2b_quote_lines (price_version_id) WHERE price_version_id IS NOT NULL;

COMMENT ON COLUMN booking.b2b_quote_lines.price_version_id IS
    'bk-078 (AA-1189 D3, contract booking.b2b.v1 1.9): the published price list version this trip_plan line was '
    'priced from (a tour without component cost basis: its hand b2b price is the agency price in the version''s '
    'window); NULL when the components and supplier rates priced it, and on a hotel_room or service line. Hashed.';
COMMENT ON COLUMN booking.b2b_quote_lines.provisional IS
    'bk-078 (AA-1189 D3, contract 1.9): the line was priced from a provisional version (source provisional: the '
    'supplier''s new rates are not in yet); such a line is never available (AA confirms it by hand). Hashed.';

-- ── 2. The business owner may approve her own partner tier discount or rate card, flagged ──────────────────────

ALTER TABLE booking.partner_price_approvals
    ADD COLUMN IF NOT EXISTS owner_self_approved boolean NOT NULL DEFAULT false;
COMMENT ON COLUMN booking.partner_price_approvals.owner_self_approved IS
    'bk-078 (AA-1189 D4, AA-1158 rule): the business owner approved a tier discount or rate card she created '
    '(checked against the CIS marker by booking.owner_self_approval_guard; the policy switches are checked by the '
    'API). Never changes (no UPDATE grant).';

CREATE OR REPLACE FUNCTION booking.partner_price_maker_checker() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path = pg_catalog
AS $$
DECLARE
    v_maker TEXT;
BEGIN
    IF NEW.entity_type = 'partner_tier_discount' THEN
        SELECT d.created_by INTO v_maker FROM booking.partner_tier_discounts d WHERE d.id = NEW.partner_tier_discount_id;
    ELSE
        SELECT c.created_by INTO v_maker FROM booking.partner_rate_cards c WHERE c.id = NEW.partner_rate_card_id;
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
    'bk-043 + bk-078 (AA-1189 D4): refuses a partner_price_approvals row whose approver created the approved tier '
    'discount / rate card, unless it is flagged owner_self_approved (then the approver must be the creator; '
    'partner_price_approvals_owner_self_approval checks the business-owner marker).';

CREATE OR REPLACE TRIGGER partner_price_approvals_owner_self_approval
    BEFORE INSERT OR UPDATE ON booking.partner_price_approvals
    FOR EACH ROW EXECUTE FUNCTION booking.owner_self_approval_guard('approved_by', 'owner_self_approved', 'final');

-- ── 3. The Dev-phase switch (Pricing > Policy, section security, approver group admin) ──────────────────────────

INSERT INTO booking.pricing_policy (id, param_key, version_no, value, unit, effective_from, reason, created_by)
VALUES
    ('00000000-0000-4000-8000-0000b7800000', 'owner_self_approval_partner_prices_allowed', 1, 'true'::jsonb, NULL,
     DATE '2026-01-01',
     'S295 pricing decision D4: in the Dev phase the business owner may approve her own agency tier discounts and '
     'rate cards, flagged; revisit at prod or the first paying tenant.',
     'seed:bk-078')
ON CONFLICT DO NOTHING;

INSERT INTO booking.pricing_policy_events (id, policy_id, maker, event, actor)
SELECT (substr(p.id::text, 1, 35) || '1')::uuid, p.id, p.created_by, 'submitted', p.created_by
FROM booking.pricing_policy p
WHERE p.created_by = 'seed:bk-078' AND p.version_no = 1
ON CONFLICT DO NOTHING;

INSERT INTO booking.pricing_policy_events (id, policy_id, maker, event, actor)
SELECT (substr(p.id::text, 1, 35) || '2')::uuid, p.id, p.created_by, 'approved',
       'tech lead S299 (S295 pricing decision D4, Dev phase)'
FROM booking.pricing_policy p
WHERE p.created_by = 'seed:bk-078' AND p.version_no = 1
ON CONFLICT DO NOTHING;

-- ── Post-checks: what this file promises (catalog only; never the CIS view) ─────────────────────────────────────

DO $$
DECLARE
    n integer;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_constraint c
                    WHERE c.conrelid = 'booking.b2b_quote_lines'::regclass
                      AND c.conname = 'b2b_quote_lines_version_chk' AND c.contype = 'c' AND c.convalidated) THEN
        RAISE EXCEPTION 'bk-078: CHECK b2b_quote_lines_version_chk is missing';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_trigger t
                    WHERE t.tgrelid = 'booking.partner_price_approvals'::regclass
                      AND t.tgname = 'partner_price_approvals_owner_self_approval' AND NOT t.tgisinternal
                      AND t.tgenabled = 'O')
       OR NOT EXISTS (SELECT 1 FROM pg_trigger t
                       WHERE t.tgrelid = 'booking.partner_price_approvals'::regclass
                         AND t.tgname = 'partner_price_approvals_maker_checker' AND NOT t.tgisinternal
                         AND t.tgenabled = 'O') THEN
        RAISE EXCEPTION 'bk-078: a partner_price_approvals trigger is missing or disabled';
    END IF;
    IF NOT has_column_privilege('booking', 'booking.b2b_quote_lines', 'price_version_id', 'INSERT')
       OR NOT has_column_privilege('booking', 'booking.b2b_quote_lines', 'provisional', 'INSERT')
       OR NOT has_column_privilege('booking', 'booking.partner_price_approvals', 'owner_self_approved', 'INSERT')
       OR has_column_privilege('booking', 'booking.partner_price_approvals', 'owner_self_approved', 'UPDATE')
       OR has_table_privilege('booking', 'booking.partner_price_approvals', 'DELETE') THEN
        RAISE EXCEPTION 'bk-078: role booking grants differ from this file';
    END IF;
    SELECT count(*) INTO n
    FROM booking.pricing_policy p
    JOIN booking.pricing_policy_events a ON a.policy_id = p.id AND a.event = 'approved'
    WHERE p.version_no = 1 AND p.param_key = 'owner_self_approval_partner_prices_allowed';
    IF n <> 1 THEN
        RAISE EXCEPTION 'bk-078: % of the 1 seeded parameter has an approved version 1', n
            USING HINT = 'The key already had a version 1 made by someone else; the seed must not overwrite it.';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('bk-078', now(), 'AA-1189 D3 + D4: b2b_quote_lines.price_version_id + provisional (a tour without component cost basis is priced from its published b2b version), partner_price_approvals.owner_self_approved (business-owner self-approval, checked against the CIS marker) and the switch owner_self_approval_partner_prices_allowed')
ON CONFLICT (version) DO NOTHING;

COMMIT;
