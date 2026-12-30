-- Migration 586: AA-1490 (S328) — which imported rows are left out, as two settings (CIS 407; tech lead S279: a
-- threshold is a setting on Platform › Settings, never a code literal or an env var alone).
--
-- Why. An import now leaves out a row whose itinerary is missing or only a placeholder, and shows every other problem of a
-- row before Save. How short is too short, and which problems stop a row instead of only warning, is staff policy.
--
-- What:
--   1. Two rows in shared.setting_definition (seed block below, read by scripts/settings/gen_compiled_defaults.py into
--      shared/settings/compiled_defaults.json in this PR), app cis, area content, scope platform, single approval, no
--      evidence, no env override, enforced (services/ingestion/policy.py names the keys):
--        cis.content.upload.itinerary_min_words   int 0-500, default 25
--        cis.content.upload.blocking_checks       list of the ten row checks, default unavailable + period_past
--      Each row carries its plain label and its EN + VI operator guide (CIS 416 rule).
--   2. A post-check of the two rows, and register 586.
--
-- Behaviour on apply. None for running code: the compiled defaults ship in this PR. No data changes. DM-6.1: no personal
-- data. DM-7.1: no new table.
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): config rows INSERTed into an existing table and a
-- DO post-check. A settings seed ships with the code that reads it (the CIS 570 / 583 precedent), so no readiness raise.
-- Applied on Dev by Infra Migration Apply when every job table is idle (root ADR 0017a).
--
-- Number. Assigned at ship by tools/github/mig_number.py (root).
--
-- Locks. One INSERT ... ON CONFLICT of two rows. lock_timeout 5s. Idempotent, one transaction, self-registering.
--
-- Rollback (a NEW forward migration, after the readers are reverted): remove the two keys' value rows, then the keys.

BEGIN;
SET LOCAL lock_timeout = '5s';

DO $$
BEGIN
    IF to_regclass('shared.setting_definition') IS NULL THEN
        RAISE EXCEPTION 'migration 586: shared.setting_definition missing (apply 407 first)';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM information_schema.columns
                    WHERE table_schema = 'shared' AND table_name = 'setting_definition' AND column_name = 'guide') THEN
        RAISE EXCEPTION 'migration 586: shared.setting_definition.guide missing (apply 416 first)';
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
{"key": "cis.content.upload.itinerary_min_words", "app": "cis", "area": "content", "label": "Import tours: fewest words of an itinerary", "description": "The fewest words the itinerary of an imported row needs. A row below it (a placeholder sentence, one line) is not saved: the import lists it with its SKU as 'Needs an itinerary', before it is compared with any other tour. A row with an empty itinerary is never saved, whatever this value is; 0 or 1 leaves only that rule. Read once per file by services/ingestion/row_checks.py through services/ingestion/policy.py.", "value_type": "int", "unit": "words", "min_value": 0, "max_value": 500, "allowed_values": null, "default_value": 25, "scope_kind": "platform", "impact": "medium", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "How many words an itinerary needs before the row is saved as a tour.", "raise": "More short rows are left out and listed; a real half-day tour with a short text can be among them.", "lower": "More short rows are saved as tours; placeholder sentences can come in and wait in Duplicate Review as copies of each other.", "when": "Raise it when tours arrive with too little text to rewrite; lower it when complete short day tours are left out.", "example": "With the default of 25, a row that only says that the programme follows later is left out and listed, while a day tour described in two sentences is saved."}, "vi": {"what": "Lịch trình cần bao nhiêu từ thì dòng mới được lưu thành tour.", "raise": "Nhiều dòng ngắn hơn bị để lại và liệt kê ra; trong đó có thể có tour nửa ngày thật nhưng viết ngắn.", "lower": "Nhiều dòng ngắn hơn được lưu thành tour; câu giữ chỗ có thể lọt vào và nằm chờ ở Duyệt trùng như bản sao của nhau.", "when": "Tăng khi tour vào hệ thống có quá ít chữ để viết lại; giảm khi tour trong ngày viết ngắn nhưng đầy đủ bị để lại.", "example": "Với mặc định 25, dòng chỉ ghi rằng chương trình sẽ gửi sau bị để lại và liệt kê ra, còn tour trong ngày mô tả bằng hai câu thì được lưu."}}},
{"key": "cis.content.upload.blocking_checks", "app": "cis", "area": "content", "label": "Import tours: checks that stop a row", "description": "The row checks of an import that keep a row from being saved. A check in this list skips the row and says why; a check that is not in it only shows a warning and the row goes on. sku_format: not the format of new SKUs. sku_country: the SKU starts with another country. unavailable: the row says the tour is not available. period_past: every date of the period is past. net_price: net or agent price wording. contact: a contact or web link in a column travellers see. supplier_name: the supplier's own name in a text. web_scraps: leftovers of a web page. not_a_tour: the name reads like a hotel, a ticket or a transfer. elephant: elephant riding, or an elephant name with too short an itinerary. A cell longer than its database column always stops the row. Read once per file by services/ingestion/row_checks.py through services/ingestion/policy.py.", "value_type": "list", "unit": null, "min_value": null, "max_value": null, "allowed_values": ["sku_format", "sku_country", "unavailable", "period_past", "net_price", "contact", "supplier_name", "web_scraps", "not_a_tour", "elephant"], "default_value": ["unavailable", "period_past"], "scope_kind": "platform", "impact": "medium", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "Which problems keep an imported row out until the file is corrected; every other problem is only shown.", "raise": "Adding a check leaves more rows out: they are listed with the reason and must be corrected in the file and imported again.", "lower": "Removing a check saves those rows as tours; the problem is still shown before and after the save.", "when": "Add a check when its warnings are ignored and bad rows keep coming in; remove it when it stops tours that are fine.", "example": "With the default, a row marked temporarily unavailable is left out, while a row with a net price is saved and its price waits for a person."}, "vi": {"what": "Những lỗi nào giữ dòng nhập lại cho tới khi sửa tệp; các lỗi khác chỉ hiện cảnh báo.", "raise": "Thêm một kiểm tra thì nhiều dòng bị để lại hơn: chúng được liệt kê kèm lý do, phải sửa trong tệp rồi nhập lại.", "lower": "Bớt một kiểm tra thì các dòng đó được lưu thành tour; lỗi vẫn hiện trước và sau khi lưu.", "when": "Thêm khi cảnh báo bị bỏ qua và dòng lỗi vẫn vào hệ thống; bớt khi nó chặn cả những tour không có vấn đề.", "example": "Với mặc định, dòng ghi tạm ngưng phục vụ bị để lại, còn dòng có giá net vẫn được lưu và giá của nó chờ người xem."}}}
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
         WHERE key IN ('cis.content.upload.itinerary_min_words', 'cis.content.upload.blocking_checks')
           AND app = 'cis' AND approval = 'single' AND enforced
           AND shared.setting_guide_complete(guide)) <> 2 THEN
        RAISE EXCEPTION 'migration 586: the two import settings are not the rows of this file';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('586', now(), 'AA-1490: two settings of the import row checks (cis.content.upload.itinerary_min_words, '
                           'blocking_checks)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
