-- Migration crm-112: AA-704 slice 1 (root ADR 0026) — the AI stage of the agency assistant, crm_assistant, on the route
-- the reply draft runs on today.
--
-- Owner: AA-Partner (api/migrations/112_crm_assistant_stage_route.sql). AA-CIS-Infra db/migrations/crm/ holds the byte
-- copy Migration Apply runs. Key crm-112; if the number moves, tools/github/mig_number.py renumbers it at ship.
--
-- What:
--   1. crm.llm_stage_profile row crm_assistant: role writer, max_attempts and degrade mode of crm_draft_reply, route
--      deadline 20 s (design section 6: a person waits in a panel for two calls). Copied switched on or off as the
--      draft is: the assistant itself is off for every agency (setting crm.assistant.enabled, default off).
--   2. crm.llm_stage_route rows of crm_assistant: a copy of the live rows of crm_draft_reply (position, provider, model,
--      family, prices, connection, temperature flag, enabled), so the route is the draft's current one, whatever it is
--      when this file runs (crm-078: Claude Haiku 5.5 on acc1, then Amazon Nova Lite on acc2).
--   3. crm_app loses DELETE and TRUNCATE on crm.assistant_usage_monthly (crm-111).
--   4. Register crm-112.
--
-- Behaviour on apply: none (no code calls the stage before the assistant's code PR; without these rows the gateway
-- refuses the stage as stage_unrouted, at 0 USD).
--
-- Class: contract (INSERTs of config rows into existing tables and a REVOKE; no migrate directive line). On Dev, Infra Migration
-- Apply once every job table is idle (root ADR 0017a). No new table (no DM-7.1 row), no personal data.
--
-- Rollback (a new forward migration, after the code is reverted): remove the crm.llm_stage_profile row of the stage
-- crm_assistant as crm_owner (its routes cascade).
--
-- Runs as crm_owner (Migration Apply switch), one BEGIN … COMMIT block, no role DDL. Re-runnable (ON CONFLICT DO
-- NOTHING).

BEGIN;

SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '30s';

-- ── Guard 0: runs as the owner, after crm-078 (connection and temperature columns) ────────────────
DO $$
BEGIN
    IF current_user <> 'crm_owner' THEN
        RAISE EXCEPTION 'crm-112: must run as crm_owner (Migration Apply live-owner switch), runs as %', current_user;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM shared.schema_versions WHERE version = 'crm-078') THEN
        RAISE EXCEPTION 'crm-112: crm-078 (the draft route with its connection) lands first';
    END IF;
    IF to_regclass('crm.assistant_usage_monthly') IS NULL THEN
        RAISE EXCEPTION 'crm-112: crm-111 (the assistant tables) lands first';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM crm.llm_stage_profile WHERE stage = 'crm_draft_reply' AND role = 'writer') THEN
        RAISE EXCEPTION 'crm-112: the crm_draft_reply writer profile (crm-037) is missing';
    END IF;
END $$;

-- ── 1. The profile and the route, copied from the reply draft ────────────────────────────────────
INSERT INTO crm.llm_stage_profile (stage, role, is_active, max_attempts, route_deadline_s, degrade_mode, updated_by)
SELECT 'crm_assistant', p.role, p.is_active, p.max_attempts, 20, p.degrade_mode, 'migration:crm-112'
  FROM crm.llm_stage_profile p
 WHERE p.stage = 'crm_draft_reply'
ON CONFLICT (stage) DO NOTHING;
INSERT INTO crm.llm_stage_route (stage, position, provider, model, family, price_in_per_mtok, price_out_per_mtok,
                                 connection_key, sends_temperature, is_enabled, updated_by)
SELECT 'crm_assistant', r.position, r.provider, r.model, r.family, r.price_in_per_mtok, r.price_out_per_mtok,
       r.connection_key, r.sends_temperature, r.is_enabled, 'migration:crm-112'
  FROM crm.llm_stage_route r
 WHERE r.stage = 'crm_draft_reply'
ON CONFLICT (stage, position) DO NOTHING;

-- ── 2. The month spend is never deleted by the app ───────────────────────────────────────────────
REVOKE DELETE, TRUNCATE ON crm.assistant_usage_monthly FROM crm_app;

-- ── Post-check: a writer profile with the draft's enabled route ──────────────────────────────────
DO $$
DECLARE
    v_draft text;
    v_mine  text;
BEGIN
    SELECT string_agg(format('%s|%s|%s', position, model, coalesce(connection_key, '-')), ';' ORDER BY position)
      INTO v_draft FROM crm.llm_stage_route WHERE stage = 'crm_draft_reply' AND is_enabled;
    SELECT string_agg(format('%s|%s|%s', position, model, coalesce(connection_key, '-')), ';' ORDER BY position)
      INTO v_mine FROM crm.llm_stage_route WHERE stage = 'crm_assistant' AND is_enabled;
    IF v_mine IS NULL OR v_mine IS DISTINCT FROM v_draft THEN
        RAISE EXCEPTION 'crm-112: the crm_assistant route (%) is not the draft''s (%)', v_mine, v_draft;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM crm.llm_stage_profile WHERE stage = 'crm_assistant' AND role = 'writer') THEN
        RAISE EXCEPTION 'crm-112: the crm_assistant writer profile is missing';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('crm-112', now(), 'AA-704 agency assistant: AI stage crm_assistant (writer, 20 s deadline) on a copy of the live crm_draft_reply route')
ON CONFLICT (version) DO NOTHING;

COMMIT;
