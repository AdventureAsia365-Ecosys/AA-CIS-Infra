-- Migration 521: AA-1372 (business owner decision 02/12/2026, answer #14; root ADR 0019 d10 S303 amendment) — an
-- agency approves AI tour text before it goes live on its TripPlanner site.
--
-- Why. CIS 404 lets catalog.v_tenant_tour_v1 (contract catalog.tenant_tour.v1, read by TripPlanner's /{slug}/plan and
-- /{slug}/tours/{tour}) serve a T2 rewrite at status ai_generated whose T3 QA gate passed, with no agency step. The
-- business owner decided that in production each agency reads and approves content in its own brand before it is
-- public. 404 left exactly this question open ("whether ... AI text should also go public without an agency step is a
-- tech-lead decision ... widening it is a later forward migration"); this file narrows it instead, per agency.
--
-- What:
--   1. One row in shared.setting_definition (seed block below, read by scripts/settings/gen_compiled_defaults.py into
--      shared/settings/compiled_defaults.json in this PR): cis.content.t2_requires_agency_approval, bool, default
--      TRUE, scope platform+tenant (an administrator sets it for one agency on Platform › Settings, "Applies to: One
--      tenant"; every change is a versioned setting_value row with its reason plus an acp_shared.audit_log row,
--      CIS 407), impact high, single approval, no env override (the database policy below cannot see an env var), no
--      evidence, enforced (services/tenant_account/agency_approval_settings.py names it; the Content studio site
--      state reads it, AA-CIS-App api/routers/v1_tours.py). Default on = every agency, new or existing, starts with
--      approval required; the S303 rollout decision for the existing Dev agencies is recorded in the ADR 0019
--      amendment and docs/implementation-notes/AA-1372.md (a tenant value, set through the audited registry).
--   2. Row-level read for catalog_owner of this one key (both settings tables have FORCE ROW LEVEL SECURITY, CIS 407):
--      policies setting_definition_t2_agency_approval_read and setting_value_t2_agency_approval_read (FOR SELECT TO
--      catalog_owner, key = this key; platform AND tenant rows). Permissive: they add exactly this key to what CIS 415
--      and 496 show catalog_owner. catalog_owner already holds the column grants (415 / 496: key, app, default_value,
--      created_at; key, tenant_id, value, version, status, effective_from), granted again here (re-runnable). The
--      names leave out "catalog_owner" on purpose (CIS 415's closing check lists that name pattern). No view and no
--      consumer gets the setting: only the policy of step 3 reads it.
--   3. The policy catalog_owner_tenant_text_read on gold_aa_internal.tenant_tour_versions (CIS 404) is replaced. A
--      version stays readable to catalog_owner (so publishable on the agency's site) when it is one of:
--        a. status approved: the agency approved it (unchanged);
--        b. status pending with edit_source tenant_edit: the agency's own edit (unchanged);
--        c. status ai_generated AND qa_status passed AND the agency does NOT require approval: the value in force of
--           the setting for the version's tenant is the JSON boolean false. The value in force, as the settings
--           reader resolves it (shared/settings/reader.py) and as CIS 415 / 496 read it: the tenant's approved value
--           whose effective_from has come (latest effective_from, then version), else the approved platform value
--           the same way, else the definition's default. Anything else (no definition row, a value that is not a
--           boolean, true) keeps AI text OFF the site: fail closed.
--      With the setting on (the default) only (a) and (b) are served; with it off for an agency, that agency's site
--      behaves exactly as under 404. catalog.v_tenant_tour_v1 itself is not changed: it reads under this policy (its
--      owner is catalog_owner), its served-version order (the agency's own text first, then the latest) stays, so an
--      approved or edited version is never displaced by the narrowing.
--   4. Proof in the same transaction (no agency-approved or agency-edited tour may disappear): before step 3, as
--      catalog_owner, the view's rows are copied into a temp table (tenant, catalogue key, served version, whether it
--      is the agency's own text: approved or tenant_edit); after step 3 every own-text row must still be served with
--      the same version, else RAISE (the whole file rolls back). NOTICE lines give the counts per tenant before and
--      after, keyed by an ordinal and the first 8 hex characters of md5(tenant_id) (no name, no id, no text: the
--      DB Migrate log of a public repo), plus the totals.
--   5. Register 521.
--
-- Behaviour on apply. From COMMIT, TripPlanner stops serving AI text an agency has not approved, for every agency
-- without a tenant value false (the default is on). The agency's approved versions and its own edits stay. The
-- Content studio (AA-Partner, AA-1372 studio PR) shows such a version as "Waiting for your approval" with Approve
-- ("Show on my site") and Reject; PATCH /v1/tours/versions/{id} action approve / reject already exists (CIS
-- api/routers/v1_tours.py). An administrator turns the requirement off for one agency (or for the platform) on
-- Platform › Settings; the policy reads the value on every query (no settings cache in the database), but
-- TripPlanner caches its catalog reads, this view included, for up to 30 minutes (frontend/lib/catalog.ts
-- CATALOG_REVALIDATE_S; only a CIS tour lifecycle event purges them early), so a setting change, an approve or a reject
-- shows on the public site within 30 minutes. Applying this file likewise leaves AI-only tours on cached agency pages
-- for up to 30 minutes.
-- DM-6.1: no personal data. DM-7.1: no new table.
--
-- shared.tenants.skip_hitl (an unused boolean from the early schema) is NOT this switch and is not read here: the
-- settings registry gives the per-agency value, its history, its reason and its audit row, which a bare column does
-- not. Retiring the column is a separate destructive change (DRY RUN rule), recorded in docs/implementation-notes.
--
-- Class: CONTRACT (root ADR 0017 decision 3; no '-- migrate:' directive): a config row INSERTed into an existing
-- table, column GRANTs and policies on existing tables, a replaced policy. MIG-4: migration-only PR first; applied on
-- Dev by Infra Migration Apply when the job tables are idle (ADR 0017a). The CIS code PR of AA-1372 does not depend
-- on this file (its site state reads the same setting with the same fail-closed rule) and may ship before or after.
--
-- Guards (RAISE rolls the whole file back): before — 404 (the view and the policy) and 407 (the settings tables)
-- registered; tenant_tour_versions has tenant_id / status / edit_source / qa_status (the column grants of 415 / 496 are
-- granted again here, so 415 is not a precondition).
-- After — the definition row as seeded; the replaced policy is FOR SELECT TO catalog_owner only and names the key; the
-- two new settings policies are FOR SELECT TO catalog_owner only and match this key; catalog_owner still has no table-
-- level SELECT and no write on the two settings tables nor on tenant_tour_versions; the own-text proof of step 4.
--
-- Recipe. Run as cis_owner by DB Migrate (login db_migrator under the live-owner switch). The view is read as
-- catalog_owner (SET LOCAL ROLE catalog_owner, then back with SET LOCAL ROLE cis_owner: never RESET ROLE). No view DDL,
-- so no GRANT CREATE on schema catalog. No SECURITY DEFINER, no role DDL, no dynamic SQL. The conftest replay runs only
-- the seed block of this file (tests/integration/_replay_parts.py: the policy needs 404, which the replay skips);
-- tests/integration/test_aa1372_migration_521.py applies the whole file the DB Migrate way inside a rolled-back
-- transaction on top of 404.
--
-- Number. 521 (S303: 520 is AA-1370's). If the owner main max + 1 differs at merge, renumber: git grep '521_' and
-- "'521'" (this file, its test, tests/integration/_replay_parts.py, shared/settings/compiled_defaults.json's
-- _generated line, docs/implementation-notes/AA-1372.md, services/tenant_account/agency_approval_settings.py).
--
-- Locks. One INSERT ... ON CONFLICT of one row, column GRANTs, two CREATE POLICY on the small settings tables and one
-- DROP + CREATE POLICY on tenant_tour_versions (ACCESS EXCLUSIVE for a moment, ~165 rows on Dev), one temp table of
-- the view's rows. lock_timeout 5s, statement_timeout 1min. Re-runnable (ON CONFLICT DO NOTHING keeps the seeded row,
-- policies dropped and created again, re-runnable grants; the temp table is created IF NOT EXISTS, so a second run in
-- the same transaction keeps the first run's snapshot and its proof stays valid).
-- One transaction, self-registering.
--
-- Rollback (a NEW forward migration under the same recipe): restore 404's policy text (status approved OR pending
-- tenant_edit OR ai_generated with qa_status passed); DROP the two t2_agency_approval policies; DELETE the key's value
-- rows, then its definition (after the code that names it is reverted).

BEGIN;
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '1min';

-- ── Preconditions (as the file's role: cis_owner on Dev) ─────────────────────────────────────────────────────────
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM shared.schema_versions WHERE version = '404')
       OR to_regclass('catalog.v_tenant_tour_v1') IS NULL THEN
        RAISE EXCEPTION 'migration 521: apply 404 (catalog.v_tenant_tour_v1 and catalog_owner_tenant_text_read) first';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM shared.schema_versions WHERE version = '407')
       OR to_regclass('shared.setting_definition') IS NULL OR to_regclass('shared.setting_value') IS NULL THEN
        RAISE EXCEPTION 'migration 521: apply 407 (the settings registry tables) first';
    END IF;
    IF (SELECT count(*) FROM pg_attribute
         WHERE attrelid = 'gold_aa_internal.tenant_tour_versions'::regclass AND NOT attisdropped
           AND attname IN ('tenant_id', 'status', 'edit_source', 'qa_status')) <> 4 THEN
        RAISE EXCEPTION 'migration 521: tenant_tour_versions lacks tenant_id / status / edit_source / qa_status';
    END IF;
END $$;

-- ── 1. The setting ───────────────────────────────────────────────────────────────────────────────────────────────
-- settings-seed:begin (scripts/settings/gen_compiled_defaults.py reads the JSON array of the dollar-quoted seed)
INSERT INTO shared.setting_definition
    (key, app, area, label, description, value_type, unit, min_value, max_value, allowed_values, default_value,
     scope_kind, impact, approval, evidence_required, env_override, cache_s, enforced, guide)
SELECT s.key, s.app, s.area, s.label, s.description, s.value_type, s.unit, s.min_value, s.max_value, s.allowed_values,
       s.default_value, s.scope_kind, s.impact, s.approval, s.evidence_required, s.env_override, s.cache_s, s.enforced,
       s.guide
  FROM jsonb_to_recordset($seed$
[
{"key": "cis.content.t2_requires_agency_approval", "app": "cis", "area": "content", "label": "Agency approval before AI tour text goes live", "description": "Whether an agency must approve a tour text that AI wrote for it before the text is shown on the agency's trip planner site. On: a rewrite that passed the quality checks waits in the agency's Content studio as 'Waiting for your approval' and is shown on the site only after the agency clicks Show on my site (an owner or editor); the agency's own edits and the texts it approved are shown as before. Off: such a rewrite is shown on the site as soon as it passes the quality checks, with no click. A value for one agency overrides the platform value. Read by the database rule behind the trip planner's tour view and by the Content studio's site status; the trip planner refreshes its pages within 30 minutes, so a change shows there within 30 minutes.", "value_type": "bool", "unit": null, "min_value": null, "max_value": null, "allowed_values": null, "default_value": true, "scope_kind": "platform+tenant", "impact": "high", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true, "guide": {"en": {"what": "Decides whether a tour text that AI wrote for an agency needs the agency's own approval before it appears on the agency's trip planner site. Texts the agency edited itself or approved are always shown.", "raise": "On: nothing AI wrote reaches the agency's site until someone at the agency (an owner or editor) reads it and clicks Show on my site. The agency sees each such tour as Waiting for your approval.", "lower": "Off: a rewrite that passed the quality checks goes on the agency's site (within 30 minutes, when the trip planner refreshes its pages), under the agency's brand, without anyone at the agency reading it first.", "when": "Keep it on for every agency in production (the business owner's rule: each agency approves content in its own brand). Turn it off for one agency only when that agency asks in writing to publish without a click, or for a demo agency whose site must stay filled.", "example": "With the default (on): a new rewrite of a 7-day trek is ready, but the agency's planner page does not list it until the agency's editor approves it. Turned off for that agency: the page lists it within 30 minutes of its quality checks passing."}, "vi": {"what": "Quyết định một bài tour do AI viết cho đại lý có cần chính đại lý duyệt trước khi hiện trên trang lập lịch trình của đại lý hay không. Bài đại lý tự sửa hoặc đã duyệt thì luôn được hiện.", "raise": "Bật: không bài nào do AI viết lên trang của đại lý cho tới khi một người của đại lý (chủ tài khoản hoặc biên tập viên) đọc và bấm Hiện trên trang của tôi. Đại lý thấy mỗi tour như vậy ở trạng thái Chờ bạn duyệt.", "lower": "Tắt: bài viết lại đã qua các bước kiểm chất lượng lên trang của đại lý (trong vòng 30 phút, khi trang lập lịch trình làm mới), dưới thương hiệu của đại lý, mà không ai bên đại lý đọc trước.", "when": "Giữ bật cho mọi đại lý trên môi trường thật (quy tắc của chủ doanh nghiệp: mỗi đại lý tự duyệt nội dung mang thương hiệu của mình). Chỉ tắt cho một đại lý khi đại lý đó yêu cầu bằng văn bản được đăng không cần bấm duyệt, hoặc cho một đại lý demo cần trang luôn có nội dung.", "example": "Với mặc định (bật): bài viết lại mới của một tour trek 7 ngày đã sẵn sàng, nhưng trang lập lịch trình của đại lý chưa liệt kê cho tới khi biên tập viên của đại lý duyệt. Khi tắt cho đại lý đó: trang liệt kê trong vòng 30 phút sau khi bài qua các bước kiểm chất lượng."}}}
]
$seed$::jsonb) AS s (key text, app text, area text, label text, description text, value_type text, unit text,
                      min_value numeric, max_value numeric, allowed_values jsonb, default_value jsonb, scope_kind text,
                      impact text, approval text, evidence_required boolean, env_override text, cache_s integer,
                      enforced boolean, guide jsonb)
ON CONFLICT (key) DO NOTHING;
-- settings-seed:end

-- ── 2. What catalog_owner may read of the setting: this one key (FORCE RLS on both tables, CIS 407) ─────────────
GRANT SELECT (key, app, default_value, created_at) ON shared.setting_definition TO catalog_owner;
GRANT SELECT (key, tenant_id, value, version, status, effective_from) ON shared.setting_value TO catalog_owner;
DROP POLICY IF EXISTS setting_definition_t2_agency_approval_read ON shared.setting_definition;
CREATE POLICY setting_definition_t2_agency_approval_read ON shared.setting_definition AS PERMISSIVE FOR SELECT
    TO catalog_owner USING (key = 'cis.content.t2_requires_agency_approval');
DROP POLICY IF EXISTS setting_value_t2_agency_approval_read ON shared.setting_value;
CREATE POLICY setting_value_t2_agency_approval_read ON shared.setting_value AS PERMISSIVE FOR SELECT
    TO catalog_owner USING (key = 'cis.content.t2_requires_agency_approval');
COMMENT ON POLICY setting_definition_t2_agency_approval_read ON shared.setting_definition IS
    'AA-1372 (521): catalog_owner_tenant_text_read reads the agency approval definition only.';
COMMENT ON POLICY setting_value_t2_agency_approval_read ON shared.setting_value IS
    'AA-1372 (521): catalog_owner_tenant_text_read reads the agency approval values (platform and tenant) only.';

-- ── 4a. Before: the view as catalog_owner (served rows, and which are the agency's own text) ────────────────────
SET LOCAL ROLE catalog_owner;
CREATE TEMP TABLE IF NOT EXISTS m521_before ON COMMIT DROP AS
SELECT t.tenant_id,
       t.source_id,
       t.version_id,
       (t.edit_source = 'tenant_edit' OR v.status = 'approved') AS own_text
  FROM catalog.v_tenant_tour_v1 t
  LEFT JOIN gold_aa_internal.tenant_tour_versions v ON v.id = t.version_id;
SET LOCAL ROLE cis_owner;

-- ── 3. Which versions catalog_owner sees: the agency's own text, and AI text only where approval is off ─────────
DROP POLICY IF EXISTS catalog_owner_tenant_text_read ON gold_aa_internal.tenant_tour_versions;
CREATE POLICY catalog_owner_tenant_text_read ON gold_aa_internal.tenant_tour_versions
    AS PERMISSIVE FOR SELECT TO catalog_owner
    USING (status = 'approved'
           OR (status = 'pending' AND edit_source = 'tenant_edit')
           OR (status = 'ai_generated' AND qa_status = 'passed'
               AND (SELECT eff.value = 'false'::jsonb
                      FROM (SELECT sv.value, 1 AS rank, sv.effective_from AS at, sv.version
                              FROM shared.setting_value sv
                             WHERE sv.key = 'cis.content.t2_requires_agency_approval'
                               AND sv.tenant_id = tenant_tour_versions.tenant_id
                               AND sv.status = 'approved' AND sv.effective_from <= now()
                            UNION ALL
                            SELECT sv.value, 2, sv.effective_from, sv.version
                              FROM shared.setting_value sv
                             WHERE sv.key = 'cis.content.t2_requires_agency_approval'
                               AND sv.tenant_id IS NULL
                               AND sv.status = 'approved' AND sv.effective_from <= now()
                            UNION ALL
                            SELECT d.default_value, 3, NULL::timestamptz, NULL::integer
                              FROM shared.setting_definition d
                             WHERE d.key = 'cis.content.t2_requires_agency_approval') eff
                     ORDER BY eff.rank, eff.at DESC NULLS LAST, eff.version DESC NULLS LAST
                     LIMIT 1) IS TRUE));
COMMENT ON POLICY catalog_owner_tenant_text_read ON gold_aa_internal.tenant_tour_versions IS
    'AA-1094 (404), narrowed by AA-1372 (521): a version publishable on the agency''s TripPlanner site: approved by the '
    'agency, the agency''s own pending edit, or ai_generated text whose QA passed when the agency does not require '
    'approval (setting cis.content.t2_requires_agency_approval in force for the tenant is false; default true; no '
    'definition or a non-boolean value = approval required).';

-- ── 4b. After: every own-text row is still served with the same version; counts per tenant ──────────────────────
SET LOCAL ROLE catalog_owner;
DO $$
DECLARE
    lost bigint;
    r record;
BEGIN
    SELECT count(*) INTO lost
      FROM m521_before b
     WHERE b.own_text
       AND NOT EXISTS (SELECT 1 FROM catalog.v_tenant_tour_v1 a
                        WHERE a.tenant_id = b.tenant_id AND a.source_id = b.source_id
                          AND a.version_id = b.version_id);
    IF lost <> 0 THEN
        RAISE EXCEPTION 'migration 521: % agency-approved or agency-edited tour row(s) would leave the site', lost;
    END IF;
    FOR r IN
        SELECT row_number() OVER (ORDER BY k.tenant_id) AS n,
               left(md5(k.tenant_id::text), 8) AS tag,
               (SELECT count(*) FROM m521_before b WHERE b.tenant_id = k.tenant_id) AS before_rows,
               (SELECT count(*) FROM m521_before b WHERE b.tenant_id = k.tenant_id AND b.own_text) AS before_own,
               (SELECT count(*) FROM catalog.v_tenant_tour_v1 a WHERE a.tenant_id = k.tenant_id) AS after_rows
          FROM (SELECT tenant_id FROM m521_before
                UNION
                SELECT tenant_id FROM catalog.v_tenant_tour_v1) k
         ORDER BY k.tenant_id
    LOOP
        RAISE NOTICE 'migration 521: tenant #% (%): before % row(s) (% own text, % AI), after % row(s)',
            r.n, r.tag, r.before_rows, r.before_own, r.before_rows - r.before_own, r.after_rows;
    END LOOP;
    RAISE NOTICE 'migration 521: totals: before % row(s) (% own text) for % tenant(s); after % row(s) for % tenant(s)',
        (SELECT count(*) FROM m521_before), (SELECT count(*) FROM m521_before WHERE own_text),
        (SELECT count(DISTINCT tenant_id) FROM m521_before),
        (SELECT count(*) FROM catalog.v_tenant_tour_v1),
        (SELECT count(DISTINCT tenant_id) FROM catalog.v_tenant_tour_v1);
END $$;
SET LOCAL ROLE cis_owner;

-- ── Closing check as cis_owner ───────────────────────────────────────────────────────────────────────────────────
DO $$
DECLARE
    k constant text := 'cis.content.t2_requires_agency_approval';
    ttv constant text := 'gold_aa_internal.tenant_tour_versions';
    t text;
    pols text;
    qual text;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM shared.setting_definition d
                    WHERE d.key = k AND d.app = 'cis' AND d.value_type = 'bool' AND d.default_value = 'true'::jsonb
                      AND d.scope_kind = 'platform+tenant' AND d.env_override IS NULL AND d.enforced) THEN
        RAISE EXCEPTION 'migration 521: the definition of % is not the seeded one', k;
    END IF;
    FOREACH t IN ARRAY ARRAY['shared.setting_definition', 'shared.setting_value', ttv] LOOP
        IF pg_catalog.has_table_privilege('catalog_owner', t, 'SELECT')
           OR pg_catalog.has_any_column_privilege('catalog_owner', t, 'INSERT')
           OR pg_catalog.has_any_column_privilege('catalog_owner', t, 'UPDATE')
           OR pg_catalog.has_table_privilege('catalog_owner', t, 'DELETE') THEN
            RAISE EXCEPTION 'migration 521: catalog_owner has more than column SELECT on %', t;
        END IF;
    END LOOP;
    SELECT string_agg(p.polname || ':' || p.polcmd::text || ':' || pg_get_userbyid(p.polroles[1])
                      || ':' || array_length(p.polroles, 1)::text, ',' ORDER BY p.polname)
      INTO pols
      FROM pg_policy p
     WHERE p.polrelid IN ('shared.setting_definition'::regclass, 'shared.setting_value'::regclass)
       AND p.polname LIKE '%t2_agency_approval%';
    IF pols IS DISTINCT FROM 'setting_definition_t2_agency_approval_read:r:catalog_owner:1,'
                             'setting_value_t2_agency_approval_read:r:catalog_owner:1' THEN
        RAISE EXCEPTION 'migration 521: agency approval settings policies are %', pols;
    END IF;
    SELECT p.qual INTO qual FROM pg_policies p
     WHERE p.schemaname = 'gold_aa_internal' AND p.tablename = 'tenant_tour_versions'
       AND p.policyname = 'catalog_owner_tenant_text_read' AND p.cmd = 'SELECT'
       AND p.roles = ARRAY['catalog_owner']::name[];
    IF qual IS NULL OR position(k IN qual) = 0 OR position('qa_status' IN qual) = 0 THEN
        RAISE EXCEPTION 'migration 521: catalog_owner_tenant_text_read is not the narrowed SELECT TO catalog_owner';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('521', now(), 'AA-1372: agency approval before AI tour text goes live (cis.content.t2_requires_agency_approval; '
                      'catalog_owner_tenant_text_read narrowed)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
