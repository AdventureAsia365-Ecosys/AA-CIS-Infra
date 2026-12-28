-- Migration bk-112: AA-1475 (S326) — the retention windows of notifications, trip case text and audit values: their
-- settings, and a retention path in the two append-only guards that accepts only rows past the window.
--
-- Owner: AA-Booking (key bk-NNN). AA-CIS-Infra Migration Sync copies it byte for byte to db/migrations/booking/ and
-- Migration Apply applies it on Dev as bk_owner once every job table is idle (root ADR 0017a). Never run it from a
-- laptop.
--
-- Why: the tech lead approved the windows on 28/12/2026 (AA-1475). The two append-only tables (audit_logs,
-- trip_case_status_history) take a redaction only inside a tenant erasure (bk-057) or a subject erasure (bk-109), so
-- a retention job cannot redact them. This file changes no row of either table and starts no job.
--
-- What:
--   1. Version 1 of 7 pricing policy parameters, section "retention" (Pricing > Policy, administrator approval):
--        retention_notification_read_days    90   a read notification is deleted
--        retention_notification_unread_days 180   an unread notification is deleted
--        retention_case_text_days           365   free text of a settled trip case is redacted
--        retention_audit_redact_days        730   values of trip case audit rows are redacted
--        retention_notifications_dry_run, retention_case_text_dry_run, retention_audit_dry_run   true
--      A dry-run switch that is on (or missing) keeps every run of its kind a DRY RUN.
--   2. The rules, one definition for the guards and the jobs of the code PR (SECURITY INVOKER, STABLE):
--        retention_policy_value(key)      the approved value in force today (UTC), as app.pricing.policy_values picks it
--        retention_cutoff(key)            UTC midnight that many days ago; raises without a whole number of days
--        retention_case_last_change(id)   the later of the trip end and the last change of the case, its versions
--                                         and its supplier bookings
--        retention_case_settled(id)       closed (completed, cancelled) or never sold (new_inquiry, discovery, building,
--                                         proposal_sent), with no draft or issued agency invoice and no received or
--                                         approved supplier bill
--        retention_audit_in_scope(...)    the audit rows the window covers: trip case and trip check edits. Rows of
--                                         money and approvals (cancellations, amendments, supplier answers, the case
--                                         close, an owner's self-approval, a rule's decision) are never in it
--        retention_redact_kind()          NULL outside a retention run. Inside one (booking.retention_redact = the
--                                         id of a RUNNING booking.job of bk_retention_case_text or
--                                         bk_retention_audit_redact, no tenant or agency bound, the kind's dry-run
--                                         switch off) that kind; anything else raises 42501
--   3. audit_logs_erase_guard and trip_case_status_history_erase_guard (bk-109 bodies): the tenant and subject paths
--      are unchanged; a retention run may redact only rows in scope and past the window in force.
--   4. Register bk-112.
--
-- Never touched: invoices, payments, bills, payouts, trip case versions. No grant on them changes.
-- Class: contract (root ADR 0017 d3): config rows in an existing table and replaced guard functions of existing
-- triggers. MIG-4: shipped alone in a migration-only PR, applied on Dev, then the AA-1475 code PR raises readiness to
-- it. The running code never sets booking.retention_redact and ignores a policy key it does not know.
-- DM-6.1: no new column. DM-7.1: no new table.
-- Locks: row inserts and CREATE OR REPLACE FUNCTION only; lock_timeout 5s.
-- Re-runnable (the Integration Tests replay every file): CREATE OR REPLACE, repeatable grants, ON CONFLICT DO NOTHING.
-- Number: the next free one on main; tools/github/mig_number.py renumbers it at ship if another file takes it first.
-- Undo (a later bk- file, after the code is reverted): restore the bk-109 bodies of the two guards, DROP the six
-- retention_* functions, DELETE the seed:bk-112 events, then the versions.

BEGIN;

SET LOCAL lock_timeout = '5s';

