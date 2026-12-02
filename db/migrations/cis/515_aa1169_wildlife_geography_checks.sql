-- Migration 515: AA-1169 r5 (S301, after the agent panel on the W5 T9 re-measure w5-t9-r4) — the modes of two more blog
-- F17 trip-fact findings, and the T9 writer prompt version whose CLAIM CHECK block and KEYWORD PLACE line name them.
--
-- Why. The S300 panel read the 12 arm-B blogs of w5-t9-r4: contract text 0 of 12 (the r4 target met), one clear
-- unsupported trip promise (t9b-029: a park "home to leopards and elephants" written as the jeep safari being "the way
-- the route meets them") and, in the same sample, the agency keyword ("... safari near Colombo") placing the safari
-- near a city in another province and the route start there; borderline place glosses elsewhere ("lunch at" a town the
-- seed has lunch "near"). The code PR adds a deterministic check for both (services/acp_content_writing/
-- trip_place_claims.py, called by trip_claims.findings, blogs only), three CLAIM CHECK lines and a per-piece KEYWORD
-- PLACE line (prompts.py, t9_write v13, only while cis.t9.blog_claim_rule is on), and lets a day-orientation line
-- ("This guide follows days 3 to 5 of the ... journey") through the older writer-instruction rule of F13_leak
-- (day_orientation.py; a precision fix, no setting). Tech lead S279: a policy switch is a setting on Platform >
-- Settings (CIS 407), never a code literal; AA-1050 / S300: a new F17 check starts in shadow.
--
-- What:
--   1. Two rows in shared.setting_definition (seed block below, read by scripts/settings/gen_compiled_defaults.py into
--      shared/settings/compiled_defaults.json), area "content", scope platform, maker-checker, enforced, with plain
--      label and EN + VI guide (CIS 416 rule), both like the CIS 512 modes:
--        cis.t9.wildlife_sighting_mode   enum enforce | shadow | off, default shadow, evidence required
--        cis.t9.place_geography_mode     enum enforce | shadow | off, default shadow, evidence required
--      They set whether parts of the blocking F17 gate block, so they are quality keys (services/quality/
--      settings_keys.ALL_KEYS: evidence-gated, counted by quality_settings.settings_fp, pinned by the change-control
--      'gates' lock).
--   2. One shared.prompt_version row (sha256 of the hashed symbols' source text, never the text; created_by
--      'migration-515'), the output of `python3 scripts/prompt_registry_check.py --sql --unregistered --created-by
--      migration-515` on the code PR's tree:
--        t9_write  v13  (the v12 symbols plus _keyword_place_note; _BLOG_CLAIM_RULE gained three lines)
--      With cis.t9.blog_claim_rule off the rendered prompts are still v9's byte for byte. Without this row every
--      t9_write call after the code deploy would carry prompt_version NULL (shared/llm_client/prompt_registry).
--   3. Guard: the prompt row exists with exactly this hash and path.
--   4. Register 515.
--
-- Behaviour on apply. None for running code: no value row is seeded, nothing on main reads the keys and no deployed
-- prompt matches v13 until the code PR deploys. After it deploys, both checks run in shadow (the seed default).
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): config rows INSERTed into existing tables.
-- MIG-4: a migration-only PR, applied on Dev by Infra Migration Apply when the job tables are idle (ADR 0017a), then the
-- code PR (no readiness raise: the readers fall back to the compiled defaults). DM-6.1: no personal data. DM-7.1: no
-- new table.
--
-- Number. 515 from the S301 orchestrator (514 is another lane's). If it differs at merge, renumber (git grep '515' in
-- this file, tests/integration/test_aa1169_migration_515.py, services/acp_content_writing/trip_place_claims.py,
-- settings_keys.py and docs/implementation-notes/AA-1169.md) and regenerate the prompt row with --created-by
-- migration-<new>.
--
-- Locks. Two single-statement INSERTs into tables owned by cis_owner (the definition guard trigger allows it).
-- lock_timeout 5s.
--
-- The SQL that is applied to Dev is the copy in AA-CIS-Infra db/migrations/cis/; keep the two byte-identical.
--
-- Rollback (a NEW forward migration, after the code PR is reverted): DELETE the keys' value rows first, then the keys;
-- DELETE FROM shared.prompt_version WHERE created_by = 'migration-515'.

BEGIN;
SET LOCAL lock_timeout = '5s';

DO $$
BEGIN
    IF to_regclass('shared.setting_definition') IS NULL THEN
        RAISE EXCEPTION 'migration 515: shared.setting_definition missing (apply 407 first)';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM information_schema.columns
                    WHERE table_schema = 'shared' AND table_name = 'setting_definition' AND column_name = 'guide') THEN
        RAISE EXCEPTION 'migration 515: shared.setting_definition.guide missing (apply 416 first)';
    END IF;
    IF to_regclass('shared.prompt_version') IS NULL THEN
        RAISE EXCEPTION 'migration 515: shared.prompt_version is missing (apply 321 first)';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM shared.prompt_version WHERE stage = 't9_write' AND version = 'v12') THEN
        RAISE EXCEPTION 'migration 515: t9_write v12 is missing (apply 513 first)';
    END IF;
