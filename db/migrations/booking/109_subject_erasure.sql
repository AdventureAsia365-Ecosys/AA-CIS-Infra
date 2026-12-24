-- Migration bk-109: AA-1443 (go-live gate GL-28) — the Booking half of a traveller (data subject) erasure: the
-- opening of a subject erasure, its scope, the narrow write paths the redaction needs on the append-only tables, and
-- (root docs/legal/dsar-erasure-runbook.md section 3).
--
-- Owner: AA-Booking (key bk-NNN). AA-CIS-Infra Migration Sync copies it byte for byte to db/migrations/booking/ and
-- Migration Apply applies it on Dev as bk_owner once every job table is idle (root ADR 0017a). Never run it from a
-- laptop.
--
-- Why: the data-subject runbook section 3 needs a Booking erasure command, and since bk-057 the two append-only
-- tables (audit_logs, trip_case_status_history) take a redaction only inside an opened TENANT erasure, for rows of
-- that tenant's B2B footprint. A traveller's b2c history case belongs to no tenant, and erasing one person must not
-- open a whole agency. booking.retired_b2c_record (bk-076) stays owner-only: its personal keys are redacted by the
-- reviewed bk_owner run-script of the runbook (section 3 step 4), not by role booking.
--
-- What:
--   1. booking.subject_erase_scope(p_cases uuid[], p_inbox uuid[]): the ids a subject erasure redacts the
--      notifications and audit rows of: the trip cases, their checks, supplier bookings and versions, and the inbox
--      events of the person. SECURITY INVOKER, STABLE.
--   2. booking.subject_erase_cases(): NULL outside a subject erasure. Inside one (GUC booking.subject_erase set, no
--      tenant bound) the scope ids of the ok DRY RUN audit row the GUC names: an audit_logs row of action
--      'subject.erase_dry_run', actor_ref 'system:bk_subject_erase', entity_type 'subject_erasure', whose after holds
--      trip_case_ids and inbox_event_ids (ids only). Any other value raises 42501.
--   3. audit_logs_erase_guard and trip_case_status_history_erase_guard (bk-057) replaced: the tenant path is
--      unchanged; a subject erasure may only redact rows of its scope (audit: before / after -> NULL or
--      {"redacted": "subject_erased"}, entity_label -> NULL, summary -> NULL or '[redacted]'; status history: note ->
--      NULL, and only on a case of the scope).
--   4. Register bk-109.
--
-- Class: contract (root ADR 0017 d3): replaced guard functions of existing triggers. MIG-4: shipped alone in a
-- migration-only PR, applied on Dev, then the AA-1443 code PR raises readiness to it. The running code never sets
-- booking.subject_erase, so nothing changes for it.
-- DM-6.1: no new column. DM-7.1: no new table (the run record is an audit_logs row).
-- Locks: CREATE OR REPLACE FUNCTION locks nothing; lock_timeout 5s.
-- Re-runnable (the Integration Tests replay every file): CREATE OR REPLACE, repeatable grants, ON CONFLICT DO NOTHING.
-- Undo (a later bk- file, after the code is reverted): restore the bk-057 bodies of the two guards; DROP the two
-- subject_erase_* functions.

BEGIN;

SET LOCAL lock_timeout = '5s';

DO $$
BEGIN
    IF current_user <> 'bk_owner' THEN
        RAISE EXCEPTION 'bk-109: expected to run as bk_owner (live owner of schema booking), running as %',
            current_user;
    END IF;
    IF to_regprocedure('booking.tenant_erase_tenant()') IS NULL THEN
        RAISE EXCEPTION 'bk-109: needs bk-057 first';
    END IF;
    IF EXISTS (SELECT 1 FROM shared.schema_versions
                WHERE version = 'bk-109' AND description NOT LIKE 'AA-1443 subject erasure:%') THEN
        RAISE EXCEPTION 'bk-109: the key is already held by another migration (not AA-1443): renumber one';
    END IF;
END $$;

