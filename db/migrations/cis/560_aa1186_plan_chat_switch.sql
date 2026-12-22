-- Migration 560: AA-1186 (S319) — the planning chat switch of the TripPlanner planner, per agency, and the pilot
-- marker TripPlanner needs to apply it.
--
-- Why. Tech lead S295 Q13 (confirmed S319): the planning chat stays OFF for a pilot agency until an administrator turns
-- it on, and the switch is an admin setting, not code. Until now the only switch was the AI switch of the whole
-- TripPlanner app profile. TripPlanner also could not see which agency is a pilot: catalog.v_tenant_account_v1 is
-- Booking's only, and catalog.v_tenant_erasure_v1 (which has is_pilot) holds one row per ERASURE REQUEST, so an
-- ordinary pilot agency has no row there at all.
--
-- What:
--   1. One row in shared.setting_definition (seed block below, read by scripts/settings/gen_compiled_defaults.py into
--      shared/settings/compiled_defaults.json in this PR), app tripplanner, area ai, scope platform+tenant, impact
--      medium, single approval, no evidence, no env override, enforced, with its plain label and EN + VI guide:
--        tripplanner.ai.plan_chat_enabled   bool, default true
--      The value in force for an agency (AA-TripPlanner-Web backend/shared/plan_chat_switch.py, through
--      catalog.v_app_settings_v1, CIS 415): its own value; else off for a pilot; else the platform value. A setting or
--      marker TripPlanner cannot read = off for an agency.
--   2. catalog.v_tenant_tripplanner_v1 appends is_pilot (474's statement with one more column; catalog_owner holds
--      SELECT (is_pilot) on shared.tenants since 357). Contract tenant.entitlements.v1 1.14, additive.
--   3. Register 560.
--
-- Behaviour on apply. No setting_value row is written. TripPlanner names its columns, so the new one changes nothing
-- until the TripPlanner code PR reads both; from then on a pilot agency has no chat, everyone else keeps it.
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): a config row INSERTed into an existing table
-- and a view change under the catalog.* recipe. Applied on Dev by Infra Migration Apply when every job table is idle
-- (root ADR 0017a), BEFORE the TripPlanner code PR deploys (its reader fails closed: every agency loses the chat while
-- the key or the column is missing). DM-6.1: no personal data. DM-7.1: no new table.
--
-- Settings Lint. The key's reader is TripPlanner, so the CIS dead-setting rule (app cis keys only) does not look for
-- one here; AA-TripPlanner-Web backend/tests/test_s279_settings.py pins the key, default and bounds on its side.
--
-- Recipe. As 474 Part B: GRANT CREATE ON SCHEMA catalog TO catalog_owner; SET LOCAL ROLE catalog_owner; the view; SET
-- LOCAL ROLE cis_owner; REVOKE CREATE. The conftest replay runs only the settings-seed block
-- (tests/integration/_replay_parts.py); tests/integration/test_aa1186_migration_plan_chat_switch.py applies the file.
--
-- Number. Assigned at ship by tools/github/mig_number.py (root).
--
-- Locks. One INSERT; one CREATE OR REPLACE VIEW (ACCESS EXCLUSIVE on the view until COMMIT, milliseconds).
-- lock_timeout 5s. Idempotent, one transaction, self-registering.
--
-- Rollback (a new forward migration, after the TripPlanner reader is reverted): DELETE the key's value rows, then the
-- key. The view column may stay (contract v1: columns are only appended).

BEGIN;
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '1min';

