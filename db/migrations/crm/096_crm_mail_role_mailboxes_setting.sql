-- Migration crm-096: the role mailboxes of AA system e-mail sent by the CRM, as a CRM setting the tech lead edits on the
-- CIS Platform > Settings page (CRM tab) (business owner decision D16 of the owner meeting of 04/12/2026: technical mail
-- answers to admin@, agency mail to sales@, supplier / DMC mail to info@; tech lead S279: a policy value is an
-- admin-editable setting, never a code literal).
--
-- Owner: AA-Partner (api/migrations/096_crm_mail_role_mailboxes_setting.sql). AA-CIS-Infra db/migrations/crm/ holds the
-- byte copy Migration Apply runs. Key crm-096; if the numbers move, renumber: file name, this header, Guard 0 and the
-- registration below, and the tests that name it (git grep '096_' and 'crm-096').
--
-- What:
--   1. One crm.setting_definition row, area "platform" (settings-seed block, read by api/scripts/gen_settings_defaults.py
--      into app/platform_settings/compiled_defaults.json; guide in app/platform_settings/guides.json; reader shipped in
--      this PR, app/mail_roles.py):
--        crm.platform.mail_role_mailboxes  json object, platform: {"technical", "agency", "supplier"}, one plain e-mail
--                                          address each. Default admin@ / sales@ / info@ of adventure.asia. The CRM's
--                                          AA system e-mail (invitations, security and data notices, disconnected
--                                          mailbox alerts, task digests) goes to agency members, so it answers to the
--                                          agency mailbox; the other two are there for the kinds a later change routes
--                                          (same shape as the CIS key cis.platform.mail_role_mailboxes, CIS 529).
--   2. Register crm-096.
--
-- Behaviour on apply: none for running code (the reader serves the compiled default, the same value, until a value is
-- approved).
--
-- Class: contract (INSERT of a config row into an existing table; no '-- migrate:' directive). Shipped with its reader
-- in the code PR like crm-084, crm-088, crm-090, crm-092 and crm-095: the reader falls back to the compiled default and
-- readiness does not wait for crm-096 (root ADR 0017a). No new table (no DM-7.1 row), no personal data (company role
-- mailboxes), no crm.erase_subject change.
--
-- Rollback (a new forward migration, after the code is reverted): DELETE FROM crm.setting_value /
-- crm.setting_definition WHERE key = 'crm.platform.mail_role_mailboxes', as crm_owner.
--
-- Runs as crm_owner (the crm-064 definition guard allows only the owner), one BEGIN … COMMIT block, no role DDL.
-- Re-runnable (ON CONFLICT DO NOTHING).

BEGIN;

SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '1min';

-- ── Guard 0: runs as the owner, the key is free ──────────────────────────────────────────────────
DO $$
BEGIN
    IF current_user <> 'crm_owner' THEN
        RAISE EXCEPTION 'crm-096: must run as crm_owner (Migration Apply live-owner switch), runs as %', current_user;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM shared.schema_versions WHERE version = 'crm-064') THEN
        RAISE EXCEPTION 'crm-096: crm-064 (the settings registry) lands first';
    END IF;
    IF EXISTS (SELECT 1 FROM shared.schema_versions
                WHERE version = 'crm-096' AND description NOT LIKE 'Role mailboxes setting:%') THEN
        RAISE EXCEPTION 'crm-096: the key crm-096 is already held by another migration: renumber one';
    END IF;
END $$;

-- ── 1. The role mailboxes setting ────────────────────────────────────────────────────────────────
-- settings-seed:begin (api/scripts/gen_settings_defaults.py reads the JSON array of the dollar-quoted seed)
INSERT INTO crm.setting_definition
    (key, app, area, label, description, value_type, unit, min_value, max_value, allowed_values, default_value,
     scope_kind, impact, approval, evidence_required, env_override, cache_s, enforced)
SELECT s.key, s.app, s.area, s.label, s.description, s.value_type, s.unit, s.min_value, s.max_value, s.allowed_values,
       s.default_value, s.scope_kind, s.impact, s.approval, s.evidence_required, s.env_override, s.cache_s, s.enforced
  FROM jsonb_to_recordset($seed$
[
{"key": "crm.platform.mail_role_mailboxes", "app": "crm", "area": "platform", "label": "Role mailboxes of AA system e-mail from the CRM", "description": "Which company mailbox answers the AA system e-mail the CRM sends through AA's mail service: {\"technical\": the mailbox of technical and alert mail, \"agency\": the mailbox of mail to agencies, \"supplier\": the mailbox of mail to suppliers and DMCs}, one plain e-mail address each. Every such e-mail goes out From AA's verified sender with Reply-To its role's mailbox. The CRM's AA system e-mail goes to agency members (invitations, owner recovery and data request notices, disconnected mailbox and messaging alerts, the task digest, the AA access notice), so it answers to the agency mailbox. No copy is kept in the role mailbox: these e-mails carry sign-in links. An agency's own client and supplier e-mail goes through the agency's own mailbox and is not affected. Read on every send. The CIS and Booking e-mail have their own key on the CIS tab (cis.platform.mail_role_mailboxes).", "value_type": "json", "unit": null, "min_value": null, "max_value": null, "allowed_values": null, "default_value": {"technical": "admin@adventure.asia", "agency": "sales@adventure.asia", "supplier": "info@adventure.asia"}, "scope_kind": "platform", "impact": "medium", "approval": "maker_checker", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true}
]
$seed$::jsonb) AS s (key text, app text, area text, label text, description text, value_type text, unit text,
                      min_value numeric, max_value numeric, allowed_values jsonb, default_value jsonb, scope_kind text,
                      impact text, approval text, evidence_required boolean, env_override text, cache_s integer,
                      enforced boolean)
ON CONFLICT (key) DO NOTHING;
-- settings-seed:end

-- ── Post-check ────────────────────────────────────────────────────────────────────────────────────
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM crm.setting_definition
                    WHERE key = 'crm.platform.mail_role_mailboxes' AND value_type = 'json'
                      AND default_value ? 'technical' AND default_value ? 'agency' AND default_value ? 'supplier') THEN
        RAISE EXCEPTION 'crm-096: the role mailboxes setting is not defined';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('crm-096', now(), 'Role mailboxes setting: crm.platform.mail_role_mailboxes (Reply-To of the AA system e-mail the CRM sends)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
