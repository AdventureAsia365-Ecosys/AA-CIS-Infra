-- Migration 568: AA-1482 (S322) — the tour SKU format, its year and the place codes staff confirmed, as settings (CIS
-- 407; tech lead S279: a policy value is a setting on Platform › Settings, never a code literal or an env var alone).
--
-- Why. The business owner set a new tour SKU rule on 24/12/2026: CC-AAA-YYNNN from 12/2026. The code of this PR works out
-- each live tour's new SKU as a dry run; the pattern, the year and the codes it may not find itself are staff data.
--
-- What:
--   1. Three rows in shared.setting_definition (seed block below, read by scripts/settings/gen_compiled_defaults.py into
--      shared/settings/compiled_defaults.json in this PR), app cis, area content, scope platform, maker_checker, no env
--      override, enforced:
--        cis.content.sku.format       json {"pattern": "CC-AAA-YYNNN"}
--        cis.content.sku.year         int 20-99, default 26
--        cis.content.sku.place_codes  json [{country, place, code}], default Bangkok (the business owner's own example)
--      Each row carries its plain label and its EN + VI operator guide (CIS 416 rule).
--   2. A post-check of the three rows, and register 568.
--
-- Behaviour on apply. None for running code: the compiled defaults ship in this PR. No data changes. DM-6.1: no personal
-- data. DM-7.1: no new table.
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): config rows INSERTed into an existing table and a
-- DO post-check. A settings seed ships with the code that reads it (the CIS 559 / 561 precedent). Applied on Dev by Infra
-- Migration Apply when every job table is idle (root ADR 0017a).
--
-- Number. Assigned at ship by tools/github/mig_number.py (root).
--
-- Locks. One INSERT ... ON CONFLICT of three rows. lock_timeout 5s. Idempotent, one transaction, self-registering.
--
-- Rollback (a NEW forward migration, after the readers are reverted): remove the three keys' value rows, then the keys.

BEGIN;
SET LOCAL lock_timeout = '5s';

