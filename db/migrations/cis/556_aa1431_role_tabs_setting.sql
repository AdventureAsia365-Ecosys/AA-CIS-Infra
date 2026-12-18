-- Migration 556: AA-1431 (S315; owner meeting 17/12/2026) — the tabs each standard staff role sees in the CIS admin:
-- cis.platform.role_tabs.
--
-- Why. Permissions follow standard roles, never merged custom roles, and each role sees only the tabs its work needs;
-- administrators see every tab and set the list. Which role sees which tab is an administrator-edited setting (tech
-- lead S279: never a code literal or an env var), edited on Platform › Roles & permissions.
--
-- What:
--   1. One row in shared.setting_definition (seed block below, read by scripts/settings/gen_compiled_defaults.py into
--      shared/settings/compiled_defaults.json in this PR), app cis, area platform, scope platform, impact medium,
--      single approval (an administrator's change applies at once, audited by the settings registry), no evidence, no
--      env override, enforced (api/core/role_tabs.py names the key and checks the shape, registered in
--      api/services/settings_registry.shape_problem):
--        cis.platform.role_tabs  json {role code: [tab id, ...]} for every built-in role but admin (admin always sees
--                                every tab). Default: each role's tabs are exactly the menu pages its permissions open
--                                today, so applying this file changes no menu; administrators narrow it afterwards.
--      Plain label and EN + VI operator guide on the seed row (CIS 416 rule).
--   2. A post-check, and register 556.
--
-- Behaviour on apply. None for running code: no value row is seeded, and the AA-1431 code (shipped with this file, the
-- CIS 551 / 553 pattern for a settings seed: the readers serve the compiled default until the row exists, so no
-- readiness raise and no code waits for it) reads the definition's default while no value is stored. The editor's
-- first save needs this row (the settings registry refuses a key the database does not define).
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): a config row INSERTed into an existing table.
-- Applied on Dev by Infra Migration Apply when every job table is idle (root ADR 0017a). DM-6.1: role codes and page
-- ids, no personal data. DM-7.1: no new table.
--
-- Number. 556: numbered at ship by tools/github/mig_number.py (root).
--
-- Locks. One INSERT ... ON CONFLICT of one row (the definition guard trigger allows the file's role, cis_owner).
-- lock_timeout 5s. Idempotent, one transaction, self-registering.
--
-- Rollback (a NEW forward migration, after the code is reverted): DELETE the key's value rows, then the key.

BEGIN;
SET LOCAL lock_timeout = '5s';

DO $$
BEGIN
    IF to_regclass('shared.setting_definition') IS NULL THEN
        RAISE EXCEPTION 'migration 556: shared.setting_definition missing (apply 407 first)';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM information_schema.columns
                    WHERE table_schema = 'shared' AND table_name = 'setting_definition' AND column_name = 'guide') THEN
        RAISE EXCEPTION 'migration 556: shared.setting_definition.guide missing (apply 416 first)';
    END IF;
END $$;

-- settings-seed:begin (scripts/settings/gen_compiled_defaults.py reads the JSON array of the dollar-quoted seed)
INSERT INTO shared.setting_definition
    (key, app, area, label, description, value_type, unit, min_value, max_value, allowed_values, default_value,
     scope_kind, impact, approval, evidence_required, env_override, cache_s, enforced, guide)
