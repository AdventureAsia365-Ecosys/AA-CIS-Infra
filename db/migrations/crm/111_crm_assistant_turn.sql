-- Migration crm-111: AA-704 slice 1 (root ADR 0026; design docs/research/agency-qa-assistant-v1-design.md sections 6 and
-- 8 in AA-Ecosys) — the record of one question to the agency assistant and the assistant's platform month spend.
--
-- Owner: AA-Partner (api/migrations/111_crm_assistant_turn.sql). AA-CIS-Infra db/migrations/crm/ holds the byte copy
-- Migration Apply runs. Key crm-111; if the number moves, tools/github/mig_number.py renumbers it at ship (file name,
-- this header, the registration below, app/db.py REQUIRED_SCHEMA_VERSIONS in the code PR, the tests).
--
-- What (DM-7.1: both tables have their row in root data standards Part B §7, merged before the Infra copy):
--   1. crm.assistant_turn (base template, FORCE RLS): one row per question a member asked. Who (member), where (area,
--      page key, the trip or the content piece the page held), how far it got (phase planning -> planned -> answering
--      -> closed), what ran (tools as codes and closed-list arguments with their status, the help chunks by id, the best
--      search score), how it ended (outcome, refusal / error code, topic code, link keys), the two ledger calls, cost,
--      latency, the member's feedback and whether they sent the question to AA. Text only as ciphertext: the question
--      after the personal data filter and the answer as it was shown, placeholders in, under the vault DEK.
--   2. crm.assistant_usage_monthly (platform table, no tenant column, no personal data, like crm.llm_usage_daily): the
--      assistant's turns and spend per UTC month over every agency, plus what the calls running now have reserved, so
--      the month cap (setting crm.assistant.month_cap_usd) holds under concurrent questions. crm-112 takes DELETE and
--      TRUNCATE away from crm_app.
--   3. Write guard (SQLSTATE CRM59): crm.guard_assistant_turn. A member writes only their own turn; the phase moves
--      forward only, so an answer turn is claimed once; a closed turn changes only its feedback and sharing; a delete is
--      a job's (the retention purge) or a cascade's. The column is `phase`, not `status`: the moves are held by this
--      guard, so no crm.status_transition rows are seeded.
--   4. Erasure without a replaced crm.erase_subject (the crm-040 pattern): a turn cascades from its member and from its
--      trip, both of which the erase deletes. tests/integration/test_crm010_schema.py lists it as cascade-erased.
--
-- Class: contract (root ADR 0017 d3), so no migrate directive line. Everything is new (two tables and one trigger
-- function with their constraints, indexes, triggers, policy and comments; foreign keys from the new table only), but
-- the expand post-check requires ENABLE + FORCE ROW LEVEL SECURITY on every new crm table, and
-- crm.assistant_usage_monthly holds no agency rows: it stays a platform table without RLS, like
-- crm.session_revocation (crm-102). Ships in the migration-only PR with crm-112: Infra Migration Apply applies both once
-- every job table is idle (root ADR 0017a), before the code PR (MIG-4), which raises readiness to crm-111 and brings
-- the settings. Re-runnable as a no-op (tests/integration/test_crm_migrations.py test_reapply_is_a_no_op).
--
-- Rollback (a forward crm- file, after the code that reads it is reverted): DROP TABLE crm.assistant_turn;
-- DROP TABLE crm.assistant_usage_monthly; DROP FUNCTION crm.guard_assistant_turn().
--
-- Runs as crm_owner (Migration Apply switch), one BEGIN … COMMIT block, no role DDL.

BEGIN;

SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '30s';

