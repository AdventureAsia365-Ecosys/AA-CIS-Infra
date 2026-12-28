-- Migration 579: AA-1110 (S326) — the technical pages hidden from the business owner, as a setting (CIS 407; tech lead
-- S279: a policy list is a setting on Platform › Settings, never a code literal or an env var alone).
--
-- Why. The business owner's CIS role is admin, which cis.platform.role_tabs (CIS 556) never narrows, so her menu shows
-- eight engineering pages she does not use. The tech lead chose on 28/12/2026 to hide them from her only.
--
-- What:
--   1. One row in shared.setting_definition (seed block below, read by scripts/settings/gen_compiled_defaults.py into
--      shared/settings/compiled_defaults.json in this PR): cis.platform.business_owner_hidden_tabs, app cis, area
--      platform, list of tab ids, scope platform, single approval, medium impact, no env override. The shape is checked
--      by api/core/role_tabs.hidden_problem. Plain label and EN + VI guide (CIS 416 rule).
--   2. A post-check of the row, and register 579.
--
-- Behaviour on apply. None for running code: no value row is seeded, and the code shipped with this file serves the
-- compiled default until the row exists (the CIS 556 pattern). An administrator needs the row to change the list.
-- No permission changes. DM-6.1: page ids, no personal data. DM-7.1: no new table.
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): a config row INSERTed into an existing table and
-- a DO post-check. A settings seed ships with the code that reads it (the CIS 556 / 576 precedent). Applied on Dev by
-- Infra Migration Apply when every job table is idle (root ADR 0017a).
--
-- Number. Assigned at ship by tools/github/mig_number.py (root).
--
-- Locks. One INSERT ... ON CONFLICT of one row. lock_timeout 5s. Idempotent, one transaction, self-registering.
--
-- Rollback (a NEW forward migration, after the reader is reverted): remove the key's value rows, then the key.

BEGIN;
SET LOCAL lock_timeout = '5s';

DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM information_schema.columns
                    WHERE table_schema = 'shared' AND table_name = 'setting_definition' AND column_name = 'guide') THEN
        RAISE EXCEPTION 'migration 579: shared.setting_definition.guide missing (apply 407 and 416 first)';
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
{"key": "cis.platform.business_owner_hidden_tabs", "app": "cis", "area": "platform", "label": "Technical pages hidden from the business owner", "description": "The pages of the CIS admin menu the business owner does not see. Her role is Administrator, which the tabs-per-role list never narrows, so her shorter menu is this list. It applies to the person marked as business owner only: platform owners and other administrators see every page. It hides pages from the menu, the search and direct links; it takes no permission away. Each entry is a tab id of api/core/role_tabs.py. An empty list shows her every page.", "value_type": "list", "unit": null, "min_value": null, "max_value": null, "allowed_values": null, "default_value": ["jobs", "platform/infra", "platform/delivery", "platform/web-vitals", "api-docs", "data-model", "platform/catalogue", "platform/ui-kit"], "scope_kind": "platform", "impact": "medium", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "Which technical pages the business owner does not see in the CIS admin menu.", "raise": "More pages: her menu gets shorter; a hidden page also refuses a direct link.", "lower": "Fewer pages: she sees those pages again within about five minutes, after a page reload.", "when": "Take a page off the list when she needs it for her work; add one when a new technical page appears.", "example": "With the default she does not see Jobs, Infra limits, Delivery, Web Vitals, API Docs, Data model, Product map and UI kit."}, "vi": {"what": "Những trang kỹ thuật mà chủ doanh nghiệp không thấy trong menu của trang quản trị CIS.", "raise": "Nhiều trang hơn: menu ngắn lại; trang đã ẩn cũng không mở được bằng đường dẫn trực tiếp.", "lower": "Ít trang hơn: trong khoảng năm phút, sau khi tải lại trang, chủ doanh nghiệp thấy lại các trang đó.", "when": "Bỏ một trang khỏi danh sách khi chủ doanh nghiệp cần trang đó cho công việc; thêm vào khi có trang kỹ thuật mới.", "example": "Với mặc định, chủ doanh nghiệp không thấy Jobs, Infra limits, Delivery, Web Vitals, API Docs, Data model, Product map và UI kit."}}}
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
                    WHERE key = 'cis.platform.business_owner_hidden_tabs' AND app = 'cis' AND value_type = 'list'
                      AND approval = 'single' AND env_override IS NULL AND enforced
                      AND shared.setting_guide_complete(guide)) THEN
        RAISE EXCEPTION 'migration 579: cis.platform.business_owner_hidden_tabs is not the row of this file';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('579', now(), 'AA-1110: setting cis.platform.business_owner_hidden_tabs (technical pages hidden from the business owner)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
