-- Migration bk-099: AA-1426 — a DMC that confirms its cancellation fee after the agency was charged: the agency's charge is
-- brought in line with the approved rule, as separate adjustment rows on its monthly settlement.
--
-- Owner: AA-Booking (key bk-NNN). AA-CIS-Infra Migration Sync copies it byte for byte to
-- db/migrations/booking/099_cancel_fee_adjustments.sql and Migration Apply applies it on Dev as bk_owner once every
-- job table is idle (root ADR 0017a). Never run it from a laptop.
--
-- Why: an agency cancel charges the DMC fees that are known at the cancel (bk-098, AA-Booking ADR 0003). A DMC fee that
-- was unknown then, or that the DMC confirms at another amount, never reached the agency: AA paid the difference. AA
-- never absorbs a DMC fee (tech lead S312). Each confirmation now recomputes the agency's charge by the rule of the
-- cancellation; what differs from everything already charged is one adjustment row, billed (or credited) as its own
-- cancellation fee line of the agency's settlement draft. The charge made at the cancel is history: never rewritten.
--
-- What (all additive for the running code):
--   1. booking.b2b_cancellations.fee_rule (new, nullable): the fee rule the cancel charged by (b2b_cancel_fee_rule);
--      null = no DMC fee was passed on, or a cancel before this file (the rule in force on the cancel day is read).
--      A fact of the cancellation: the bk-047 guard refuses a change.
--   2. booking.b2b_cancel_adjustments (new, append-only): one row per change of the agency's charge after the cancel:
--      why (a DMC confirmed its fee, or a lower fee was approved), the rule, the parts, what was charged before, what
--      is billed (signed), what is left out under the waive limit, what the booking's total cannot carry.
--   3. booking.agency_invoice_line.source_cancel_adjustment_id (new, nullable): the adjustment a cancellation_fee line
--      bills; one live line per adjustment. The one-line-per-(hold, role) index of bk-041 leaves those lines out.
--   4. booking.v_case_profit (same columns): the revenue of a cancelled case includes its adjustments.
--   5. A Pricing > Policy parameter, section payments, approved by the finance group:
--        b2b_cancel_adjustment_waive_limit_usd  "0"  an increase up to this amount (USD) is not billed; 0 = bill all.
--      A version 1 made by the migration ('seed:bk-099'), submitted and approved by another actor.
--   6. Register bk-099.
--
-- Class: contract (root ADR 0017 d3): it alters existing tables, replaces a view and a function and inserts config
-- rows. MIG-4: shipped alone in a migration-only PR, applied on Dev by Infra Migration Apply once every job table is
-- idle (root ADR 0017a), then the AA-1426 code PR raises readiness to bk-099. The running code reads and writes none of
-- it (no adjustment row exists before the code PR, so the view and the index behave as before).
-- DM-6.1: no personal data (ids, codes, amounts, times); the amounts are conf:commercial. DM-7.1: the table has its
-- retention row in the root data standards (kept with its agency cancellation).
-- Locks: ACCESS EXCLUSIVE on b2b_cancellations and agency_invoice_line (tens to hundreds of rows), SHARE ROW EXCLUSIVE
-- on the FK targets, for the length of this file; lock_timeout 5s.
-- Re-runnable (the Integration Tests replay every file): IF NOT EXISTS, DROP ... IF EXISTS + ADD, CREATE OR REPLACE,
-- ON CONFLICT DO NOTHING, repeatable grants.
-- Number: bk-099 (bk-098 is the last on main). If it moves, renumber: file name, this header, the guard, the policy
-- id (...b990000...), the registration, app/db.py and the tests that name it (git grep '099_' and 'bk-099').
-- Rollback (DB Migrate run-script as bk_owner, after the code is reverted and no adjustment row exists): the bk-047
-- view and guard; the bk-041 index; DROP the two columns and booking.b2b_cancel_adjustments; DELETE the seed:bk-099
-- policy events and version; DELETE the bk-099 row of shared.schema_versions.

BEGIN;

SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '1min';