-- ── 1. The scope of a subject erasure ───────────────────────────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION booking.subject_erase_scope(p_cases uuid[], p_inbox uuid[]) RETURNS SETOF uuid
    LANGUAGE sql
    STABLE
AS $$
    SELECT id FROM booking.trip_cases WHERE id = ANY (p_cases)
    UNION ALL SELECT id FROM booking.trip_case_checks WHERE trip_case_id = ANY (p_cases)
    UNION ALL SELECT id FROM booking.supplier_bookings WHERE trip_case_id = ANY (p_cases)
    UNION ALL SELECT id FROM booking.trip_case_versions WHERE trip_case_id = ANY (p_cases)
    UNION ALL SELECT id FROM booking.inbox_events WHERE id = ANY (p_inbox)
$$;

COMMENT ON FUNCTION booking.subject_erase_scope(uuid[], uuid[]) IS
    'bk-109 (AA-1443): ids of one data subject''s footprint (the trip cases, their checks, supplier bookings and '
    'versions, the inbox events). A subject erasure redacts the notifications and audit rows of exactly these ids.';

REVOKE ALL ON FUNCTION booking.subject_erase_scope(uuid[], uuid[]) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION booking.subject_erase_scope(uuid[], uuid[]) TO booking;

-- ── 2. The opening of a subject erasure ─────────────────────────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION booking.subject_erase_cases() RETURNS uuid[]
    LANGUAGE plpgsql
    STABLE
    SET search_path = pg_catalog
AS $$
DECLARE
    v_setting text := NULLIF(current_setting('booking.subject_erase', true), '');
    v_after   jsonb;
    v_cases   uuid[];
    v_inbox   uuid[];
BEGIN
    IF v_setting IS NULL THEN
        RETURN NULL;
    END IF;
    IF NULLIF(current_setting('app.tenant_id', true), '') IS NOT NULL THEN
        RAISE EXCEPTION 'a subject erasure never runs with a tenant bound (bk-109)'
            USING ERRCODE = 'insufficient_privilege';
    END IF;
    IF v_setting !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
        RAISE EXCEPTION 'booking.subject_erase must be the id of an ok subject erasure DRY RUN audit row (bk-109)'
            USING ERRCODE = 'insufficient_privilege';
    END IF;
    SELECT a.after INTO v_after
      FROM booking.audit_logs a
     WHERE a.id = v_setting::uuid AND a.action = 'subject.erase_dry_run' AND a.actor_ref = 'system:bk_subject_erase'
       AND a.entity_type = 'subject_erasure' AND jsonb_typeof(a.after -> 'trip_case_ids') = 'array'
       AND jsonb_typeof(a.after -> 'inbox_event_ids') = 'array';
    IF v_after IS NULL THEN
        RAISE EXCEPTION 'booking.subject_erase names no subject erasure DRY RUN audit row (bk-109)'
            USING ERRCODE = 'insufficient_privilege';
    END IF;
    SELECT coalesce(array_agg(x::uuid), '{}') INTO v_cases FROM jsonb_array_elements_text(v_after -> 'trip_case_ids') x;
    SELECT coalesce(array_agg(x::uuid), '{}') INTO v_inbox FROM jsonb_array_elements_text(v_after -> 'inbox_event_ids') x;
    RETURN ARRAY(SELECT booking.subject_erase_scope(v_cases, v_inbox));
END $$;

COMMENT ON FUNCTION booking.subject_erase_cases() IS
    'bk-109 (AA-1443): NULL outside a subject erasure; inside one (booking.subject_erase set, no tenant bound) the '
    'scope ids (subject_erase_scope) of the subject erasure DRY RUN audit row the setting names; any other value '
    'raises 42501.';

REVOKE ALL ON FUNCTION booking.subject_erase_cases() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION booking.subject_erase_cases() TO booking;