END $$;

-- ── 1. the settings ──────────────────────────────────────────────────────────────────────────────────────────────

-- settings-seed:begin (scripts/settings/gen_compiled_defaults.py reads the JSON array of the dollar-quoted seed)
INSERT INTO shared.setting_definition
    (key, app, area, label, description, value_type, unit, min_value, max_value, allowed_values, default_value,
     scope_kind, impact, approval, evidence_required, env_override, cache_s, enforced, guide)
SELECT s.key, s.app, s.area, s.label, s.description, s.value_type, s.unit, s.min_value, s.max_value, s.allowed_values,
       s.default_value, s.scope_kind, s.impact, s.approval, s.evidence_required, s.env_override, s.cache_s, s.enforced,
       s.guide
  FROM jsonb_to_recordset($seed$
[
{"key": "cis.t9.wildlife_sighting_mode", "app": "cis", "area": "content", "label": "Blog check: wildlife a place is home to written as a sighting", "description": "The blog trip-fact check (F17) can flag a sentence, title or meta description where the trip or the reader sees, spots, meets, watches or encounters animals that the content seed only says a place is home to ('Yala is home to leopards and elephants' written as 'the jeep safari is the way the route meets them', 'leopard sightings on the safari'). A sighting a trip line or Facts line of the seed states itself ('a game drive to spot elephants') is never flagged, nor is 'the park is home to leopards'. shadow (default): the findings are recorded with the check and logged, never blocking and never repaired, until a measurement shows their precision. enforce: they are F17 findings (a body finding goes to the cheap sentence repair; title and meta findings are warnings). off: not run. Blogs only. Read by services/acp_content_writing/trip_claim_settings.py on every blog quality check; an unknown or unreadable value counts as shadow. Evidence required: a $0 replay of the check on stored blogs or an eval run that shows the precision.", "value_type": "enum", "unit": null, "min_value": null, "max_value": null, "allowed_values": ["enforce", "shadow", "off"], "default_value": "shadow", "scope_kind": "platform", "impact": "medium", "approval": "maker_checker", "evidence_required": true, "env_override": null, "cache_s": 30, "enforced": true, "guide": {"en": {"what": "Whether the blog check acts on a promise that the trip shows animals when the trip only says the park or reserve is home to them.", "raise": "enforce: such sentences are rewritten before the blog is delivered, so readers are not promised a sighting nobody can guarantee; a wrong flag costs one small rewrite.", "lower": "shadow: they are only recorded for review; off: the check does not run, and only the later AI claim review can still catch them.", "when": "Keep shadow until a measured run shows the flags are right; then switch to enforce with that run as evidence.", "example": "With the default shadow: the trip's day is a jeep safari in a park that is home to leopards. 'On the safari you will meet the leopards' is recorded, not rewritten; 'The park is home to leopards' is never flagged."}, "vi": {"what": "Bước kiểm blog có xử lý câu hứa chuyến đi cho khách thấy động vật trong khi nguồn chỉ nói vườn quốc gia hay khu bảo tồn là nơi chúng sinh sống hay không.", "raise": "enforce: những câu như vậy được viết lại trước khi giao blog, nên người đọc không bị hứa một lần nhìn thấy mà không ai đảm bảo được; một lần đánh dấu sai tốn một lần sửa nhỏ.", "lower": "shadow: chỉ ghi lại để xem xét; off: bước kiểm không chạy, chỉ còn bước AI rà câu khẳng định phía sau có thể bắt được.", "when": "Giữ shadow cho tới khi một lần chạy đo được cho thấy các đánh dấu là đúng; sau đó chuyển sang enforce với lần chạy đó làm bằng chứng.", "example": "Với mặc định shadow: ngày của chuyến đi là safari bằng xe jeep trong một vườn quốc gia có báo hoa mai sinh sống. Câu 'Trong chuyến safari bạn sẽ gặp những con báo' được ghi lại, không bị viết lại; câu 'Vườn là nơi sinh sống của báo hoa mai' không bao giờ bị đánh dấu."}}},
{"key": "cis.t9.place_geography_mode", "app": "cis", "area": "content", "label": "Blog check: a stop moved by the keyword, a start or a place word the trip does not give", "description": "The blog trip-fact check (F17) can flag three place errors the content seed does not support: a stop's activity or name put near another place the seed does not tie it to, usually carried by the agency's SEO keyword ('a Sri Lanka safari near Colombo' when the safari is in a park in another province; a sentence that quotes the reader's search is not flagged); a route said to start at a place that is not the seed's first stop, or a day said to begin at a stop that is not that day's first and whose own line says no start; and a seed's 'lunch near X' written as 'lunch at X' or 'in X' (title and meta: the first two only). shadow (default): the findings are recorded with the check and logged, never blocking and never repaired, until a measurement shows their precision. enforce: they are F17 findings (a body finding goes to the cheap sentence repair; title and meta findings are warnings). off: not run. Blogs only. Read by services/acp_content_writing/trip_claim_settings.py on every blog quality check; an unknown or unreadable value counts as shadow. Evidence required: a $0 replay of the check on stored blogs or an eval run that shows the precision.", "value_type": "enum", "unit": null, "min_value": null, "max_value": null, "allowed_values": ["enforce", "shadow", "off"], "default_value": "shadow", "scope_kind": "platform", "impact": "medium", "approval": "maker_checker", "evidence_required": true, "env_override": null, "cache_s": 30, "enforced": true, "guide": {"en": {"what": "Whether the blog check acts on place errors: a stop moved next to another place (often by the SEO keyword), a start the trip does not give, or 'at' a town the trip only stops near.", "raise": "enforce: such sentences are rewritten before the blog is delivered, so readers get the route's real geography; a wrong flag costs one small rewrite.", "lower": "shadow: they are only recorded for review; off: the check does not run, and only the later AI claim review can still catch them.", "when": "Keep shadow until a measured run shows the flags are right; then switch to enforce with that run as evidence.", "example": "With the default shadow: the keyword is 'safari near Colombo' and the safari is in a park far from Colombo. 'A safari near Colombo leads to Yala' is recorded, not rewritten; 'The route starts on the coast near Colombo and reaches Yala on Day 4' is never flagged."}, "vi": {"what": "Bước kiểm blog có xử lý lỗi về địa điểm hay không: một điểm dừng bị đặt cạnh một nơi khác (thường do từ khóa SEO), một điểm xuất phát mà chuyến đi không nêu, hoặc viết 'tại' một thị trấn mà chuyến đi chỉ dừng 'gần' đó.", "raise": "enforce: những câu như vậy được viết lại trước khi giao blog, nên người đọc nhận đúng địa lý thật của lộ trình; một lần đánh dấu sai tốn một lần sửa nhỏ.", "lower": "shadow: chỉ ghi lại để xem xét; off: bước kiểm không chạy, chỉ còn bước AI rà câu khẳng định phía sau có thể bắt được.", "when": "Giữ shadow cho tới khi một lần chạy đo được cho thấy các đánh dấu là đúng; sau đó chuyển sang enforce với lần chạy đó làm bằng chứng.", "example": "Với mặc định shadow: từ khóa là 'safari gần Colombo' còn chuyến safari ở một vườn quốc gia cách xa Colombo. Câu 'Chuyến safari gần Colombo dẫn tới Yala' được ghi lại, không bị viết lại; câu 'Lộ trình bắt đầu ở vùng biển gần Colombo và tới Yala vào ngày 4' không bao giờ bị đánh dấu."}}}
]
$seed$::jsonb) AS s (key text, app text, area text, label text, description text, value_type text, unit text,
                      min_value numeric, max_value numeric, allowed_values jsonb, default_value jsonb, scope_kind text,
                      impact text, approval text, evidence_required boolean, env_override text, cache_s integer,
                      enforced boolean, guide jsonb)
