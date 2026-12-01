-- Migration 512: AA-1169 (S300, tech lead option (b) after the agent panel on the W5 T9 re-measure w5-t9-r2) — the
-- settings of two new blog trip-fact (F17) findings and the T9 writer prompt version whose CLAIM CHECK block names them.
--
-- Why. The S300 panel (six agent reviewers, two per sample) read the 12 arm-B blogs of w5-t9-r2: 0 contract text, but
-- one clear unsupported trip promise (a park's background monastic site written as half of the safari day) and brand
-- framing ("private cultural journeys ... this stretch suits that approach", "Lake X Family Trip") read as properties of
-- the trip in 7 samples. The code PR adds two deterministic F17 findings (services/acp_content_writing/trip_claims.py:
-- background_visits / background_in_seo, framing_claims) and two lines of the blog CLAIM CHECK block (prompts.py,
-- t9_write v11, still only while cis.t9.blog_claim_rule is on). Tech lead S279: a policy value or threshold is a setting
-- on Platform › Settings (CIS 407 registry), never a code literal.
--
-- What:
--   1. Three rows in shared.setting_definition (seed block below, read by scripts/settings/gen_compiled_defaults.py
--      into shared/settings/compiled_defaults.json), area "content", scope platform, maker-checker, enforced
--      (services/acp_content_writing/trip_claim_settings.py reads them through shared.settings; keys in
--      services/quality/settings_keys.py). Each carries its plain label and its EN + VI operator guide (CIS 416 rule):
--        cis.t9.background_visit_mode      enum enforce | shadow | off, default shadow, evidence required
--        cis.t9.trip_framing_mode          enum enforce | shadow | off, default shadow, evidence required
--        cis.t9.background_descriptor_min  int 1..5, default 2, evidence required
--      The modes follow the quality detector modes (cis.quality_detectors.*): shadow first (S300 tech lead, AA-1050):
--      the findings are recorded and logged, never blocking, never repaired, until the w5-t9-r3 measurement shows their
--      precision. They set whether parts of the blocking F17 gate block, so they are quality keys
--      (settings_keys.ALL_KEYS): evidence-gated, counted by quality_settings.settings_fp and pinned by the
--      change-control 'gates' lock.
--   2. One shared.prompt_version row (sha256 of the hashed symbols' source text, never the text; created_by
--      'migration-512'), the output of `python3 scripts/prompt_registry_check.py --sql --unregistered --created-by
--      migration-512` on the code PR's tree:
--        t9_write  v11  (the v10 symbols; _BLOG_CLAIM_RULE gained two lines)
--      With cis.t9.blog_claim_rule off the rendered prompts are still v9's byte for byte
--      (tests/unit/test_aa1169_blog_claim_rule.py). Without this row every t9_write call after the code deploy would
--      carry prompt_version NULL (shared/llm_client/prompt_registry.version_for).
--   3. Guard: the prompt row exists with exactly this hash and path.
--   4. Register 512.
--
-- Behaviour on apply. None for running code: no value row is seeded, nothing on main reads the keys and no deployed
-- prompt matches v11 until the code PR deploys. After it deploys, both findings run in shadow (recorded, not blocking).
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): config rows INSERTed into existing tables.
-- MIG-4: a migration-only PR, applied on Dev by Infra Migration Apply when the job tables are idle (ADR 0017a), then the
-- code PR (no readiness raise: the reader falls back to the compiled defaults). DM-6.1: no personal data. DM-7.1: no
-- new table.
--
-- Number. 512 from the S300 orchestrator (509-511 held by other lanes). If it differs at merge, renumber (git grep
-- '512' in this file, tests/integration/test_aa1169_migration_512.py, services/acp_content_writing/trip_claim_settings.py
-- and docs/implementation-notes/AA-1169.md) and regenerate the prompt row with --created-by migration-<new>.
--
-- Locks. Four single-statement INSERTs into tables owned by cis_owner (the definition guard trigger allows it).
-- lock_timeout 5s.
--
-- The SQL that is applied to Dev is the copy in AA-CIS-Infra db/migrations/cis/; keep the two byte-identical.
--
-- Rollback (a NEW forward migration, after the code PR is reverted): DELETE the keys' value rows first, then the keys;
-- DELETE FROM shared.prompt_version WHERE created_by = 'migration-512'.

