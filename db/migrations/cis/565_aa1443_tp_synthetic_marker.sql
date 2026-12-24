-- Migration 565: AA-1443 (S321, go-live gate GL-28) — catalog.v_tenant_tripplanner_v1 appends is_synthetic, so
-- TripPlanner's erasure jobs can tell a synthetic tenant on Dev.
--
-- Why. Live on Dev (S321) an apply of TripPlanner's tp_traveller_erase was refused tenant_markers_unknown: outside prod
-- an erasure apply touches only rows of tenants CIS marks synthetic, and TripPlanner reads that marker only from
-- catalog.v_tenant_erasure_v1 (one row per ERASURE REQUEST, so an ordinary synthetic tenant has none) or
-- catalog.v_tenant_account_v1 (Booking's only). The view TripPlanner is granted already carries is_pilot (560).
--
-- What:
--   1. catalog.v_tenant_tripplanner_v1 appends is_synthetic = (is_canary IS TRUE AND NOT is_pilot), exactly the rule
--      of 401 (catalog.v_tenant_account_v1.is_synthetic). 560's statement with one more column; catalog_owner holds
--      SELECT (is_canary) on shared.tenants since 401 and SELECT (is_pilot) since 357. Contract tenant.entitlements.v1
--      1.15, additive. No new grant: tripplanner keeps SELECT on the view, and nobody else gets it.
--   2. Register the file.
--
-- Behaviour on apply. TripPlanner names its columns, so nothing changes until the AA-TripPlanner-Web PR of AA-1443
-- reads it (backend/jobs/tenant_target.py MARKER_SOURCES, feature-detected by column; before this file its reader
-- keeps the old answer). From then on an erasure apply outside prod passes the marker guard for a synthetic tenant
-- with a TripPlanner subscription. The view's least privilege is kept: a boolean per tenant, no account column.
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): a view change under the catalog.* recipe.
-- Applied on Dev by Infra Migration Apply when every job table is idle (root ADR 0017a), before the TripPlanner code
-- needs it. DM-6.1: no personal data. DM-7.1: no new table.
--
-- Recipe. As 560: GRANT CREATE ON SCHEMA catalog TO catalog_owner; SET LOCAL ROLE catalog_owner; the view; SET LOCAL
-- ROLE cis_owner; REVOKE CREATE. The conftest replay skips this file (its view needs 379 ... 560, skipped by the
-- replay); tests/integration/test_aa1443_migration_tp_synthetic_marker.py applies it.
--
-- Number. Assigned at ship by tools/github/mig_number.py (root).
--
-- Locks. One CREATE OR REPLACE VIEW (ACCESS EXCLUSIVE on the view until COMMIT, milliseconds). lock_timeout 5s.
-- Idempotent, one transaction, self-registering.
--
-- Rollback: none needed (contract v1: columns are only appended); a reader that should stop using it reverts its code.

BEGIN;
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '1min';

