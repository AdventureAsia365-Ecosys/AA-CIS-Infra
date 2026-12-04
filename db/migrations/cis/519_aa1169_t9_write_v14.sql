-- Migration 519: AA-1169 r8 follow-up (S302, after the agent panel on the W5 T9 re-measure w5-t9-r7) — the T9 writer
-- prompt version whose CLAIM CHECK block carries the r8 lines.
--
-- Why. The S301 panel read the 12 arm-B blogs of w5-t9-r7: contract text 0 of 12 and clear unsupported trip promises
-- 0 of 12 (AA-1169 closed on r6 + r7), but every sample kept borderline items: place words lost in metas and headings,
-- day framing (a whole day on foot, an inferred overnight, one moment the "anchor" of a shared day), whole-trip mode
-- labels, lines outside the article's day range, angle-brief and Status words in reader copy, SEO talk about the
-- keyword, and family / group framing of the trip itself. The tech lead approved one W5 proof (w5-t9-r8) on 02/12. The
-- code PR adds six CLAIM CHECK lines and widens the place-word line (services/acp_content_writing/prompts.py,
-- _BLOG_CLAIM_RULE, t9_write v14, only while cis.t9.blog_claim_rule is on; off renders v9 byte for byte).
--
-- What:
--   1. One shared.prompt_version row (sha256 of the hashed symbols' source text, never the text; created_by
--      'migration-519'), the output of `python3 scripts/prompt_registry_check.py --sql --unregistered --created-by
--      migration-519` on the code PR's tree:
--        t9_write  v14  (the v13 symbols; _BLOG_CLAIM_RULE gained six lines and a wider place-word line)
--      Without this row every t9_write call after the code deploy would carry prompt_version NULL
--      (shared/llm_client/prompt_registry).
--   2. Guard: the prompt row exists with exactly this hash and path.
--   3. Register 519.
--
-- Behaviour on apply. None for running code: no deployed prompt matches v14 until the code PR deploys.
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): a config row INSERTed into an existing table.
-- MIG-4: a migration-only PR, applied on Dev by Infra Migration Apply when the job tables are idle (ADR 0017a), then the
-- code PR (no readiness raise: nothing reads the row before the code deploys). DM-6.1: no personal data. DM-7.1: no
-- new table.
--
-- Number. 519 = CIS main max (518) + 1 at S302. If it differs at merge, renumber (git grep '519_' and 'migration-519'
-- in this file, tests/integration/test_aa1169_migration_519.py, tests/unit/test_aa1169_r8_claim_lines.py and
-- docs/implementation-notes/AA-1169.md) and regenerate the row with --created-by migration-<new>.
--
-- Locks. One single-statement INSERT into a table owned by cis_owner. lock_timeout 5s.
--
-- The SQL that is applied to Dev is the copy in AA-CIS-Infra db/migrations/cis/; keep the two byte-identical.
--
-- Rollback (a NEW forward migration, after the code PR is reverted): DELETE FROM shared.prompt_version WHERE
-- created_by = 'migration-519'.

BEGIN;
SET LOCAL lock_timeout = '5s';

DO $$
BEGIN
    IF to_regclass('shared.prompt_version') IS NULL THEN
        RAISE EXCEPTION 'migration 519: shared.prompt_version is missing (apply 321 first)';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM shared.prompt_version WHERE stage = 't9_write' AND version = 'v13') THEN
        RAISE EXCEPTION 'migration 519: t9_write v13 is missing (apply 515 first)';
    END IF;
END $$;

-- ── 1. the prompt version row ────────────────────────────────────────────────────────────────────────────────────

INSERT INTO shared.prompt_version (stage, version, prompt_sha256, source_path, created_by) VALUES
    ('t9_write', 'v14', '61603023676e498a55746b7b2ea8d8c439369dbaf91d16f6861330fe2a3b1d91', 'services/acp_content_writing/prompts.py', 'migration-519')
ON CONFLICT (stage, version) DO NOTHING;

-- ── 2. guard: the prompt row ─────────────────────────────────────────────────────────────────────────────────────

DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM shared.prompt_version
         WHERE stage = 't9_write' AND version = 'v14'
           AND prompt_sha256 = '61603023676e498a55746b7b2ea8d8c439369dbaf91d16f6861330fe2a3b1d91'
           AND source_path = 'services/acp_content_writing/prompts.py'
    ) THEN
        RAISE EXCEPTION 'migration 519: t9_write v14 is registered with another hash or path, or missing (a version '
                        'is never edited: bump the manifest instead)';
    END IF;
END $$;

-- ── 3. register ──────────────────────────────────────────────────────────────────────────────────────────────────

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('519', now(), 'AA-1169 S302 r8: prompt t9_write v14 (claim-check lines from the w5-t9-r7 panel)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
