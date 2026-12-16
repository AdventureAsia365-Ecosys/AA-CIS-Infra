-- Migration 550: AA-1428 slice 2 (S314) — the S1 writer prompt version that writes in the page's own
-- voice, and the modes of the two copy checks behind it.
--
-- Why. 261 of the 929 live tours name the text they were written from ("The source gives April to June as the best time
-- to go", "described in the source as the oldest temple"), and 3 promise a meal the exclusions leave out. The writer
-- prompt speaks of "the source" in seven of its nine rules and never said that the reader does not see it. This PR
-- adds rule 10 (state the fact itself, never name the source, the supplier or the sheet, never say a fact is missing)
-- and one sentence to rule 8 (a meal NOT INCLUDED leaves out is a "lunch stop (not included)"):
-- services/content_generation/s1_writer_v2.py w_system_prompt. Two checks stand behind the prompt (services/quality/
-- source_wording.py and meal_promise.py): the first holds a tour, both send a draft back for one paid redraft. That is a
-- policy switch, so it is a setting on Platform › Settings (tech lead S279, CIS 407; the pattern of the blog's own
-- pipeline-word check, CIS 513), never a code literal.
--
-- What:
--   1. Two rows in shared.setting_definition (seed block below, read by scripts/settings/gen_compiled_defaults.py into
--      shared/settings/compiled_defaults.json), area quality_modes, scope platform, maker-checker, evidence required,
--      enforced, each with its plain label and EN + VI guide (CIS 416 rule):
--        cis.quality_modes.a1_source_wording   enum enforce | shadow | off, default enforce
--        cis.quality_modes.a1_meal_promise     enum redraft | shadow | off, default redraft
--      They decide whether a check holds or redrafts a tour, so they are quality keys (services/quality/settings_keys
--      .ALL_KEYS: in quality_settings.settings_fp and the change-control 'gates' lock), like the CIS 512 / 515 modes.
--   2. One shared.prompt_version row (sha256 of the hashed symbols' source text, never the text; created_by
--      'migration-550'), the output of `python3 scripts/prompt_registry_check.py --sql --unregistered --created-by
--      migration-550` on this PR's tree:
--        s1_generate  v5  (w_system_prompt, w_user_prompt, VERSION)
--      Without this row every s1_generate call after the code deploy would carry prompt_version NULL
--      (shared/llm_client/prompt_registry).
--   3. Guards: both settings are the rows of this file; the prompt row exists with exactly this hash and path.
--   4. Register 550.
--
-- Behaviour on apply. No value row is seeded: the running code already serves the same defaults (compiled_defaults.json)
-- until the rows exist. After the apply the two modes show on Platform > Settings and s1_generate calls carry v5.
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): config rows INSERTed into existing tables.
-- Shipped WITH its reader and the prompt (CIS 542 / 546 / 547 pattern of a settings seed), applied on Dev by Infra
-- Migration Apply right after the merge, when the job tables are idle (ADR 0017a); no readiness raise: the reader falls
-- back to the compiled defaults. DM-6.1: no personal data. DM-7.1: no new table.
--
-- The hash is of this PR's prompt text: if that text changes in review before this file is applied, regenerate the
-- row here with the command above. After the apply, a change is v6 in a new file (a version is never edited).
--
-- Locks. Three single-statement INSERTs into tables owned by cis_owner (the definition guard trigger allows it).
-- lock_timeout 5s. Idempotent, one transaction, self-registering.
--
-- The SQL that is applied to Dev is the copy in AA-CIS-Infra db/migrations/cis/; keep the two byte-identical.
--
-- Rollback (a NEW forward migration, after this PR is reverted): remove the two keys' value rows, then the keys,
-- then the prompt_version row created by 'migration-550'. To switch a check off, use the setting instead.

BEGIN;
SET LOCAL lock_timeout = '5s';

DO $$
BEGIN
    IF to_regclass('shared.setting_definition') IS NULL THEN
        RAISE EXCEPTION 'migration 550: shared.setting_definition missing (apply 407 first)';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM information_schema.columns
                    WHERE table_schema = 'shared' AND table_name = 'setting_definition' AND column_name = 'guide') THEN
        RAISE EXCEPTION 'migration 550: shared.setting_definition.guide missing (apply 416 first)';
    END IF;
    IF to_regclass('shared.prompt_version') IS NULL THEN
        RAISE EXCEPTION 'migration 550: shared.prompt_version is missing (apply 321 first)';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM shared.prompt_version WHERE stage = 's1_generate' AND version = 'v4') THEN
        RAISE EXCEPTION 'migration 550: s1_generate v4 is missing (apply 467 first)';
    END IF;
END $$;

-- ── 1. the two settings ──────────────────────────────────────────────────────────────────────────────────────────────

-- settings-seed:begin (scripts/settings/gen_compiled_defaults.py reads the JSON array of the dollar-quoted seed)
INSERT INTO shared.setting_definition
    (key, app, area, label, description, value_type, unit, min_value, max_value, allowed_values, default_value,
     scope_kind, impact, approval, evidence_required, env_override, cache_s, enforced, guide)
