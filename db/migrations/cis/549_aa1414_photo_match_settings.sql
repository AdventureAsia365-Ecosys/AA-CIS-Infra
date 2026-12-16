-- Migration 549: AA-1414 (S314) — the six values that decide when a photo folder is linked to a tour without a person,
-- seeded in the platform settings registry (CIS 407; tech lead S279: every threshold is a setting on Platform ›
-- Settings, never a code literal).
--
-- Why. Photo folders are linked to tours by a score (services/photos/folder_score.py). Above one limit a folder is
-- linked, under another nobody is asked, between them a person picks in the photo review list. Measured on 324 tour
-- folders on 16/12/2026: 135 of 135 automatic links right at the defaults.
--
-- What:
--   1. Six rows in shared.setting_definition (seed block below, read by scripts/settings/gen_compiled_defaults.py into
--      shared/settings/compiled_defaults.json in this PR), app cis, area content, scope platform, single approval, no
--      evidence, no env override, enforced (services/photos/policy.py names the keys):
--        cis.photos.match_auto_min           numeric 0.70-1, default 0.80
--        cis.photos.match_review_min         numeric 0.20-0.80, default 0.45
--        cis.photos.match_margin_min         numeric 0-0.30, default 0.08
--        cis.photos.match_code_name_min      numeric 0-1, default 0.85 (folders that start with a product code)
--        cis.photos.match_weights            json, four numbers 0-1 that add up to 1 (name 0.60, days 0.20, supplier
--                                            0.08, places 0.12; services/photos/policy.py weights_problem)
--        cis.photos.match_places_full_share  numeric 0.20-1, default 0.60
--      Each seed row carries its plain label and its EN + VI operator guide (CIS 416 rule).
--   2. A post-check of the six rows, and register 549.
--
-- Behaviour on apply. None for running code: the readers ship with this file in the code PR and serve the compiled
-- defaults until the rows exist. No data changes. DM-6.1: no personal data. DM-7.1: no new table.
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): config rows INSERTed into an existing table
-- and a DO post-check. Applied on Dev by Infra Migration Apply when every job table is idle (root ADR 0017a). Shipped
-- WITH its readers in the code PR (CIS 542 / 544 / 546 pattern of a settings seed: the readers fall back to the compiled
-- defaults, so readiness requires 548, the tables, and not 549).
--
-- Number. 549 on 16/12/2026: CIS main max is 547, 548 is the AA-1414 migration-only PR. If the owner main max + 1
-- differs at merge, renumber with tools/github/mig_number.py (this file, compiled_defaults.json's _generated line,
-- services/photos/policy.py, services/photos/folder_score.py, api/core/readiness.py, api/services/settings_registry.py,
-- docs/implementation-notes/AA-1414.md, tests/integration/test_aa1414_migration_549.py).
--
-- Locks. One INSERT ... ON CONFLICT of six rows (the definition guard trigger allows the file's role, cis_owner).
-- lock_timeout 5s. Idempotent, one transaction, self-registering.
--
-- Rollback (a NEW forward migration, after the readers are reverted): remove the six keys' value rows, then the keys.

BEGIN;
SET LOCAL lock_timeout = '5s';

DO $$
BEGIN
    IF to_regclass('shared.setting_definition') IS NULL THEN
        RAISE EXCEPTION 'migration 549: shared.setting_definition missing (apply 407 first)';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM information_schema.columns
                    WHERE table_schema = 'shared' AND table_name = 'setting_definition' AND column_name = 'guide') THEN
        RAISE EXCEPTION 'migration 549: shared.setting_definition.guide missing (apply 416 first)';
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
{"key": "cis.photos.match_auto_min", "app": "cis", "area": "content", "label": "Photo folders: lowest score linked without a person", "description": "The lowest match score (0 to 1) at which a photo folder is linked to a tour automatically. Under it, the folder goes to the photo review list with its three best tours. A folder that fails a hard check (another length, another supplier, two equal tours) is never linked automatically, whatever its score. Read by services/photos/folder_score.py through services/photos/policy.py.", "value_type": "numeric", "unit": "score", "min_value": 0.7, "max_value": 1, "allowed_values": null, "default_value": 0.8, "scope_kind": "platform", "impact": "medium", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "How sure the system must be before it links a photo folder to a tour without asking anyone.", "raise": "Fewer folders are linked automatically and more wait in the photo review list.", "lower": "More folders are linked automatically, and a photo may show on the wrong tour.", "when": "Raise it if photos turn up on a wrong tour; lower it in small steps, start a check run (dry run) right after saving, and set it back before the nightly photo sync if the extra links are wrong.", "example": "With the default of 0.80, a folder named like the tour and of the same length is linked, while a folder with a partly similar name waits for a person."}, "vi": {"what": "Hệ thống phải chắc đến mức nào mới tự gắn một thư mục ảnh vào tour mà không hỏi ai.", "raise": "Ít thư mục được gắn tự động hơn và nhiều thư mục chờ trong danh sách duyệt ảnh hơn.", "lower": "Nhiều thư mục được gắn tự động hơn, và ảnh có thể hiện ở sai tour.", "when": "Tăng nếu thấy ảnh nằm sai tour; chỉ giảm từng bước nhỏ, chạy thử (dry run) ngay sau khi lưu, và trả lại giá trị cũ trước lượt đồng bộ ảnh ban đêm nếu các liên kết thêm bị sai.", "example": "Với mặc định 0,80, một thư mục trùng tên và cùng số ngày với tour được gắn, còn thư mục chỉ giống một phần tên thì chờ người xem."}}},
{"key": "cis.photos.match_review_min", "app": "cis", "area": "content", "label": "Photo folders: lowest score shown for review", "description": "The lowest match score (0 to 1) at which a photo folder is put in the photo review list with its best tours. Under it, the folder is left without a tour and nobody is asked. A folder that starts with a supplier's product code must also reach the setting Photo folders: name match needed after a product code. Read by services/photos/folder_score.py through services/photos/policy.py.", "value_type": "numeric", "unit": "score", "min_value": 0.2, "max_value": 0.8, "allowed_values": null, "default_value": 0.45, "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "How close a tour must be before a person is asked whether a photo folder belongs to it.", "raise": "The review list gets shorter, and a folder whose name is very different from its tour is left without a tour silently.", "lower": "The review list gets longer, with more folders whose suggested tours are all wrong.", "when": "Lower it if folders that do have a tour are left without one because their score is too low (for folders that start with a product code, change the product code setting instead); raise it if the review list is full of hopeless suggestions.", "example": "With the default of 0.45, a folder that shares two telling words with a tour is listed for review, and a folder that shares only the word tour is not."}, "vi": {"what": "Một tour phải gần đến mức nào thì mới hỏi người xem thư mục ảnh có thuộc tour đó không.", "raise": "Danh sách duyệt ngắn hơn, và thư mục có tên rất khác tour của nó bị để trống mà không ai được hỏi.", "lower": "Danh sách duyệt dài hơn, có thêm nhiều thư mục mà mọi tour gợi ý đều sai.", "when": "Giảm nếu thư mục thật ra có tour lại bị để trống vì điểm quá thấp (với thư mục bắt đầu bằng mã sản phẩm thì đổi giá trị riêng cho mã sản phẩm); tăng nếu danh sách duyệt toàn gợi ý vô ích.", "example": "Với mặc định 0,45, một thư mục có chung hai từ đặc trưng với tour sẽ vào danh sách duyệt, còn thư mục chỉ chung chữ tour thì không."}}},
{"key": "cis.photos.match_margin_min", "app": "cis", "area": "content", "label": "Photo folders: lead over the second tour", "description": "How much the best tour's match score must lead the second best tour's before a photo folder is linked automatically. With a smaller lead the folder goes to the photo review list. The same lead decides whether an existing link is kept while the system is unsure. Read by services/photos/folder_score.py through services/photos/policy.py.", "value_type": "numeric", "unit": "score", "min_value": 0, "max_value": 0.3, "allowed_values": null, "default_value": 0.08, "scope_kind": "platform", "impact": "medium", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "How clearly the best tour must beat the second best before a photo folder is linked without asking.", "raise": "More folders with two similar tours wait for a person.", "lower": "A folder may be linked to one of two nearly equal tours without anyone looking.", "when": "Raise it if photos land on a sister tour of the right one; lower it if the review list is full of folders whose first suggestion is always right.", "example": "With the default of 0.08, a best score of 0.90 with a second tour at 0.85 waits for a person, and with a second tour at 0.70 it is linked."}, "vi": {"what": "Tour tốt nhất phải hơn tour thứ nhì rõ đến mức nào thì mới gắn thư mục ảnh mà không hỏi.", "raise": "Nhiều thư mục có hai tour giống nhau phải chờ người xem hơn.", "lower": "Một thư mục có thể được gắn vào một trong hai tour gần như bằng nhau mà không ai xem.", "when": "Tăng nếu ảnh rơi vào tour anh em của tour đúng; giảm nếu danh sách duyệt toàn thư mục có gợi ý đầu tiên luôn đúng.", "example": "Với mặc định 0,08, điểm cao nhất 0,90 và tour thứ nhì 0,85 thì chờ người xem, còn tour thứ nhì 0,70 thì được gắn."}}},
{"key": "cis.photos.match_code_name_min", "app": "cis", "area": "content", "label": "Photo folders: name match needed after a product code", "description": "A photo folder whose name starts with a supplier's product code (for example GB-01) is the folder of one product of that supplier, often one that is not in the catalogue. This is the lowest name match (0 to 1, the name part alone, not the whole score) the best tour must have before such a folder is linked or put in the photo review list. Under it, the folder is shown as not in the catalogue and nobody is asked. Other folders do not use this value. Read by services/photos/folder_score.py through services/photos/policy.py.", "value_type": "numeric", "unit": "score", "min_value": 0, "max_value": 1, "allowed_values": null, "default_value": 0.85, "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "How close a tour's name must be before a photo folder that starts with a supplier's product code is linked to it or shown to a person.", "raise": "Only folders named almost exactly like a tour are left, and the other product folders are set aside without asking anyone.", "lower": "More product folders come to the review list, many of them for products that are not in the catalogue.", "when": "Lower it if folders that start with a product code and do have a tour are listed as not in the catalogue; raise it if the review list fills up with products you do not sell.", "example": "With the default of 0.85, a folder GB-01 Old Town Food Walk is compared with the tour Old Town Food Walk, while GB-02 Old Town by Night is set aside because no tour has a near name."}, "vi": {"what": "Tên tour phải gần đến mức nào thì một thư mục ảnh bắt đầu bằng mã sản phẩm của nhà cung cấp mới được gắn vào tour đó hoặc đưa cho người xem.", "raise": "Chỉ còn những thư mục có tên gần như trùng với tour, các thư mục sản phẩm khác bị để riêng mà không hỏi ai.", "lower": "Nhiều thư mục sản phẩm vào danh sách duyệt hơn, trong đó có nhiều sản phẩm không có trong danh mục.", "when": "Giảm nếu thư mục bắt đầu bằng mã sản phẩm và thật ra có tour lại bị ghi là không có trong danh mục; tăng nếu danh sách duyệt đầy những sản phẩm mình không bán.", "example": "Với mặc định 0,85, thư mục GB-01 Old Town Food Walk được so với tour Old Town Food Walk, còn GB-02 Old Town by Night bị để riêng vì không tour nào có tên gần giống."}}},
{"key": "cis.photos.match_weights", "app": "cis", "area": "content", "label": "Photo folders: what the score is made of", "description": "How much each part counts in the match score of a photo folder and a tour: name, days (trip length), supplier, places (the place names of the photo files found among the tour's places). Exactly these four parts, each 0 to 1, together 1; the Settings page refuses anything else, and a stored value that breaks the rule is not used. Changing a weight moves every score, so check the two score limits with a dry run afterwards. Read by services/photos/folder_score.py through services/photos/policy.py.", "value_type": "json", "unit": "share", "min_value": 0, "max_value": 1, "allowed_values": null, "default_value": {"name": 0.6, "days": 0.2, "supplier": 0.08, "places": 0.12}, "scope_kind": "platform", "impact": "medium", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "How much the name, the trip length, the supplier and the photographed places count when a photo folder is compared with a tour. The four numbers add up to 1.", "raise": "A bigger number gives that part more say: more weight on places helps folders with a poor name but well named photos.", "lower": "A smaller number gives that part less say: 0 leaves it out.", "when": "Change it when the review list shows the same kind of mistake again and again, and run a dry run before anything is linked with the new numbers.", "example": "With the default, the name decides 60 percent of the score, the length 20, the places 12 and the supplier 8."}, "vi": {"what": "Tên, số ngày, nhà cung cấp và các địa danh trong ảnh được tính bao nhiêu khi so một thư mục ảnh với một tour. Bốn số cộng lại bằng 1.", "raise": "Số lớn hơn thì phần đó có tiếng nói hơn: tăng phần địa danh giúp các thư mục đặt tên kém nhưng ảnh đặt tên tốt.", "lower": "Số nhỏ hơn thì phần đó ít ảnh hưởng hơn: 0 là bỏ hẳn.", "when": "Đổi khi danh sách duyệt lặp đi lặp lại cùng một kiểu sai, và chạy thử (dry run) trước khi có thư mục nào được gắn theo số mới.", "example": "Với mặc định, tên quyết định 60 phần trăm điểm, số ngày 20, địa danh 12 và nhà cung cấp 8."}}},
{"key": "cis.photos.match_places_full_share", "app": "cis", "area": "content", "label": "Photo folders: share of known places that counts in full", "description": "The share of a folder's photo place names that must be among the tour's places for the places part of the match score to count in full. A lower share counts in proportion. Folders with fewer than three named photos, and tours whose places are not known yet, get half of this part. Read by services/photos/folder_score.py through services/photos/policy.py.", "value_type": "numeric", "unit": "share", "min_value": 0.2, "max_value": 1, "allowed_values": null, "default_value": 0.6, "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "How many of the places named in a folder's photos must be on the tour before the places count fully in the score.", "raise": "Folders need more matching places for the same score, so a few more wait for a person.", "lower": "A few matching places are already enough, so nearby tours of one region score closer to each other.", "when": "Lower it if right folders miss the automatic limit because their photos show places the itinerary does not name; raise it if tours of the same region are mixed up.", "example": "With the default of 0.60, a folder of ten named places gets the full places part when six of them are on the tour."}, "vi": {"what": "Bao nhiêu phần địa danh trong ảnh của thư mục phải có trong tour thì phần địa danh mới được tính trọn điểm.", "raise": "Thư mục cần nhiều địa danh khớp hơn để có cùng điểm, nên thêm vài thư mục phải chờ người xem.", "lower": "Chỉ vài địa danh khớp là đủ, nên các tour cùng vùng có điểm gần nhau hơn.", "when": "Giảm nếu thư mục đúng không đạt mức tự động vì ảnh có địa danh mà lịch trình không nêu; tăng nếu các tour cùng vùng bị lẫn.", "example": "Với mặc định 0,60, một thư mục có mười địa danh được trọn phần này khi sáu địa danh nằm trong tour."}}}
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
         WHERE key IN ('cis.photos.match_auto_min', 'cis.photos.match_review_min', 'cis.photos.match_margin_min',
                       'cis.photos.match_code_name_min', 'cis.photos.match_weights',
                       'cis.photos.match_places_full_share')
           AND app = 'cis' AND area = 'content' AND value_type IN ('numeric', 'json') AND approval = 'single'
           AND enforced AND shared.setting_guide_complete(guide)) <> 6 THEN
        RAISE EXCEPTION 'migration 549: the six photo folder match settings are not the rows of this file';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('549', now(), 'AA-1414: six photo folder match settings (cis.photos.match_auto_min, match_review_min, '
                      'match_margin_min, match_code_name_min, match_weights, match_places_full_share)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
