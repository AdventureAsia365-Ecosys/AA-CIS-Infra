-- Migration 511: AA-1200 (S300, UI/UX audit M12a / TripPlanner F2) — the minimum match scores of the TripPlanner planner
-- search (English / default and Vietnamese), in the platform settings registry (CIS 407; tech lead S279: a policy value is a setting on Platform > Settings,
-- never a code literal or an env var alone).
--
-- Why. The planner search (/plan) is semantic: it embeds the visitor's words and ranks places by cosine distance, so it
-- always returns the nearest places, even for random letters ("zzqxw" showed "60 places match"). TripPlanner
-- (backend/browse/search.py) now drops places whose best similarity (1 - distance) is below this floor and shows a real
-- empty state when none is left.
--
-- What:
--   1. Two rows in shared.setting_definition (seed block below, read by scripts/settings/gen_compiled_defaults.py into
--      shared/settings/compiled_defaults.json in this PR), app tripplanner, area search, scope platform, impact low,
--      single approval, no evidence, no env override, enforced (read by AA-TripPlanner-Web through
--      catalog.v_app_settings_v1, CIS 415; its code default equals this seed, backend/tests/test_s279_settings.py):
--        tripplanner.search.min_similarity      numeric score, 0..0.9, default 0.35 (English and the default; 0 = none)
--        tripplanner.search.min_similarity_vi   numeric score, 0..0.9, default 0.30 (the Vietnamese planner)
--      Each seed row carries its plain label and its EN + VI operator guide (CIS 416 rule).
--      Defaults from Dev measurements on 01/12/2026 (Cohere Embed v4, the search_query input type, nearest places of
--      geo.tour_place):
--        English: 3 random-letter queries scored at most 0.278 (top 1); 5 real queries ("elephant sanctuary",
--          "sunrise trek", "street food", "temples", "kayaking") 0.437-0.494 (top 1), 0.376-0.438 (top 10).
--          0.35 sits between the two with a margin on both sides.
--        Vietnamese: 6 real queries ("chùa cổ", "ẩm thực đường phố", "leo núi", "biển đẹp", "chợ nổi", "làng nghề")
--          0.324-0.420 (top 1), 0.280-0.382 (top 10); 3 Vietnamese-looking random queries 0.260-0.329 (top 1). The two
--          overlap, so no floor separates them: 0.30 fails open on purpose (a real Vietnamese query never ends empty;
--          some random words still show places).
--   2. Register 511.
--
-- Behaviour on apply. None for running code: no value row is seeded; TripPlanner serves its code defaults (0.35, 0.30)
-- until the view lists the keys, then the defaults here until an administrator changes them.
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): a config row INSERTed into an existing table.
-- MIG-4: a migration-only PR, applied on Dev by Infra Migration Apply when the job tables are idle (ADR 0017a), then
-- the TripPlanner code PR (no readiness raise: the reader falls back to its code default). DM-6.1: no personal data.
-- DM-7.1: no new table.
--
-- Number. 511 = CIS main max (509) + 2 on 01/12/2026 (510 is AA-921's open PR). If the owner main max + 1 differs at
-- merge, renumber: git grep '511_' and "'511'" (this file, tests/integration/test_aa1200_migration_511.py,
-- tests/integration/test_aa1096_migration_414.py, tests/integration/test_aa1096_migration_415.py,
-- tests/unit/test_aa1096_tp_settings_seed.py and compiled_defaults.json; AA-TripPlanner-Web names CIS 511 in
-- backend/config.py, backend/shared/settings.py and backend/tests/test_s279_settings.py).
--
-- Locks. One INSERT of two rows (the definition guard trigger allows the file's role, cis_owner). lock_timeout 5s.
--
-- Rollback (a new forward migration, after the TripPlanner code PR is reverted): DELETE the key's value rows first,
-- then the key.

BEGIN;
SET LOCAL lock_timeout = '5s';

-- settings-seed:begin (scripts/settings/gen_compiled_defaults.py reads the JSON array of the dollar-quoted seed)
INSERT INTO shared.setting_definition
    (key, app, area, label, description, value_type, unit, min_value, max_value, allowed_values, default_value,
     scope_kind, impact, approval, evidence_required, env_override, cache_s, enforced, guide)
SELECT s.key, s.app, s.area, s.label, s.description, s.value_type, s.unit, s.min_value, s.max_value, s.allowed_values,
       s.default_value, s.scope_kind, s.impact, s.approval, s.evidence_required, s.env_override, s.cache_s, s.enforced,
       s.guide
  FROM jsonb_to_recordset($seed$
[
{"key": "tripplanner.search.min_similarity", "app": "tripplanner", "area": "search", "label": "TripPlanner: minimum match score for planner search (English)", "description": "The planner search on /plan ranks places by how close their text is to the visitor's words (semantic search, cosine similarity from 0 to 1). A place whose best score is below this value is not shown; when no place reaches it the planner says that nothing matched, keeps the words in the box and offers other searches, instead of showing the nearest but unrelated places. 0 shows every nearest place (no floor). Applies to the English planner and any language without its own key (Vietnamese: tripplanner.search.min_similarity_vi). Read by AA-TripPlanner-Web backend/browse/search.py through catalog.v_app_settings_v1.", "value_type": "numeric", "unit": "score", "min_value": 0, "max_value": 0.9, "allowed_values": null, "default_value": 0.35, "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true, "guide": {"en": {"what": "How close a place must be to the visitor's search words before the planner shows it. Scores run from 0 (unrelated) to 1 (the same meaning); real searches such as \"street food\" usually score clearly higher than random letters.", "raise": "Higher: fewer, closer results, but a real search with unusual words can end in \"nothing matched\".", "lower": "Lower: more searches show places, but random or unrelated words show unrelated places again (0 turns the floor off).", "when": "Raise it if visitors see unrelated places for nonsense or very specific words; lower it if real searches end in \"nothing matched\" (the search_no_match log lines list them).", "example": "With the default 0.35: \"zzqxw\" scores at most 0.28 anywhere, so the planner shows the empty state; \"street food\" scores above it in several places, so they show, best first."}, "vi": {"what": "Mức gần nhau tối thiểu giữa một địa điểm và từ khoá khách gõ để địa điểm đó hiện trong kết quả tìm kiếm của planner. Điểm chạy từ 0 (không liên quan) tới 1 (cùng nghĩa); tìm kiếm thật như \"street food\" thường có điểm cao hơn rõ so với chuỗi chữ ngẫu nhiên.", "raise": "Cao hơn: ít kết quả hơn và sát hơn, nhưng một tìm kiếm thật dùng từ lạ có thể ra \"không có kết quả\".", "lower": "Thấp hơn: nhiều tìm kiếm có kết quả hơn, nhưng chuỗi ngẫu nhiên hoặc từ không liên quan lại hiện các địa điểm không liên quan (0 là tắt ngưỡng).", "when": "Tăng nếu khách thấy địa điểm không liên quan khi gõ chuỗi vô nghĩa hoặc từ quá cụ thể; giảm nếu tìm kiếm thật ra \"không có kết quả\" (các dòng log search_no_match liệt kê chúng).", "example": "Với mặc định 0.35: \"zzqxw\" chỉ đạt tối đa 0.28 ở mọi nơi nên planner hiện trạng thái không có kết quả; \"street food\" vượt ngưỡng ở nhiều nơi nên các nơi đó hiện ra, nơi khớp nhất trước."}}},
{"key": "tripplanner.search.min_similarity_vi", "app": "tripplanner", "area": "search", "label": "TripPlanner: minimum match score for planner search (Vietnamese)", "description": "The same floor as tripplanner.search.min_similarity for the planner in Vietnamese (an agency planner with the vi locale). Vietnamese words score lower against the catalogue than English ones, so this floor is lower and fails open on purpose: some Vietnamese-looking random words still show places, and a real Vietnamese search never ends in \"nothing matched\". 0 shows every nearest place. Read by AA-TripPlanner-Web backend/browse/search.py through catalog.v_app_settings_v1.", "value_type": "numeric", "unit": "score", "min_value": 0, "max_value": 0.9, "allowed_values": null, "default_value": 0.3, "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true, "guide": {"en": {"what": "How close a place must be to the visitor's search words before the Vietnamese planner shows it. Vietnamese words score lower than English ones (real searches 0.32-0.42 at the top on Dev), so this floor is lower than the English one.", "raise": "Higher: fewer unrelated places for random Vietnamese-looking words, but real Vietnamese searches start to end in \"nothing matched\" (one measured at 0.324).", "lower": "Lower: every real Vietnamese search keeps its places, and more random words show places too (0 turns the floor off).", "when": "Raise it only if new measurements show real Vietnamese searches scoring clearly higher; lower it if real Vietnamese searches end in \"nothing matched\" (search_no_match log lines).", "example": "With the default 0.30: \"biển đẹp\" (best 0.324) shows its places; \"thoăng quơn bịt\" (best 0.26) shows the empty state; \"xươm phịch ngoẳ\" (best 0.33) still shows places, by design."}, "vi": {"what": "Mức gần nhau tối thiểu giữa một địa điểm và từ khoá khách gõ để planner tiếng Việt hiện địa điểm đó. Từ tiếng Việt có điểm thấp hơn tiếng Anh (tìm kiếm thật đạt 0.32-0.42 ở kết quả đầu trên Dev), nên ngưỡng này thấp hơn ngưỡng tiếng Anh.", "raise": "Cao hơn: chuỗi ngẫu nhiên trông như tiếng Việt ít ra địa điểm không liên quan hơn, nhưng tìm kiếm tiếng Việt thật bắt đầu ra \"không có kết quả\" (một tìm kiếm đo được 0.324).", "lower": "Thấp hơn: mọi tìm kiếm tiếng Việt thật đều giữ kết quả, và nhiều chuỗi ngẫu nhiên cũng ra địa điểm hơn (0 là tắt ngưỡng).", "when": "Chỉ tăng khi đo lại thấy tìm kiếm tiếng Việt thật có điểm cao hơn rõ; giảm nếu tìm kiếm tiếng Việt thật ra \"không có kết quả\" (các dòng log search_no_match).", "example": "Với mặc định 0.30: \"biển đẹp\" (cao nhất 0.324) hiện các địa điểm; \"thoăng quơn bịt\" (cao nhất 0.26) hiện trạng thái không có kết quả; \"xươm phịch ngoẳ\" (cao nhất 0.33) vẫn ra địa điểm, đúng thiết kế."}}}
]
$seed$::jsonb) AS s (key text, app text, area text, label text, description text, value_type text, unit text,
                      min_value numeric, max_value numeric, allowed_values jsonb, default_value jsonb, scope_kind text,
                      impact text, approval text, evidence_required boolean, env_override text, cache_s integer,
                      enforced boolean, guide jsonb)
ON CONFLICT (key) DO NOTHING;
-- settings-seed:end

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('511', now(), 'AA-1200: TripPlanner planner search minimum match scores (tripplanner.search.min_similarity, _vi)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
