-- Migration 580: AA-1486 — an agency's logo and introduction: columns on
-- shared.tenant_tripplanner_site, read by TripPlanner through catalog.v_tenant_tripplanner_v1. Schema only: nothing
-- writes or reads the columns yet.
--
-- What:
--   1. shared.tenant_tripplanner_site gains intro_text, logo_key, logo_sha256, logo_width, logo_height (all NULL for
--      every tenant) with their CHECKs. A CHECK is the hard outer bound of the stored value; the limits an agency meets
--      (file size, pixels, characters) are platform settings, seeded with the CIS writer that reads them (next file).
--      logo_key is the S3 key (a random uuid, never the tenant id: the path is public); logo_sha256 is the hash of the
--      stored WebP, NULL = no logo is shown (a removed logo keeps its key, so the next upload reuses the object).
--   2. catalog_owner gets column SELECT on the five columns, nothing more. cis_app's table grant (379) covers them.
--   3. catalog.v_tenant_tripplanner_v1 appends intro_text, logo_path, logo_width, logo_height: 565's statement with
--      four more columns. logo_path is relative to the photos CDN's root and carries ?v=<first 12 of the hash>;
--      it and both sizes are NULL without logo_sha256. Contract tenant.entitlements.v1 1.16, additive.
--   4. Register the file.
--
-- Behaviour on apply. None: TripPlanner names its columns, and every new value is NULL.
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): columns and CHECKs on an existing table and a
-- view change under the catalog.* recipe. Applied on Dev by Infra Migration Apply when every job table is idle (root
-- ADR 0017a), before the CIS writer and the TripPlanner reader. DM-6.1: no personal data (an agency's public brand).
-- DM-7.1: no new table; the row goes with its tenant.
--
-- Recipe. As 565: GRANT CREATE ON SCHEMA catalog TO catalog_owner; SET LOCAL ROLE catalog_owner; the view; SET LOCAL
-- ROLE cis_owner; REVOKE CREATE. The conftest replay skips this file (it needs 379 ... 565, skipped by the replay);
-- tests/integration/test_aa1486_migration_site_brand_columns.py applies it.
--
-- Number. Assigned at ship by tools/github/mig_number.py (root).
--
-- Locks. ACCESS EXCLUSIVE on the site table (one row per TripPlanner tenant, so the CHECK scans are instant) and on the
-- view until COMMIT, milliseconds. lock_timeout 5s. Idempotent, one transaction, self-registering.
--
-- Rollback: none needed (contract v1: columns are only appended; NULL columns change nothing).

BEGIN;
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '1min';

-- ── Preconditions (as the file's role: cis_owner on Dev) ─────────────────────────────────────────────────────────
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM shared.schema_versions WHERE version = '565') THEN
        RAISE EXCEPTION 'migration 580: apply 565 first';
    END IF;
    IF (SELECT pg_get_userbyid(nspowner) FROM pg_namespace WHERE nspname = 'catalog') IS DISTINCT FROM 'cis_owner' THEN
        RAISE EXCEPTION 'migration 580: schema catalog is not owned by cis_owner (apply 245 first)';
    END IF;
END $$;

-- ── 1. The agency's logo and introduction ────────────────────────────────────────────────────────────────────────
ALTER TABLE shared.tenant_tripplanner_site
    ADD COLUMN IF NOT EXISTS intro_text  text,
    ADD COLUMN IF NOT EXISTS logo_key    text,
    ADD COLUMN IF NOT EXISTS logo_sha256 text,
    ADD COLUMN IF NOT EXISTS logo_width  integer,
    ADD COLUMN IF NOT EXISTS logo_height integer;

ALTER TABLE shared.tenant_tripplanner_site DROP CONSTRAINT IF EXISTS tenant_tripplanner_site_intro_text_chk;
ALTER TABLE shared.tenant_tripplanner_site ADD CONSTRAINT tenant_tripplanner_site_intro_text_chk CHECK (
    char_length(intro_text) BETWEEN 1 AND 600 AND intro_text !~ '[[:cntrl:]]');
ALTER TABLE shared.tenant_tripplanner_site DROP CONSTRAINT IF EXISTS tenant_tripplanner_site_logo_key_chk;
ALTER TABLE shared.tenant_tripplanner_site ADD CONSTRAINT tenant_tripplanner_site_logo_key_chk CHECK (
    logo_key ~ '^photos/agency-logos/[0-9a-f-]{36}-logo[.]webp$');
ALTER TABLE shared.tenant_tripplanner_site DROP CONSTRAINT IF EXISTS tenant_tripplanner_site_logo_sha256_chk;
ALTER TABLE shared.tenant_tripplanner_site ADD CONSTRAINT tenant_tripplanner_site_logo_sha256_chk CHECK (
    logo_sha256 ~ '^[0-9a-f]{64}$');
ALTER TABLE shared.tenant_tripplanner_site DROP CONSTRAINT IF EXISTS tenant_tripplanner_site_logo_width_chk;
ALTER TABLE shared.tenant_tripplanner_site ADD CONSTRAINT tenant_tripplanner_site_logo_width_chk CHECK (
    logo_width BETWEEN 1 AND 960);
ALTER TABLE shared.tenant_tripplanner_site DROP CONSTRAINT IF EXISTS tenant_tripplanner_site_logo_height_chk;
ALTER TABLE shared.tenant_tripplanner_site ADD CONSTRAINT tenant_tripplanner_site_logo_height_chk CHECK (
    logo_height BETWEEN 1 AND 960);
ALTER TABLE shared.tenant_tripplanner_site DROP CONSTRAINT IF EXISTS tenant_tripplanner_site_logo_complete_chk;
ALTER TABLE shared.tenant_tripplanner_site ADD CONSTRAINT tenant_tripplanner_site_logo_complete_chk CHECK (
    logo_sha256 IS NULL
    OR (logo_key IS NOT NULL AND logo_width IS NOT NULL AND logo_height IS NOT NULL));

COMMENT ON COLUMN shared.tenant_tripplanner_site.intro_text IS
    'AA-1486 (580): the agency''s own introduction for its planner''s start page: plain text, one paragraph (no '
    'control characters). NULL = none.';
COMMENT ON COLUMN shared.tenant_tripplanner_site.logo_key IS
    'AA-1486 (580): S3 key of the agency''s logo (WebP re-encoded by CIS) in the photos bucket; the uuid is '
    'random, not the tenant id. Kept when the logo is removed. Not served: the catalog view derives logo_path from it.';
COMMENT ON COLUMN shared.tenant_tripplanner_site.logo_sha256 IS
    'AA-1486 (580): sha256 (hex) of the stored WebP; NULL = no logo is shown.';
COMMENT ON COLUMN shared.tenant_tripplanner_site.logo_width IS
    'AA-1486 (580): pixel width of the stored WebP.';
COMMENT ON COLUMN shared.tenant_tripplanner_site.logo_height IS
    'AA-1486 (580): pixel height of the stored WebP.';

-- ── 2. What catalog_owner may read (column grants, re-runnable) ──────────────────────────────────────────────────
GRANT SELECT (intro_text, logo_key, logo_sha256, logo_width, logo_height)
    ON shared.tenant_tripplanner_site TO catalog_owner;

-- ── 3. The TripPlanner tenant view, four columns appended ────────────────────────────────────────────────────────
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
       (t.is_canary IS TRUE AND NOT t.is_pilot) AS is_synthetic,
       -- AA-1486: the agency's own introduction and logo (all three logo columns NULL while no logo is shown)
       site.intro_text,
       CASE WHEN site.logo_sha256 IS NOT NULL
            THEN substr(site.logo_key, char_length('photos/') + 1) || '?v=' || left(site.logo_sha256, 12)
       END AS logo_path,
       CASE WHEN site.logo_sha256 IS NOT NULL THEN site.logo_width END AS logo_width,
       CASE WHEN site.logo_sha256 IS NOT NULL THEN site.logo_height END AS logo_height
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
    'AA-1038 R5 slices 2-3, AA-1090 R8, AA-1116, AA-1160, AA-1186, AA-1443, AA-1486 (379, 390, 429, 438, 474, '
    '560, 565, 580; contract tenant.entitlements.v1 1.16, root ADR 0019 d10, d11, b4): one row per tenant '
    'with a TripPlanner subscription (kind internal excluded) for the /{slug} site: the slug, the '
    'trading name (brand label), kind, the lifecycle status, in_service (trial, active, past_due), '
    'served (in service and tp.hosted live: answer /{slug} only '
    'then), tp_launcher, tp_branding (BO-8 badge), theme (kit token name -> #rrggbb) and locale; 390: crm_core and the '
    'resolved lead route with its target (crm while crm.core is live); 429: custom_domains, the active custom hosts of '
    'the site (served only when served is true); 438: ai_sessions_monthly (resolved tp.ai_sessions, NULL = no limit); '
    '474: the fallback route (fallback_channel webhook / email / none with its target: the route without the CRM '
    'add-on). TripPlanner sends a lead to the CRM only while the CRM pulled the tenant lately (its beacon), else to the '
    'fallback. 560: is_pilot (the planning chat is off for a pilot until its own setting value says on). AA-1443: '
    'is_synthetic (is_canary and not the pilot, the rule of catalog.v_tenant_account_v1; outside prod TripPlanner '
    'erases only rows of a synthetic tenant). AA-1486: intro_text (plain text) and logo_path (relative to the photos '
    'CDN root) with logo_width and logo_height; NULL = none. '
    'A bound tenant reads AA master catalogue rows only. TripPlanner only. '
    'Contract v1: columns are only appended.';

GRANT SELECT ON catalog.v_tenant_tripplanner_v1 TO tripplanner;

DO $$
BEGIN
    RAISE NOTICE 'migration 580: as catalog_owner, % TripPlanner tenant(s), % with a logo or an introduction',
        (SELECT count(*) FROM catalog.v_tenant_tripplanner_v1),
        (SELECT count(*) FROM catalog.v_tenant_tripplanner_v1 WHERE intro_text IS NOT NULL OR logo_path IS NOT NULL);
END $$;

SET LOCAL ROLE cis_owner;
REVOKE CREATE ON SCHEMA catalog FROM catalog_owner;

-- ── Closing check as cis_owner ───────────────────────────────────────────────────────────────────────────────────
DO $$
DECLARE
    v constant text := 'catalog.v_tenant_tripplanner_v1';
    r text;
    cols text;
    granted text;
    site constant text := 'shared.tenant_tripplanner_site';
BEGIN
    IF (SELECT pg_get_userbyid(relowner) FROM pg_class WHERE oid = v::regclass) <> 'catalog_owner' THEN
        RAISE EXCEPTION 'migration 580: % is not catalog_owner''s', v;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_class WHERE oid = v::regclass AND 'security_barrier=true' = ANY(reloptions)) THEN
        RAISE EXCEPTION 'migration 580: % is not security_barrier', v;
    END IF;
    IF NOT pg_catalog.has_table_privilege('tripplanner', v, 'SELECT') THEN
        RAISE EXCEPTION 'migration 580: tripplanner cannot read %', v;
    END IF;
    FOREACH r IN ARRAY ARRAY['booking', 'aa_app_user', 'cis_app', 'crm_app'] LOOP
        IF EXISTS (SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = r)
           AND pg_catalog.has_table_privilege(r, v, 'SELECT') THEN
            RAISE EXCEPTION 'migration 580: % can read % (tripplanner only)', r, v;
        END IF;
    END LOOP;
    SELECT string_agg(a.attname || ' ' || format_type(a.atttypid, a.atttypmod), ', ' ORDER BY a.attnum) INTO cols
      FROM pg_attribute a WHERE a.attrelid = v::regclass AND a.attnum > 0 AND NOT a.attisdropped;
    IF cols IS DISTINCT FROM 'tenant_id uuid, slug text, name text, kind text, account_status text, '
                             'in_service boolean, served boolean, tp_launcher boolean, tp_branding boolean, '
                             'theme jsonb, locale text, crm_core boolean, lead_channel text, '
                             'lead_webhook_url text, lead_email text, custom_domains text[], '
                             'ai_sessions_monthly integer, fallback_channel text, fallback_webhook_url text, '
                             'fallback_email text, is_pilot boolean, is_synthetic boolean, intro_text text, '
                             'logo_path text, logo_width integer, logo_height integer' THEN
        RAISE EXCEPTION 'migration 580: % columns are %', v, cols;
    END IF;
    SELECT string_agg(a.attname, ',' ORDER BY a.attname) INTO granted
      FROM pg_attribute a
     WHERE a.attrelid = site::regclass AND a.attnum > 0 AND NOT a.attisdropped
       AND pg_catalog.has_column_privilege('catalog_owner', a.attrelid, a.attnum, 'SELECT');
    IF granted IS DISTINCT FROM 'intro_text,lead_channel,lead_email,lead_webhook_url,locale,logo_height,logo_key,'
                                'logo_sha256,logo_width,tenant_id,theme' THEN
        RAISE EXCEPTION 'migration 580: catalog_owner reads % columns %', site, granted;
    END IF;
    IF pg_catalog.has_table_privilege('catalog_owner', site, 'SELECT')
       OR pg_catalog.has_any_column_privilege('catalog_owner', site, 'INSERT, UPDATE')
       OR pg_catalog.has_any_column_privilege('tripplanner', site, 'SELECT, INSERT, UPDATE') THEN
        RAISE EXCEPTION 'migration 580: the grants on % are wider than designed', site;
    END IF;
    IF pg_catalog.has_schema_privilege('catalog_owner', 'catalog', 'CREATE') THEN
        RAISE EXCEPTION 'migration 580: catalog_owner still has CREATE on schema catalog';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('580', now(), 'AA-1486: the agency logo and intro on shared.tenant_tripplanner_site and '
        'catalog.v_tenant_tripplanner_v1')
ON CONFLICT (version) DO NOTHING;

COMMIT;
