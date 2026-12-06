-- Migration bk-087: AA-1355 (S306; root ADR 0024 "contract-driven B2B policies", slice "DMC commercial rules") — the
-- commercial rules each DMC contract may set over the AA defaults of Pricing > Policy, and the rules a supplier request
-- was sent under.
--
-- Owner: AA-Booking (key bk-NNN). AA-CIS-Infra Migration Sync copies it byte for byte to
-- db/migrations/booking/087_dmc_commercial_rules.sql and Migration Apply applies it on Dev as bk_owner once every job
-- table is idle (root ADR 0017a). Never run it from a laptop.
--
-- Why: the tech lead asked (S305, 05/12/2026) that the B2B business rules live in the contract of each DMC and each
-- agency, with Pricing > Policy holding only the defaults (ADR 0024 decisions 1 to 3, 7e, 8, 12). Today every rule is
-- global: one answer time for every supplier request, auto-accept on a full confirmation for every DMC, no record of how
-- long a DMC holds a price it confirmed, and no DMC surcharge clause. ADR 0024 decision 3: DMC rules are nullable
-- typed columns on booking.supplier_contract_terms, written while the contract is a draft and published by a second
-- person (the bk-008 / bk-060 maker-checker); NULL = "use the AA default". Decision 5: a decision keeps the rules it
-- was made under, so a supplier request records them when it is sent.
--
-- What:
--   1. booking.supplier_contract_terms gains five nullable columns (CHECK supplier_contract_terms_rules_chk):
--        request_answer_hours      1-720   hours the DMC has to answer a booking request (AA default:
--                                          supplier_request_answer_hours)
--        auto_accept_full_confirm  boolean a line is accepted with no staff step when this DMC confirms every item
--                                          (AA default: b2b_auto_accept_full_confirm, seeded true below)
--        price_hold_hours          1-720   how long the DMC holds a new net it confirmed (ADR 0024 decision 12; no AA
--                                          default: a DMC that states none is flagged, one below the policy
--                                          b2b_hold_after_price_change_hours is warned)
--        surcharge_notice_days     0-365   the DMC's surcharge notice to AA after confirmation (AA default:
--                                          surcharge_notice_days; stored, not enforced, like the agency clause)
--        surcharge_free_cancel_pct >0-100  above this surcharge AA may cancel the DMC free of charge (AA default:
--                                          surcharge_free_cancel_pct; stored, not enforced)
--      The DMC bounds are wider than the agency-side policy bounds (notice >= 20, free cancel <= 8): they record what
--      the DMC signed, and the back-to-back warnings (decision 8) need a DMC value outside the agency range to show.
--      The bk-060 guard (supplier_contract_terms_guard) already fixes every column once the contract is published.
--   2. booking.supplier_requests.terms_basis (nullable jsonb object): the DMC rules resolved when the request was sent,
--      {"contract_id": <uuid|null>, "rules": {<key>: {"value", "source": contract | default | not_stated}}}. Fixed
--      after the insert: booking.supplier_requests_guard() is replaced with the bk-081 body plus terms_basis in the
--      "what a supplier request asked is fixed" list. Requests sent before the code PR keep NULL (= the AA defaults
--      of their time; the code reads NULL as "auto-accept on", today's behaviour).
--   3. Pricing policy parameters, version 1 approved (Pricing > Policy, pricing group, maker-checker):
--        b2b_auto_accept_full_confirm       true  (tech lead decision 2 of 05/12/2026, approval-UX advisory S305)
--        b2b_hold_after_price_change_hours  48    (tech lead decision 3 of 05/12/2026; the hold itself is a later
--                                                  slice, the DMC contract warnings compare the DMC price hold with it)
--
-- Class: contract (root ADR 0017 d3: ADD COLUMNs + a CHECK on two existing tables, a replaced trigger function, config
-- rows into booking.pricing_policy). Migration-only PR first (MIG-4); the code PR raises readiness to bk-087. The
-- running code never names the new columns (its terms upsert lists its own six columns, so a re-save keeps the new
-- ones NULL), never writes terms_basis, and app.pricing.policy_values ignores a key the code does not know, so nothing
-- changes until the code PR.
-- DM-6.1: no personal data (hour / day counts, a %, a flag, contract ids); the new columns are conf:commercial (DMC
-- terms are never shown to an agency, data standards DM-6.11). DM-7.1: no new table.
-- Locks: ACCESS EXCLUSIVE, briefly, on booking.supplier_contract_terms and booking.supplier_requests (nullable ADD
-- COLUMNs, no rewrite; the CHECKs validate a few rows). lock_timeout 5s.
-- Re-runnable (the Integration Tests replay every file): ADD COLUMN IF NOT EXISTS, DROP CONSTRAINT IF EXISTS + ADD,
-- CREATE OR REPLACE FUNCTION, ON CONFLICT DO NOTHING.
-- Number: owner main max + 1 (bk-086 is AA-1362). If it moves, renumber: file name, this header, the guard, the ids
-- (...b87...), the post-check, the registration, the tests that name it and CONTEXT.md (git grep '087_' and 'bk-087').
-- Undo (a later bk- file run as bk_owner, after the code is reverted): restore the bk-081 body of
-- booking.supplier_requests_guard(), DROP COLUMN supplier_requests.terms_basis, DROP CONSTRAINT
-- supplier_contract_terms_rules_chk and the five columns (published contracts' values are lost: export them first);
-- the two policy keys stay as unread history.

BEGIN;

SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '1min';

DO $$
BEGIN
    IF current_user <> 'bk_owner' THEN
        RAISE EXCEPTION 'bk-087: expected to run as bk_owner (live owner of schema booking), running as %', current_user;
    END IF;
    IF to_regclass('booking.supplier_contract_terms') IS NULL OR to_regclass('booking.supplier_requests') IS NULL
       OR to_regclass('booking.pricing_policy') IS NULL THEN
        RAISE EXCEPTION 'bk-087: needs bk-050 (pricing policy), bk-060 (contract terms) and bk-081 (supplier requests) first';
    END IF;
    IF EXISTS (SELECT 1 FROM shared.schema_versions
                WHERE version = 'bk-087' AND description NOT LIKE 'AA-1355:%') THEN
        RAISE EXCEPTION 'bk-087: the key bk-087 is already held by another migration (not AA-1355): renumber one';
    END IF;
END $$;

-- ── 1. The DMC commercial rules on the contract terms ────────────────────────────────────────────────────────────

ALTER TABLE booking.supplier_contract_terms ADD COLUMN IF NOT EXISTS request_answer_hours smallint;
ALTER TABLE booking.supplier_contract_terms ADD COLUMN IF NOT EXISTS auto_accept_full_confirm boolean;
ALTER TABLE booking.supplier_contract_terms ADD COLUMN IF NOT EXISTS price_hold_hours smallint;
ALTER TABLE booking.supplier_contract_terms ADD COLUMN IF NOT EXISTS surcharge_notice_days smallint;
ALTER TABLE booking.supplier_contract_terms ADD COLUMN IF NOT EXISTS surcharge_free_cancel_pct numeric(5, 2);

ALTER TABLE booking.supplier_contract_terms DROP CONSTRAINT IF EXISTS supplier_contract_terms_rules_chk;
ALTER TABLE booking.supplier_contract_terms ADD CONSTRAINT supplier_contract_terms_rules_chk CHECK (
    (request_answer_hours IS NULL OR request_answer_hours BETWEEN 1 AND 720)
    AND (price_hold_hours IS NULL OR price_hold_hours BETWEEN 1 AND 720)
    AND (surcharge_notice_days IS NULL OR surcharge_notice_days BETWEEN 0 AND 365)
    AND (surcharge_free_cancel_pct IS NULL OR (surcharge_free_cancel_pct > 0 AND surcharge_free_cancel_pct <= 100)));

COMMENT ON COLUMN booking.supplier_contract_terms.request_answer_hours IS
    'conf:commercial; bk-087 (ADR 0024): hours this DMC has to answer a booking request; NULL = the AA default '
    '(Pricing > Policy supplier_request_answer_hours). Copied onto each request when it is sent.';
COMMENT ON COLUMN booking.supplier_contract_terms.auto_accept_full_confirm IS
    'conf:commercial; bk-087 (ADR 0024 decision 7e): false = a line this DMC confirms in full still waits for a staff '
    'accept; NULL = the AA default (b2b_auto_accept_full_confirm).';
COMMENT ON COLUMN booking.supplier_contract_terms.price_hold_hours IS
    'conf:commercial; bk-087 (ADR 0024 decision 12): how long this DMC holds a new net it confirmed; NULL = not '
    'stated (no AA default: staff are warned, the DMC is asked).';
COMMENT ON COLUMN booking.supplier_contract_terms.surcharge_notice_days IS
    'conf:commercial; bk-087 (ADR 0024 decision 7f): days before the service the DMC must announce a surcharge to AA; '
    'NULL = the AA default (surcharge_notice_days). Stored, not enforced yet.';
COMMENT ON COLUMN booking.supplier_contract_terms.surcharge_free_cancel_pct IS
    'conf:commercial; bk-087 (ADR 0024 decision 7f): above this surcharge % AA may cancel the DMC free of charge; '
    'NULL = the AA default (surcharge_free_cancel_pct). Stored, not enforced yet.';

-- ── 2. The rules a supplier request was sent under ───────────────────────────────────────────────────────────────

ALTER TABLE booking.supplier_requests ADD COLUMN IF NOT EXISTS terms_basis jsonb;

ALTER TABLE booking.supplier_requests DROP CONSTRAINT IF EXISTS supplier_requests_terms_basis_chk;
ALTER TABLE booking.supplier_requests ADD CONSTRAINT supplier_requests_terms_basis_chk
    CHECK (terms_basis IS NULL OR jsonb_typeof(terms_basis) = 'object');

COMMENT ON COLUMN booking.supplier_requests.terms_basis IS
    'conf:commercial; bk-087 (ADR 0024 decision 5): the DMC rules resolved when the request was sent '
    '({contract_id, rules: {key: {value, source}}}), source contract | default | not_stated; staff only, fixed. NULL '
    'on requests sent before bk-087.';

CREATE OR REPLACE FUNCTION booking.supplier_requests_guard() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path = pg_catalog
AS $$
BEGIN
    IF TG_OP = 'INSERT' THEN
        IF NEW.status <> 'open' OR NEW.reminder_count <> 0 THEN
            RAISE EXCEPTION 'a supplier request starts open with no reminder' USING ERRCODE = 'check_violation';
        END IF;
        RETURN NEW;
    END IF;
    IF NEW.code IS DISTINCT FROM OLD.code OR NEW.partner_id IS DISTINCT FROM OLD.partner_id
       OR NEW.proposal_ref IS DISTINCT FROM OLD.proposal_ref OR NEW.supplier_id IS DISTINCT FROM OLD.supplier_id
       OR NEW.fingerprint IS DISTINCT FROM OLD.fingerprint OR NEW.first_quote_id IS DISTINCT FROM OLD.first_quote_id
       OR NEW.sent_at IS DISTINCT FROM OLD.sent_at OR NEW.due_at IS DISTINCT FROM OLD.due_at
       OR NEW.answer_hours IS DISTINCT FROM OLD.answer_hours OR NEW.created_by IS DISTINCT FROM OLD.created_by
       OR NEW.terms_basis IS DISTINCT FROM OLD.terms_basis THEN
        RAISE EXCEPTION 'what a supplier request asked is fixed' USING ERRCODE = 'check_violation';
    END IF;
    IF NEW.reminder_count < OLD.reminder_count THEN
        RAISE EXCEPTION 'a supplier request reminder count never goes down' USING ERRCODE = 'check_violation';
    END IF;
    IF OLD.status <> NEW.status THEN
        IF NOT (OLD.status = 'open' AND NEW.status IN ('confirmed', 'confirmed_new_net', 'declined', 'cancelled')
                OR OLD.status IN ('confirmed', 'confirmed_new_net') AND NEW.status = 'cancelled') THEN
            RAISE EXCEPTION 'a supplier request cannot move from % to %', OLD.status, NEW.status
                USING ERRCODE = 'check_violation';
        END IF;
    ELSIF OLD.status <> 'open' AND (NEW.reminder_count <> OLD.reminder_count
                                    OR NEW.next_reminder_at IS DISTINCT FROM OLD.next_reminder_at) THEN
        RAISE EXCEPTION 'an answered or cancelled supplier request is not reminded' USING ERRCODE = 'check_violation';
    END IF;
    IF OLD.status <> 'open' AND (NEW.answered_at IS DISTINCT FROM OLD.answered_at
                                 OR NEW.answered_by IS DISTINCT FROM OLD.answered_by
                                 OR NEW.supplier_ref IS DISTINCT FROM OLD.supplier_ref
                                 OR NEW.new_net_amount IS DISTINCT FROM OLD.new_net_amount
                                 OR NEW.new_net_currency IS DISTINCT FROM OLD.new_net_currency
                                 OR NEW.decline_code IS DISTINCT FROM OLD.decline_code) THEN
        RAISE EXCEPTION 'the answer of a supplier request is fixed' USING ERRCODE = 'check_violation';
    END IF;
    RETURN NEW;
END
$$;

COMMENT ON FUNCTION booking.supplier_requests_guard() IS
    'bk-081 (AA-1357), bk-087 (ADR 0024: terms_basis fixed too): a supplier request starts open, is answered once, may then be cancelled (not when declined), never moves back; what it asked, the rules it was sent under and its answer are fixed.';

-- ── 3. The two AA defaults, version 1 ────────────────────────────────────────────────────────────────────────────

INSERT INTO booking.pricing_policy (id, param_key, version_no, value, unit, effective_from, reason, created_by)
VALUES
    ('00000000-0000-4000-8000-0000b8700010', 'b2b_auto_accept_full_confirm', 1, 'true'::jsonb, NULL,
     DATE '2026-01-01',
     'Tech lead decision 2 of 05/12/2026: a line is accepted with no staff step when its DMC confirms every item.',
     'seed:bk-087'),
    ('00000000-0000-4000-8000-0000b8700020', 'b2b_hold_after_price_change_hours', 1, '48'::jsonb, 'hours',
     DATE '2026-01-01',
     'Tech lead decision 3 of 05/12/2026: the hold stays at least 48 hours after a price change.',
     'seed:bk-087')
ON CONFLICT DO NOTHING;

INSERT INTO booking.pricing_policy_events (id, policy_id, maker, event, actor)
SELECT (substr(p.id::text, 1, 35) || '1')::uuid, p.id, p.created_by, 'submitted', p.created_by
FROM booking.pricing_policy p
WHERE p.created_by = 'seed:bk-087' AND p.version_no = 1
ON CONFLICT DO NOTHING;

INSERT INTO booking.pricing_policy_events (id, policy_id, maker, event, actor)
SELECT (substr(p.id::text, 1, 35) || '2')::uuid, p.id, p.created_by, 'approved',
       'tech lead decisions of 05/12/2026 (root ADR 0024: auto-accept on a full confirmation, 48 h hold after a price change)'
FROM booking.pricing_policy p
WHERE p.created_by = 'seed:bk-087' AND p.version_no = 1
ON CONFLICT DO NOTHING;

-- ── 4. Post-check ────────────────────────────────────────────────────────────────────────────────────────────────

DO $$
DECLARE
    n integer;
BEGIN
    SELECT count(*) INTO n
    FROM booking.pricing_policy p
    JOIN booking.pricing_policy_events a ON a.policy_id = p.id AND a.event = 'approved'
    WHERE p.version_no = 1 AND p.param_key IN ('b2b_auto_accept_full_confirm', 'b2b_hold_after_price_change_hours');
    IF n <> 2 THEN
        RAISE EXCEPTION 'bk-087: % approved version 1 rows of the two new parameters (2 expected)', n
            USING HINT = 'A key already had a version 1 made by someone else; the seed must not overwrite it.';
    END IF;
    SELECT count(*) INTO n FROM pg_catalog.pg_attribute
     WHERE attrelid = 'booking.supplier_contract_terms'::regclass AND NOT attisdropped
       AND attname IN ('request_answer_hours', 'auto_accept_full_confirm', 'price_hold_hours', 'surcharge_notice_days',
                       'surcharge_free_cancel_pct');
    IF n <> 5 THEN
        RAISE EXCEPTION 'bk-087: % of the 5 DMC rule columns exist on supplier_contract_terms', n;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_trigger
                    WHERE tgrelid = 'booking.supplier_contract_terms'::regclass
                      AND tgname = 'supplier_contract_terms_guard' AND tgenabled = 'O')
       OR NOT EXISTS (SELECT 1 FROM pg_catalog.pg_trigger
                       WHERE tgrelid = 'booking.supplier_requests'::regclass
                         AND tgname = 'supplier_requests_guard' AND tgenabled = 'O') THEN
        RAISE EXCEPTION 'bk-087: the contract terms guard or the supplier requests guard is not enabled';
    END IF;
    IF position('terms_basis' IN pg_get_functiondef('booking.supplier_requests_guard()'::regprocedure)) = 0 THEN
        RAISE EXCEPTION 'bk-087: booking.supplier_requests_guard() does not fix terms_basis';
    END IF;
    IF NOT has_column_privilege('booking', 'booking.supplier_requests', 'terms_basis', 'INSERT')
       OR NOT has_column_privilege('booking', 'booking.supplier_contract_terms', 'price_hold_hours', 'UPDATE') THEN
        RAISE EXCEPTION 'bk-087: role booking cannot write the new columns';
    END IF;
END
$$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('bk-087', now(), 'AA-1355: DMC commercial rules on supplier_contract_terms (answer hours, auto-accept, price hold, surcharge clause), supplier_requests.terms_basis, policies b2b_auto_accept_full_confirm (true) + b2b_hold_after_price_change_hours (48)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
