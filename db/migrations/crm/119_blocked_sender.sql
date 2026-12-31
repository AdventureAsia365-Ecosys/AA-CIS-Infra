-- migrate: expand
-- Migration crm-119: AA-1336 — the e-mail senders an agency has blocked, so mail from them that belongs to nobody
-- is not stored any more.
--
-- Owner: AA-Partner (api/migrations/119_blocked_sender.sql). AA-CIS-Infra db/migrations/crm/ holds the byte copy
-- Migration Apply runs. The number is assigned at ship (tools/github/mig_number.py).
--
-- What (DM-7.1: its row is in root data standards Part B §7, merged before the Infra copy):
--   1. crm.blocked_sender (base template; the app only inserts and deletes rows): one address an owner or agent blocked
--      from an unmatched e-mail conversation. sender_bidx = the blind index the mail ingest computes for a From address
--      (the traveller e-mail index, crm.message.from_bidx), sender_enc = the address under the agency's vault DEK, so
--      the agency can see whom it blocked and unblock them. One row per agency and address.
--      An unblock deletes the row (no trash). Cascades from the agency's crm.tenant_settings row, which the agency
--      erase deletes, so crm.erase_subject is not replaced (tests/integration/test_crm010_schema.py CASCADE_ERASED).
--   2. RLS (ENABLE + FORCE, tenant_isolation TO the CRM roles); crm_app keeps the default DML of crm-001; no reader
--      grant (AI context, insights and support never read it).
--
-- Class: expand (root ADR 0017 d3): one new table with its constraints, trigger, policy and comments; the foreign keys
-- are from the new table only; no change to an existing object, no DO block, no CREATE OR REPLACE. Not re-runnable by
-- itself (plain CREATE POLICY / TRIGGER); Migration Apply never applies a registered key again and the test conftest
-- skips it. Ships in one PR with the code that reads it and raises readiness (root ADR 0017: an expand file).
--
-- Rollback (a forward crm- file, after the code that reads it is reverted): DROP TABLE crm.blocked_sender.
--
-- Runs as crm_owner (Migration Apply switch), one BEGIN … COMMIT block, no role DDL.

BEGIN;

SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '30s';

CREATE TABLE IF NOT EXISTS crm.blocked_sender (
    blocked_sender_id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    tenant_id         UUID NOT NULL DEFAULT NULLIF(current_setting('app.tenant_id', true), '')::uuid
                      REFERENCES crm.tenant (tenant_id),
    sender_bidx       BYTEA NOT NULL,
    sender_enc        BYTEA NOT NULL,
    created_at        TIMESTAMPTZ NOT NULL DEFAULT now(),
    created_by        TEXT NOT NULL DEFAULT COALESCE(NULLIF(current_setting('app.actor', true), ''), current_user::text),
    updated_at        TIMESTAMPTZ NOT NULL DEFAULT now(),
    deleted_at        TIMESTAMPTZ,
    deleted_by        TEXT,
    purge_after       TIMESTAMPTZ,
    CONSTRAINT blocked_sender_tenant_id_uq UNIQUE (tenant_id, blocked_sender_id),
    -- The mail ingest looks a sender up by this index.
    CONSTRAINT blocked_sender_once_uq UNIQUE (tenant_id, sender_bidx),
    CONSTRAINT blocked_sender_settings_fk FOREIGN KEY (tenant_id)
        REFERENCES crm.tenant_settings (tenant_id) ON DELETE CASCADE,
    CONSTRAINT blocked_sender_values_chk CHECK (octet_length(sender_bidx) = 16 AND octet_length(sender_enc) >= 30),
    CONSTRAINT blocked_sender_trash_chk CHECK (
        (deleted_at IS NULL) = (deleted_by IS NULL) AND (deleted_at IS NULL) = (purge_after IS NULL)
    )
);
ALTER TABLE crm.blocked_sender ENABLE ROW LEVEL SECURITY;
ALTER TABLE crm.blocked_sender FORCE ROW LEVEL SECURITY;
CREATE POLICY tenant_isolation ON crm.blocked_sender
    TO crm_owner, crm_app, crm_ai_reader, crm_insights, crm_support_reader, crm_eraser
    USING (tenant_id = NULLIF(current_setting('app.tenant_id', true), '')::uuid)
    WITH CHECK (tenant_id = NULLIF(current_setting('app.tenant_id', true), '')::uuid);
CREATE TRIGGER blocked_sender_set_updated_at
    BEFORE UPDATE ON crm.blocked_sender
    FOR EACH ROW EXECUTE FUNCTION crm.set_updated_at();
COMMENT ON TABLE crm.blocked_sender IS 'AA-1336 (crm-119): the e-mail addresses an agency blocked from its unmatched mail; the mail ingest stores nothing from them while they are no client and the mail answers no conversation or trip. One row per agency and address; an unblock deletes it. Cascades from the agency''s tenant_settings row. No reader grant.';
COMMENT ON COLUMN crm.blocked_sender.sender_bidx IS 'pii:contact; the blind index (HMAC) of the address, the traveller e-mail index of the agency (as crm.message.from_bidx)';
COMMENT ON COLUMN crm.blocked_sender.sender_enc IS 'pii:contact; the address, AES-GCM under the agency vault DEK, shown in the list of blocked senders';

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('crm-119', now(), 'AA-1336 blocked e-mail senders: crm.blocked_sender (blind index + sealed address, one per agency and address); cascades from tenant_settings, no erase_subject change')
ON CONFLICT (version) DO NOTHING;

COMMIT;