DO $$
BEGIN
    IF current_user <> 'bk_owner' THEN
        RAISE EXCEPTION 'bk-099: expected to run as bk_owner (live owner of schema booking), running as %', current_user;
    END IF;
    IF to_regclass('booking.supplier_cancel_requests') IS NULL OR to_regclass('booking.agency_invoice_line') IS NULL
       OR to_regclass('booking.pricing_policy') IS NULL THEN
        RAISE EXCEPTION 'bk-099: needs bk-041 (agency invoices), bk-098 (DMC cancel requests) and the pricing policy first';
    END IF;
    IF EXISTS (SELECT 1 FROM shared.schema_versions
                WHERE version = 'bk-099' AND description NOT LIKE 'AA-1426:%') THEN
        RAISE EXCEPTION 'bk-099: the key bk-099 is already held by another migration (not AA-1426): renumber one';
    END IF;
END $$;

-- ── 1. The rule a cancellation was charged by ────────────────────────────────────────────────────────────────────

ALTER TABLE booking.b2b_cancellations ADD COLUMN IF NOT EXISTS fee_rule TEXT;
ALTER TABLE booking.b2b_cancellations DROP CONSTRAINT IF EXISTS b2b_cancellations_fee_rule_chk;
ALTER TABLE booking.b2b_cancellations ADD CONSTRAINT b2b_cancellations_fee_rule_chk CHECK (
    fee_rule IS NULL OR fee_rule IN ('max_policy_or_supplier', 'supplier_plus_policy'));
COMMENT ON COLUMN booking.b2b_cancellations.fee_rule IS
    'bk-099 (AA-1426): the fee rule (b2b_cancel_fee_rule) the cancel charged by; a later DMC confirmation recomputes the charge by it. Null: no DMC fee was passed on at the cancel, or a cancel before bk-099.';

CREATE OR REPLACE FUNCTION booking.b2b_cancellations_guard() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path = pg_catalog
AS $$
DECLARE
    unredacted booking.b2b_cancellations;
BEGIN
    -- DM-6.7 erasure: the one move allowed on any row, approved or not: waive_reason set to the fixed marker
    -- '[redacted]', every other column unchanged (run as bk_owner by a reviewed DB Migrate run-script).
    unredacted := NEW;
    unredacted.waive_reason := OLD.waive_reason;
    IF NEW.waive_reason = '[redacted]' AND OLD.waive_reason IS NOT NULL
       AND OLD.waive_reason IS DISTINCT FROM NEW.waive_reason AND unredacted IS NOT DISTINCT FROM OLD THEN
        RETURN NEW;
    END IF;
    IF (NEW.hold_id, NEW.trip_case_id, NEW.partner_id, NEW.m2m_client_id, NEW.policy_id, NEW.reason_code,
        NEW.idempotency_key, NEW.departure_date, NEW.days_before_departure, NEW.fee_pct, NEW.currency,
        NEW.total_b2b_price, NEW.cancelled_at, NEW.entered_via, NEW.entered_by, NEW.fee_rule)
       IS DISTINCT FROM
       (OLD.hold_id, OLD.trip_case_id, OLD.partner_id, OLD.m2m_client_id, OLD.policy_id, OLD.reason_code,
        OLD.idempotency_key, OLD.departure_date, OLD.days_before_departure, OLD.fee_pct, OLD.currency,
        OLD.total_b2b_price, OLD.cancelled_at, OLD.entered_via, OLD.entered_by, OLD.fee_rule) THEN
        RAISE EXCEPTION 'cancellation %: its facts never change', OLD.id USING ERRCODE = 'check_violation';
    END IF;
    IF OLD.override_approved_at IS NOT NULL AND NEW IS DISTINCT FROM OLD THEN
        RAISE EXCEPTION 'cancellation %: the fee override is approved and final', OLD.id
            USING ERRCODE = 'check_violation';
    END IF;
    IF (NEW.fee_amount, NEW.refundable_amount) IS DISTINCT FROM (OLD.fee_amount, OLD.refundable_amount)
       AND NOT (OLD.override_approved_at IS NULL AND NEW.override_approved_at IS NOT NULL
                AND NEW.fee_amount < OLD.fee_amount) THEN
        RAISE EXCEPTION 'cancellation %: the fee changes only to a lower amount, when the override is approved', OLD.id
            USING ERRCODE = 'check_violation';
    END IF;
    RETURN NEW;
