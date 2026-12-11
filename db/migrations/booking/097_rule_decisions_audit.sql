-- Migration bk-097: AA-1405 (S311 automation over approval, wave 1) — the "Decided by rules" watch tile of Booking
-- Today: the window parameter, the audit marker index and the closed list of rule decisions that may carry the marker.
-- AA-1412 (S311 owner agenda item 2) — the window parameter of the "Cancellations where AA pays supplier fees" watch
-- tile, seeded in the same file so one Migration Apply run carries both.
--
-- Owner: AA-Booking (key bk-NNN). AA-CIS-Infra Migration Sync copies it byte for byte to
-- db/migrations/booking/097_rule_decisions_audit.sql and Migration Apply applies it on Dev as bk_owner once every
-- job table is idle (root ADR 0017a). Never run it from a laptop.
--
-- Why: Booking already decides one thing on its own: an on-request line of a confirmed agency booking is accepted
-- when every supplier confirmed it in full (b2b_line.accepted by system:supplier_confirmation, root ADR 0024 d7e).
-- The business owner and the tech lead see how many lines the rule decided ("Decided by rules since <date> (N)",
-- a watch row on Today that opens exactly those audit rows), so they can spot-check the rule instead of every line.
-- The decision's audit row carries after.auto_rule = <rule code>, written in the decision's own transaction.
--
-- What:
--   1. Pricing > Policy parameter rule_decisions_window_days = 1 (days; section security, approved by the
--      administrator group like the owner-oversight switches): how many ICT days back the tile counts (a Monday also
--      covers Saturday and Sunday). Version 1 made by the migration ('seed:bk-097'), submitted and approved by another
--      actor (tech lead S311).
--   1b. Pricing > Policy parameter cancellation_aa_loss_window_days = 30 (days; section security, approved by the
--      administrator group): how many ICT days (today included) the "Cancellations where AA pays supplier fees" watch
--      tile lists. When an agency cancels a confirmed booking and the suppliers' fees by contract tier exceed the
--      agency's fee (or a supplier fee cannot be computed), the cancel writes one audit row b2b_cancellation.aa_loss;
--      the tile counts those rows. The agency's fee and its cancel flow do not change (tech lead S311: warn only).
--      Version 1 made by the migration ('seed:bk-097'), submitted and approved by another actor (tech lead S311).
--   2. audit_logs_auto_rule_idx: the partial index of the marker (the audit filter auto_decided=true and the tile
--      count), the bk-064 audit_logs_owner_self_idx pattern.
--   3. audit_logs_auto_rule_chk: only a listed rule decision may carry the marker. Today the list has one entry:
--      a system b2b_line.accepted by system:supplier_confirmation with auto_rule supplier_full_confirm (governed
--      by the policy switch b2b_auto_accept_full_confirm, bk-087). No money, approval, staff or housekeeping row can carry it (a payout,
--      a bank account change, an agency payment, a price version, a recompute, a tenant pull). COALESCE(..., false):
--      a row with no actor_ref is refused too (a NULL in the IN must never pass the CHECK). A new rule needs a new
--      migration and a review. The backend list app.rule_decisions.RULES is kept equal to this CHECK by a unit test.
--      ADD ... NOT VALID, then VALIDATE: no existing row has the key; VALIDATE only reads (the erase guard trigger is
--      an UPDATE trigger and is not hit). A tenant erasure rewrites after to the redaction marker, which has no key.
--
-- Class: contract (root ADR 0017 d3): config rows into existing tables, an index and a CHECK on an existing table.
-- Migration-only PR first (MIG-4), then the code PR raises readiness to bk-097. On Dev: Infra Migration Apply once
-- every job table is idle (root ADR 0017a). The running code before the code PR never writes the marker and ignores
-- the key (app.pricing.policy_values ignores a key the code does not know), so nothing changes here.
-- DM-6.1: no personal data (numbers of days, a rule code). DM-7.1: no new table.
-- Locks: row inserts; CREATE INDEX (SHARE lock, small table, ~1.8k rows); ADD CONSTRAINT NOT VALID (short ACCESS
-- EXCLUSIVE) and VALIDATE (SHARE UPDATE EXCLUSIVE); lock_timeout 5s.
-- Re-runnable (the Integration Tests replay every file): ON CONFLICT DO NOTHING, IF NOT EXISTS, and the constraint is
-- added only when it is missing.
-- Number: bk-097, right after bk-096 (the supplier request links of another S311 lane). If it moves, renumber: file
-- name, this header, the post-check, the registration, the ids (…b97000…) and the tests that name it
-- (git grep '097_' and 'bk-097').
-- Undo (a later bk- file, after the code is reverted): DROP CONSTRAINT audit_logs_auto_rule_chk, DROP INDEX
-- audit_logs_auto_rule_idx, DELETE the seed:bk-097 events, then the versions.