-- ── 3. The two append-only guards: the bk-057 tenant path, plus the subject path ─────────────────────────────────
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
        IF v_subject IS NULL THEN
            RAISE EXCEPTION 'booking.audit_logs is append-only (bk-001): only a tenant erasure (bk-057) or a subject '
                'erasure (bk-109) redacts a row' USING ERRCODE = 'insufficient_privilege';
        END IF;
        v_marker := '{"redacted": "subject_erased"}'::jsonb;
        IF OLD.entity_id IS NULL OR NOT (OLD.entity_id = ANY (v_subject)) THEN
            RAISE EXCEPTION 'audit row %: its entity is not in the erased subject''s scope', OLD.id
                USING ERRCODE = 'insufficient_privilege';
        END IF;
    END IF;
    IF (NEW.id, NEW.actor_type, NEW.actor_id, NEW.actor_ref, NEW.action, NEW.entity_type, NEW.entity_id,
        NEW.created_at)
       IS DISTINCT FROM (OLD.id, OLD.actor_type, OLD.actor_id, OLD.actor_ref, OLD.action, OLD.entity_type,
                         OLD.entity_id, OLD.created_at) THEN
        RAISE EXCEPTION 'audit row %: an erasure redacts before / after / entity_label / summary only', OLD.id
            USING ERRCODE = 'check_violation';
    END IF;
    IF (NEW.before IS NOT NULL AND NEW.before <> v_marker) OR (NEW.after IS NOT NULL AND NEW.after <> v_marker)
       OR (NEW.entity_label IS NOT NULL AND NEW.entity_label IS DISTINCT FROM OLD.entity_label)
       OR (NEW.summary IS NOT NULL AND NEW.summary <> '[redacted]' AND NEW.summary IS DISTINCT FROM OLD.summary) THEN
        RAISE EXCEPTION 'audit row %: an erasure writes only NULL or the redaction marker', OLD.id
            USING ERRCODE = 'check_violation';
    END IF;
    RETURN NEW;
END $$;

COMMENT ON FUNCTION booking.audit_logs_erase_guard() IS
    'bk-057 (AA-1093), bk-109 (AA-1443): audit_logs stays append-only; inside an opened tenant erasure an update of '
    'a row whose entity is in that tenant''s scope, or inside an opened subject erasure of a row whose entity is in '
    'that subject''s scope, may only set before / after to NULL or the marker ({"redacted":"tenant_erased"}, '
    '{"redacted":"subject_erased"}), entity_label to NULL and summary to NULL or ''[redacted]''.';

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
        IF v_subject IS NULL THEN
            RAISE EXCEPTION 'booking.trip_case_status_history is append-only: only a tenant erasure (bk-057) or a '
                'subject erasure (bk-109) clears a note' USING ERRCODE = 'insufficient_privilege';
        END IF;
        IF NOT (OLD.trip_case_id = ANY (v_subject)) THEN
            RAISE EXCEPTION 'status history row %: not a trip case of the erased subject', OLD.id
                USING ERRCODE = 'insufficient_privilege';
        END IF;
    END IF;
    IF NEW.note IS NOT NULL
       OR (NEW.id, NEW.trip_case_id, NEW.from_status, NEW.to_status, NEW.changed_by, NEW.changed_at, NEW.seq)
          IS DISTINCT FROM (OLD.id, OLD.trip_case_id, OLD.from_status, OLD.to_status, OLD.changed_by, OLD.changed_at,
                            OLD.seq) THEN
        RAISE EXCEPTION 'status history row %: an erasure only clears the note', OLD.id
            USING ERRCODE = 'check_violation';
    END IF;
    RETURN NEW;
END $$;

COMMENT ON FUNCTION booking.trip_case_status_history_erase_guard() IS
    'bk-057 (AA-1093), bk-109 (AA-1443): the status history stays append-only; inside an opened tenant erasure '
    '(a B2B case of that tenant) or an opened subject erasure (a case of that subject) an update may only set note to '
    'NULL.';

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('bk-109', now(), 'AA-1443 subject erasure: opening, scope and guards')
ON CONFLICT (version) DO NOTHING;

COMMIT;
