-- Migration bk-095: AA-1365 (S311; B2B booking pipeline slice 9, S302 gap analysis 2.3 "changes") — changes after AA
-- confirmed an agency booking: the agency's own cancellation policy, and the amendment record of a booking whose dates
-- or party change (the suppliers are asked again and a new final quote replaces the old one).
--
-- Owner: AA-Booking (key bk-NNN). AA-CIS-Infra Migration Sync copies it byte for byte to
-- db/migrations/booking/095_after_confirm_changes.sql and Migration Apply applies it on Dev as bk_owner once every job
-- table is idle (root ADR 0017a). Never run it from a laptop.
--
-- Why (gap analysis 2.3): the agency's cancellation fee follows the tour's policy (or the B2B default) although the
-- business owner's default (question 5) is "the agency's terms when it has its own, else the tour's policy"; and a
-- confirmed booking whose client moves the dates or changes the party has no way back through the suppliers: today
-- the only path is a cancel (with its fee) and a new booking.
--
-- What:
--   1. booking.cancellation_policies.party_tenant_id (uuid, NULL = not an agency's own policy): a policy of one agency
--      (the tenant of its booking.b2b_partners row). CHECK cancellation_policies_agency_chk: an agency policy names no
--      trip plan (agency-wide). The scope unique index now includes the agency (cancellation_policies_scope_v2_uq,
--      NULLS NOT DISTINCT); the bk-021 index cancellation_policies_scope_uq is dropped (the running code inserts
--      without ON CONFLICT and catches the unique violation, so it never names the index). Resolution (app): the
--      agency's own policy in force, else the tour's, else the B2B default; maker-checker as before
--      (booking.policy_approvals).
--   2. booking.b2b_amendments (new): one staff request to change a confirmed booking's start date and/or party
--      (AM-000123). It keeps the quote the booking held (old_quote_id), the quote priced for the new dates / party
--      (amend_quote_id, whose suppliers are asked under request_ref) and, once applied, the final quote the hold now
--      holds (final_quote_id); old and new start date and party; the totals (conf:commercial); status
--      waiting_suppliers -> applied | withdrawn (decided_by / decided_at). One waiting amendment per hold
--      (b2b_amendments_waiting_uq). No free text (the staff reason goes to the audit row of the trip case, which the
--      tenant erasure already redacts); travellers are counts only (DM-6.8). Guard trigger b2b_amendments_guard: a
--      new row is waiting and undecided; what was asked is fixed; the status moves once, from waiting_suppliers.
--   3. Register bk-095.
--
-- Class: contract (root ADR 0017 d3): a column, a CHECK and an index swap on an existing table (and a new table in the
-- same file). MIG-4: shipped alone in a migration-only PR, applied on Dev by Infra Migration Apply once every job table
-- is idle (root ADR 0017a), then the AA-1365 code PR raises readiness to bk-095.
-- Before the code PR: the running code never writes party_tenant_id (NULL rows read as before: its in-force query
-- picks the plan row or the default and no agency row exists until the new code creates one) and never reads
-- b2b_amendments.
--
-- Rollback (DB Migrate run-script as bk_owner, only before any agency policy or amendment exists): DROP TABLE
-- booking.b2b_amendments and its sequence and guard function; recreate cancellation_policies_scope_uq on (channel,
-- trip_plan_id, valid_from) NULLS NOT DISTINCT, drop the v2 index, the CHECK and the column; DELETE the bk-095 row of
-- shared.schema_versions.

BEGIN;

SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '1min';

DO $$
BEGIN
    IF current_user <> 'bk_owner' THEN
        RAISE EXCEPTION 'bk-095: expected to run as bk_owner (live owner of schema booking), running as %', current_user;
    END IF;
    IF to_regclass('booking.cancellation_policies') IS NULL OR to_regclass('booking.b2b_holds') IS NULL
       OR to_regclass('booking.b2b_quotes') IS NULL OR to_regclass('booking.b2b_partners') IS NULL THEN
        RAISE EXCEPTION 'bk-095: needs bk-019 / bk-020 (quotes, holds, partners) and bk-021 (cancellation policies)';
    END IF;
    IF EXISTS (SELECT 1 FROM shared.schema_versions
                WHERE version = 'bk-095' AND description NOT LIKE 'AA-1365:%') THEN
        RAISE EXCEPTION 'bk-095: the key bk-095 is already held by another migration (not AA-1365): renumber one';
    END IF;
END $$;

-- ── 1. An agency's own cancellation policy ───────────────────────────────────────────────────────────────────────

ALTER TABLE booking.cancellation_policies ADD COLUMN IF NOT EXISTS party_tenant_id uuid;
COMMENT ON COLUMN booking.cancellation_policies.party_tenant_id IS
    'conf:commercial; bk-095 (AA-1365): the agency (tenant of its b2b_partners row) whose own policy this is; NULL = a trip plan policy or the B2B default. An agency policy is agency-wide (no trip plan) and wins over the tour''s and the default when a booking of that agency is confirmed.';

ALTER TABLE booking.cancellation_policies DROP CONSTRAINT IF EXISTS cancellation_policies_agency_chk;
ALTER TABLE booking.cancellation_policies ADD CONSTRAINT cancellation_policies_agency_chk
    CHECK (party_tenant_id IS NULL OR trip_plan_id IS NULL);

CREATE UNIQUE INDEX IF NOT EXISTS cancellation_policies_scope_v2_uq ON booking.cancellation_policies
    (channel, trip_plan_id, party_tenant_id, valid_from) NULLS NOT DISTINCT;
DROP INDEX IF EXISTS booking.cancellation_policies_scope_uq;
CREATE INDEX IF NOT EXISTS cancellation_policies_agency_idx ON booking.cancellation_policies (party_tenant_id)
    WHERE party_tenant_id IS NOT NULL;

-- ── 2. Amendments of a confirmed booking ─────────────────────────────────────────────────────────────────────────

CREATE SEQUENCE IF NOT EXISTS booking.b2b_amendment_code_seq;

CREATE TABLE IF NOT EXISTS booking.b2b_amendments (
    id              UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    code            TEXT NOT NULL DEFAULT ('AM-' || lpad(nextval('booking.b2b_amendment_code_seq')::text, 6, '0')),
    hold_id         UUID NOT NULL REFERENCES booking.b2b_holds (id),
    trip_case_id    UUID NOT NULL REFERENCES booking.trip_cases (id),
    partner_id      UUID NOT NULL REFERENCES booking.b2b_partners (id),
    request_ref     TEXT NOT NULL,
    reason_code     TEXT NOT NULL,
    old_quote_id    UUID NOT NULL REFERENCES booking.b2b_quotes (id),
    amend_quote_id  UUID NOT NULL REFERENCES booking.b2b_quotes (id),
    final_quote_id  UUID REFERENCES booking.b2b_quotes (id),
    old_start_date  DATE NOT NULL,
    new_start_date  DATE NOT NULL,
    old_adults      SMALLINT NOT NULL,
    old_children    SMALLINT NOT NULL,
    old_infants     SMALLINT NOT NULL,
    new_adults      SMALLINT NOT NULL,
    new_children    SMALLINT NOT NULL,
    new_infants     SMALLINT NOT NULL,
    currency        CHAR(3) NOT NULL,
    old_total       NUMERIC(14, 2) NOT NULL,
    quoted_total    NUMERIC(14, 2) NOT NULL,
    final_total     NUMERIC(14, 2),
    status          TEXT NOT NULL DEFAULT 'waiting_suppliers',
    requested_by    TEXT NOT NULL,
    requested_at    TIMESTAMPTZ NOT NULL DEFAULT now(),
    decided_by      TEXT,
    decided_at      TIMESTAMPTZ,
    CONSTRAINT b2b_amendments_code_chk CHECK (code ~ '^AM-[0-9]{6,}$'),
    CONSTRAINT b2b_amendments_ref_chk CHECK (length(request_ref) BETWEEN 1 AND 64),
    CONSTRAINT b2b_amendments_reason_chk CHECK (reason_code IN ('client_request', 'agency_request', 'other')),
    CONSTRAINT b2b_amendments_quotes_chk CHECK (
        amend_quote_id <> old_quote_id AND (final_quote_id IS NULL OR final_quote_id <> old_quote_id)),
    CONSTRAINT b2b_amendments_party_chk CHECK (
        old_adults BETWEEN 1 AND 60 AND old_children BETWEEN 0 AND 60 AND old_infants BETWEEN 0 AND 20
        AND new_adults BETWEEN 1 AND 60 AND new_children BETWEEN 0 AND 60 AND new_infants BETWEEN 0 AND 20),
    CONSTRAINT b2b_amendments_change_chk CHECK (
        new_start_date <> old_start_date OR new_adults <> old_adults OR new_children <> old_children
        OR new_infants <> old_infants),
    CONSTRAINT b2b_amendments_money_chk CHECK (
        currency ~ '^[A-Z]{3}$' AND old_total >= 0 AND quoted_total >= 0 AND (final_total IS NULL OR final_total >= 0)),
    CONSTRAINT b2b_amendments_status_chk CHECK (
        status IN ('waiting_suppliers', 'applied', 'withdrawn')
        AND (status = 'applied') = (final_quote_id IS NOT NULL AND final_total IS NOT NULL)
        AND (status = 'waiting_suppliers') = (decided_by IS NULL AND decided_at IS NULL)
        AND (decided_by IS NULL) = (decided_at IS NULL)),
    CONSTRAINT b2b_amendments_actor_chk CHECK (
        length(requested_by) BETWEEN 1 AND 128 AND (decided_by IS NULL OR length(decided_by) BETWEEN 1 AND 128))
);

CREATE UNIQUE INDEX IF NOT EXISTS b2b_amendments_code_uq ON booking.b2b_amendments (code);
-- One amendment waits per booking: a second change waits until the first is applied or withdrawn.
CREATE UNIQUE INDEX IF NOT EXISTS b2b_amendments_waiting_uq ON booking.b2b_amendments (hold_id)
    WHERE status = 'waiting_suppliers';
CREATE INDEX IF NOT EXISTS b2b_amendments_case_idx ON booking.b2b_amendments (trip_case_id, requested_at DESC);
CREATE INDEX IF NOT EXISTS b2b_amendments_quote_idx ON booking.b2b_amendments (amend_quote_id);
CREATE INDEX IF NOT EXISTS b2b_amendments_partner_idx ON booking.b2b_amendments (partner_id, requested_at DESC);

COMMENT ON TABLE booking.b2b_amendments IS
    'bk-095 (AA-1365, PR-33 changes after confirmation): staff change a confirmed agency booking''s start date and/or party (AM-000123). The quote for the new dates / party (amend_quote_id) asks its suppliers again under request_ref; once they all said yes, applying it points the hold at the final quote (final_quote_id; a supplier''s new net re-prices it at the same margin), moves the trip case and keeps the old quote (old_quote_id). waiting_suppliers -> applied | withdrawn, once. Counts only, no free text (DM-6.8).';
COMMENT ON COLUMN booking.b2b_amendments.request_ref IS
    'the key the amendment''s supplier requests are made under (the agency proposal ref with an amendment suffix), so they never supersede the confirmed booking''s own requests while the amendment waits.';
COMMENT ON COLUMN booking.b2b_amendments.old_total IS 'conf:commercial; total of the quote the booking held when the amendment was asked.';
COMMENT ON COLUMN booking.b2b_amendments.quoted_total IS 'conf:commercial; total of the quote priced for the new dates / party (AA''s contract rates).';
COMMENT ON COLUMN booking.b2b_amendments.final_total IS 'conf:commercial; total of the final quote the hold holds once applied.';

-- The life of an amendment: it starts waiting for its suppliers; it is applied or withdrawn once; what was asked is
-- fixed.
CREATE OR REPLACE FUNCTION booking.b2b_amendments_guard() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path = pg_catalog
AS $$
BEGIN
    IF TG_OP = 'INSERT' THEN
        IF NEW.status <> 'waiting_suppliers' OR NEW.final_quote_id IS NOT NULL OR NEW.final_total IS NOT NULL THEN
            RAISE EXCEPTION 'an amendment starts waiting for its suppliers' USING ERRCODE = 'check_violation';
        END IF;
        RETURN NEW;
    END IF;
    IF NEW.id IS DISTINCT FROM OLD.id OR NEW.code IS DISTINCT FROM OLD.code
       OR NEW.hold_id IS DISTINCT FROM OLD.hold_id OR NEW.trip_case_id IS DISTINCT FROM OLD.trip_case_id
       OR NEW.partner_id IS DISTINCT FROM OLD.partner_id OR NEW.request_ref IS DISTINCT FROM OLD.request_ref
       OR NEW.reason_code IS DISTINCT FROM OLD.reason_code OR NEW.old_quote_id IS DISTINCT FROM OLD.old_quote_id
       OR NEW.amend_quote_id IS DISTINCT FROM OLD.amend_quote_id
       OR NEW.old_start_date IS DISTINCT FROM OLD.old_start_date
       OR NEW.new_start_date IS DISTINCT FROM OLD.new_start_date
       OR NEW.old_adults IS DISTINCT FROM OLD.old_adults OR NEW.old_children IS DISTINCT FROM OLD.old_children
       OR NEW.old_infants IS DISTINCT FROM OLD.old_infants OR NEW.new_adults IS DISTINCT FROM OLD.new_adults
       OR NEW.new_children IS DISTINCT FROM OLD.new_children OR NEW.new_infants IS DISTINCT FROM OLD.new_infants
       OR NEW.currency IS DISTINCT FROM OLD.currency OR NEW.old_total IS DISTINCT FROM OLD.old_total
       OR NEW.quoted_total IS DISTINCT FROM OLD.quoted_total OR NEW.requested_by IS DISTINCT FROM OLD.requested_by
       OR NEW.requested_at IS DISTINCT FROM OLD.requested_at THEN
        RAISE EXCEPTION 'what an amendment asked is fixed' USING ERRCODE = 'check_violation';
    END IF;
    IF OLD.status <> 'waiting_suppliers' THEN
        RAISE EXCEPTION 'an applied or withdrawn amendment is final' USING ERRCODE = 'check_violation';
    END IF;
    RETURN NEW;
END
$$;
COMMENT ON FUNCTION booking.b2b_amendments_guard() IS
    'bk-095 (AA-1365): an amendment starts waiting for its suppliers, is applied or withdrawn once, and what it asked is fixed.';

DROP TRIGGER IF EXISTS b2b_amendments_guard ON booking.b2b_amendments;
CREATE TRIGGER b2b_amendments_guard
    BEFORE INSERT OR UPDATE ON booking.b2b_amendments
    FOR EACH ROW EXECUTE FUNCTION booking.b2b_amendments_guard();

-- ── Grants (per object) ──────────────────────────────────────────────────────────────────────────────────────────

GRANT USAGE, SELECT ON SEQUENCE booking.b2b_amendment_code_seq TO booking;
REVOKE ALL ON booking.b2b_amendments FROM booking;
GRANT SELECT, INSERT ON booking.b2b_amendments TO booking;
GRANT UPDATE (status, final_quote_id, final_total, decided_by, decided_at) ON booking.b2b_amendments TO booking;
GRANT EXECUTE ON FUNCTION booking.b2b_amendments_guard() TO booking;

-- ── Self-check ───────────────────────────────────────────────────────────────────────────────────────────────────

DO $$
BEGIN
    IF to_regclass('booking.cancellation_policies_scope_v2_uq') IS NULL THEN
        RAISE EXCEPTION 'bk-095: the agency scope index of cancellation_policies is missing';
    END IF;
    IF to_regclass('booking.cancellation_policies_scope_uq') IS NOT NULL THEN
        RAISE EXCEPTION 'bk-095: the bk-021 scope index must be gone (it would refuse a second agency''s policy)';
    END IF;
    IF NOT has_column_privilege('booking', 'booking.b2b_amendments', 'status', 'UPDATE')
       OR has_column_privilege('booking', 'booking.b2b_amendments', 'new_start_date', 'UPDATE') THEN
        RAISE EXCEPTION 'bk-095: role booking updates only the decision columns of b2b_amendments';
    END IF;
END
$$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('bk-095', now(), 'AA-1365: cancellation_policies.party_tenant_id (an agency''s own cancellation policy, scope index v2), b2b_amendments (date / party changes of a confirmed booking asked of the suppliers again, guard, grants)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