BEGIN;

SET LOCAL lock_timeout = '5s';

-- ── 1. The parameters, version 1 ─────────────────────────────────────────────────────────────────────────────────

INSERT INTO booking.pricing_policy (id, param_key, version_no, value, unit, effective_from, reason, created_by)
VALUES
    ('00000000-0000-4000-8000-0000b9700000', 'rule_decisions_window_days', 1, '1'::jsonb, 'days',
     DATE '2026-01-01',
     'S311 automation over approval: Today shows the decisions the rules made in the last day (Monday: since Saturday).',
     'seed:bk-097'),
    ('00000000-0000-4000-8000-0000b9700010', 'cancellation_aa_loss_window_days', 1, '30'::jsonb, 'days',
     DATE '2026-01-01',
     'S311 owner agenda item 2: Today warns of agency cancels that leave AA paying supplier fees (last 30 days).',
     'seed:bk-097')
ON CONFLICT DO NOTHING;

INSERT INTO booking.pricing_policy_events (id, policy_id, maker, event, actor)
SELECT (substr(p.id::text, 1, 35) || '1')::uuid, p.id, p.created_by, 'submitted', p.created_by
FROM booking.pricing_policy p
WHERE p.created_by = 'seed:bk-097' AND p.version_no = 1
ON CONFLICT DO NOTHING;

INSERT INTO booking.pricing_policy_events (id, policy_id, maker, event, actor)
SELECT (substr(p.id::text, 1, 35) || '2')::uuid, p.id, p.created_by, 'approved',
       'tech lead S311 (automation over approval, wave 1)'
FROM booking.pricing_policy p
WHERE p.created_by = 'seed:bk-097' AND p.version_no = 1
ON CONFLICT DO NOTHING;

-- ── 2. The marker index ──────────────────────────────────────────────────────────────────────────────────────────

CREATE INDEX IF NOT EXISTS audit_logs_auto_rule_idx
    ON booking.audit_logs (created_at DESC) WHERE (after ->> 'auto_rule') IS NOT NULL;

-- ── 3. The closed list of rule decisions ─────────────────────────────────────────────────────────────────────────

DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_constraint
                   WHERE conname = 'audit_logs_auto_rule_chk' AND conrelid = 'booking.audit_logs'::regclass) THEN
        ALTER TABLE booking.audit_logs ADD CONSTRAINT audit_logs_auto_rule_chk CHECK (
            (after ->> 'auto_rule') IS NULL
            OR COALESCE(actor_type = 'system'
                AND (action, actor_ref, after ->> 'auto_rule') IN (
                    ('b2b_line.accepted', 'system:supplier_confirmation', 'supplier_full_confirm')
                ), false)
        ) NOT VALID;
    END IF;
END
$$;

ALTER TABLE booking.audit_logs VALIDATE CONSTRAINT audit_logs_auto_rule_chk;

COMMENT ON CONSTRAINT audit_logs_auto_rule_chk ON booking.audit_logs IS
    'bk-097 (AA-1405): after.auto_rule marks a decision a listed rule made on its own (the Today watch tile '
    'rule_decisions). Only a listed (action, system actor, rule) may carry it; never a money, approval, staff or '
    'housekeeping row. A new rule needs a migration (app.rule_decisions.RULES lists the same entries).';

-- ── 4. Post-check ────────────────────────────────────────────────────────────────────────────────────────────────

DO $$
DECLARE
    n integer;
BEGIN
    SELECT count(DISTINCT p.param_key) INTO n
    FROM booking.pricing_policy p
    JOIN booking.pricing_policy_events a ON a.policy_id = p.id AND a.event = 'approved'
    WHERE p.version_no = 1 AND p.param_key IN ('rule_decisions_window_days', 'cancellation_aa_loss_window_days');
    IF n <> 2 THEN
        RAISE EXCEPTION 'bk-097: % of the 2 seeded parameters have an approved version 1', n
            USING HINT = 'A key already had a version 1 made by someone else; the seed must not overwrite it.';
    END IF;
    IF to_regclass('booking.audit_logs_auto_rule_idx') IS NULL THEN
        RAISE EXCEPTION 'bk-097: index booking.audit_logs_auto_rule_idx is missing';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_constraint
                   WHERE conname = 'audit_logs_auto_rule_chk' AND conrelid = 'booking.audit_logs'::regclass
                     AND convalidated) THEN
        RAISE EXCEPTION 'bk-097: CHECK audit_logs_auto_rule_chk is missing or not validated';
    END IF;
END
$$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('bk-097', now(), 'AA-1405: rule_decisions_window_days, audit_logs auto_rule index and the closed list of rule decisions, AA-1412: cancellation_aa_loss_window_days')
ON CONFLICT (version) DO NOTHING;

COMMIT;