DO $$
BEGIN
    IF current_user <> 'bk_owner' THEN
        RAISE EXCEPTION 'bk-112: expected to run as bk_owner (live owner of schema booking), running as %',
            current_user;
    END IF;
    IF to_regprocedure('booking.subject_erase_cases()') IS NULL THEN
        RAISE EXCEPTION 'bk-112: needs bk-109 (the guard bodies it replaces) first';
    END IF;
    IF EXISTS (SELECT 1 FROM shared.schema_versions
                WHERE version = 'bk-112' AND description NOT LIKE 'AA-1475 retention:%') THEN
        RAISE EXCEPTION 'bk-112: the key is already held by another migration (not AA-1475): renumber one';
    END IF;
END $$;

-- ── 1. The settings, version 1 ──────────────────────────────────────────────────────────────────────────────────
INSERT INTO booking.pricing_policy (id, param_key, version_no, value, unit, effective_from, reason, created_by)
VALUES
    ('00000000-0000-4000-8000-0000b1475010', 'retention_notification_read_days', 1, '90'::jsonb, 'days',
     DATE '2026-01-01', 'AA-1475: a notification is deleted 90 days after it was last read.', 'seed:bk-112'),
    ('00000000-0000-4000-8000-0000b1475020', 'retention_notification_unread_days', 1, '180'::jsonb, 'days',
     DATE '2026-01-01', 'AA-1475: a notification nobody read is deleted 180 days after it was made.', 'seed:bk-112'),
    ('00000000-0000-4000-8000-0000b1475030', 'retention_case_text_days', 1, '365'::jsonb, 'days',
     DATE '2026-01-01', 'AA-1475: free text of a settled trip case is redacted 365 days after the later of the trip '
     'end and the last change.', 'seed:bk-112'),
    ('00000000-0000-4000-8000-0000b1475040', 'retention_audit_redact_days', 1, '730'::jsonb, 'days',
     DATE '2026-01-01', 'AA-1475: values of trip case audit rows are redacted after 730 days; the row stays.',
     'seed:bk-112'),
    ('00000000-0000-4000-8000-0000b1475050', 'retention_notifications_dry_run', 1, 'true'::jsonb, NULL,
     DATE '2026-01-01', 'AA-1475: DRY RUN until the tech lead approves the first live run.', 'seed:bk-112'),
    ('00000000-0000-4000-8000-0000b1475060', 'retention_case_text_dry_run', 1, 'true'::jsonb, NULL,
     DATE '2026-01-01', 'AA-1475: DRY RUN until the tech lead approves the first live run.', 'seed:bk-112'),
    ('00000000-0000-4000-8000-0000b1475070', 'retention_audit_dry_run', 1, 'true'::jsonb, NULL,
     DATE '2026-01-01', 'AA-1475: DRY RUN until the tech lead approves the first live run.', 'seed:bk-112')
ON CONFLICT DO NOTHING;

INSERT INTO booking.pricing_policy_events (id, policy_id, maker, event, actor)
SELECT (substr(p.id::text, 1, 35) || '1')::uuid, p.id, p.created_by, 'submitted', p.created_by
FROM booking.pricing_policy p
WHERE p.created_by = 'seed:bk-112' AND p.version_no = 1
ON CONFLICT DO NOTHING;

INSERT INTO booking.pricing_policy_events (id, policy_id, maker, event, actor)
SELECT (substr(p.id::text, 1, 35) || '2')::uuid, p.id, p.created_by, 'approved',
       'tech lead S326 (AA-1475 retention windows, 28/12/2026)'
FROM booking.pricing_policy p
WHERE p.created_by = 'seed:bk-112' AND p.version_no = 1
ON CONFLICT DO NOTHING;

-- ── 2. The rules ────────────────────────────────────────────────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION booking.retention_policy_value(p_key text) RETURNS jsonb
    LANGUAGE sql
    STABLE
    SET search_path = pg_catalog