SELECT s.key, s.app, s.area, s.label, s.description, s.value_type, s.unit, s.min_value, s.max_value, s.allowed_values,
       s.default_value, s.scope_kind, s.impact, s.approval, s.evidence_required, s.env_override, s.cache_s, s.enforced,
       s.guide
  FROM jsonb_to_recordset($seed$
[
{"key": "cis.quality_modes.a1_source_wording", "app": "cis", "area": "quality_modes", "label": "Catalogue tour check: the page names its own source text", "description": "enforce (default): a catalogue tour page that names the text it was written from ('the source gives April to June as the best time to go', 'according to the supplier, ...', 'Distance: not stated') gets the code FORBIDDEN_WORD: one paid redraft with the sentences quoted, then the tour is held for review; the Review Queue marks the words. shadow: the sentences are recorded on the version only, with no redraft, no hold and no mark. off: the check does not run. Agency rewrites are never checked. Read by services/quality/copy_guard_modes.py on every check; an unreadable value counts as enforce. Evidence required: an eval or golden-set run id, or a $0 replay of stored tours (scripts/aa1428/copy_guards_report.py) that shows the new verdicts.", "value_type": "enum", "unit": null, "min_value": null, "max_value": null, "allowed_values": ["enforce", "shadow", "off"], "default_value": "enforce", "scope_kind": "platform", "impact": "high", "approval": "maker_checker", "evidence_required": true, "env_override": null, "cache_s": 30, "enforced": true, "guide": {"en": {"what": "What happens when a catalogue tour page talks about the text it was written from ('the source rates the day as moderate') instead of telling the traveller the fact. enforce: the tour is rewritten once and, if the words are still there, held for a person. shadow: recorded only. off: not checked.", "raise": "enforce (the stricter choice): travellers never read notes about the source; a wrong flag costs one more paid rewrite and a review.", "lower": "shadow or off (the looser choices): no tour is rewritten or held for these words, and such sentences can reach the traveller. shadow still records them, so you can count them.", "when": "Choose shadow when reviewers find that the check keeps flagging correct sentences, for example in the tours of a new country; go back to enforce once the patterns are fixed. The change form asks for evidence: an evaluation run on a fixed set of reviewed tours, or a free replay of stored tours that shows the new verdicts.", "example": "With the default enforce: 'The source rates the day as moderate' is sent back and becomes 'The day is moderate'; 'the source of the river' and 'Meals: not provided' are never flagged."}, "vi": {"what": "Xử lý ra sao khi trang tour của catalogue nói về tài liệu mà nó được viết từ đó ('nguồn đánh giá ngày này ở mức vừa phải') thay vì nói thẳng dữ kiện cho khách. enforce: viết lại tour một lần, nếu vẫn còn thì giữ lại cho người duyệt. shadow: chỉ ghi lại. off: không kiểm.", "raise": "enforce (lựa chọn chặt hơn): khách không bao giờ đọc phải ghi chú về nguồn; một lần đánh dấu sai tốn thêm một lần viết lại có phí và một lần duyệt.", "lower": "shadow hoặc off (các lựa chọn nới hơn): không tour nào bị viết lại hay bị giữ vì những chữ này, và câu như vậy có thể đến tay khách. shadow vẫn ghi lại nên đếm được.", "when": "Chọn shadow khi người duyệt thấy bước kiểm hay đánh dấu nhầm câu đúng, ví dụ ở tour của một nước mới; quay lại enforce khi mẫu câu đã được sửa. Form đổi giá trị yêu cầu bằng chứng: một lần chạy đánh giá trên một bộ tour đã được duyệt cố định, hoặc một lần replay miễn phí các tour đã lưu cho thấy kết quả mới.", "example": "Với mặc định enforce: câu 'Nguồn đánh giá ngày này ở mức vừa phải' bị trả lại và thành 'Ngày này ở mức vừa phải'; 'nguồn của con sông' và 'Bữa ăn: không cung cấp' không bao giờ bị đánh dấu."}}},
{"key": "cis.quality_modes.a1_meal_promise", "app": "cis", "area": "quality_modes", "label": "Catalogue tour check: the page promises a meal the price leaves out", "description": "redraft (default): a catalogue tour page that promises a meal the supplier's exclusions leave out for the whole tour ('with lunch' while the exclusions say 'Meals') is sent back once for a paid redraft with the sentences quoted, and recorded on the version. shadow: recorded only, with no redraft. off: the check does not run. It never holds a tour. Agency rewrites are never checked. Read by services/quality/copy_guard_modes.py on every check; an unreadable value counts as redraft. Evidence required: an eval or golden-set run id, or a $0 replay of stored tours (scripts/aa1428/copy_guards_report.py) that shows the new verdicts.", "value_type": "enum", "unit": null, "min_value": null, "max_value": null, "allowed_values": ["redraft", "shadow", "off"], "default_value": "redraft", "scope_kind": "platform", "impact": "medium", "approval": "maker_checker", "evidence_required": true, "env_override": null, "cache_s": 30, "enforced": true, "guide": {"en": {"what": "What happens when a catalogue tour page promises a meal that the supplier's price does not include. redraft: the tour is rewritten once (a paid call) and the finding is recorded. shadow: recorded only. off: not checked. The tour is never held for this.", "raise": "redraft (the stricter choice): the page is corrected once before it goes on; one more paid call for each tour found.", "lower": "shadow or off (the looser choices): the page goes on as written, and a traveller may expect a meal that is not paid for. shadow still records it, so you can count it.", "when": "Choose shadow when the rewrites do not help or the check keeps flagging meals that are included. The change form asks for evidence: an evaluation run on a fixed set of reviewed tours, or a free replay of stored tours that shows the new verdicts.", "example": "With the default redraft: exclusions that say 'Meals or refreshments' and a page that says 'plus lunch' give one rewrite, where it becomes 'lunch stop (not included)'."}, "vi": {"what": "Xử lý ra sao khi trang tour của catalogue hứa một bữa ăn mà giá của nhà cung cấp không gồm. redraft: viết lại tour một lần (lượt gọi có phí) và ghi lại phát hiện. shadow: chỉ ghi lại. off: không kiểm. Tour không bao giờ bị giữ vì lỗi này.", "raise": "redraft (lựa chọn chặt hơn): trang được sửa một lần trước khi đi tiếp; thêm một lượt gọi có phí cho mỗi tour bị phát hiện.", "lower": "shadow hoặc off (các lựa chọn nới hơn): trang đi tiếp nguyên trạng, và khách có thể chờ một bữa ăn chưa được trả tiền. shadow vẫn ghi lại nên đếm được.", "when": "Chọn shadow khi lần viết lại không giúp được gì hoặc bước kiểm hay đánh dấu nhầm bữa ăn đã gồm trong giá. Form đổi giá trị yêu cầu bằng chứng: một lần chạy đánh giá trên một bộ tour đã được duyệt cố định, hoặc một lần replay miễn phí các tour đã lưu cho thấy kết quả mới.", "example": "Với mặc định redraft: phần không gồm ghi 'Meals or refreshments' mà trang viết 'plus lunch' thì được viết lại một lần, thành 'lunch stop (not included)'."}}}
]
$seed$::jsonb) AS s (key text, app text, area text, label text, description text, value_type text, unit text,
                      min_value numeric, max_value numeric, allowed_values jsonb, default_value jsonb, scope_kind text,
                      impact text, approval text, evidence_required boolean, env_override text, cache_s integer,
                      enforced boolean, guide jsonb)
