-- Migration 527: AA-1209 (S308) — the daily LLM rollup carries what the External Spend tree shows.
--
-- Why. The External Spend tree (GET /admin/llm-usage/tree, api/routers/admin_llm_ops.py) missed its C1.2 target in the
-- weekly DB review W50 (mean 768 ms, p95 about 1.5 s, about 41 MB of temp per call): it groups 30 days of raw
-- shared.llm_call_log rows and reads every row's quality_signal jsonb. Closed days can come from the daily rollup
-- shared.llm_call_daily instead, as the platform cost, the cost statement and the Jev spend already do, but the rollup
-- has no quality counts, averages, truncated count or last call time, so the tree could not use it.
--
-- What.
--   1. shared.llm_call_daily, per rollup row (day, app, tenant, stage, role, model, provider, account, shadow):
--        ok_calls               rows whose quality_signal says the call succeeded (any of the tree's ok keys true,
--                               or status 'pass'; shared/llm_client/call_log.OK_RATE_KEYS)
--        ok_eligible_calls      rows whose quality_signal has one of those keys at all
--        truncated_calls        rows with stop_reason 'max_tokens'
--        atoms_extracted_sum / atoms_extracted_count        sum and count of quality_signal atoms_extracted
--        output_len_chars_sum / output_len_chars_count      sum and count of quality_signal output_len_chars
--                               (the tree's averages are sum / count over every rolled and raw row)
--        last_call_at           the newest created_at of the row's calls (the tree's "last call")
--      Counts and sums bigint / numeric NOT NULL DEFAULT 0 (constant defaults: no rewrite); last_call_at nullable.
--   2. Column comments.
--   3. Register 527.
--
-- Behaviour. None on apply. services/retention/rollups.py fills the columns once they exist (it checks the catalog,
-- as for CIS 312 and 319). Rows rolled before 527 keep 0 / NULL: on Dev that is the one day 17/09/2026 (the S239
-- retention proof run). The tree then shows no ok-rate or average for that day and counts it as never truncated;
-- its calls, tokens and cost are right. The code PR that reads and writes the columns ships after this file is
-- applied (the erasure merge names them; api/core/readiness.py lists 527).
--
-- Class: contract (no '-- migrate:' directive): it ALTERs an existing table (root ADR 0017 d3). MIG-4: this
-- migration-only PR ships first (Infra copy, then Infra Migration Apply once every job table is idle, root ADR
-- 0017a); the AA-1209 code PR follows.
--
-- Number. 527 is this lane's number (S308). If main moved past it at merge, renumber: git grep '527_' and "'527'"
-- (this file, tests/integration/test_aa1209_migration_527.py, api/core/readiness.py,
-- docs/implementation-notes/AA-1209-cost-rollup-reads.md).
--
-- Idempotent: ADD COLUMN IF NOT EXISTS, comments re-set, registration ON CONFLICT DO NOTHING.
--
-- Rollback (a NEW forward migration, after the code PR is reverted; the code reads the tree raw without the columns):
--   ALTER TABLE shared.llm_call_daily DROP COLUMN ok_calls, DROP COLUMN ok_eligible_calls, DROP COLUMN truncated_calls,
--     DROP COLUMN atoms_extracted_sum, DROP COLUMN atoms_extracted_count, DROP COLUMN output_len_chars_sum,
--     DROP COLUMN output_len_chars_count, DROP COLUMN last_call_at;                       (a destructive file)
--
-- DM-6.1: no personal data (counts, sums, one timestamp). DM-7.1: no new table.
--
-- X1. One BEGIN … COMMIT block, no role switch. Migration Apply runs cis/ files as cis_owner, the table's owner.
-- Grants unchanged: cis_app has table-level SELECT / INSERT / UPDATE / DELETE on shared.llm_call_daily.

BEGIN;

SET LOCAL lock_timeout = '5s';

DO $$
BEGIN
    IF to_regclass('shared.llm_call_daily') IS NULL THEN
        RAISE EXCEPTION 'migration 527: shared.llm_call_daily (AA-825, CIS 233) is missing';
    END IF;
END $$;

ALTER TABLE shared.llm_call_daily
    ADD COLUMN IF NOT EXISTS ok_calls               bigint  NOT NULL DEFAULT 0,
    ADD COLUMN IF NOT EXISTS ok_eligible_calls      bigint  NOT NULL DEFAULT 0,
    ADD COLUMN IF NOT EXISTS truncated_calls        bigint  NOT NULL DEFAULT 0,
    ADD COLUMN IF NOT EXISTS atoms_extracted_sum    numeric NOT NULL DEFAULT 0,
    ADD COLUMN IF NOT EXISTS atoms_extracted_count  bigint  NOT NULL DEFAULT 0,
    ADD COLUMN IF NOT EXISTS output_len_chars_sum   numeric NOT NULL DEFAULT 0,
    ADD COLUMN IF NOT EXISTS output_len_chars_count bigint  NOT NULL DEFAULT 0,
    ADD COLUMN IF NOT EXISTS last_call_at           timestamptz;

COMMENT ON COLUMN shared.llm_call_daily.ok_calls IS
    'AA-1209 (527): rows of the group whose quality_signal marks the call ok (an ok key true or status pass), as the '
    'External Spend tree counts them. 0 on rows rolled before 527.';
COMMENT ON COLUMN shared.llm_call_daily.ok_eligible_calls IS
    'AA-1209 (527): rows of the group whose quality_signal has one of the tree''s ok keys (the ok-rate denominator).';
COMMENT ON COLUMN shared.llm_call_daily.truncated_calls IS
    'AA-1209 (527): rows of the group with stop_reason max_tokens.';
COMMENT ON COLUMN shared.llm_call_daily.atoms_extracted_sum IS
    'AA-1209 (527): sum of quality_signal atoms_extracted over the rows that have a numeric value (with _count: the '
    'tree''s average).';
COMMENT ON COLUMN shared.llm_call_daily.atoms_extracted_count IS
    'AA-1209 (527): rows of the group with a numeric quality_signal atoms_extracted.';
COMMENT ON COLUMN shared.llm_call_daily.output_len_chars_sum IS
    'AA-1209 (527): sum of quality_signal output_len_chars over the rows that have a numeric value.';
COMMENT ON COLUMN shared.llm_call_daily.output_len_chars_count IS
    'AA-1209 (527): rows of the group with a numeric quality_signal output_len_chars.';
COMMENT ON COLUMN shared.llm_call_daily.last_call_at IS
    'AA-1209 (527): the newest created_at of the group''s rows. NULL on rows rolled before 527.';

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('527', now(), 'AA-1209: shared.llm_call_daily ok / ok-eligible / truncated counts, quality sums and last call '
                      'time, so the External Spend tree reads closed days from the rollup')
ON CONFLICT (version) DO NOTHING;

COMMIT;
