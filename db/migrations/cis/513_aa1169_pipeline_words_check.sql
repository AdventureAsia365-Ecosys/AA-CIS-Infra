-- Migration 513: AA-1169 r4 (S300, tech lead go after the agent panel on the W5 T9 re-measure w5-t9-r3) — the kill
-- switch of the blog pipeline-word check (F13_leak) and the T9 writer prompt version whose CLAIM CHECK block names it.
--
-- Why. The S300 panel read the 12 arm-B blogs of w5-t9-r3: contract text in 2 of 12, both the writer naming its own
-- input ("the source describes …", a word that is "the seed's own"), softer attributions in 3 more ("the itinerary
-- describes it as …", "X is described as …"), and one clear unsupported promise where an angle-brief layout
-- instruction became a trip fact. The code PR adds a deterministic check of those pipeline words in the blog's title,
-- meta description and body (services/acp_content_writing/pipeline_words.py, F13_leak: a body finding blocks and goes
-- to the cheap sentence repair, a title / meta finding is a warning; the same words are a QA trace, hard stop 3, of the
-- t9_blog writer in the R2 runner) and two lines of the blog CLAIM CHECK block (prompts.py, t9_write v12, still only
-- while cis.t9.blog_claim_rule is on). Tech lead S279: a policy switch is a setting on Platform › Settings (CIS 407),
-- never a code literal.
--
-- What:
--   1. One row in shared.setting_definition (seed block below, read by scripts/settings/gen_compiled_defaults.py into
--      shared/settings/compiled_defaults.json), area "content", scope platform, maker-checker, enforced, with its plain
--      label and EN + VI guide (CIS 416 rule):
--        cis.t9.pipeline_words_check   bool, default true, evidence required
--      The existing F13_leak source-notes words (hygiene.LEAK_RE) have no mode, so the new words are enforced directly
--      (no shadow phase) and this is their kill switch. It switches off part of a blocking gate, so it is a quality key
--      (services/quality/settings_keys.ALL_KEYS: evidence-gated, counted by quality_settings.settings_fp and pinned by
--      the change-control 'gates' lock), like the CIS 512 modes. The R2 runner's QA-trace check never reads it.
--   2. One shared.prompt_version row (sha256 of the hashed symbols' source text, never the text; created_by
--      'migration-513'), the output of `python3 scripts/prompt_registry_check.py --sql --unregistered --created-by
--      migration-513` on the code PR's tree:
--        t9_write  v12  (the v11 symbols; _BLOG_CLAIM_RULE gained two lines)
--      With cis.t9.blog_claim_rule off the rendered prompts are still v9's byte for byte
--      (tests/unit/test_aa1169_blog_claim_rule.py). Without this row every t9_write call after the code deploy would
--      carry prompt_version NULL (shared/llm_client/prompt_registry.version_for).
--   3. Guard: the prompt row exists with exactly this hash and path.
--   4. Register 513.
--
-- Behaviour on apply. None for running code: no value row is seeded, nothing on main reads the key and no deployed
-- prompt matches v12 until the code PR deploys. After it deploys, the check is on (the seed default).
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): config rows INSERTed into existing tables.
-- MIG-4: a migration-only PR, applied on Dev by Infra Migration Apply when the job tables are idle (ADR 0017a), then the
-- code PR (no readiness raise: the reader falls back to the compiled defaults). DM-6.1: no personal data. DM-7.1: no
-- new table.
--
-- Number. 513 from the S300 orchestrator. If it differs at merge, renumber (git grep '513' in this file,
-- tests/integration/test_aa1169_migration_513.py, services/acp_content_writing/pipeline_words.py, settings_keys.py and
-- docs/implementation-notes/AA-1169.md) and regenerate the prompt row with --created-by migration-<new>.
--
-- Locks. Three single-statement INSERTs into tables owned by cis_owner (the definition guard trigger allows it).
-- lock_timeout 5s.
--
-- The SQL that is applied to Dev is the copy in AA-CIS-Infra db/migrations/cis/; keep the two byte-identical.
--
-- Rollback (a NEW forward migration, after the code PR is reverted): DELETE the key's value rows first, then the key;
-- DELETE FROM shared.prompt_version WHERE created_by = 'migration-513'.

BEGIN;
SET LOCAL lock_timeout = '5s';

DO $$
BEGIN
    IF to_regclass('shared.setting_definition') IS NULL THEN
        RAISE EXCEPTION 'migration 513: shared.setting_definition missing (apply 407 first)';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM information_schema.columns
                    WHERE table_schema = 'shared' AND table_name = 'setting_definition' AND column_name = 'guide') THEN
        RAISE EXCEPTION 'migration 513: shared.setting_definition.guide missing (apply 416 first)';
    END IF;
    IF to_regclass('shared.prompt_version') IS NULL THEN
        RAISE EXCEPTION 'migration 513: shared.prompt_version is missing (apply 321 first)';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM shared.prompt_version WHERE stage = 't9_write' AND version = 'v11') THEN
        RAISE EXCEPTION 'migration 513: t9_write v11 is missing (apply 512 first)';
    END IF;
END $$;

-- ── 1. the setting ───────────────────────────────────────────────────────────────────────────────────────────────

-- settings-seed:begin (scripts/settings/gen_compiled_defaults.py reads the JSON array of the dollar-quoted seed)
INSERT INTO shared.setting_definition
    (key, app, area, label, description, value_type, unit, min_value, max_value, allowed_values, default_value,
     scope_kind, impact, approval, evidence_required, env_override, cache_s, enforced, guide)