BEGIN;
SET LOCAL lock_timeout = '5s';

DO $$
BEGIN
    IF to_regclass('shared.setting_definition') IS NULL THEN
        RAISE EXCEPTION 'migration 512: shared.setting_definition missing (apply 407 first)';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM information_schema.columns
                    WHERE table_schema = 'shared' AND table_name = 'setting_definition' AND column_name = 'guide') THEN
        RAISE EXCEPTION 'migration 512: shared.setting_definition.guide missing (apply 416 first)';
    END IF;
    IF to_regclass('shared.prompt_version') IS NULL THEN
        RAISE EXCEPTION 'migration 512: shared.prompt_version is missing (apply 321 first)';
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
{"key": "cis.t9.background_visit_mode", "app": "cis", "area": "content", "label": "Blog check: a background place written as part of the trip", "description": "The blog trip-fact check (F17) can flag a sentence that makes a place the content seed names only in a 'Place background' bullet part of the trip: the trip, the day, the group or the reader visits, sees, explores or looks at it, or a day is said to give it ('the other is a monastic site'), and a title or meta description that names such a place. shadow (default): the findings are recorded with the check and logged, never blocking and never repaired, until a measurement shows their precision. enforce: they are F17 findings (a body finding goes to the cheap sentence repair; title and meta findings are warnings). off: not run. Blogs only. Read by services/acp_content_writing/trip_claim_settings.py on every blog quality check; an unknown or unreadable value counts as shadow. Evidence required: a $0 replay of the check on stored blogs or an eval run that shows the precision.", "value_type": "enum", "unit": null, "min_value": null, "max_value": null, "allowed_values": ["enforce", "shadow", "off"], "default_value": "shadow", "scope_kind": "platform", "impact": "medium", "approval": "maker_checker", "evidence_required": true, "env_override": null, "cache_s": 30, "enforced": true, "guide": {"en": {"what": "Whether the blog check acts on a place the trip only mentions as background (a temple inside a park, a town's history) when the blog writes it as something the trip visits or a day includes.", "raise": "enforce: such sentences are rewritten before the blog is delivered, so readers are not promised a visit the trip does not make; a wrong flag costs one small rewrite.", "lower": "shadow: they are only recorded for review; off: the check does not run, and only the later AI claim review can still catch them.", "when": "Keep shadow until a measured run shows the flags are right; then switch to enforce with that run as evidence.", "example": "With the default shadow: the trip's day is a jeep safari in a park that contains an old monastery. 'The safari day is also a look at the monastery' is recorded, not rewritten; 'The park also contains an old monastery' is never flagged."}, "vi": {"what": "Bước kiểm blog có xử lý một địa điểm mà chuyến đi chỉ nhắc như thông tin nền (ngôi chùa trong vườn quốc gia, lịch sử của thị trấn) khi blog viết nó thành nơi chuyến đi ghé thăm hoặc một ngày có bao gồm hay không.", "raise": "enforce: những câu như vậy được viết lại trước khi giao blog, nên người đọc không bị hứa một chuyến ghé thăm mà chuyến đi không có; một lần đánh dấu sai tốn một lần sửa nhỏ.", "lower": "shadow: chỉ ghi lại để xem xét; off: bước kiểm không chạy, chỉ còn bước AI rà câu khẳng định phía sau có thể bắt được.", "when": "Giữ shadow cho tới khi một lần chạy đo được cho thấy các đánh dấu là đúng; sau đó chuyển sang enforce với lần chạy đó làm bằng chứng.", "example": "Với mặc định shadow: ngày của chuyến đi là safari bằng xe jeep trong một vườn quốc gia có một tu viện cổ. Câu 'Ngày safari cũng là dịp ngắm tu viện' được ghi lại, không bị viết lại; câu 'Trong vườn còn có một tu viện cổ' không bao giờ bị đánh dấu."}}},
{"key": "cis.t9.trip_framing_mode", "app": "cis", "area": "content", "label": "Blog check: brand framing written as a property of the trip", "description": "The blog trip-fact check (F17) can flag a sentence, title or meta description that calls this trip private, small-group, exclusive, a family trip, family-friendly or suited to children when no trip line of the content seed and no Facts line states it ('Lake X Family Trip', '... and this stretch suits that approach'). A sentence that names the brand or speaks as the brand ('We design ...') and does not tie the label to this trip is the brand's own line; the brand name itself never counts, nor does wording the seed carries word for word. shadow (default): recorded with the check and logged, never blocking and never repaired, until a measurement shows the precision. enforce: F17 findings (body: the cheap sentence repair; title and meta: warnings). off: not run. Blogs only. Read by services/acp_content_writing/trip_claim_settings.py; an unknown or unreadable value counts as shadow. Evidence required: a $0 replay of the check on stored blogs or an eval run that shows the precision.", "value_type": "enum", "unit": null, "min_value": null, "max_value": null, "allowed_values": ["enforce", "shadow", "off"], "default_value": "shadow", "scope_kind": "platform", "impact": "medium", "approval": "maker_checker", "evidence_required": true, "env_override": null, "cache_s": 30, "enforced": true, "guide": {"en": {"what": "Whether the blog check acts on the brand's own style (private journeys, a family brand) written as if this particular trip were private, a family trip or suited to children, when the trip itself does not say so.", "raise": "enforce: such labels are removed from the blog body, and flagged in the title and meta description, so the blog only promises what the trip offers.", "lower": "shadow: the labels are only recorded for review; off: the check does not run.", "when": "Keep shadow until a measured run shows the flags are right; then switch to enforce with that run as evidence.", "example": "With the default shadow, a family brand's blog titled 'Lake Khövsgöl Family Trip' for a trip that never says it is for families is recorded, not changed; 'You and the children ride to the lake' is never flagged when the trip includes the ride."}, "vi": {"what": "Bước kiểm blog có xử lý phong cách riêng của thương hiệu (hành trình riêng tư, thương hiệu gia đình) bị viết như thể chính chuyến đi này là riêng tư, là chuyến đi gia đình hay hợp với trẻ em, khi chuyến đi không nói vậy hay không.", "raise": "enforce: những nhãn như vậy được bỏ khỏi thân blog, và được đánh dấu ở tiêu đề và mô tả meta, để blog chỉ hứa điều chuyến đi có.", "lower": "shadow: các nhãn chỉ được ghi lại để xem xét; off: bước kiểm không chạy.", "when": "Giữ shadow cho tới khi một lần chạy đo được cho thấy các đánh dấu là đúng; sau đó chuyển sang enforce với lần chạy đó làm bằng chứng.", "example": "Với mặc định shadow, blog của một thương hiệu gia đình đặt tiêu đề 'Lake Khövsgöl Family Trip' cho chuyến đi không hề nói dành cho gia đình sẽ được ghi lại, không bị sửa; câu 'Bạn và các con đi ngựa ra hồ' không bao giờ bị đánh dấu khi chuyến đi có chặng đi ngựa đó."}}},
{"key": "cis.t9.background_descriptor_min", "app": "cis", "area": "content", "label": "Blog check: words that identify a background place", "description": "Read only while cis.t9.background_visit_mode is not off. A sentence that does not name a background-only place is read as that place when it carries at least this many of the words that describe it in its 'Place background' bullet and that no trip line or other bullet uses (right after the place was named, any word of its bullet counts). Lower finds more such sentences and flags more correct ones; higher flags fewer. 1-5, default 2. Evidence required: a $0 replay of the check on stored blogs (services/writer_proof first-pass gate replay) showing the change.", "value_type": "int", "unit": "words", "min_value": 1, "max_value": 5, "allowed_values": null, "default_value": 2, "scope_kind": "platform", "impact": "medium", "approval": "maker_checker", "evidence_required": true, "env_override": null, "cache_s": 30, "enforced": true, "guide": {"en": {"what": "How many describing words a sentence needs before the check reads it as being about a background place it does not name ('a monastic site' for a named monastery).", "raise": "Higher: the check flags fewer sentences; some background places written as part of the trip are missed.", "lower": "Lower: the check finds more of them, but may flag sentences about the trip's own stops that share a word.", "when": "Change it only with a replay on stored blogs that shows fewer wrong flags or fewer misses.", "example": "With 2, after 'The park contains the ancient Buddhist monastic site of X' and a sentence that counts it into the day ('The day is a look at two kinds of heritage.'), the sentence 'The other is a monastic site from the ancient past' is read as X: it carries two words of that bullet, 'monastic' and 'ancient'."}, "vi": {"what": "Một câu cần bao nhiêu từ mô tả thì bước kiểm hiểu nó đang nói về một địa điểm nền mà câu không gọi tên ('một khu tu viện' cho một tu viện đã nêu tên).", "raise": "Cao hơn: bước kiểm đánh dấu ít câu hơn; có thể bỏ sót vài địa điểm nền bị viết thành một phần chuyến đi.", "lower": "Thấp hơn: bước kiểm tìm được nhiều câu như vậy hơn, nhưng có thể đánh dấu nhầm câu về điểm dừng thật của chuyến đi có chung một từ.", "when": "Chỉ đổi khi có lần chạy lại trên các blog đã lưu cho thấy ít đánh dấu sai hơn hoặc ít bỏ sót hơn.", "example": "Với giá trị 2, sau câu 'Vườn có khu tu viện Phật giáo cổ X' và một câu tính nó vào ngày đi ('Ngày hôm đó là dịp ngắm hai loại di sản.'), câu 'Loại còn lại là một khu tu viện từ thời cổ' được hiểu là X: nó có hai từ của câu nền đó, 'tu viện' và 'cổ'."}}}
]
$seed$::jsonb) AS s (key text, app text, area text, label text, description text, value_type text, unit text,
                      min_value numeric, max_value numeric, allowed_values jsonb, default_value jsonb, scope_kind text,
                      impact text, approval text, evidence_required boolean, env_override text, cache_s integer,
                      enforced boolean, guide jsonb)
