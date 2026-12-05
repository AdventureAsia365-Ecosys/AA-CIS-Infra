-- Migration 523: AA-1377 (S305; business owner request at the owner meeting of 04/12/2026, tech lead approved option A
-- of the S304 Review Queue decision with the note "no two-person approval") — the switch of the human-attest publish:
-- cis.content.human_attest_publish.
--
-- Why. After a person edits a tour in the Review Queue, the version may reach Master Content today only after a passing
-- re-validation (AA-234: the AI judge, the brand audit and Jev run again and the score must clear the floor). Editors
-- loop: fix, wait, fail again. Option A: a human-edited version goes to Master through checks that cost nothing (empty
-- day, day count and order against the source, day headings, broken markup, column length, the hard-block codes; a
-- tick to confirm elephant riding and, as listed by the second setting, forbidden words and an unbacked meal or clock
-- line), with no AI judge, no brand audit and no score floor. Whether this path is open, and which points a tick may
-- clear, are policy values (tech lead S279: never a code literal or an env var), so they are administrator-edited
-- settings: the switch off brings back the re-validation gate of today on every publish route; a point taken off the
-- list blocks the publish until the text is fixed.
--
-- What:
--   1. Two rows in shared.setting_definition (seed block below, read by scripts/settings/gen_compiled_defaults.py into
--      shared/settings/compiled_defaults.json in this PR), app cis, area content, scope platform, impact high,
--      maker-checker, no evidence, no env override, enforced (services/quality/human_attest_settings.py names the keys,
--      the settings-lint reader check; the code PR reads them in the publish transaction):
--        cis.content.human_attest_publish        bool, default true (the approved behaviour on Dev)
--        cis.content.human_attest_confirm_codes  list of forbidden_word | meal_claim_unbacked | clock_time_unbacked,
--                                                default all three (a listed point is a tick, a missing one blocks).
--      Elephant riding is not on the list on purpose: the business owner's policy keeps such a tour as it is with a
--      person's confirmation, so it is always a tick. The structural codes (empty day, missing / repeated day,
--      unreadable heading, broken markup, empty required field, column lengths) are not policy: they are the S1
--      storage contract and the page itself, and always block.
--      Plain label and EN + VI operator guide on each seed row (CIS 416 rule).
--   2. Register 523.
--
-- Behaviour on apply. None for running code: no value row is seeded and nothing on main reads the key until the AA-1377
-- code PR merges (its routes read the definition's default, on, while no value is stored).
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): a config row INSERTed into an existing table.
-- MIG-4: the AA-1377 migration-only PR, applied on Dev by Infra Migration Apply when every job table is idle (root ADR
-- 0017a), then the code PR. DM-6.1: no personal data. DM-7.1: no new table.
--
-- Number. 523 (522, the Web Vitals file, is merged and the newest CIS file on main). If the owner main max + 1 differs
-- at merge, renumber: git grep '523_' and "'523'" (this file, compiled_defaults.json's _generated line,
-- docs/implementation-notes/AA-1375.md).
--
-- Locks. One INSERT ... ON CONFLICT of two rows (the definition guard trigger allows the file's role, cis_owner).
-- lock_timeout 5s. Idempotent, one transaction, self-registering.
--
-- Rollback (a NEW forward migration, after the code PR is reverted): DELETE the keys' value rows, then the keys.

BEGIN;
SET LOCAL lock_timeout = '5s';

DO $$
BEGIN
    IF to_regclass('shared.setting_definition') IS NULL THEN
        RAISE EXCEPTION 'migration 523: shared.setting_definition missing (apply 407 first)';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM information_schema.columns
                    WHERE table_schema = 'shared' AND table_name = 'setting_definition' AND column_name = 'guide') THEN
        RAISE EXCEPTION 'migration 523: shared.setting_definition.guide missing (apply 416 first)';
    END IF;
END $$;

-- settings-seed:begin (scripts/settings/gen_compiled_defaults.py reads the JSON array of the dollar-quoted seed)
INSERT INTO shared.setting_definition
    (key, app, area, label, description, value_type, unit, min_value, max_value, allowed_values, default_value,
     scope_kind, impact, approval, evidence_required, env_override, cache_s, enforced, guide)