ON CONFLICT (key) DO NOTHING;
-- settings-seed:end

-- ── 2. the prompt version row ────────────────────────────────────────────────────────────────────────────────────

INSERT INTO shared.prompt_version (stage, version, prompt_sha256, source_path, created_by) VALUES
    ('t9_write', 'v13', 'd8bc472b8e6e6b73088b97cdf16abacfbbe62c589e1c44c8eea66c88320eed2f', 'services/acp_content_writing/prompts.py', 'migration-515')
ON CONFLICT (stage, version) DO NOTHING;

-- ── 3. guard: the prompt row ─────────────────────────────────────────────────────────────────────────────────────

DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM shared.prompt_version
         WHERE stage = 't9_write' AND version = 'v13'
           AND prompt_sha256 = 'd8bc472b8e6e6b73088b97cdf16abacfbbe62c589e1c44c8eea66c88320eed2f'
           AND source_path = 'services/acp_content_writing/prompts.py'
    ) THEN
        RAISE EXCEPTION 'migration 515: t9_write v13 is registered with another hash or path, or missing (a version '
                        'is never edited: bump the manifest instead)';
    END IF;
END $$;

-- ── 4. register ──────────────────────────────────────────────────────────────────────────────────────────────────

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('515', now(), 'AA-1169 S301 r5: blog wildlife sighting and place geography check modes, prompt t9_write v13')
ON CONFLICT (version) DO NOTHING;

COMMIT;
