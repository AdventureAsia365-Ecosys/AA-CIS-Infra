-- Migration 551: AA-1414 (S314) — the four values that decide when a photo gets a place of its country without a person,
-- seeded in the platform settings registry (CIS 407; tech lead S279: every threshold is a setting on Platform ›
-- Settings, never a code literal).
--
-- Why. A photo whose own tour has no place for its file name is compared with every place of its country
-- (services/photos/place_match.py). An exact name is taken; a near spelling only from a limit, under it a person picks.
-- Measured on 16/12/2026: 148 of 150 sampled automatic answers right at the defaults.
--
-- What:
--   1. Four rows in shared.setting_definition (seed block below, read by scripts/settings/gen_compiled_defaults.py into
--      shared/settings/compiled_defaults.json in this PR), app cis, area content, scope platform, single approval, no
--      evidence, no env override, enforced (services/photos/policy.py names the keys):
--        cis.photos.match_place_auto_min    numeric 0.75-1, default 0.90
--        cis.photos.match_place_review_min  numeric 0.75-1, default 0.80
--        cis.photos.match_place_min_chars   int 4-12, default 5
--        cis.photos.place_match_on_sync     bool, default false (on after the reviewed first apply of every source)
--      Each seed row carries its plain label and its EN + VI operator guide (CIS 416 rule).
--   2. A post-check of the four rows, and register 551.
--
-- Behaviour on apply. None for running code: the readers ship with this file in the code PR and serve the compiled
-- defaults until the rows exist. No data changes. DM-6.1: no personal data. DM-7.1: no new table.
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): config rows INSERTed into an existing table
-- and a DO post-check. Applied on Dev by Infra Migration Apply when every job table is idle (root ADR 0017a). Shipped
-- WITH its readers in the code PR (the CIS 549 pattern of a settings seed: the readers fall back to the compiled
-- defaults, so readiness does not require 551).
--
-- Number. 551 on 16/12/2026: CIS main max is 550. If the owner main max + 1
-- differs at merge, renumber with tools/github/mig_number.py.
--
-- Locks. One INSERT ... ON CONFLICT of four rows (the definition guard trigger allows the file's role, cis_owner).
-- lock_timeout 5s. Idempotent, one transaction, self-registering.
--
-- Rollback (a NEW forward migration, after the readers are reverted): remove the four keys' value rows, then the keys.

BEGIN;
SET LOCAL lock_timeout = '5s';

DO $$
BEGIN
    IF to_regclass('shared.setting_definition') IS NULL THEN
        RAISE EXCEPTION 'migration 551: shared.setting_definition missing (apply 407 first)';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM information_schema.columns
                    WHERE table_schema = 'shared' AND table_name = 'setting_definition' AND column_name = 'guide') THEN
        RAISE EXCEPTION 'migration 551: shared.setting_definition.guide missing (apply 416 first)';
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
{"key": "cis.photos.match_place_auto_min", "app": "cis", "area": "content", "label": "Photo places: how near a spelling must be", "description": "The lowest likeness (0 to 1) between a photo's file name and a place name at which the photo gets that place automatically although the spelling differs. Under it, the photo goes to the photo review list. An exact name needs no likeness, and a near spelling inside a longer file name always goes to a person. Read by services/photos/place_match.py through services/photos/policy.py.", "value_type": "numeric", "unit": "score", "min_value": 0.75, "max_value": 1, "allowed_values": null, "default_value": 0.9, "scope_kind": "platform", "impact": "medium", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "How close the spelling of a photo's name must be to a place name before the photo gets that place without asking.", "raise": "Fewer misspelled names are accepted and more photos wait in the photo review list.", "lower": "More spellings are accepted automatically, and a photo may get a place with a similar name.", "when": "Raise it if photos carry a place whose name only looks similar; lower it in small steps when the review list is full of plain typing mistakes, and start a check run (dry run) right after saving.", "example": "With the default of 0.90, a photo named Velmorra gets the place Velmora, while a photo named Velmore waits for a person."}, "vi": {"what": "Cách viết tên ảnh phải gần tên địa danh đến mức nào thì ảnh mới được gắn địa danh đó mà không hỏi.", "raise": "Ít tên viết sai được chấp nhận hơn và nhiều ảnh chờ trong danh sách duyệt ảnh hơn.", "lower": "Nhiều cách viết được chấp nhận tự động hơn, và ảnh có thể nhận một địa danh có tên na ná.", "when": "Tăng nếu ảnh mang địa danh chỉ giống tên; giảm từng bước nhỏ khi danh sách duyệt toàn lỗi gõ, và chạy thử (dry run) ngay sau khi lưu.", "example": "Với mặc định 0,90, ảnh tên Velmorra nhận địa danh Velmora, còn ảnh tên Velmore thì chờ người xem."}}},
{"key": "cis.photos.match_place_review_min", "app": "cis", "area": "content", "label": "Photo places: lowest likeness shown for review", "description": "The lowest likeness (0 to 1) between a photo's file name and a place name at which the place is suggested to a person in the photo review list. Under it, no place is suggested. A value above the automatic limit (Photo places: how near a spelling must be) counts as that limit. Read by services/photos/place_match.py through services/photos/policy.py.", "value_type": "numeric", "unit": "score", "min_value": 0.75, "max_value": 1, "allowed_values": null, "default_value": 0.8, "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "How close a place name must be before it is suggested for a photo in the review list.", "raise": "Fewer suggestions are shown, and photos with a badly misspelled name stay without a place.", "lower": "More suggestions are shown, and more of them are wrong.", "when": "Lower it if the right place is often missing from the suggestions; raise it if most suggestions are wrong.", "example": "With the default of 0.80, a photo named Velmore is suggested the place Velmora, and a photo named Velder is not."}, "vi": {"what": "Tên địa danh phải gần đến mức nào thì mới được gợi ý cho một ảnh trong danh sách duyệt.", "raise": "Ít gợi ý hơn, và ảnh có tên viết sai nhiều sẽ không có địa danh.", "lower": "Nhiều gợi ý hơn, trong đó có nhiều gợi ý sai hơn.", "when": "Giảm nếu gợi ý thường thiếu địa danh đúng; tăng nếu phần lớn gợi ý là sai.", "example": "Với mặc định 0,80, ảnh tên Velmore được gợi ý địa danh Velmora, còn ảnh tên Velder thì không."}}},
{"key": "cis.photos.match_place_min_chars", "app": "cis", "area": "content", "label": "Photo places: shortest place name found inside a file name", "description": "How many letters a place name must have before it is accepted automatically when it stands inside a longer file name. A shorter name is only suggested in the photo review list. A file name that is exactly the place name is accepted whatever its length. Read by services/photos/place_match.py through services/photos/policy.py.", "value_type": "int", "unit": "letters", "min_value": 4, "max_value": 12, "allowed_values": null, "default_value": 5, "scope_kind": "platform", "impact": "medium", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "How long a place name must be before it is trusted when it is only a part of a photo's file name.", "raise": "Short place names inside longer file names wait for a person.", "lower": "Short names are accepted automatically, and a short word may be taken for a place.", "when": "Raise it if photos get a place because of a short word in their name; lower it if many right short names wait in the review list.", "example": "With the default of 5, a photo named Sunset over Zarna gets the place Zarna, while Sunset over Zarn waits for a person."}, "vi": {"what": "Tên địa danh phải dài bao nhiêu chữ cái thì mới được tin khi nó chỉ là một phần của tên tệp ảnh.", "raise": "Các tên địa danh ngắn nằm trong tên tệp dài hơn phải chờ người xem.", "lower": "Tên ngắn được chấp nhận tự động, và một từ ngắn có thể bị hiểu nhầm là địa danh.", "when": "Tăng nếu ảnh bị gắn địa danh vì một từ ngắn trong tên; giảm nếu nhiều tên ngắn đúng phải chờ trong danh sách duyệt.", "example": "Với mặc định 5, ảnh tên Sunset over Zarna nhận địa danh Zarna, còn Sunset over Zarn thì chờ người xem."}}},
{"key": "cis.photos.place_match_on_sync", "app": "cis", "area": "content", "label": "Photo places: find places for new photos at each sync", "description": "Whether the photo sync (job photo_sync) looks up the place of each photo among all places of its country and flags photos that seem to show another country. Off, only the places of the photo's own tour are used at a sync, and the country-wide search runs only when a person starts the folder match job for places. Turn it on after the first check run (dry run) of every Drive source was read and applied. A source whose folders were never matched by that job is left alone either way. Read by services/photos/policy.py.", "value_type": "bool", "unit": null, "min_value": null, "max_value": null, "allowed_values": null, "default_value": false, "scope_kind": "platform", "impact": "medium", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "Whether the nightly photo sync also finds the place of photos by their file name in the whole country, and holds back photos that seem to show another country.", "raise": "On: new photos get a place or appear in the photo review list the next morning; a photo that names another country is hidden until a person looks at it.", "lower": "Off: new photos only get a place of their own tour, and nothing is held back; decisions already made stay.", "when": "Turn it on when the first run of every photo source was checked and applied; turn it off if a night run gives photos wrong places.", "example": "With the default (off), a photo of a place library added today has no place until someone starts the match for places."}, "vi": {"what": "Lượt đồng bộ ảnh ban đêm có tìm địa danh của ảnh theo tên tệp trong cả nước và giữ lại ảnh có vẻ thuộc nước khác hay không.", "raise": "Bật: ảnh mới có địa danh hoặc nằm trong danh sách duyệt ảnh vào sáng hôm sau; ảnh ghi tên nước khác bị ẩn cho tới khi có người xem.", "lower": "Tắt: ảnh mới chỉ nhận địa danh của chính tour của nó và không ảnh nào bị giữ lại; các quyết định đã có vẫn giữ nguyên.", "when": "Bật khi lượt chạy đầu tiên của mọi nguồn ảnh đã được kiểm tra và áp dụng; tắt nếu một lượt ban đêm gắn sai địa danh.", "example": "Với mặc định (tắt), ảnh thư viện địa danh thêm hôm nay chưa có địa danh cho tới khi có người chạy việc tìm địa danh."}}}
]
$seed$::jsonb) AS s (key text, app text, area text, label text, description text, value_type text, unit text,
                      min_value numeric, max_value numeric, allowed_values jsonb, default_value jsonb, scope_kind text,
                      impact text, approval text, evidence_required boolean, env_override text, cache_s integer,
                      enforced boolean, guide jsonb)
ON CONFLICT (key) DO NOTHING;
-- settings-seed:end

DO $$
BEGIN
    IF (SELECT count(*) FROM shared.setting_definition
         WHERE key IN ('cis.photos.match_place_auto_min', 'cis.photos.match_place_review_min',
                       'cis.photos.match_place_min_chars', 'cis.photos.place_match_on_sync')
           AND app = 'cis' AND area = 'content' AND value_type IN ('numeric', 'int', 'bool') AND approval = 'single'
           AND enforced AND shared.setting_guide_complete(guide)) <> 4 THEN
        RAISE EXCEPTION 'migration 551: the four photo place settings are not the rows of this file';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('551', now(), 'AA-1414: four photo place match settings (cis.photos.match_place_auto_min, '
                      'match_place_review_min, match_place_min_chars, place_match_on_sync)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