-- ── Preconditions (as the file's role: cis_owner on Dev) ─────────────────────────────────────────────────────────
DO $$
BEGIN
    IF (SELECT count(*) FROM shared.schema_versions WHERE version IN ('401', '560')) <> 2 THEN
        RAISE EXCEPTION 'migration 565: apply 401 and 560 first';
    END IF;
    IF (SELECT pg_get_userbyid(nspowner) FROM pg_namespace WHERE nspname = 'catalog') IS DISTINCT FROM 'cis_owner' THEN
        RAISE EXCEPTION 'migration 565: schema catalog is not owned by cis_owner (apply 245 first)';
    END IF;
    IF NOT has_column_privilege('catalog_owner', 'shared.tenants', 'is_canary', 'SELECT') THEN
        RAISE EXCEPTION 'migration 565: catalog_owner cannot read shared.tenants.is_canary (apply 401 first)';
    END IF;
END $$;

-- ── 1. The synthetic marker on TripPlanner's tenant view ─────────────────────────────────────────────────────────
GRANT CREATE ON SCHEMA catalog TO catalog_owner;
SET LOCAL ROLE catalog_owner;

CREATE OR REPLACE VIEW catalog.v_tenant_tripplanner_v1 WITH (security_barrier = true) AS
SELECT t.tenant_id,
       t.slug::text AS slug,
       t.name::text AS name,
       t.kind,
       t.account_status,
       t.account_status IN ('trial', 'active', 'past_due') AS in_service,
       t.account_status IN ('trial', 'active', 'past_due')
           AND EXISTS (SELECT 1 FROM shared.v_tenant_entitlement_resolved r
                        WHERE r.tenant_id = t.tenant_id AND r.feature_key = 'tp.hosted') AS served,
       EXISTS (SELECT 1 FROM shared.v_tenant_entitlement_resolved r
                WHERE r.tenant_id = t.tenant_id AND r.feature_key = 'tp.launcher') AS tp_launcher,
       EXISTS (SELECT 1 FROM shared.v_tenant_entitlement_resolved r
                WHERE r.tenant_id = t.tenant_id AND r.feature_key = 'tp.branding') AS tp_branding,
       COALESCE(site.theme, '{}'::jsonb) AS theme,
       COALESCE(site.locale, 'en') AS locale,
       crm.live AS crm_core,
       route.channel AS lead_channel,
       CASE WHEN route.channel = 'webhook' THEN site.lead_webhook_url END AS lead_webhook_url,
       CASE WHEN route.channel = 'email' THEN site.lead_email END AS lead_email,
       ARRAY(SELECT d.domain FROM shared.tenant_tripplanner_domain d
              WHERE d.tenant_id = t.tenant_id AND d.status = 'active'
              ORDER BY d.domain) AS custom_domains,
       (SELECT r.limit_value FROM shared.v_tenant_entitlement_resolved r
         WHERE r.tenant_id = t.tenant_id AND r.feature_key = 'tp.ai_sessions')::integer AS ai_sessions_monthly,
       fallback.channel AS fallback_channel,
       CASE WHEN fallback.channel = 'webhook' THEN site.lead_webhook_url END AS fallback_webhook_url,
       CASE WHEN fallback.channel = 'email' THEN site.lead_email END AS fallback_email,
       -- 560: the pilot marker (the planning chat of a pilot agency is off until its own setting value says on)
       t.is_pilot,
       -- AA-1443: the synthetic marker, CIS's own rule (401): a canary tenant that is not the pilot
       (t.is_canary IS TRUE AND NOT t.is_pilot) AS is_synthetic
  FROM shared.tenants t
  LEFT JOIN shared.tenant_tripplanner_site site ON site.tenant_id = t.tenant_id
 CROSS JOIN LATERAL (
        SELECT EXISTS (SELECT 1 FROM shared.v_tenant_entitlement_resolved r
                        WHERE r.tenant_id = t.tenant_id AND r.feature_key = 'crm.core') AS live
       ) crm
 CROSS JOIN LATERAL (
        SELECT CASE WHEN site.lead_channel = 'webhook' AND site.lead_webhook_url IS NOT NULL THEN 'webhook'
                    WHEN site.lead_channel = 'email' AND site.lead_email IS NOT NULL THEN 'email'
                    ELSE 'none' END AS channel
       ) fallback
 CROSS JOIN LATERAL (
        SELECT CASE WHEN crm.live THEN 'crm' ELSE fallback.channel END AS channel
       ) route
 WHERE t.kind <> 'internal'
   AND EXISTS (SELECT 1 FROM shared.tenant_subscription s
                WHERE s.tenant_id = t.tenant_id AND s.product = 'tripplanner');


COMMENT ON VIEW catalog.v_tenant_tripplanner_v1 IS
    'AA-1038 R5 slices 2-3, AA-1090 R8, AA-1116, AA-1160, AA-1186, AA-1443 (379, 390, 429, 438, 474, 560, 565; '
    'contract tenant.entitlements.v1 1.15, root ADR 0019 d10, d11, b4): one row per tenant with a TripPlanner '
    'subscription (kind internal excluded) for the /{slug} site: the slug, the trading name (brand label), kind, the '
    'lifecycle status, in_service (trial, active, past_due), served (in service and tp.hosted live: answer /{slug} only '
    'then), tp_launcher, tp_branding (BO-8 badge), theme (kit token name -> #rrggbb) and locale; 390: crm_core and the '
    'resolved lead route with its target (crm while crm.core is live); 429: custom_domains, the active custom hosts of '
    'the site (served only when served is true); 438: ai_sessions_monthly (resolved tp.ai_sessions, NULL = no limit); '
    '474: the fallback route (fallback_channel webhook / email / none with its target: the route without the CRM '
    'add-on). TripPlanner sends a lead to the CRM only while the CRM pulled the tenant lately (its beacon), else to the '
    'fallback. 560: is_pilot (the planning chat is off for a pilot until its own setting value says on). AA-1443: '
    'is_synthetic (is_canary and not the pilot, the rule of catalog.v_tenant_account_v1; outside prod TripPlanner '
    'erases only rows of a synthetic tenant). A bound tenant reads AA master catalogue rows only. TripPlanner only. '
    'Contract v1: columns are only appended.';

GRANT SELECT ON catalog.v_tenant_tripplanner_v1 TO tripplanner;

DO $$
BEGIN
    RAISE NOTICE 'migration 565: as catalog_owner, % TripPlanner tenant(s), % of them synthetic',
        (SELECT count(*) FROM catalog.v_tenant_tripplanner_v1),
        (SELECT count(*) FROM catalog.v_tenant_tripplanner_v1 WHERE is_synthetic);
END $$;

SET LOCAL ROLE cis_owner;
REVOKE CREATE ON SCHEMA catalog FROM catalog_owner;

-- ── Closing check as cis_owner ───────────────────────────────────────────────────────────────────────────────────
DO $$
DECLARE
    v constant text := 'catalog.v_tenant_tripplanner_v1';
    r text;
    cols text;
BEGIN
    IF (SELECT pg_get_userbyid(relowner) FROM pg_class WHERE oid = v::regclass) <> 'catalog_owner' THEN
        RAISE EXCEPTION 'migration 565: % is not catalog_owner''s', v;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_class WHERE oid = v::regclass AND 'security_barrier=true' = ANY(reloptions)) THEN
        RAISE EXCEPTION 'migration 565: % is not security_barrier', v;
    END IF;
    IF NOT pg_catalog.has_table_privilege('tripplanner', v, 'SELECT') THEN
        RAISE EXCEPTION 'migration 565: tripplanner cannot read %', v;
    END IF;
    FOREACH r IN ARRAY ARRAY['booking', 'aa_app_user', 'cis_app', 'crm_app'] LOOP
        IF EXISTS (SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = r)
           AND pg_catalog.has_table_privilege(r, v, 'SELECT') THEN
            RAISE EXCEPTION 'migration 565: % can read % (tripplanner only)', r, v;
        END IF;
    END LOOP;
    SELECT string_agg(a.attname || ' ' || format_type(a.atttypid, a.atttypmod), ', ' ORDER BY a.attnum) INTO cols
      FROM pg_attribute a WHERE a.attrelid = v::regclass AND a.attnum > 0 AND NOT a.attisdropped;
    IF cols IS DISTINCT FROM 'tenant_id uuid, slug text, name text, kind text, account_status text, '
                             'in_service boolean, served boolean, tp_launcher boolean, tp_branding boolean, '
                             'theme jsonb, locale text, crm_core boolean, lead_channel text, '
                             'lead_webhook_url text, lead_email text, custom_domains text[], '
                             'ai_sessions_monthly integer, fallback_channel text, fallback_webhook_url text, '
                             'fallback_email text, is_pilot boolean, is_synthetic boolean' THEN
        RAISE EXCEPTION 'migration 565: % columns are %', v, cols;
    END IF;
    IF pg_catalog.has_schema_privilege('catalog_owner', 'catalog', 'CREATE') THEN
        RAISE EXCEPTION 'migration 565: catalog_owner still has CREATE on schema catalog';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('565', now(), 'AA-1443: is_synthetic on catalog.v_tenant_tripplanner_v1 (TripPlanner erasure marker)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