SELECT s.key, s.app, s.area, s.label, s.description, s.value_type, s.unit, s.min_value, s.max_value, s.allowed_values,
       s.default_value, s.scope_kind, s.impact, s.approval, s.evidence_required, s.env_override, s.cache_s, s.enforced,
       s.guide
  FROM jsonb_to_recordset($seed$
[
{"key": "cis.t9.pipeline_words_check", "app": "cis", "area": "content", "label": "Blog check: the blog names its own sources or the writing process", "description": "On (default): the blog leak check (F13_leak) also flags a sentence, title or meta description that names the writer's inputs or the writing process instead of stating a fact: 'the source describes', 'the seed', 'the brief', 'the angle brief', 'the keyword', 'the itinerary describes / lists ... as', 'according to the itinerary', 'as noted in the facts', 'no other stops are listed', and the bare passive 'X is described as' (not 'is often described as', not 'described as one of the region's oldest', not 'the source of the river'). A body finding blocks and goes to the cheap sentence repair; a title or meta finding is a warning. Off: only the older source-notes words are checked. Like those words it reads every T9 channel's body (and a blog's title and meta). Read by services/acp_content_writing/pipeline_words.py on every quality check; an unreadable value counts as on. The R2 runner's QA-trace check (hard stop 3, t9_blog) does not read it. Evidence required: a $0 replay of the check on stored blogs (scripts/aa1169/pipeline_words_replay.py) or an eval run.", "value_type": "bool", "unit": null, "min_value": null, "max_value": null, "allowed_values": null, "default_value": true, "scope_kind": "platform", "impact": "medium", "approval": "maker_checker", "evidence_required": true, "env_override": null, "cache_s": 30, "enforced": true, "guide": {"en": {"what": "Whether the blog check catches text where the AI writer talks about its own material ('the source describes the bay as calm', 'the brief asks for') instead of telling the reader the fact.", "raise": "On: such sentences are rewritten before the blog is delivered, so readers never see notes about how the blog was written; a wrong flag costs one small rewrite.", "lower": "Off: only the older list of words is checked, and such sentences can reach the reader.", "when": "Keep it on. Turn it off only if a replay on stored blogs shows it flags correct sentences often, and record that replay as the evidence.", "example": "On: 'The source describes the bay as calm in the dry months' is flagged and becomes 'The bay is calm in the dry months'; 'The source of the river lies under a glacier' is never flagged."}, "vi": {"what": "Bước kiểm blog có bắt những câu mà bộ viết AI nói về tài liệu của chính nó ('nguồn mô tả vịnh là yên tĩnh', 'bản yêu cầu muốn…') thay vì nói thẳng dữ kiện cho người đọc hay không.", "raise": "Bật: những câu như vậy được viết lại trước khi giao blog, nên người đọc không bao giờ thấy ghi chú về cách blog được viết; một lần đánh dấu sai tốn một lần sửa nhỏ.", "lower": "Tắt: chỉ còn kiểm danh sách từ cũ, và những câu như vậy có thể đến tay người đọc.", "when": "Giữ bật. Chỉ tắt khi một lần chạy lại trên các blog đã lưu cho thấy nó hay đánh dấu nhầm câu đúng, và ghi lần chạy lại đó làm bằng chứng.", "example": "Bật: câu 'Nguồn mô tả vịnh yên tĩnh vào mùa khô' bị đánh dấu và được viết lại thành 'Vịnh yên tĩnh vào mùa khô'; câu 'Nguồn của con sông nằm dưới một sông băng' không bao giờ bị đánh dấu."}}}
]
$seed$::jsonb) AS s (key text, app text, area text, label text, description text, value_type text, unit text,
                      min_value numeric, max_value numeric, allowed_values jsonb, default_value jsonb, scope_kind text,
                      impact text, approval text, evidence_required boolean, env_override text, cache_s integer,
                      enforced boolean, guide jsonb)
ON CONFLICT (key) DO NOTHING;
-- settings-seed:end

-- ── 2. the prompt version row ────────────────────────────────────────────────────────────────────────────────────

INSERT INTO shared.prompt_version (stage, version, prompt_sha256, source_path, created_by) VALUES
    ('t9_write', 'v12', '35a17f1d134db251cf1c033708c1334f479d35b19dbb9296cc0919e722c73730', 'services/acp_content_writing/prompts.py', 'migration-513')
ON CONFLICT (stage, version) DO NOTHING;

-- ── 3. guard: the prompt row ─────────────────────────────────────────────────────────────────────────────────────

DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM shared.prompt_version
         WHERE stage = 't9_write' AND version = 'v12'
           AND prompt_sha256 = '35a17f1d134db251cf1c033708c1334f479d35b19dbb9296cc0919e722c73730'
           AND source_path = 'services/acp_content_writing/prompts.py'
    ) THEN
        RAISE EXCEPTION 'migration 513: t9_write v12 is registered with another hash or path, or missing (a version '
                        'is never edited: bump the manifest instead)';
    END IF;
END $$;

-- ── 4. register ──────────────────────────────────────────────────────────────────────────────────────────────────

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('513', now(), 'AA-1169 S300 r4: blog pipeline-word check kill switch and prompt version t9_write v12')
ON CONFLICT (version) DO NOTHING;

COMMIT;