SELECT s.key, s.app, s.area, s.label, s.description, s.value_type, s.unit, s.min_value, s.max_value, s.allowed_values,
       s.default_value, s.scope_kind, s.impact, s.approval, s.evidence_required, s.env_override, s.cache_s, s.enforced,
       s.guide
  FROM jsonb_to_recordset($seed$
[
{"key": "cis.content.human_attest_publish", "app": "cis", "area": "content", "label": "Publish a human-edited tour without AI re-validation", "description": "Whether a tour version a person edited (Review Queue, Master Content draft) goes live after structural checks only. On: Publish to Master runs the checks that cost nothing (no empty day, the day count and order of the source, readable day headings, no broken markup, the column lengths, the hard-block codes) and asks the person to confirm elephant riding and the points listed in cis.content.human_attest_confirm_codes (by default forbidden words and a meal or clock line the source does not back; a point left out of that list blocks); no AI judge, no brand audit and no score floor run again, and the person who published is recorded on the version (who, when, a hash of the text). Off: a human-edited version needs a passing re-validation (the AI judge, the brand audit and Jev) before any publish route accepts it. Read on every publish of a human-edited version, in the publish transaction (an unreadable value counts as off). The two-person publishing switch still applies on top of either way.", "value_type": "bool", "unit": null, "min_value": null, "max_value": null, "allowed_values": null, "default_value": true, "scope_kind": "platform", "impact": "high", "approval": "maker_checker", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true, "guide": {"en": {"what": "Decides how a tour that a person corrected reaches Master Content: after structural checks and the person's confirmation, or only after the AI checks pass again.", "raise": "On: the editor fixes the flagged days and clicks Publish to Master; the text goes live at once if no day is empty, the days match the source and nothing breaks the page. No AI cost per edit, and the editor's name is kept on the version.", "lower": "Off: every edit waits for the AI re-validation (judge score, brand audit, source check) and can fail again; slower, and each edit costs the AI checks.", "when": "Keep it on while trained staff fix held tours. Turn it off if published edits show mistakes a person should not have let through, until the team is trained again.", "example": "With the default (on): an editor removes a forbidden word from Day 3 of a held trek, ticks the confirmation and publishes; the atoms of Day 3 are refreshed. Off: the same edit runs the AI checks first and goes live only if the score clears the floor."}, "vi": {"what": "Quyết định một tour đã được người sửa lên Master Content bằng cách nào: sau bước kiểm cấu trúc và xác nhận của người sửa, hay chỉ sau khi các bước kiểm AI chạy lại và đạt.", "raise": "Bật: người sửa chữa các ngày bị đánh dấu rồi bấm Đưa lên Master; bài lên ngay nếu không ngày nào trống, các ngày khớp nguồn và không có gì làm hỏng trang. Không tốn chi phí AI cho mỗi lần sửa, và tên người sửa được lưu trên phiên bản.", "lower": "Tắt: mọi bản sửa phải chờ AI kiểm lại (điểm chấm, kiểm thương hiệu, kiểm với nguồn) và có thể trượt lại; chậm hơn, và mỗi lần sửa tốn chi phí các bước kiểm AI.", "when": "Giữ bật khi nhân viên đã được hướng dẫn sửa các tour bị giữ. Tắt nếu các bản sửa đã đăng có lỗi mà người sửa lẽ ra phải chặn, cho tới khi nhóm được hướng dẫn lại.", "example": "Với mặc định (bật): người sửa bỏ một từ cấm ở Ngày 3 của một tour trek bị giữ, tick xác nhận và đưa lên; các atom của Ngày 3 được làm mới. Khi tắt: cùng bản sửa đó phải qua các bước kiểm AI trước và chỉ lên khi điểm đạt mức sàn."}}},
{"key": "cis.content.human_attest_confirm_codes", "app": "cis", "area": "content", "label": "Points a person may confirm when publishing an edited tour", "description": "Which findings of the human-attest publish (cis.content.human_attest_publish) the person publishing may clear with a confirmation tick. A finding listed here asks for a tick; a finding left out blocks Publish to Master until the text is fixed. forbidden_word: a word on the forbidden-word list (the AA list and the brand's own); meal_claim_unbacked: a meal line the source day does not state; clock_time_unbacked: a clock time the source does not have. Elephant riding is always a tick, never a block (the business owner's policy keeps the tour as it is and has a person confirm it), and the structural problems (an empty day, a missing or repeated day, an unreadable day heading, broken markup, an empty required field, the SEO column lengths) always block. Read on every human-attest publish, in the publish transaction, and by the Review Queue findings view so the editor sees the same rule (an unreadable value counts as an empty list: every listed point blocks). The AI re-validation path is not affected.", "value_type": "list", "unit": null, "min_value": null, "max_value": null, "allowed_values": ["forbidden_word", "meal_claim_unbacked", "clock_time_unbacked"], "default_value": ["forbidden_word", "meal_claim_unbacked", "clock_time_unbacked"], "scope_kind": "platform", "impact": "high", "approval": "maker_checker", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true, "guide": {"en": {"what": "Decides which flagged points an editor may accept with a tick when publishing a corrected tour, and which ones must be fixed in the text first.", "raise": "Adding a point: the editor sees it as a tick to confirm and can publish the tour as it is once ticked; faster, but the text goes live with that point unchanged.", "lower": "Removing a point: it blocks Publish to Master until the editor rewrites the text; stricter brand control, more editing work.", "when": "Keep all three while trained staff fix held tours. Remove forbidden words (or the meal and clock lines) if published edits show such points going live that should have been rewritten.", "example": "With the default (all three): an editor ticks a forbidden word on Day 2 and publishes. With forbidden_word removed: the same tour cannot be published until the word is gone from Day 2."}, "vi": {"what": "Quyết định những điểm bị đánh dấu nào người sửa được chấp nhận bằng một dấu tick khi đưa một tour đã sửa lên, và những điểm nào phải sửa trong bài trước.", "raise": "Thêm một điểm: người sửa thấy nó là một ô tick xác nhận và có thể đưa tour lên như hiện tại sau khi tick; nhanh hơn, nhưng bài lên với điểm đó giữ nguyên.", "lower": "Bỏ một điểm: nó chặn Đưa lên Master cho tới khi người sửa viết lại bài; kiểm soát thương hiệu chặt hơn, tốn công sửa hơn.", "when": "Giữ cả ba khi nhân viên đã được hướng dẫn sửa các tour bị giữ. Bỏ từ cấm (hoặc dòng bữa ăn và giờ) nếu các bản sửa đã đăng để lọt những điểm lẽ ra phải viết lại.", "example": "Với mặc định (cả ba): người sửa tick một từ cấm ở Ngày 2 rồi đưa lên. Khi bỏ forbidden_word: cùng tour đó không đưa lên được cho tới khi từ đó không còn ở Ngày 2."}}}
]
$seed$::jsonb) AS s (key text, app text, area text, label text, description text, value_type text, unit text,
                      min_value numeric, max_value numeric, allowed_values jsonb, default_value jsonb, scope_kind text,
                      impact text, approval text, evidence_required boolean, env_override text, cache_s integer,
                      enforced boolean, guide jsonb)
ON CONFLICT (key) DO NOTHING;
-- settings-seed:end

DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM shared.setting_definition
                    WHERE key = 'cis.content.human_attest_publish' AND area = 'content' AND value_type = 'bool'
                      AND approval = 'maker_checker' AND default_value = 'true'::jsonb) THEN
        RAISE EXCEPTION 'migration 523: cis.content.human_attest_publish is not the switch of this file';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM shared.setting_definition
                    WHERE key = 'cis.content.human_attest_confirm_codes' AND area = 'content' AND value_type = 'list'
                      AND approval = 'maker_checker'
                      AND allowed_values = '["forbidden_word", "meal_claim_unbacked", "clock_time_unbacked"]'::jsonb) THEN
        RAISE EXCEPTION 'migration 523: cis.content.human_attest_confirm_codes is not the list of this file';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('523', now(),
        'AA-1377: switch and confirm list of the human-attest publish (structural checks only for a human-edited tour)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