-- ── 1. crm.assistant_turn ────────────────────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS crm.assistant_turn (
    assistant_turn_id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    tenant_id         UUID NOT NULL DEFAULT NULLIF(current_setting('app.tenant_id', true), '')::uuid
                      REFERENCES crm.tenant (tenant_id),
    member_id         UUID NOT NULL,
    lang              TEXT NOT NULL,
    area              TEXT NOT NULL,
    page_key          TEXT NOT NULL,
    trip_id           UUID,
    piece_id          UUID,
    phase             TEXT NOT NULL DEFAULT 'planning',
    topic             TEXT,
    tools             JSONB NOT NULL DEFAULT '[]'::jsonb,
    chunk_ids         TEXT[] NOT NULL DEFAULT '{}',
    top_score         NUMERIC(8, 3),
    link_keys         TEXT[] NOT NULL DEFAULT '{}',
    question_enc      BYTEA,
    answer_enc        BYTEA,
    plan_call_id      UUID,
    answer_call_id    UUID,
    outcome           TEXT,
    refusal_code      TEXT,
    error_code        TEXT,
    cost_usd          NUMERIC(12, 6) NOT NULL DEFAULT 0,
    latency_ms        INTEGER NOT NULL DEFAULT 0,
    feedback          TEXT,
    feedback_code     TEXT,
    feedback_at       TIMESTAMPTZ,
    shared_with_aa    BOOLEAN NOT NULL DEFAULT false,
    shared_at         TIMESTAMPTZ,
    closed_at         TIMESTAMPTZ,
    created_at        TIMESTAMPTZ NOT NULL DEFAULT now(),
    created_by        TEXT NOT NULL DEFAULT COALESCE(NULLIF(current_setting('app.actor', true), ''), current_user::text),
    updated_at        TIMESTAMPTZ NOT NULL DEFAULT now(),
    deleted_at        TIMESTAMPTZ,
    deleted_by        TEXT,
    purge_after       TIMESTAMPTZ,
    CONSTRAINT assistant_turn_tenant_id_uq UNIQUE (tenant_id, assistant_turn_id),
    CONSTRAINT assistant_turn_member_fk FOREIGN KEY (tenant_id, member_id)
        REFERENCES crm.member (tenant_id, member_id) ON DELETE CASCADE,
    CONSTRAINT assistant_turn_trip_fk FOREIGN KEY (tenant_id, trip_id)
        REFERENCES crm.trip (tenant_id, trip_id) ON DELETE CASCADE,
    CONSTRAINT assistant_turn_place_chk CHECK (
        lang IN ('en', 'vi') AND area IN ('crm', 'studio') AND page_key ~ '^[a-z][a-z0-9-]{0,40}$'
    ),
    CONSTRAINT assistant_turn_phase_chk CHECK (
        phase IN ('planning', 'planned', 'answering', 'closed')
        AND (phase = 'closed') = (outcome IS NOT NULL)
        AND (phase = 'closed') = (closed_at IS NOT NULL)
    ),
    CONSTRAINT assistant_turn_outcome_chk CHECK (
        (outcome IS NULL OR outcome IN ('answered', 'no_answer', 'refused', 'capped', 'error'))
        AND (refusal_code IS NOT NULL) = (outcome IS NOT DISTINCT FROM 'refused')
        AND (error_code IS NULL OR outcome IN ('error', 'capped'))
        AND (answer_enc IS NULL OR outcome IN ('answered', 'no_answer'))
    ),
    -- Codes only in the clear columns: no text of the question, the answer or a record.
    CONSTRAINT assistant_turn_codes_chk CHECK (
        (topic IS NULL OR topic ~ '^[a-z][a-z0-9_]{0,40}$')
        AND (refusal_code IS NULL OR refusal_code ~ '^[a-z][a-z0-9_]{0,60}$')
        AND (error_code IS NULL OR error_code ~ '^[a-z][a-z0-9_]{0,60}$')
        AND (feedback_code IS NULL OR feedback_code ~ '^[a-z][a-z0-9_]{0,40}$')
    ),
    CONSTRAINT assistant_turn_sizes_chk CHECK (
        jsonb_typeof(tools) = 'array' AND pg_column_size(tools) <= 4096
        AND cardinality(chunk_ids) <= 20 AND cardinality(link_keys) <= 20
        AND (question_enc IS NULL OR octet_length(question_enc) BETWEEN 30 AND 65536)
        AND (answer_enc IS NULL OR octet_length(answer_enc) BETWEEN 30 AND 65536)
        AND cost_usd >= 0 AND latency_ms >= 0
    ),
    CONSTRAINT assistant_turn_feedback_chk CHECK (
        (feedback IS NULL OR feedback IN ('helpful', 'not_helpful'))
        AND (feedback IS NULL) = (feedback_at IS NULL)
        AND (feedback_code IS NULL OR feedback IS NOT NULL)
        AND shared_with_aa = (shared_at IS NOT NULL)
    ),
    CONSTRAINT assistant_turn_trash_chk CHECK (
        (deleted_at IS NULL) = (deleted_by IS NULL) AND (deleted_at IS NULL) = (purge_after IS NULL)
    )
);
-- The member's day count and their own last questions.
CREATE INDEX IF NOT EXISTS assistant_turn_member_idx ON crm.assistant_turn (tenant_id, member_id, created_at DESC);
-- The agency's month and the retention purge.
CREATE INDEX IF NOT EXISTS assistant_turn_created_idx ON crm.assistant_turn (tenant_id, created_at);
-- The cascade from a deleted trip.
CREATE INDEX IF NOT EXISTS assistant_turn_trip_idx ON crm.assistant_turn (tenant_id, trip_id) WHERE trip_id IS NOT NULL;