END $$;
COMMENT ON FUNCTION booking.b2b_cancellations_guard() IS
    'bk-047 (AA-1075), bk-099 (AA-1426: fee_rule): a cancellation''s facts never change; the fee and refundable amounts change once, to a lower fee, in the update that approves the override; an approved override is final. Erasure (DM-6.7): waive_reason may be set to ''[redacted]'' with nothing else changed.';

-- ── 2. The adjustments of an agency's cancellation charge ────────────────────────────────────────────────────────

CREATE TABLE IF NOT EXISTS booking.b2b_cancel_adjustments (
    id                         UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    cancellation_id            UUID NOT NULL REFERENCES booking.b2b_cancellations (id),
    trip_case_id               UUID NOT NULL REFERENCES booking.trip_cases (id),
    supplier_cancel_request_id UUID REFERENCES booking.supplier_cancel_requests (id),
    reason                     TEXT NOT NULL,
    fee_rule                   TEXT,
    currency                   CHAR(3) NOT NULL,
    policy_fee                 NUMERIC(14, 2) NOT NULL,
    supplier_total             NUMERIC(14, 2) NOT NULL,
    charged_before             NUMERIC(14, 2) NOT NULL,
    amount                     NUMERIC(14, 2) NOT NULL,
    waived_amount              NUMERIC(14, 2) NOT NULL DEFAULT 0,
    not_billed_amount          NUMERIC(14, 2) NOT NULL DEFAULT 0,
    created_by                 TEXT NOT NULL,
    created_at                 TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT b2b_cancel_adjustments_reason_chk CHECK (
        reason IN ('dmc_confirmed', 'fee_lowered')
        AND (reason = 'dmc_confirmed') = (supplier_cancel_request_id IS NOT NULL)),
    CONSTRAINT b2b_cancel_adjustments_rule_chk CHECK (
        fee_rule IS NULL OR fee_rule IN ('max_policy_or_supplier', 'supplier_plus_policy')),
    CONSTRAINT b2b_cancel_adjustments_currency_chk CHECK (currency ~ '^[A-Z]{3}$'),
    CONSTRAINT b2b_cancel_adjustments_money_chk CHECK (
        policy_fee >= 0 AND supplier_total >= 0 AND waived_amount >= 0 AND not_billed_amount >= 0
        AND charged_before + amount >= 0
        AND (waived_amount = 0 OR amount = 0)),
    CONSTRAINT b2b_cancel_adjustments_created_by_chk CHECK (length(created_by) BETWEEN 1 AND 128)
);

CREATE INDEX IF NOT EXISTS b2b_cancel_adjustments_cancellation_idx ON booking.b2b_cancel_adjustments
    (cancellation_id, created_at);
CREATE INDEX IF NOT EXISTS b2b_cancel_adjustments_case_idx ON booking.b2b_cancel_adjustments (trip_case_id);
CREATE INDEX IF NOT EXISTS b2b_cancel_adjustments_request_idx ON booking.b2b_cancel_adjustments
    (supplier_cancel_request_id) WHERE supplier_cancel_request_id IS NOT NULL;

COMMENT ON TABLE booking.b2b_cancel_adjustments IS
    'bk-099 (AA-1426): append-only. One row per change of an agency''s cancellation charge after the cancel: the charge recomputed by the cancellation''s fee rule with the fees the DMCs confirmed, less everything already charged (the fee of b2b_cancellations plus the earlier rows). Billed as its own cancellation_fee line of the monthly settlement. Kept with its agency cancellation. No personal data.';
COMMENT ON COLUMN booking.b2b_cancel_adjustments.reason IS
    'bk-099: dmc_confirmed (a DMC confirmed its cancellation fee: supplier_cancel_request_id) or fee_lowered (a second person approved a lower fee after an adjustment).';
COMMENT ON COLUMN booking.b2b_cancel_adjustments.supplier_total IS
    'conf:commercial; bk-099 (AA-1426): the DMC fees behind the recomputed charge (confirmed, else the estimate of the cancel), in the cancellation''s currency.';