ON CONFLICT (key) DO NOTHING;
-- settings-seed:end

-- ── 2. the prompt version row ────────────────────────────────────────────────────────────────────────────────────

INSERT INTO shared.prompt_version (stage, version, prompt_sha256, source_path, created_by) VALUES
    ('t9_write', 'v11', '9a4989da4fe1ca2eb48912d954efe67be433d878a00d31230fb4d924a7a31874', 'services/acp_content_writing/prompts.py', 'migration-512')
ON CONFLICT (stage, version) DO NOTHING;

-- ── 3. guard: the prompt row ─────────────────────────────────────────────────────────────────────────────────────

DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM shared.prompt_version
         WHERE stage = 't9_write' AND version = 'v11'
           AND prompt_sha256 = '9a4989da4fe1ca2eb48912d954efe67be433d878a00d31230fb4d924a7a31874'
           AND source_path = 'services/acp_content_writing/prompts.py'
    ) THEN
        RAISE EXCEPTION 'migration 512: t9_write v11 is registered with another hash or path, or missing (a version '
                        'is never edited: bump the manifest instead)';
    END IF;
END $$;

-- ── 4. register ──────────────────────────────────────────────────────────────────────────────────────────────────

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('512', now(), 'AA-1169 S300: blog trip-fact checks (background visit, trip framing, descriptor threshold) and prompt version t9_write v11')
ON CONFLICT (version) DO NOTHING;

COMMIT;