ALTER TABLE crm.assistant_turn ENABLE ROW LEVEL SECURITY;
ALTER TABLE crm.assistant_turn FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS tenant_isolation ON crm.assistant_turn;
CREATE POLICY tenant_isolation ON crm.assistant_turn
    TO crm_owner, crm_app, crm_ai_reader, crm_insights, crm_support_reader, crm_eraser
    USING (tenant_id = NULLIF(current_setting('app.tenant_id', true), '')::uuid)
    WITH CHECK (tenant_id = NULLIF(current_setting('app.tenant_id', true), '')::uuid);

CREATE OR REPLACE TRIGGER assistant_turn_set_updated_at
    BEFORE UPDATE ON crm.assistant_turn
    FOR EACH ROW EXECUTE FUNCTION crm.set_updated_at();

CREATE OR REPLACE FUNCTION crm.guard_assistant_turn() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_actor text := COALESCE(NULLIF(current_setting('app.actor', true), ''), '');
    -- What each write may change; every other column stays as it was.
    v_work text[] := ARRAY['phase', 'topic', 'tools', 'chunk_ids', 'top_score', 'link_keys', 'question_enc',
                           'answer_enc', 'plan_call_id', 'answer_call_id', 'outcome', 'refusal_code', 'error_code',
                           'cost_usd', 'latency_ms', 'closed_at', 'updated_at'];
    v_after text[] := ARRAY['feedback', 'feedback_code', 'feedback_at', 'shared_with_aa', 'shared_at', 'updated_at'];
    v_free text[];
BEGIN
    -- A cascade from the member or the trip (an erase, trigger depth > 1) passes: their own rules ruled.
    IF pg_catalog.pg_trigger_depth() > 1 OR current_user = 'crm_owner' THEN
        RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
    END IF;
    IF TG_OP = 'DELETE' THEN
        IF v_actor NOT LIKE 'job:%' THEN
            RAISE EXCEPTION 'crm: assistant_turn_guard (a turn is deleted by the retention job only)'
                USING ERRCODE = 'CRM59';
        END IF;
        RETURN OLD;
    END IF;
    IF v_actor <> 'member:' || NEW.member_id::text THEN
        RAISE EXCEPTION 'crm: assistant_turn_guard (a member writes only their own turn, actor %)', v_actor
            USING ERRCODE = 'CRM59';
    END IF;
    IF TG_OP = 'INSERT' THEN
        IF NEW.phase <> 'planning' AND NEW.outcome IS DISTINCT FROM 'capped' THEN
            RAISE EXCEPTION 'crm: assistant_turn_guard (a new turn is planning, or refused at a cap)'
                USING ERRCODE = 'CRM59';
        END IF;
        RETURN NEW;
    END IF;
    IF OLD.phase = 'closed' THEN
        v_free := v_after;
    ELSIF (OLD.phase = 'planning' AND NEW.phase IN ('planned', 'closed'))
       OR (OLD.phase = 'planned' AND NEW.phase IN ('answering', 'closed'))
       OR (OLD.phase = 'answering' AND NEW.phase = 'closed') THEN
        v_free := v_work;
    ELSE
        RAISE EXCEPTION 'crm: assistant_turn_guard (a turn moves forward once, % to %)', OLD.phase, NEW.phase
            USING ERRCODE = 'CRM59';
    END IF;
    IF (pg_catalog.to_jsonb(NEW) - v_free) IS DISTINCT FROM (pg_catalog.to_jsonb(OLD) - v_free) THEN
        RAISE EXCEPTION 'crm: assistant_turn_guard (this write may not change another column)' USING ERRCODE = 'CRM59';
    END IF;
    RETURN NEW;