AS $$
    SELECT p.value
      FROM booking.pricing_policy p
      JOIN booking.pricing_policy_events a ON a.policy_id = p.id AND a.event = 'approved'
     WHERE p.param_key = p_key AND p.effective_from <= (now() AT TIME ZONE 'UTC')::date
     ORDER BY p.effective_from DESC, a.created_at DESC, p.version_no DESC
     LIMIT 1
$$;

CREATE OR REPLACE FUNCTION booking.retention_cutoff(p_key text) RETURNS timestamptz
    LANGUAGE plpgsql
    STABLE
    SET search_path = pg_catalog
AS $$
DECLARE
    v_value jsonb := booking.retention_policy_value(p_key);
BEGIN
    IF v_value IS NULL OR v_value::text !~ '^[1-9][0-9]{0,4}$' THEN
        RAISE EXCEPTION 'no valid retention window % is in force (bk-112)', p_key
            USING ERRCODE = 'insufficient_privilege';
    END IF;
    RETURN (date_trunc('day', now() AT TIME ZONE 'UTC') - make_interval(days => v_value::text::integer))
           AT TIME ZONE 'UTC';
END $$;

CREATE OR REPLACE FUNCTION booking.retention_case_last_change(p_case uuid) RETURNS timestamptz
    LANGUAGE sql
    STABLE
    SET search_path = pg_catalog
AS $$
    SELECT greatest(coalesce(c.end_date, c.start_date)::timestamp AT TIME ZONE 'UTC', c.updated_at,
                    (SELECT max(v.updated_at) FROM booking.trip_case_versions v WHERE v.trip_case_id = c.id),
                    (SELECT max(b.updated_at) FROM booking.supplier_bookings b WHERE b.trip_case_id = c.id))
      FROM booking.trip_cases c
     WHERE c.id = p_case
$$;

CREATE OR REPLACE FUNCTION booking.retention_case_settled(p_case uuid) RETURNS boolean
    LANGUAGE sql
    STABLE
    SET search_path = pg_catalog
AS $$
    SELECT EXISTS (SELECT 1 FROM booking.trip_cases c
                    WHERE c.id = p_case
                      AND c.status IN ('completed', 'cancelled', 'new_inquiry', 'discovery', 'building',
                                       'proposal_sent'))
       AND NOT EXISTS (SELECT 1 FROM booking.b2b_holds h
                         JOIN booking.agency_invoice i
                           ON i.source_hold_id = h.id
                              OR i.id IN (SELECT l.invoice_id FROM booking.agency_invoice_line l
                                           WHERE l.source_hold_id = h.id)
                        WHERE h.trip_case_id = p_case AND i.status IN ('draft', 'issued'))
       AND NOT EXISTS (SELECT 1 FROM booking.supplier_bills b
                        WHERE b.trip_case_id = p_case AND b.status IN ('received', 'approved'))
       AND NOT EXISTS (SELECT 1 FROM booking.supplier_bookings s
                         JOIN booking.supplier_bill_items it ON it.supplier_booking_id = s.id
                         JOIN booking.supplier_bills b ON b.id = it.bill_id
                        WHERE s.trip_case_id = p_case AND b.status IN ('received', 'approved'))
$$;

CREATE OR REPLACE FUNCTION booking.retention_audit_in_scope(p_entity_type text, p_action text, p_before jsonb,
                                                            p_after jsonb) RETURNS boolean
    LANGUAGE sql
    IMMUTABLE
    SET search_path = pg_catalog
AS $$
    -- A closed list: an action a later release adds keeps its values until a migration names it here.
    SELECT coalesce(
        ((p_entity_type = 'trip_case'
              AND p_action IN ('trip_case.created', 'trip_case.updated', 'trip_case.status_changed',
                               'trip_case.assigned', 'trip_case.unassigned', 'trip_case.legacy_display_fixed'))
          OR (p_entity_type IN ('trip_case', 'trip_case_check')
              AND p_action IN ('trip_check.created', 'trip_check.updated', 'trip_check.personal_data_cleared')))
        AND NOT coalesce(p_after ? 'owner_self_approved' OR p_after ? 'auto_rule', false)
        AND NOT coalesce(p_before ? 'owner_self_approved' OR p_before ? 'auto_rule', false), false)