SELECT s.key, s.app, s.area, s.label, s.description, s.value_type, s.unit, s.min_value, s.max_value, s.allowed_values,
       s.default_value, s.scope_kind, s.impact, s.approval, s.evidence_required, s.env_override, s.cache_s, s.enforced,
       s.guide
  FROM jsonb_to_recordset($seed$
[
{"key": "cis.platform.role_tabs", "app": "cis", "area": "platform", "label": "Tabs each staff role sees in CIS admin", "description": "Which tabs of the CIS admin menu each standard staff role sees: role code to the list of tab ids (a tab id is a menu page without /admin/, such as review or platform/staff; a Booking page of the Trade group is booking plus its path). Administrators always see every tab and are never listed. A role sees a tab only when this list names it AND its permissions open the page: the list narrows, never widens. A hidden tab leaves the menu, the bottom bar and the search palette, and a direct link to it shows the not-allowed page. Today, the person's own Security page and Notifications are never hidden. Edited on Platform › Roles & permissions; read by the CIS API on each sign-in check and each session read.", "value_type": "json", "unit": null, "min_value": null, "max_value": null, "allowed_values": null, "default_value": {"content_lead": ["upload", "upload/reconcile", "content-workspace", "s1-rewrite", "review", "master-content", "atom-curation", "places", "places/cards", "photos", "facts", "reference-prices", "supply-content", "aa-content", "seo-intelligence", "settings", "tenant-qa/quality", "tenant-qa/trace", "tenant-qa/review-log", "tenant-qa/slate", "tenant-qa/compliance", "lab", "lab/writing-memory", "lab/eval-runs", "docs"], "content": ["upload", "upload/reconcile", "content-workspace", "s1-rewrite", "review", "master-content", "places", "places/cards", "photos", "facts", "reference-prices", "supply-content", "aa-content", "settings", "docs"], "tenant_qa": ["content-workspace", "review", "master-content", "places/cards", "facts", "supply-content", "aa-content", "settings", "tenant-qa/quality", "tenant-qa/trace", "tenant-qa/review-log", "tenant-qa/slate", "tenant-qa/compliance", "lab", "lab/writing-memory", "lab/eval-runs", "docs"], "customer_success": ["tenants", "tenants/assignments", "tenants/agencies", "reference-prices", "tenant-qa/quality", "booking", "booking/agency-billing", "booking/pricing/agency-tiers", "booking/b2b-desk", "docs"], "support": ["tenants", "tenants/assignments", "tenants/agencies", "docs"], "finance": ["tenants", "tenants/plans", "reference-prices", "ai-gateway", "spend", "usage", "booking", "booking/agency-billing", "booking/pricing/agency-tiers", "booking/b2b-desk", "docs"], "ai_ops": ["content-workspace", "review", "master-content", "facts", "supply-content", "aa-content", "settings", "ai-gateway", "spend", "usage", "lab", "lab/writing-memory", "lab/eval-runs", "docs"], "viewer": ["content-workspace", "review", "master-content", "facts", "supply-content", "aa-content", "settings", "docs"]}, "scope_kind": "platform", "impact": "medium", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true, "guide": {"en": {"what": "Decides which menu tabs of the CIS admin each staff role sees, so a person sees only the pages of their job.", "raise": "Adding a tab to a role: people with that role see the page in the menu and may open it, if their permissions open it.", "lower": "Removing a tab from a role: the page leaves their menu and search, and a saved link to it shows the not-allowed page. Their permissions do not change.", "when": "Change it when a role's work changes, or when a role sees a page it never uses. Keep the landing page of each role (Directory for the tenant desk roles).", "example": "With the default, Content Team sees the AA Catalogue pages it works on and Docs; removing Facts hides the Facts page from everyone with that role."}, "vi": {"what": "Quyết định mỗi vai trò nhân viên thấy những tab nào trong menu admin CIS, để mỗi người chỉ thấy các trang của việc mình.", "raise": "Thêm một tab cho một vai trò: người có vai trò đó thấy trang trong menu và mở được, nếu quyền của họ cho phép mở trang.", "lower": "Bỏ một tab khỏi một vai trò: trang biến khỏi menu và ô tìm kiếm của họ, đường dẫn đã lưu tới trang đó hiện trang không được phép. Quyền của họ không đổi.", "when": "Đổi khi công việc của một vai trò thay đổi, hoặc khi một vai trò thấy trang họ không bao giờ dùng. Giữ trang mở đầu của mỗi vai trò (Directory với các vai trò chăm sóc khách hàng).", "example": "Với mặc định, Content Team thấy các trang AA Catalogue họ làm và Docs; bỏ Facts thì mọi người có vai trò đó không thấy trang Facts nữa."}}}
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
                    WHERE key = 'cis.platform.role_tabs' AND area = 'platform' AND value_type = 'json'
                      AND approval = 'single' AND jsonb_typeof(default_value) = 'object'
                      AND NOT (default_value ? 'admin') AND default_value ? 'content') THEN
        RAISE EXCEPTION 'migration 556: cis.platform.role_tabs is not the setting of this file';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('556', now(), 'AA-1431: tabs each standard staff role sees in the CIS admin')
ON CONFLICT (version) DO NOTHING;

COMMIT;