END;
$$;
COMMENT ON FUNCTION crm.guard_assistant_turn() IS 'AA-704 (crm-111, SQLSTATE CRM59): who may write crm.assistant_turn. INSERT / UPDATE: the member of the row only (member:<id>); phase moves forward only (planning, planned, answering, closed), so an answer is claimed once; a closed turn changes only its feedback and sharing. DELETE: a job (the retention purge) or a cascade (depth > 1). crm_owner unguarded (migrations, tests). Invoker rights.';
CREATE OR REPLACE TRIGGER assistant_turn_guard
    BEFORE INSERT OR UPDATE OR DELETE ON crm.assistant_turn
    FOR EACH ROW EXECUTE FUNCTION crm.guard_assistant_turn();

COMMENT ON TABLE crm.assistant_turn IS 'AA-704 (crm-111, root ADR 0026): one question a member asked the agency assistant: where it was asked, the tools and help chunks used (codes and ids), how it ended, its ledger calls (crm.llm_call.job_id = this id), cost and feedback. The question (after the personal data filter) and the answer (as shown, placeholders in) only as ciphertext. Retention: setting crm.assistant.turn_retention_days (90). No reader role is granted it.';
COMMENT ON COLUMN crm.assistant_turn.question_enc IS 'pii:free_text; the question after the personal data filter (placeholders such as <PERSON_1>), under the tenant vault DEK, AAD = tenant, assistant_turn, question_enc, row id';
COMMENT ON COLUMN crm.assistant_turn.answer_enc IS 'pii:free_text; the answer as shown (placeholders kept, never restored at rest), under the tenant vault DEK, AAD = tenant, assistant_turn, answer_enc, row id';
COMMENT ON COLUMN crm.assistant_turn.piece_id IS 'the content piece (CIS) the page showed; no key: the piece lives in CIS';
COMMENT ON COLUMN crm.assistant_turn.tools IS 'the tools the plan named: [{tool, args, status}], codes from closed lists only, no result';
COMMENT ON COLUMN crm.assistant_turn.plan_call_id IS 'the crm.llm_call row of the plan call (no key: the ledger is purged after 180 days)';
COMMENT ON COLUMN crm.assistant_turn.shared_with_aa IS 'the member chose "Send to Adventure Asia" for this question; only then may AA staff read its filtered text';

-- ── 2. crm.assistant_usage_monthly ───────────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS crm.assistant_usage_monthly (
    month        DATE PRIMARY KEY,
    turns        INTEGER NOT NULL DEFAULT 0,
    cost_usd     NUMERIC(14, 6) NOT NULL DEFAULT 0,
    reserved_usd NUMERIC(14, 6) NOT NULL DEFAULT 0,
    reserved_at  TIMESTAMPTZ,
    updated_at   TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT assistant_usage_monthly_month_chk CHECK (extract(day FROM month) = 1),
    CONSTRAINT assistant_usage_monthly_counts_chk CHECK (turns >= 0 AND cost_usd >= 0 AND reserved_usd >= 0)
);
COMMENT ON TABLE crm.assistant_usage_monthly IS 'AA-704 (crm-111, root ADR 0026): platform rollup of the agency assistant per UTC month over every agency (no tenant column, no PII): questions, spend (model calls and the personal data filter) and what running calls have reserved. Read and written before and after each paid step, so the month cap crm.assistant.month_cap_usd holds under concurrent questions.';
COMMENT ON COLUMN crm.assistant_usage_monthly.reserved_usd IS 'the reserve of the calls running now; taken before a paid call, given back when its real cost is added';
COMMENT ON COLUMN crm.assistant_usage_monthly.reserved_at IS 'when the last reserve was taken; a reserve older than any call can run belongs to a process that died and is dropped';

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('crm-111', now(), 'AA-704 agency assistant: crm.assistant_turn (one row per question, codes and ciphertext only, forward-only guard CRM59, cascades from its member and trip) and crm.assistant_usage_monthly (platform month spend with reserves)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