$$;

CREATE OR REPLACE FUNCTION booking.retention_redact_kind() RETURNS text
    LANGUAGE plpgsql
    STABLE
    SET search_path = pg_catalog
AS $$
DECLARE
    v_setting text := NULLIF(current_setting('booking.retention_redact', true), '');
    v_kind    text;
    v_switch  text;
BEGIN
    IF v_setting IS NULL THEN
        RETURN NULL;
    END IF;
    IF NULLIF(current_setting('app.tenant_id', true), '') IS NOT NULL
       OR NULLIF(current_setting('app.agency_scope', true), '') IS NOT NULL THEN
        RAISE EXCEPTION 'a retention run never runs with a tenant or an agency bound (bk-112)'
            USING ERRCODE = 'insufficient_privilege';
    END IF;
    IF v_setting !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
        RAISE EXCEPTION 'booking.retention_redact must be the id of a running retention job (bk-112)'
            USING ERRCODE = 'insufficient_privilege';
    END IF;
    SELECT j.kind INTO v_kind
      FROM booking.job j
     WHERE j.id = v_setting::uuid AND j.status = 'running'
       AND j.kind IN ('bk_retention_case_text', 'bk_retention_audit_redact');
    IF v_kind IS NULL THEN
        RAISE EXCEPTION 'booking.retention_redact names no running retention job (bk-112)'
            USING ERRCODE = 'insufficient_privilege';
    END IF;
    v_switch := CASE v_kind WHEN 'bk_retention_case_text' THEN 'retention_case_text_dry_run'
                            ELSE 'retention_audit_dry_run' END;
    IF booking.retention_policy_value(v_switch) IS DISTINCT FROM 'false'::jsonb THEN
        RAISE EXCEPTION 'the dry-run switch % is on: nothing is redacted (bk-112)', v_switch
            USING ERRCODE = 'insufficient_privilege';
    END IF;
    RETURN v_kind;
END $$;

COMMENT ON FUNCTION booking.retention_policy_value(text) IS
    'bk-112 (AA-1475): the approved pricing policy value in force today (UTC), NULL when there is none.';
COMMENT ON FUNCTION booking.retention_cutoff(text) IS
    'bk-112 (AA-1475): UTC midnight as many days ago as the retention window parameter says; raises 42501 without one.';
COMMENT ON FUNCTION booking.retention_case_last_change(uuid) IS
    'bk-112 (AA-1475): the later of a trip case''s end and the last change of the case, its versions and its '
    'supplier bookings: what retention_case_text_days counts from.';
COMMENT ON FUNCTION booking.retention_case_settled(uuid) IS
    'bk-112 (AA-1475): a closed or never sold trip case with no draft or issued agency invoice and no received or '
    'approved supplier bill.';
COMMENT ON FUNCTION booking.retention_audit_in_scope(text, text, jsonb, jsonb) IS
    'bk-112 (AA-1475): the audit rows retention_audit_redact_days covers: trip case and trip check edits, never a row '
    'of money or an approval.';
COMMENT ON FUNCTION booking.retention_redact_kind() IS
    'bk-112 (AA-1475): NULL outside a retention run; inside one (booking.retention_redact = the id of a running '
    'bk_retention_case_text or bk_retention_audit_redact job, no tenant bound, its dry-run switch off) the kind; any '
    'other value raises 42501.';

REVOKE ALL ON FUNCTION booking.retention_policy_value(text), booking.retention_cutoff(text),
    booking.retention_case_last_change(uuid), booking.retention_case_settled(uuid),
    booking.retention_audit_in_scope(text, text, jsonb, jsonb), booking.retention_redact_kind() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION booking.retention_policy_value(text), booking.retention_cutoff(text),
    booking.retention_case_last_change(uuid), booking.retention_case_settled(uuid),
    booking.retention_audit_in_scope(text, text, jsonb, jsonb), booking.retention_redact_kind() TO booking;