-- ── Preconditions (as the file's role: cis_owner on Dev) ─────────────────────────────────────────────────────────
DO $$
BEGIN
    IF (SELECT count(*) FROM shared.schema_versions WHERE version IN ('416', '474')) <> 2 THEN
        RAISE EXCEPTION 'migration 560: apply 416 and 474 first';
    END IF;
    IF (SELECT pg_get_userbyid(nspowner) FROM pg_namespace WHERE nspname = 'catalog') IS DISTINCT FROM 'cis_owner' THEN
        RAISE EXCEPTION 'migration 560: schema catalog is not owned by cis_owner (apply 245 first)';
    END IF;
END $$;

-- ── 1. The switch ────────────────────────────────────────────────────────────────────────────────────────────────
-- settings-seed:begin (scripts/settings/gen_compiled_defaults.py reads the JSON array of the dollar-quoted seed)
INSERT INTO shared.setting_definition
    (key, app, area, label, description, value_type, unit, min_value, max_value, allowed_values, default_value,
     scope_kind, impact, approval, evidence_required, env_override, cache_s, enforced, guide)
SELECT s.key, s.app, s.area, s.label, s.description, s.value_type, s.unit, s.min_value, s.max_value, s.allowed_values,
       s.default_value, s.scope_kind, s.impact, s.approval, s.evidence_required, s.env_override, s.cache_s, s.enforced,
       s.guide
  FROM jsonb_to_recordset($seed$
[
{"key": "tripplanner.ai.plan_chat_enabled", "app": "tripplanner", "area": "ai", "label": "Planning chat on the trip planner", "description": "Whether the planner offers the planning chat (stage tp_plan_chat). An agency's own value always wins. Without one, a pilot agency (shared.tenants.is_pilot, read through catalog.v_tenant_tripplanner_v1) has no chat, and every other agency and Adventure Asia's own planner follow the platform value. When TripPlanner cannot read this setting or the pilot marker, an agency's chat is off and Adventure Asia's own planner keeps the code default (on). Off: the planner shows no chat tab and the server refuses a chat message before any model call. Read by AA-TripPlanner-Web (backend/shared/plan_chat_switch.py) through catalog.v_app_settings_v1.", "value_type": "bool", "unit": null, "min_value": null, "max_value": null, "allowed_values": null, "default_value": true, "scope_kind": "platform+tenant", "impact": "medium", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true, "guide": {"en": {"what": "Whether travellers see the planning chat in the trip planner. A value set for one agency always decides for that agency. An agency in its pilot has no chat until its own value is set to on, whatever the platform value says.", "raise": "On: the planner shows the chat tab and each message can cost AI money, within the chat's monthly caps and the agency's AI budget. For a pilot agency, choose One tenant and turn it on there.", "lower": "Off: the server refuses chat messages without calling the AI, and a planner page opened about two minutes later has no chat tab (Adventure Asia's own planner: up to half an hour later). The map, the tours and the trip itself keep working.", "when": "Turn it on for a pilot agency when it has agreed to try the chat; turn it off for an agency that does not want it, or for everyone during a problem with the chat's answers.", "example": "With the default (on), every agency has the chat except a pilot agency without its own value."}, "vi": {"what": "Khách có thấy phần chat lên lịch trình trong trip planner hay không. Giá trị đặt riêng cho một đại lý luôn quyết định cho đại lý đó. Đại lý đang chạy thử (pilot) không có chat cho tới khi giá trị riêng của họ được bật, dù giá trị chung là gì.", "raise": "Bật: planner hiện tab chat và mỗi tin nhắn có thể tốn tiền AI, trong mức trần tháng của chat và ngân sách AI của đại lý. Với đại lý pilot, chọn One tenant rồi bật ở đó.", "lower": "Tắt: máy chủ từ chối tin nhắn chat mà không gọi AI, và trang planner mở sau đó khoảng hai phút không còn tab chat (planner của chính Adventure Asia: tối đa nửa giờ). Bản đồ, tour và lịch trình vẫn dùng bình thường.", "when": "Bật cho đại lý pilot khi họ đồng ý dùng thử chat; tắt cho đại lý không muốn có chat, hoặc tắt chung khi câu trả lời của chat có vấn đề.", "example": "Với mặc định (bật), mọi đại lý đều có chat, trừ đại lý pilot chưa có giá trị riêng."}}}
]
$seed$::jsonb) AS s (key text, app text, area text, label text, description text, value_type text, unit text,
                      min_value numeric, max_value numeric, allowed_values jsonb, default_value jsonb, scope_kind text,
                      impact text, approval text, evidence_required boolean, env_override text, cache_s integer,
                      enforced boolean, guide jsonb)
ON CONFLICT (key) DO NOTHING;
-- settings-seed:end

DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM shared.setting_definition
                    WHERE key IN ('tripplanner.ai.plan_chat_enabled') AND app = 'tripplanner' AND value_type = 'bool'
                      AND scope_kind = 'platform+tenant' AND enforced AND shared.setting_guide_complete(guide)) THEN
        RAISE EXCEPTION 'migration 560: tripplanner.ai.plan_chat_enabled is not the row of this file';
    END IF;
