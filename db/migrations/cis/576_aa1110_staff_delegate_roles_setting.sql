-- Migration 576: AA-1110 (S326) — the roles the business owner may hand out, as a setting (CIS 407; tech lead S279: a
-- policy list is a setting on Platform › Settings, never a code literal or an env var alone).
--
-- Why. The tech lead approved a narrow staff right on 28/12/2026: the business owner may add staff with ordinary roles
-- and lock or unlock ordinary staff (root ADR 0006a A16). Which roles count as ordinary is this setting.
--
-- What:
--   1. One row in shared.setting_definition (seed block below, read by scripts/settings/gen_compiled_defaults.py into
--      shared/settings/compiled_defaults.json in this PR): cis.staff.delegate_roles, app cis, area platform, list,
--      scope platform, maker_checker, high impact, no env override. allowed_values holds no administrator role and no
--      custom role; the code refuses both as well. The row carries its plain label and its EN + VI guide (CIS 416 rule).
--   2. A post-check of the row, and register 576.
--
-- Behaviour on apply. The business owner's add / lock right starts to work for the roles below. Until the row exists the
-- code finds no list and refuses her every add, unlock, sync and invitation (fail closed). No data changes.
-- DM-6.1: no personal data. DM-7.1: no new table.
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): a config row INSERTed into an existing table and
-- a DO post-check. A settings seed ships with the code that reads it (the CIS 559 / 571 / 573 precedent; the settings lint
-- refuses an enforced key without a reader), so no readiness raise. Applied on Dev by Infra Migration Apply when every job table is idle (root ADR 0017a).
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
        RAISE EXCEPTION 'migration 576: shared.setting_definition.guide missing (apply 407 and 416 first)';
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
{"key": "cis.staff.delegate_roles", "app": "cis", "area": "platform", "label": "Roles the business owner may hand out", "description": "The staff roles the business owner may give when she adds a person on Platform › Staff, and the only roles an account may hold for her to enable it, sync it or send its invitation again (the add / lock right, staff.add_lock). Each entry is app:role. Administrator, Booking administrator, Agency admin and every custom role are refused in code even when listed here. Adding a role needs a second administrator whatever the two-person switch says; removing one does not. An empty list means she can add nobody and unlock nobody; locking still works. A platform owner is not limited by this list. Read in the write's transaction by api/services/staff_delegate.py.", "value_type": "list", "unit": null, "min_value": null, "max_value": null, "allowed_values": ["cis:content_lead", "cis:content", "cis:tenant_qa", "cis:customer_success", "cis:support", "cis:finance", "cis:ai_ops", "booking:sales", "booking:contracting", "booking:finance", "crm:ops", "crm:support"], "default_value": ["cis:content_lead", "cis:content", "cis:tenant_qa", "cis:customer_success", "cis:support", "booking:sales", "booking:contracting", "crm:ops", "crm:support"], "scope_kind": "platform", "impact": "high", "approval": "maker_checker", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "Which staff roles the business owner may give to a new person, and which accounts she may enable again.", "raise": "More roles: she can add and enable more kinds of staff without a platform owner. A second administrator must approve it.", "lower": "Fewer roles: accounts with a removed role can be locked by her but only a platform owner can enable them.", "when": "Add a role when she regularly has to add such staff while the platform owner is away. Leave the finance and AI operations roles out unless there is a clear need.", "example": "With the default she can add a person with the Content Team role; a person with the Finance role is added by a platform owner."}, "vi": {"what": "Những vai trò nhân sự mà chủ doanh nghiệp được cấp cho người mới, và những tài khoản mà người này được mở khoá lại.", "raise": "Nhiều vai trò hơn: chủ doanh nghiệp tự thêm và mở khoá được nhiều loại nhân sự hơn, không cần chủ sở hữu nền tảng. Phải có quản trị viên thứ hai duyệt.", "lower": "Ít vai trò hơn: tài khoản giữ vai trò đã bỏ vẫn khoá được, nhưng chỉ chủ sở hữu nền tảng mới mở khoá lại.", "when": "Thêm một vai trò khi chủ doanh nghiệp thường phải thêm loại nhân sự đó lúc chủ sở hữu nền tảng vắng mặt. Không thêm vai trò tài chính và vận hành AI nếu không thật cần.", "example": "Với mặc định, chủ doanh nghiệp thêm được người có vai trò Nhóm nội dung; người có vai trò Tài chính do chủ sở hữu nền tảng thêm."}}}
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
                    WHERE key = 'cis.staff.delegate_roles' AND app = 'cis' AND value_type = 'list'
                      AND approval = 'maker_checker' AND env_override IS NULL AND enforced
                      AND NOT allowed_values ?| ARRAY['cis:admin', 'booking:admin', 'crm:platform_admin']
                      AND shared.setting_guide_complete(guide)) THEN
        RAISE EXCEPTION 'migration 576: cis.staff.delegate_roles is not the row of this file';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('576', now(), 'AA-1110: setting cis.staff.delegate_roles (roles the business owner may hand out)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
