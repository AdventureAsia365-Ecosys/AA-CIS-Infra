-- Migration crm-116: AA-1340 (root ADR 0025) — the counts of the staff Today page over many agencies in one call,
-- instead of one transaction with several round trips per agency.
--
-- Owner: AA-Partner (api/migrations/116_staff_today_counts.sql). AA-CIS-Infra db/migrations/crm/ holds the byte
-- copy Migration Apply runs. The number is assigned at ship (tools/github/mig_number.py).
--
-- What:
--   1. crm.staff_today_counts(...): one row per agency of p_agencies that the caller's gates let through: its status,
--      its calendar day, counts and times. No name, no id but the agency's own, no personal data.
--   2. Register crm-116.
--
-- SECURITY INVOKER on purpose. The function reads as crm_app under the FORCE RLS policy tenant_isolation: for each
-- agency it sets app.tenant_id for the transaction (what app.tenancy.staff_tx / ops_tx do), counts, and puts the
-- caller's value back before it returns. An error needs no handler: PostgreSQL undoes a transaction-local setting when
-- the transaction, or the savepoint around the call, rolls back. A definer function would read past the policy. Every
-- statement also names its agency (tenant_id = v_agency), so a role that skips RLS gets the same rows, never more. It
-- gives crm_app nothing new: crm_app sets app.tenant_id itself on every request.
--
-- The gates, one agency at a time, before anything of it is counted:
--   - the agency exists and is not in the trash;
--   - its status is in p_ops_statuses or p_session_statuses (app.tenancy OPS_STATUSES and STAFF_STATUSES). Ops counts,
--     grants and sessions each read only behind their own list; a NULL or empty list opens nothing, which is how a
--     caller without the group is served;
--   - unless p_synthetic_only is false (NULL counts as true), a synthetic agency that is not the pilot (the Dev-only
--     E2E staff identity, root ADR 0006a A10c).
--
-- The WHERE of each count is the text of the list its row opens (MISSING_WHERE, WITHDRAWN_WHERE, OPEN_WHERE,
-- GRANT_SUMMARY_SQL, _LIVE in the API). tests/unit/test_aa1340_counts_where.py compares the texts and
-- tests/integration/test_aa1340_counts_fn_db.py the numbers: a list that changes needs a new version of this function.
--
-- Behaviour on apply: none for running code (nothing calls it before the code PR).
--
-- Class: contract (a function with a grant; no migrate directive line). Migration-only PR first (MIG-4); the code PR
-- raises readiness. No new table (no DM-7.1 row), no personal data, no crm.erase_subject change.
--
-- Rollback (a new forward migration, after the code is reverted): DROP FUNCTION crm.staff_today_counts(uuid[], text[],
-- text[], text[], text, text, boolean, integer, integer, text), as crm_owner.
--
-- Runs as crm_owner, one BEGIN … COMMIT block, no role DDL. Re-runnable (CREATE OR REPLACE, ON CONFLICT DO NOTHING).

BEGIN;

SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '1min';

-- ── Guard 0: runs as the owner, after the tables it reads ────────────────────────────────────────
DO $$
BEGIN
    IF current_user <> 'crm_owner' THEN
        RAISE EXCEPTION 'crm-116: must run as crm_owner (Migration Apply live-owner switch), runs as %',
            current_user;
    END IF;
    IF to_regclass('crm.support_session') IS NULL OR to_regclass('crm.ops_release') IS NULL
       OR to_regclass('crm.aa_extra_night_request') IS NULL THEN
        RAISE EXCEPTION 'crm-116: crm-033, crm-034 and crm-080 land first';
    END IF;
    IF EXISTS (SELECT 1 FROM shared.schema_versions
                WHERE version = 'crm-116' AND description NOT LIKE 'AA-1340 staff Today counts:%') THEN
        RAISE EXCEPTION 'crm-116: the key crm-116 is already held by another migration (not AA-1340): renumber one';
    END IF;
END $$;

-- ── 1. crm.staff_today_counts ────────────────────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION crm.staff_today_counts(p_agencies uuid[], p_ops_statuses text[],
                                                  p_session_statuses text[], p_grant_statuses text[],
                                                  p_staff_iss text, p_staff_sub text, p_synthetic_only boolean,
                                                  p_due_days integer, p_past_days integer, p_default_tz text)
    RETURNS TABLE (agency_id uuid, agency_status text, local_day date,
                   missing integer, missing_due date,
                   withdrawn integer, withdrawn_oldest timestamptz,
                   extra_nights integer, extra_nights_oldest timestamptz,
                   waiting integer, waiting_oldest timestamptz, waiting_due timestamptz,
                   support_sessions integer, support_oldest timestamptz, support_due timestamptz,
                   breakglass_sessions integer, breakglass_oldest timestamptz, breakglass_due timestamptz)
    LANGUAGE plpgsql
    VOLATILE
    SECURITY INVOKER
    SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_before text := current_setting('app.tenant_id', true);
    v_agency uuid;
    v_synthetic boolean;
    v_tz text;
    v_until date;
    v_since date;