END $$;

-- ── 2. The pilot marker on TripPlanner's tenant view ─────────────────────────────────────────────────────────────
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
       t.is_pilot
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
    'AA-1038 R5 slices 2-3, AA-1090 R8, AA-1116, AA-1160, AA-1186 (379, 390, 429, 438, 474, 560; contract '
    'tenant.entitlements.v1 1.14, root ADR 0019 d10, d11, b4): one row per tenant with a TripPlanner subscription (kind '
    'internal excluded) for the /{slug} site: the slug, the trading name (brand label), kind, the lifecycle status, '
    'in_service (trial, active, past_due), served (in service and tp.hosted live: answer /{slug} only then), '
    'tp_launcher, tp_branding (BO-8 badge), theme (kit token name -> #rrggbb) and locale; 390: crm_core and the resolved '
    'lead route with its target (crm while crm.core is live); 429: custom_domains, the active custom hosts of the site '
    '(served only when served is true); 438: ai_sessions_monthly (resolved tp.ai_sessions, NULL = no limit); 474: the '
    'fallback route (fallback_channel webhook / email / none with its target: the route without the CRM add-on). '
    'TripPlanner sends a lead to the CRM only while the CRM pulled the tenant lately (its beacon), else to the '
    'fallback. 560: is_pilot (the planning chat is off for a pilot until its own setting value says on). A bound '
    'tenant reads AA master catalogue rows only. TripPlanner only. Contract v1: columns are only appended.';

GRANT SELECT ON catalog.v_tenant_tripplanner_v1 TO tripplanner;

DO $$
BEGIN
    RAISE NOTICE 'migration 560: as catalog_owner, % TripPlanner tenant(s), % of them a pilot',
        (SELECT count(*) FROM catalog.v_tenant_tripplanner_v1),
        (SELECT count(*) FROM catalog.v_tenant_tripplanner_v1 WHERE is_pilot);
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
        RAISE EXCEPTION 'migration 560: % is not catalog_owner''s', v;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_class WHERE oid = v::regclass AND 'security_barrier=true' = ANY(reloptions)) THEN
        RAISE EXCEPTION 'migration 560: % is not security_barrier', v;
    END IF;
    IF NOT pg_catalog.has_table_privilege('tripplanner', v, 'SELECT') THEN
        RAISE EXCEPTION 'migration 560: tripplanner cannot read %', v;
    END IF;
    FOREACH r IN ARRAY ARRAY['booking', 'aa_app_user', 'cis_app', 'crm_app'] LOOP
        IF EXISTS (SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = r)
           AND pg_catalog.has_table_privilege(r, v, 'SELECT') THEN
            RAISE EXCEPTION 'migration 560: % can read % (tripplanner only)', r, v;
        END IF;
    END LOOP;
    SELECT string_agg(a.attname || ' ' || format_type(a.atttypid, a.atttypmod), ', ' ORDER BY a.attnum) INTO cols
      FROM pg_attribute a WHERE a.attrelid = v::regclass AND a.attnum > 0 AND NOT a.attisdropped;
    IF cols IS DISTINCT FROM 'tenant_id uuid, slug text, name text, kind text, account_status text, '
                             'in_service boolean, served boolean, tp_launcher boolean, tp_branding boolean, '
                             'theme jsonb, locale text, crm_core boolean, lead_channel text, '
                             'lead_webhook_url text, lead_email text, custom_domains text[], '
                             'ai_sessions_monthly integer, fallback_channel text, fallback_webhook_url text, '
                             'fallback_email text, is_pilot boolean' THEN
        RAISE EXCEPTION 'migration 560: % columns are %', v, cols;
    END IF;
    IF pg_catalog.has_schema_privilege('catalog_owner', 'catalog', 'CREATE') THEN
        RAISE EXCEPTION 'migration 560: catalog_owner still has CREATE on schema catalog';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('560', now(), 'AA-1186: tripplanner.ai.plan_chat_enabled (planning chat per agency) and is_pilot on '
                           'catalog.v_tenant_tripplanner_v1')
ON CONFLICT (version) DO NOTHING;

COMMIT;