COMMENT ON COLUMN booking.b2b_cancel_adjustments.charged_before IS
    'bk-099: what the agency was charged for this cancellation before the row (the fee plus the earlier amounts).';
COMMENT ON COLUMN booking.b2b_cancel_adjustments.amount IS
    'bk-099: billed to the agency (positive) or credited (negative); 0 when the change is only waived or not billable.';
COMMENT ON COLUMN booking.b2b_cancel_adjustments.waived_amount IS
    'conf:commercial; bk-099: an increase at or below b2b_cancel_adjustment_waive_limit_usd, not billed.';
COMMENT ON COLUMN booking.b2b_cancel_adjustments.not_billed_amount IS
    'conf:commercial; bk-099: the DMC fees above what is left of the booking''s total (a contract mismatch), not billed.';

-- ── 3. The settlement line that bills an adjustment ──────────────────────────────────────────────────────────────

ALTER TABLE booking.agency_invoice_line
    ADD COLUMN IF NOT EXISTS source_cancel_adjustment_id UUID REFERENCES booking.b2b_cancel_adjustments (id);
ALTER TABLE booking.agency_invoice_line DROP CONSTRAINT IF EXISTS agency_invoice_line_cancel_adjustment_chk;
ALTER TABLE booking.agency_invoice_line ADD CONSTRAINT agency_invoice_line_cancel_adjustment_chk CHECK (
    source_cancel_adjustment_id IS NULL OR line_role = 'cancellation_fee');
COMMENT ON COLUMN booking.agency_invoice_line.source_cancel_adjustment_id IS
    'bk-099 (AA-1426): the cancellation charge adjustment a cancellation_fee line bills (one live line per adjustment); null = the fee of the cancel itself.';

DROP INDEX IF EXISTS booking.agency_invoice_line_hold_uq;
CREATE UNIQUE INDEX agency_invoice_line_hold_uq ON booking.agency_invoice_line (source_hold_id, line_role)
    WHERE source_hold_id IS NOT NULL AND NOT voided AND source_cancel_adjustment_id IS NULL;
CREATE UNIQUE INDEX IF NOT EXISTS agency_invoice_line_cancel_adjustment_uq ON booking.agency_invoice_line
    (source_cancel_adjustment_id) WHERE source_cancel_adjustment_id IS NOT NULL AND NOT voided;

-- ── 4. The profit view: a cancelled case earns its fee plus the adjustments ──────────────────────────────────────