BEGIN
    FOR v_agency IN SELECT DISTINCT a.id FROM unnest(p_agencies) AS a(id) WHERE a.id IS NOT NULL ORDER BY a.id LOOP
        PERFORM set_config('app.tenant_id', v_agency::text, true);

        SELECT t.status, t.is_synthetic IS TRUE AND t.is_pilot IS NOT TRUE INTO agency_status, v_synthetic
          FROM crm.tenant t WHERE t.tenant_id = v_agency AND t.deleted_at IS NULL;
        CONTINUE WHEN NOT FOUND;
        CONTINUE WHEN (agency_status = ANY (p_ops_statuses) OR agency_status = ANY (p_session_statuses)) IS NOT TRUE;
        CONTINUE WHEN p_synthetic_only IS NOT FALSE AND NOT v_synthetic;

        agency_id := v_agency;
        v_tz := coalesce((SELECT s.timezone FROM crm.tenant_settings s WHERE s.tenant_id = v_agency), p_default_tz);
        local_day := (now() AT TIME ZONE v_tz)::date;
        missing := 0; missing_due := NULL;
        withdrawn := 0; withdrawn_oldest := NULL;
        extra_nights := 0; extra_nights_oldest := NULL;
        waiting := 0; waiting_oldest := NULL; waiting_due := NULL;
        support_sessions := 0; support_oldest := NULL; support_due := NULL;
        breakglass_sessions := 0; breakglass_oldest := NULL; breakglass_due := NULL;

        IF agency_status = ANY (p_ops_statuses) THEN
            v_until := local_day + p_due_days;
            v_since := local_day - p_past_days;
            -- Due p_due_days before departure, or on the day it was released when the booking came later than that.
            SELECT count(*), min(greatest(r.start_date - p_due_days, (r.released_at AT TIME ZONE v_tz)::date))
              INTO missing, missing_due
              FROM crm.ops_release r
             WHERE r.tenant_id = v_agency
               AND r.purged_at IS NULL AND r.withdrawn_at IS NULL AND NOT r.complete
               AND r.start_date BETWEEN local_day AND v_until;
            SELECT count(*), min(r.withdrawn_at) INTO withdrawn, withdrawn_oldest
              FROM crm.ops_release r
             WHERE r.tenant_id = v_agency
               AND r.withdrawn_at IS NOT NULL AND r.withdrawn_at >= v_since;
            SELECT count(*), min(x.created_at) INTO extra_nights, extra_nights_oldest
              FROM crm.aa_extra_night_request x
             WHERE x.tenant_id = v_agency
               AND status = 'open' AND deleted_at IS NULL;
        END IF;

        IF agency_status = ANY (p_grant_statuses) THEN
            SELECT count(*), min(g.starts_at), min(g.expires_at) INTO waiting, waiting_oldest, waiting_due
              FROM crm.support_grant g
             WHERE g.tenant_id = v_agency
               AND g.status = 'active' AND g.expires_at > now()
               AND NOT EXISTS (SELECT 1 FROM crm.support_session s WHERE s.support_grant_id = g.support_grant_id);
        END IF;

        IF agency_status = ANY (p_session_statuses) THEN
            SELECT count(*) FILTER (WHERE s.kind = 'support'),
                   min(s.started_at) FILTER (WHERE s.kind = 'support'),
                   min(s.expires_at) FILTER (WHERE s.kind = 'support'),
                   count(*) FILTER (WHERE s.kind = 'breakglass'),
                   min(s.started_at) FILTER (WHERE s.kind = 'breakglass'),
                   min(s.expires_at) FILTER (WHERE s.kind = 'breakglass')
              INTO support_sessions, support_oldest, support_due,
                   breakglass_sessions, breakglass_oldest, breakglass_due
              FROM crm.support_session s
              LEFT JOIN crm.support_grant g ON g.support_grant_id = s.support_grant_id
             WHERE s.tenant_id = v_agency AND s.staff_iss = p_staff_iss AND s.staff_sub = p_staff_sub
               AND s.status = 'active' AND s.expires_at > now()
               AND (s.kind = 'breakglass' OR (g.status = 'active' AND g.expires_at > now()));
        END IF;
        RETURN NEXT;
    END LOOP;
    PERFORM set_config('app.tenant_id', coalesce(v_before, ''), true);
END;
$$;
REVOKE ALL ON FUNCTION crm.staff_today_counts(uuid[], text[], text[], text[], text, text, boolean, integer, integer,
                                              text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION crm.staff_today_counts(uuid[], text[], text[], text[], text, text, boolean, integer,
                                                 integer, text) TO crm_app;
COMMENT ON FUNCTION crm.staff_today_counts(uuid[], text[], text[], text[], text, text, boolean, integer, integer, text) IS 'AA-1340 (crm-116): the counts of the staff Today page (GET /crm/staff/v1/today), one row per agency of p_agencies that is not in the trash, has a status of p_ops_statuses or p_session_statuses and, unless p_synthetic_only is false, is synthetic and not the pilot. Counts and times only. SECURITY INVOKER: it sets app.tenant_id per agency under the RLS of crm_app and puts the caller''s value back. EXECUTE crm_app.';

-- ── Post-check ────────────────────────────────────────────────────────────────────────────────────
DO $$
DECLARE
    v_fn regprocedure :=
        'crm.staff_today_counts(uuid[],text[],text[],text[],text,text,boolean,integer,integer,text)'::regprocedure;
BEGIN
    IF (SELECT p.prosecdef FROM pg_proc p WHERE p.oid = v_fn) THEN
        RAISE EXCEPTION 'crm-116: crm.staff_today_counts must be SECURITY INVOKER';
    END IF;
    IF NOT has_function_privilege('crm_app', v_fn, 'EXECUTE') THEN
        RAISE EXCEPTION 'crm-116: crm_app cannot execute crm.staff_today_counts';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('crm-116', now(), 'AA-1340 staff Today counts: crm.staff_today_counts (one row of counts per agency, SECURITY INVOKER under crm_app RLS)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
