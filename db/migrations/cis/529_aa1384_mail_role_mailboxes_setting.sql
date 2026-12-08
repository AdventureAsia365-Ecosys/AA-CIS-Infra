-- Migration 529: AA-1384 (S308; business owner decision D16 of the owner meeting of 04/12/2026, Jira PR-34) — the role
-- mailboxes of AA system mail: cis.platform.mail_role_mailboxes.
--
-- Why. System mail today goes out From the one verified sender (no-reply@ of the SES domain identity) with no Reply-To,
-- so a supplier's answer to a booking request, an agency's question about an invoice reminder or a reply to an alert
-- lands nowhere a person watches. D16: technical mail (alerts, sign-in and security notices to staff, system reports)
-- answers to admin@, everything to or from agencies (quotes, invoices, agency notices) to sales@, everything to or from
-- suppliers / DMCs (booking requests, purchase orders, confirmations) to info@. The three addresses are the business
-- owner's choice and may change (a new mailbox, a forwarder), so they are an administrator-edited setting (tech lead
-- S279: never a code literal or an env var), one value for the CIS mailers and, through the contract view of CIS 530,
-- the AA-Booking mailers too.
--
-- What:
--   1. One row in shared.setting_definition (seed block below, read by scripts/settings/gen_compiled_defaults.py into
--      shared/settings/compiled_defaults.json in this PR), app cis, area platform, scope platform, impact medium,
--      maker-checker, no evidence, no env override, enforced (shared/mail_roles.py names the key and checks the shape,
--      registered in api/services/settings_registry.shape_problem):
--        cis.platform.mail_role_mailboxes  json {"technical", "agency", "supplier": one e-mail address each,
--                                           "copy_roles": the roles whose mail also goes to the role mailbox as a
--                                           blind copy (prod only)}, default admin@ / sales@ / info@ of adventure.asia
--                                           and copies of agency and supplier mail.
--      Plain label and EN + VI operator guide on the seed row (CIS 416 rule).
--   2. A post-check, and register 529.
--
-- Behaviour on apply. None for running code: no value row is seeded and nothing on main reads the key until the AA-1384
-- code PR merges (it reads the definition's default while no value is stored).
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): a config row INSERTed into an existing table.
-- MIG-4: the AA-1384 migration-only PR (with 530), applied on Dev by Infra Migration Apply when every job table is idle
-- (root ADR 0017a), then the code PRs. DM-6.1: the value holds role mailboxes of the company, no personal address.
-- DM-7.1: no new table.
--
-- Number. 529 (assigned at lane launch, S308). If the owner main max + 1 differs at merge, renumber: git grep '529_'
-- and "'529'" (this file, 530's precondition, compiled_defaults.json's _generated line, docs/implementation-notes/AA-1384.md).
--
-- Locks. One INSERT ... ON CONFLICT of one row (the definition guard trigger allows the file's role, cis_owner).
-- lock_timeout 5s. Idempotent, one transaction, self-registering.
--
-- Rollback (a NEW forward migration, after the code PRs and 530 are reverted): DELETE the key's value rows, then the key.

BEGIN;
SET LOCAL lock_timeout = '5s';

DO $$
BEGIN
    IF to_regclass('shared.setting_definition') IS NULL THEN
        RAISE EXCEPTION 'migration 529: shared.setting_definition missing (apply 407 first)';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM information_schema.columns
                    WHERE table_schema = 'shared' AND table_name = 'setting_definition' AND column_name = 'guide') THEN
        RAISE EXCEPTION 'migration 529: shared.setting_definition.guide missing (apply 416 first)';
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
{"key": "cis.platform.mail_role_mailboxes", "app": "cis", "area": "platform", "label": "Role mailboxes of system e-mail", "description": "Which company mailbox answers each kind of e-mail the AA systems send. technical: alerts, reports and the sign-in and security e-mail to staff (the CIS ops alert, report and staff invitation e-mails, the Booking contract expiry e-mail). agency: e-mail to agencies (the CIS retired-tour notice, the Booking invoice reminders). supplier: e-mail to suppliers and DMCs (the Booking booking requests, their reminders and withdrawals, the purchase orders). Each mail kind goes out From the verified sender of the SES domain with Reply-To its role's address, so a reply reaches that mailbox. copy_roles: the roles whose e-mail also goes to the role mailbox as a blind copy, so the team keeps what was sent; only in prod (outside prod agency and supplier e-mail already goes to the staff inbox). Read by the CIS worker on each send and by AA-Booking through the view catalog.v_mail_role_mailboxes_v1 on each send. A role mailbox is never a sign-in: staff keep their own named accounts. The CRM system e-mail to agency members has its own key on the CRM tab.", "value_type": "json", "unit": null, "min_value": null, "max_value": null, "allowed_values": null, "default_value": {"technical": "admin@adventure.asia", "agency": "sales@adventure.asia", "supplier": "info@adventure.asia", "copy_roles": ["agency", "supplier"]}, "scope_kind": "platform", "impact": "medium", "approval": "maker_checker", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true, "guide": {"en": {"what": "Decides which company mailbox receives the replies to each kind of system e-mail: technical (admin), agency (sales) and supplier or DMC (info), and which of them also get a copy of what was sent.", "raise": "Changing an address: from the next e-mail on, replies of that kind go to the new mailbox. Adding a role to copy_roles: in prod that mailbox also gets a blind copy of every e-mail of the role.", "lower": "Taking a role out of copy_roles: no more copies of that role's e-mail; replies still reach the role mailbox. An address must stay a working mailbox: a wrong one loses the replies of that kind.", "when": "Change an address when the business owner moves a role to another mailbox or forwarder. Keep the copies on while the team works from the shared mailboxes.", "example": "With the default: a DMC answers a booking request and the reply lands in info@adventure.asia; an agency answers an invoice reminder and it lands in sales@adventure.asia; a reply to an ops alert lands in admin@adventure.asia."}, "vi": {"what": "Quyết định hộp thư công ty nào nhận thư trả lời cho từng loại thư hệ thống: kỹ thuật (admin), đại lý (sales) và nhà cung cấp hoặc DMC (info), và loại nào được gửi thêm một bản sao thư đã gửi.", "raise": "Đổi một địa chỉ: từ thư kế tiếp, thư trả lời loại đó về hộp thư mới. Thêm một vai trò vào copy_roles: trên prod hộp thư đó nhận thêm bản sao ẩn của mọi thư thuộc vai trò đó.", "lower": "Bỏ một vai trò khỏi copy_roles: không còn bản sao thư của vai trò đó; thư trả lời vẫn về hộp thư vai trò. Địa chỉ phải là hộp thư đang dùng được: sai địa chỉ là mất thư trả lời loại đó.", "when": "Đổi địa chỉ khi chủ doanh nghiệp chuyển một vai trò sang hộp thư hoặc địa chỉ chuyển tiếp khác. Giữ bản sao khi nhóm làm việc từ các hộp thư dùng chung.", "example": "Với mặc định: DMC trả lời một yêu cầu đặt dịch vụ, thư về info@adventure.asia; đại lý trả lời thư nhắc hoá đơn, thư về sales@adventure.asia; trả lời một cảnh báo vận hành về admin@adventure.asia."}}}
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
                    WHERE key = 'cis.platform.mail_role_mailboxes' AND area = 'platform' AND value_type = 'json'
                      AND approval = 'maker_checker'
                      AND default_value ? 'technical' AND default_value ? 'agency' AND default_value ? 'supplier'
                      AND default_value ? 'copy_roles') THEN
        RAISE EXCEPTION 'migration 529: cis.platform.mail_role_mailboxes is not the setting of this file';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('529', now(), 'AA-1384: role mailboxes of system e-mail (Reply-To and copy per mail role)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