-- ── 3. The two append-only guards: the bk-109 bodies, plus the retention path ────────────────────────────────────
CREATE OR REPLACE FUNCTION booking.audit_logs_erase_guard() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path = pg_catalog
AS $$
DECLARE
    v_tenant  uuid := booking.tenant_erase_tenant();
    v_subject uuid[];
    v_marker  jsonb;
BEGIN
    IF v_tenant IS NOT NULL THEN
        v_marker := '{"redacted": "tenant_erased"}'::jsonb;
        IF OLD.entity_id IS NULL OR NOT EXISTS (
               SELECT 1 FROM booking.tenant_erase_scope(v_tenant) AS s(id) WHERE s.id = OLD.entity_id) THEN
            RAISE EXCEPTION 'audit row %: its entity is not in the erased tenant''s scope', OLD.id
                USING ERRCODE = 'insufficient_privilege';
        END IF;
    ELSE
        v_subject := booking.subject_erase_cases();
        IF v_subject IS NOT NULL THEN
            v_marker := '{"redacted": "subject_erased"}'::jsonb;
            IF OLD.entity_id IS NULL OR NOT (OLD.entity_id = ANY (v_subject)) THEN
                RAISE EXCEPTION 'audit row %: its entity is not in the erased subject''s scope', OLD.id
                    USING ERRCODE = 'insufficient_privilege';
            END IF;
        ELSIF booking.retention_redact_kind() = 'bk_retention_audit_redact' THEN
            v_marker := '{"redacted": "retention"}'::jsonb;
            IF NOT booking.retention_audit_in_scope(OLD.entity_type, OLD.action, OLD.before, OLD.after) THEN
                RAISE EXCEPTION 'audit row %: not a trip case row the retention window covers', OLD.id
                    USING ERRCODE = 'insufficient_privilege';
            END IF;
            IF NOT (OLD.created_at < booking.retention_cutoff('retention_audit_redact_days')) THEN
                RAISE EXCEPTION 'audit row %: still inside its retention window', OLD.id
                    USING ERRCODE = 'insufficient_privilege';
            END IF;
        ELSE
            RAISE EXCEPTION 'booking.audit_logs is append-only (bk-001): only a tenant erasure (bk-057), a subject '
                'erasure (bk-109) or a live retention run (bk-112) redacts a row'
                USING ERRCODE = 'insufficient_privilege';
        END IF;
    END IF;
    IF (NEW.id, NEW.actor_type, NEW.actor_id, NEW.actor_ref, NEW.action, NEW.entity_type, NEW.entity_id,
        NEW.created_at)
       IS DISTINCT FROM (OLD.id, OLD.actor_type, OLD.actor_id, OLD.actor_ref, OLD.action, OLD.entity_type,
                         OLD.entity_id, OLD.created_at) THEN
        RAISE EXCEPTION 'audit row %: a redaction changes before / after / entity_label / summary only', OLD.id
            USING ERRCODE = 'check_violation';
    END IF;
    IF (NEW.before IS NOT NULL AND NEW.before <> v_marker) OR (NEW.after IS NOT NULL AND NEW.after <> v_marker)
       OR (NEW.entity_label IS NOT NULL AND NEW.entity_label IS DISTINCT FROM OLD.entity_label)
       OR (NEW.summary IS NOT NULL AND NEW.summary <> '[redacted]' AND NEW.summary IS DISTINCT FROM OLD.summary) THEN
        RAISE EXCEPTION 'audit row %: a redaction writes only NULL or the redaction marker', OLD.id
            USING ERRCODE = 'check_violation';
    END IF;
    RETURN NEW;
END $$;