CREATE OR REPLACE VIEW booking.v_case_profit AS
WITH own AS (
    SELECT cv.trip_case_id,
           count(*) FILTER (WHERE cv.live OR cv.billed)::int AS bookings,
           sum(cv.planned_usd) FILTER (WHERE cv.live) AS planned_usd,
           sum(cv.billed_usd) FILTER (WHERE cv.billed) AS billed_usd,
           sum(cv.cost_usd) FILTER (WHERE cv.status = 'cancelled') AS cancel_fee_usd,
           sum(cv.cost_usd) AS cost_usd,
           count(*) FILTER (WHERE cv.status = 'confirmed' AND NOT cv.billed)::int AS unbilled,
           bool_or(cv.fx_missing AND (cv.live OR cv.billed OR cv.status = 'cancelled')) AS fx_missing
      FROM booking.v_cost_variance cv
     WHERE cv.trip_case_id IS NOT NULL
     GROUP BY cv.trip_case_id
), shared AS (
    SELECT trip_case_id, sum(share_planned_usd) AS planned_usd, sum(share_billed_usd) AS billed_usd,
           sum(share_cost_usd) AS cost_usd
      FROM booking.v_departure_cost_share GROUP BY trip_case_id
), reduced AS (
    SELECT hold_id, sum(removed_amount) AS removed, sum(fee_amount) AS fees
      FROM booking.b2b_line_reductions GROUP BY hold_id
), adjusted AS (
    SELECT cancellation_id, sum(amount) AS amount FROM booking.b2b_cancel_adjustments GROUP BY cancellation_id
), base AS (
    SELECT tc.id AS trip_case_id, tc.code, tc.status, tc.start_date, tc.end_date, tc.pax,
           h.partner_id, h.id AS hold_id,
           (SELECT l.departure_id FROM booking.b2b_hold_lines l
             WHERE l.hold_id = h.id AND l.departure_id IS NOT NULL ORDER BY l.line_no LIMIT 1) AS departure_id,
           q.currency::text AS currency,
           CASE WHEN q.currency = 'USD' THEN 1::numeric ELSE q.fx_rate_per_usd END AS fx_rate_per_usd,
           c.id IS NOT NULL AS cancelled,
           (CASE WHEN c.id IS NOT NULL THEN c.fee_amount + coalesce(a.amount, 0) + coalesce(r.fees, 0)
                 ELSE q.total_b2b_price - coalesce(r.removed, 0) + coalesce(r.fees, 0) END)::numeric(14,2) AS revenue,
           (SELECT round(sum(ql.net_cost_usd), 2) FROM booking.b2b_quote_lines ql WHERE ql.quote_id = q.id)
               AS quoted_cost_usd
      FROM booking.trip_cases tc
      JOIN booking.b2b_holds h ON h.trip_case_id = tc.id AND h.status = 'confirmed'
      JOIN booking.b2b_quotes q ON q.id = h.quote_id
      LEFT JOIN booking.b2b_cancellations c ON c.trip_case_id = tc.id
      LEFT JOIN reduced r ON r.hold_id = h.id
      LEFT JOIN adjusted a ON a.cancellation_id = c.id
     WHERE tc.channel = 'b2b' AND tc.deleted_at IS NULL
), costed AS (
    SELECT b.*, d.trip_plan_id,
           round(b.revenue / b.fx_rate_per_usd, 2) AS revenue_usd,
           coalesce(o.bookings, 0) AS bookings,
           coalesce(o.planned_usd, 0) + coalesce(s.planned_usd, 0) AS planned_cost_usd,
           coalesce(o.billed_usd, 0) + coalesce(s.billed_usd, 0) AS actual_cost_usd,
           coalesce(o.cancel_fee_usd, 0) AS supplier_cancel_fee_usd,
           coalesce(s.cost_usd, 0) AS shared_cost_usd,
           coalesce(o.unbilled, 0) AS unbilled_bookings,
           coalesce(o.fx_missing, false) AS fx_missing,
           CASE WHEN coalesce(o.bookings, 0) = 0 AND NOT b.cancelled AND b.quoted_cost_usd IS NOT NULL THEN 'quote'
                ELSE 'bookings' END AS cost_basis,
           CASE WHEN coalesce(o.bookings, 0) = 0 AND NOT b.cancelled
                THEN coalesce(b.quoted_cost_usd, 0)
                ELSE coalesce(o.cost_usd, 0) END + coalesce(s.cost_usd, 0) AS cost_usd
      FROM base b
      LEFT JOIN booking.departures d ON d.id = b.departure_id
      LEFT JOIN own o ON o.trip_case_id = b.trip_case_id
      LEFT JOIN shared s ON s.trip_case_id = b.trip_case_id
)
SELECT trip_case_id, code, status, start_date, end_date, pax, partner_id, hold_id, departure_id, trip_plan_id,
       currency, fx_rate_per_usd, cancelled, revenue, revenue_usd, quoted_cost_usd, bookings, planned_cost_usd,
       actual_cost_usd, supplier_cancel_fee_usd, shared_cost_usd, unbilled_bookings, fx_missing, cost_basis, cost_usd,
       revenue_usd - cost_usd AS profit_usd,
       revenue_usd - planned_cost_usd AS planned_profit_usd,
       round((revenue_usd - cost_usd) * fx_rate_per_usd, 2) AS profit,
       CASE WHEN revenue_usd > 0 THEN round((revenue_usd - cost_usd) / revenue_usd, 4) END AS margin
  FROM costed;

COMMENT ON VIEW booking.v_case_profit IS
    'bk-045 (AA-1074, bk-08), bk-047 (AA-1075, bk-14), bk-099 (AA-1426): conf:commercial, staff only (profit.read), never in booking.b2b.v1. Per B2B trip case with a confirmed hold: revenue (quote total less the removed seats of partial cancellations plus their fees, or the cancellation fee plus its adjustments and those fees once cancelled) in the quote currency and USD at the quote''s plain rate; costs in USD: quoted (quote lines), planned (live supplier bookings + departure share), actual (approved bills incl. supplier cancellation fees + share), supplier_cancel_fee_usd (billed or recorded cancel fees), best (cost_usd: billed, else planned, else recorded cancel fees, else the quote while no booking exists); profit_usd, profit (quote currency), margin (fraction of revenue).';