DO $$
BEGIN
    IF to_regclass('shared.setting_definition') IS NULL THEN
        RAISE EXCEPTION 'migration 568: shared.setting_definition missing (apply 407 first)';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM information_schema.columns
                    WHERE table_schema = 'shared' AND table_name = 'setting_definition' AND column_name = 'guide') THEN
        RAISE EXCEPTION 'migration 568: shared.setting_definition.guide missing (apply 416 first)';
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
{"key": "cis.content.sku.format", "app": "cis", "area": "content", "label": "Tour SKU: format of a new SKU", "description": "How a new tour SKU is built: CC the country of the first-day place, AAA its Amadeus code, YY the year, N the trip order. The four parts keep this order; the separators and the number of N (2 to 5) can change. An older SKU stays valid and keeps naming its tour. Read by services/content_workspace/sku_format.py for the dry run of the new SKUs and to decide when an old SKU is kept as an alias.", "value_type": "json", "unit": null, "min_value": null, "max_value": null, "allowed_values": null, "default_value": {"pattern": "CC-AAA-YYNNN"}, "scope_kind": "platform", "impact": "medium", "approval": "maker_checker", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "The shape of a new tour SKU: country, code of the first-day place, year, trip number.", "raise": "More N: the trip number has more digits, so more trips fit under one place and year; every SKU gets longer.", "lower": "Fewer N: shorter SKUs, but an old trip number with more digits no longer fits and a person must decide that tour.", "when": "Change it only when the business owner changes the SKU rule, and run the dry run of the new SKUs again afterwards.", "example": "With the default CC-AAA-YYNNN, trip 28 from Bangkok in Thailand collected in 2026 is TH-BKK-26028."}, "vi": {"what": "Dạng của một SKU tour mới: nước, mã của điểm ngày đầu, năm, số thứ tự tour.", "raise": "Nhiều N hơn: số thứ tự có nhiều chữ số hơn nên chứa được nhiều tour hơn cho một nơi trong một năm; mọi SKU dài hơn.", "lower": "Ít N hơn: SKU ngắn hơn, nhưng số thứ tự cũ có nhiều chữ số hơn thì không vừa và tour đó phải có người quyết định.", "when": "Chỉ đổi khi chủ doanh nghiệp đổi quy tắc SKU, rồi chạy lại bản chạy thử của SKU mới.", "example": "Với mặc định CC-AAA-YYNNN, tour số 28 đi từ Bangkok, Thái Lan, thu thập năm 2026 là TH-BKK-26028."}}},
{"key": "cis.content.sku.year", "app": "cis", "area": "content", "label": "Tour SKU: year in a new SKU", "description": "The two-digit year every new tour SKU carries (the year the trip was collected; the business owner set 26 for every trip on 24/12/2026). Read by services/content_workspace/sku_format.py for the dry run of the new SKUs. SKUs already given do not change.", "value_type": "int", "unit": "year", "min_value": 20, "max_value": 99, "allowed_values": null, "default_value": 26, "scope_kind": "platform", "impact": "medium", "approval": "maker_checker", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "The two digits of the year inside a new tour SKU.", "raise": "A later year: SKUs proposed from now on carry it; SKUs already given stay as they are.", "lower": "An earlier year: the same, with the earlier year; it can bring back numbers that are already used.", "when": "Change it when the business owner says that newly collected trips belong to a new year, then run the dry run again.", "example": "With the default of 26, a new SKU for Thailand, Bangkok, trip 1 is TH-BKK-26001; with 27 it is TH-BKK-27001."}, "vi": {"what": "Hai chữ số năm nằm trong SKU tour mới.", "raise": "Năm sau: SKU đề xuất từ bây giờ mang năm đó; SKU đã cấp giữ nguyên.", "lower": "Năm trước: tương tự với năm trước đó; có thể tạo lại số đã dùng.", "when": "Đổi khi chủ doanh nghiệp nói các tour mới thu thập thuộc năm mới, rồi chạy lại bản chạy thử.", "example": "Với mặc định 26, SKU mới cho Thái Lan, Bangkok, tour số 1 là TH-BKK-26001; với 27 là TH-BKK-27001."}}},
{"key": "cis.content.sku.place_codes", "app": "cis", "area": "content", "label": "Tour SKU: Amadeus codes confirmed by staff", "description": "The Amadeus code of a first-day place, as staff confirmed it: a list of country (two letters), place (the name CIS uses) and code (three letters). It wins over the public airport list (services/content_workspace/airport_codes.csv), which is used only when a place has exactly one airport of its own name or city. A place in neither stays undecided. Read by services/content_workspace/sku_places.py for the dry run of the new SKUs.", "value_type": "json", "unit": null, "min_value": null, "max_value": null, "allowed_values": null, "default_value": [{"country": "TH", "place": "Bangkok", "code": "BKK"}], "scope_kind": "platform", "impact": "medium", "approval": "maker_checker", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "Which three-letter Amadeus code a first-day place has, when the airport list has none, has two, or has another one than the old SKUs.", "raise": "More entries: more tours get a proposed SKU instead of waiting for a person; a wrong entry gives every tour from that place a wrong SKU.", "lower": "Fewer entries: more tours wait on the list New format with the reason that the place has no single code.", "when": "Add an entry after checking the code in Amadeus, then run the dry run again. Use the place name shown on the list New format.", "example": "Bangkok has two airports, so the list alone cannot decide; the entry TH, Bangkok, BKK gives its tours TH-BKK."}, "vi": {"what": "Mã Amadeus ba chữ cái của một điểm ngày đầu, khi danh sách sân bay không có mã, có hai mã, hoặc có mã khác với SKU cũ.", "raise": "Nhiều dòng hơn: nhiều tour có SKU đề xuất hơn thay vì chờ người; một dòng sai làm mọi tour từ nơi đó mang SKU sai.", "lower": "Ít dòng hơn: nhiều tour chờ ở danh sách Định dạng mới với lý do nơi đó chưa có một mã duy nhất.", "when": "Thêm một dòng sau khi kiểm mã trong Amadeus, rồi chạy lại bản chạy thử. Dùng đúng tên nơi hiện trên danh sách Định dạng mới.", "example": "Bangkok có hai sân bay nên danh sách không tự quyết được; dòng TH, Bangkok, BKK cho các tour ở đó mã TH-BKK."}}}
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
         WHERE key IN ('cis.content.sku.format', 'cis.content.sku.year', 'cis.content.sku.place_codes')
           AND app = 'cis' AND approval = 'maker_checker' AND enforced
           AND shared.setting_guide_complete(guide)) <> 3 THEN
        RAISE EXCEPTION 'migration 568: the three tour SKU settings are not the rows of this file';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('568', now(), 'AA-1482: three settings of the tour SKU format (cis.content.sku.format, cis.content.sku.year, '
                           'cis.content.sku.place_codes)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
