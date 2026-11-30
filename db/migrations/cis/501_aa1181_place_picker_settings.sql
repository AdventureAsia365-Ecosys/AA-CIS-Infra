-- Migration 501: AA-1181 (S299, slice c) — the catalog place picker of the hand-made tour editor: two settings of the
-- content workspace (/admin/content-workspace), read by services/content_workspace/policy.py place_picker().
--
-- Why. The day cards of a hand-made tour took places as typed text (AA-1148). They now offer the catalog places
-- (shared.destinations, through GET /admin/content-workspace/places), and a name that matches no catalog place is a
-- typed place, flagged in the editor and listed by the required list. How many places one search lists, and whether a
-- typed place is still allowed, are policy values (tech lead S279: never a code literal), so they are two keys an
-- administrator edits in Platform > Settings.
--
-- What:
--   1. Two rows in shared.setting_definition (seed block below, read by scripts/settings/gen_compiled_defaults.py into
--      shared/settings/compiled_defaults.json in this PR), app cis, area content, scope platform, impact low, single
--      approval, no evidence, no env override, enforced (services/content_workspace/policy.py names both keys):
--        cis.content.manual_tour.place_search_limit  int places, 5-50, default 20
--        cis.content.manual_tour.typed_places        bool, default true (typed places allowed, a hint only)
--      Their plain labels and EN + VI operator guides ship on the seed rows (CIS 416 rule).
--   2. Register 501.
--
-- Behaviour on apply. None for running code: no value row is seeded, and the reader serves the compiled defaults (20,
-- on) until an administrator approves another value. No data changes. DM-6.1: no personal data. DM-7.1: no new table.
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): config rows INSERTed into an existing table.
-- Applied on Dev by Infra Migration Apply when the job tables are idle (ADR 0017a). No readiness raise: the reader
-- serves the compiled defaults while the rows are missing, so the code of the same PR may deploy first.
--
-- Number. 501 = CIS main max (500) + 1 on 30/11/2026. If the owner main max + 1 differs at merge, renumber: git grep
-- '501_' and "'501'" (this file, compiled_defaults.json's _generated line, docs/implementation-notes/AA-1181.md,
-- services/content_workspace/policy.py).
--
-- Locks. One INSERT ... ON CONFLICT of two rows (the definition guard trigger allows the file's role, cis_owner).
-- lock_timeout 5s. Re-runnable: ON CONFLICT DO NOTHING keeps a row an earlier run wrote.
--
-- Rollback (a new forward migration, after the code is reverted): DELETE the keys' value rows first, then the keys.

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
{"key": "cis.content.manual_tour.place_search_limit", "app": "cis", "area": "content", "label": "Hand-made tour: places listed per search", "description": "The most catalog places one search of the place picker lists on a day card of a hand-made tour in the content workspace (/admin/content-workspace). The exact name comes first, then names that start with the search, then places of the tour's country. Read by services/content_workspace/policy.py.", "value_type": "int", "unit": "places", "min_value": 5, "max_value": 50, "allowed_values": null, "default_value": 20, "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "How many catalog places the place picker of a day card shows for one search.", "raise": "Higher: a short search such as \"ba\" still shows the place staff want, but the list under the day card gets long.", "lower": "Lower: a short, tidy list; staff type a few more letters to find a place with a common name.", "when": "Raise it if staff often cannot find a place without typing its whole name; lower it if the list is too long to scan on a phone.", "example": "With the default of 20: typing \"river\" shows at most 20 catalog places whose name contains \"river\"."}, "vi": {"what": "Ô chọn địa điểm của một thẻ ngày hiện tối đa bao nhiêu địa điểm trong danh mục cho một lần tìm.", "raise": "Cao hơn: tìm ngắn như \"ba\" vẫn thấy địa điểm cần chọn, nhưng danh sách dưới thẻ ngày dài hơn.", "lower": "Thấp hơn: danh sách ngắn gọn; nhân viên gõ thêm vài chữ để tìm địa điểm có tên phổ biến.", "when": "Tăng nếu nhân viên hay phải gõ đủ tên mới thấy địa điểm; giảm nếu danh sách quá dài để đọc trên điện thoại.", "example": "Với mặc định 20: gõ \"river\" hiện tối đa 20 địa điểm trong danh mục có chữ \"river\" trong tên."}}},
{"key": "cis.content.manual_tour.typed_places", "app": "cis", "area": "content", "label": "Hand-made tour: allow places outside the catalog", "description": "When on, staff may type a place on a day card of a hand-made tour that is not in the catalog: it is flagged on the card and listed as a hint in the required list, and the pipeline locates it later. When off, the editor offers catalog places only and a tour whose days hold a typed place cannot be published until each one is picked from the catalog. Read by services/content_workspace/policy.py.", "value_type": "bool", "unit": null, "min_value": null, "max_value": null, "allowed_values": null, "default_value": true, "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "Whether staff may type a place that is not in the catalog on a day card of a hand-made tour.", "raise": "Turn on: a tour can name a small place the catalog does not have yet; it is flagged and located by the pipeline later.", "lower": "Turn off: every place is picked from the catalog, so every place of the tour is on the map, but a place missing from the catalog blocks the publish until it is added.", "when": "Turn it off once the catalog covers the places AA sells; keep it on while suppliers often send places the catalog lacks.", "example": "With the default (on): staff type \"Quiet Bay\", the card shows it as typed and the required list adds a hint; the tour can still be published."}, "vi": {"what": "Nhân viên có được gõ một địa điểm không có trong danh mục vào thẻ ngày của tour tạo tay hay không.", "raise": "Bật: tour ghi được địa điểm nhỏ mà danh mục chưa có; địa điểm đó được đánh dấu và pipeline định vị sau.", "lower": "Tắt: mọi địa điểm phải chọn từ danh mục nên địa điểm nào cũng có trên bản đồ, nhưng địa điểm thiếu trong danh mục chặn xuất bản cho tới khi được thêm.", "when": "Tắt khi danh mục đã đủ các địa điểm AA bán; giữ bật khi nhà cung cấp hay gửi địa điểm danh mục chưa có.", "example": "Với mặc định (bật): nhân viên gõ \"Quiet Bay\", thẻ ngày ghi là địa điểm gõ tay và danh sách bắt buộc thêm một gợi ý; tour vẫn xuất bản được."}}}
]
$seed$::jsonb) AS s (key text, app text, area text, label text, description text, value_type text, unit text,
                      min_value numeric, max_value numeric, allowed_values jsonb, default_value jsonb, scope_kind text,
                      impact text, approval text, evidence_required boolean, env_override text, cache_s integer,
                      enforced boolean, guide jsonb)
ON CONFLICT (key) DO NOTHING;
-- settings-seed:end

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('501', now(), 'AA-1181: place picker settings of the hand-made tour editor (20 places per search, typed allowed)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