-- ── 5. The waive limit, version 1 ────────────────────────────────────────────────────────────────────────────────

INSERT INTO booking.pricing_policy (id, param_key, version_no, value, unit, effective_from, reason, created_by)
VALUES
    ('00000000-0000-4000-8000-0000b9900000', 'b2b_cancel_adjustment_waive_limit_usd', 1, '"0"'::jsonb, 'USD',
     DATE '2026-01-01',
     'AA-1426: every increase of an agency cancellation charge after a DMC confirmed its fee is billed; AA never absorbs a DMC fee (tech lead S312).',
     'seed:bk-099')
ON CONFLICT DO NOTHING;

INSERT INTO booking.pricing_policy_events (id, policy_id, maker, event, actor)
SELECT (substr(p.id::text, 1, 35) || '1')::uuid, p.id, p.created_by, 'submitted', p.created_by
FROM booking.pricing_policy p
WHERE p.created_by = 'seed:bk-099' AND p.version_no = 1
ON CONFLICT DO NOTHING;

INSERT INTO booking.pricing_policy_events (id, policy_id, maker, event, actor)
SELECT (substr(p.id::text, 1, 35) || '2')::uuid, p.id, p.created_by, 'approved',
       'tech lead S312 (AA never absorbs a DMC fee: bill every adjustment; editable on Pricing > Policy)'
FROM booking.pricing_policy p
WHERE p.created_by = 'seed:bk-099' AND p.version_no = 1
ON CONFLICT DO NOTHING;

-- ── Grants (per object) ──────────────────────────────────────────────────────────────────────────────────────────

-- Append-only for the app. b2b_cancellations and agency_invoice_line: the table grants of bk-021 / bk-041 cover the new
-- columns (fee_rule stays out of the bk-047 column UPDATE grant). The view keeps its grants; read-only repeated.
REVOKE ALL ON booking.b2b_cancel_adjustments FROM booking;
GRANT SELECT, INSERT ON booking.b2b_cancel_adjustments TO booking;
REVOKE INSERT, UPDATE, DELETE ON booking.v_case_profit FROM booking;
GRANT SELECT ON booking.v_case_profit TO booking;

-- ── Self-check ───────────────────────────────────────────────────────────────────────────────────────────────────

DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM booking.pricing_policy p
                   JOIN booking.pricing_policy_events a ON a.policy_id = p.id AND a.event = 'approved'
                   WHERE p.version_no = 1 AND p.param_key = 'b2b_cancel_adjustment_waive_limit_usd') THEN
        RAISE EXCEPTION 'bk-099: b2b_cancel_adjustment_waive_limit_usd has no approved version 1'
            USING HINT = 'The key already had a version 1 made by someone else; the seed must not overwrite it.';
    END IF;
    IF has_table_privilege('booking', 'booking.b2b_cancel_adjustments', 'UPDATE')
       OR has_table_privilege('booking', 'booking.b2b_cancel_adjustments', 'DELETE')
       OR has_column_privilege('booking', 'booking.b2b_cancellations', 'fee_rule', 'UPDATE') THEN
        RAISE EXCEPTION 'bk-099: role booking only reads and adds cancellation adjustments, and never changes a fee rule';
    END IF;
    IF NOT has_table_privilege('booking', 'booking.v_case_profit', 'SELECT') THEN
        RAISE EXCEPTION 'bk-099: role booking reads booking.v_case_profit';
    END IF;
END
$$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('bk-099', now(), 'AA-1426: b2b_cancel_adjustments (the agency cancellation charge after a DMC confirmed its fee), b2b_cancellations.fee_rule, agency_invoice_line.source_cancel_adjustment_id, v_case_profit counts the adjustments, parameter b2b_cancel_adjustment_waive_limit_usd')
ON CONFLICT (version) DO NOTHING;

COMMIT;