ON CONFLICT (key) DO NOTHING;
-- settings-seed:end

-- ── 2. the prompt version row ────────────────────────────────────────────────────────────────────────────────────────

INSERT INTO shared.prompt_version (stage, version, prompt_sha256, source_path, created_by) VALUES
    ('s1_generate', 'v5', '32aada3460c420ed8db65e3af2e5b84c430574737e9647ca80bb6eb60fce309b', 'services/content_generation/s1_writer_v2.py', 'migration-550')
ON CONFLICT (stage, version) DO NOTHING;

-- ── 3. guards: the settings and the prompt row ───────────────────────────────────────────────────────────────────────

DO $$
BEGIN
    IF (SELECT count(*) FROM shared.setting_definition
         WHERE app = 'cis' AND area = 'quality_modes' AND scope_kind = 'platform' AND approval = 'maker_checker'
           AND evidence_required AND enforced AND shared.setting_guide_complete(guide)
           AND ((key = 'cis.quality_modes.a1_source_wording' AND default_value = '"enforce"'::jsonb
                 AND allowed_values = '["enforce", "shadow", "off"]'::jsonb)
             OR (key = 'cis.quality_modes.a1_meal_promise' AND default_value = '"redraft"'::jsonb
                 AND allowed_values = '["redraft", "shadow", "off"]'::jsonb))) <> 2 THEN
        RAISE EXCEPTION 'migration 550: the two copy check settings are not the rows of this file';
    END IF;
    IF NOT EXISTS (
        SELECT 1 FROM shared.prompt_version
         WHERE stage = 's1_generate' AND version = 'v5'
           AND prompt_sha256 = '32aada3460c420ed8db65e3af2e5b84c430574737e9647ca80bb6eb60fce309b'
           AND source_path = 'services/content_generation/s1_writer_v2.py'
    ) THEN
        RAISE EXCEPTION 'migration 550: s1_generate v5 is registered with another hash or path, or missing (a '
                        'version is never edited: bump the manifest instead)';
    END IF;
END $$;

-- ── 4. register ──────────────────────────────────────────────────────────────────────────────────────────────────────

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('550', now(), 'AA-1428 S314: prompt s1_generate v5 and the modes of the two S1 copy checks')
ON CONFLICT (version) DO NOTHING;

COMMIT;