COMMENT ON FUNCTION booking.audit_logs_erase_guard() IS
    'bk-057 (AA-1093), bk-109 (AA-1443), bk-112 (AA-1475): audit_logs stays append-only. Inside an opened tenant or '
    'subject erasure a row of that scope, and inside a live bk_retention_audit_redact run a trip case row past '
    'retention_audit_redact_days, may only set before / after to NULL or the marker ({"redacted":"tenant_erased"}, '
    '{"redacted":"subject_erased"}, {"redacted":"retention"}), entity_label to NULL and summary to NULL or '
    '''[redacted]''.';

CREATE OR REPLACE FUNCTION booking.trip_case_status_history_erase_guard() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path = pg_catalog
AS $$
DECLARE
    v_tenant  uuid := booking.tenant_erase_tenant();
    v_subject uuid[];
BEGIN
    IF v_tenant IS NOT NULL THEN
        IF NOT EXISTS (SELECT 1 FROM booking.trip_cases c
                        WHERE c.id = OLD.trip_case_id AND c.channel = 'b2b' AND c.party_tenant_id = v_tenant) THEN
            RAISE EXCEPTION 'status history row %: not a B2B trip case of the erased tenant', OLD.id
                USING ERRCODE = 'insufficient_privilege';
        END IF;
    ELSE
        v_subject := booking.subject_erase_cases();
        IF v_subject IS NOT NULL THEN
            IF NOT (OLD.trip_case_id = ANY (v_subject)) THEN
                RAISE EXCEPTION 'status history row %: not a trip case of the erased subject', OLD.id
                    USING ERRCODE = 'insufficient_privilege';
            END IF;
        ELSIF booking.retention_redact_kind() = 'bk_retention_case_text' THEN
            IF NOT booking.retention_case_settled(OLD.trip_case_id) THEN
                RAISE EXCEPTION 'status history row %: its trip case is open or has an unpaid invoice or bill', OLD.id
                    USING ERRCODE = 'insufficient_privilege';
            END IF;
            IF (booking.retention_case_last_change(OLD.trip_case_id)
                    < booking.retention_cutoff('retention_case_text_days')) IS NOT TRUE THEN
                RAISE EXCEPTION 'status history row %: its trip case is still inside its retention window', OLD.id
                    USING ERRCODE = 'insufficient_privilege';
            END IF;
        ELSE
            RAISE EXCEPTION 'booking.trip_case_status_history is append-only: only a tenant erasure (bk-057), a '
                'subject erasure (bk-109) or a live retention run (bk-112) clears a note'
                USING ERRCODE = 'insufficient_privilege';
        END IF;
    END IF;
    IF NEW.note IS NOT NULL
       OR (NEW.id, NEW.trip_case_id, NEW.from_status, NEW.to_status, NEW.changed_by, NEW.changed_at, NEW.seq)
          IS DISTINCT FROM (OLD.id, OLD.trip_case_id, OLD.from_status, OLD.to_status, OLD.changed_by, OLD.changed_at,
                            OLD.seq) THEN
        RAISE EXCEPTION 'status history row %: a redaction only clears the note', OLD.id
            USING ERRCODE = 'check_violation';
    END IF;
    RETURN NEW;
END $$;

COMMENT ON FUNCTION booking.trip_case_status_history_erase_guard() IS
    'bk-057 (AA-1093), bk-109 (AA-1443), bk-112 (AA-1475): the status history stays append-only. Inside an opened '
    'tenant erasure (a B2B case of that tenant), an opened subject erasure (a case of that subject) or a live '
    'bk_retention_case_text run (a settled case past retention_case_text_days) an update may only set note to NULL.';

-- ── 4. Post-check and registration ──────────────────────────────────────────────────────────────────────────────
DO $$
DECLARE
    n integer;
BEGIN
    SELECT count(*) INTO n
    FROM booking.pricing_policy p
    JOIN booking.pricing_policy_events a ON a.policy_id = p.id AND a.event = 'approved'
    WHERE p.created_by = 'seed:bk-112' AND p.version_no = 1;
    IF n <> 7 THEN
        RAISE EXCEPTION 'bk-112: % of the 7 retention parameters have an approved version 1', n
            USING HINT = 'A key already had a version 1 made by someone else; the seed must not overwrite it.';
    END IF;
END
$$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('bk-112', now(), 'AA-1475 retention: 7 settings and the retention path of the two append-only guards')
ON CONFLICT (version) DO NOTHING;

COMMIT;
