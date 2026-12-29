-- Migration 583: AA-1488 (S327) — the three word shares of the import's same-tour check as settings (CIS 407; tech lead
-- S279: a threshold is a setting on Platform › Settings, never a code literal or an env var alone).
--
-- Why. Since AA-1488 the itinerary share alone decides whether an imported row waits in Duplicate Review. Too low floods
-- the content staff with decisions, too high makes a second live tour, and the value was a literal of
-- services/ingestion/near_duplicate.py, so staff could not tune it without a deploy.
--
-- What:
--   1. Three rows in shared.setting_definition (seed block below, read by scripts/settings/gen_compiled_defaults.py into
--      shared/settings/compiled_defaults.json in this PR), app cis, area content, scope platform, single approval, no
--      evidence, no env override, enforced (services/ingestion/policy.py names the keys), with the values of the code
--      until now:
--        cis.content.upload.near_duplicate_itinerary_min   numeric 0.5-1, default 0.9
--        cis.content.upload.near_duplicate_name_min        numeric 0.5-1, default 0.8
--        cis.content.upload.variant_name_min               numeric 0.3-1, default 0.6
--      Each row carries its plain label and its EN + VI operator guide (CIS 416 rule).
--   2. A post-check of the three rows, and register 583.
--
-- Behaviour on apply. None for running code: the compiled defaults ship in this PR. No data changes. DM-6.1: no personal
-- data. DM-7.1: no new table.
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): config rows INSERTed into an existing table and a
-- DO post-check. A settings seed ships with the code that reads it (the CIS 568 / 570 precedent), so no readiness raise.
-- Applied on Dev by Infra Migration Apply when every job table is idle (root ADR 0017a).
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
        RAISE EXCEPTION 'migration 583: shared.setting_definition missing (apply 407 first)';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM information_schema.columns
                    WHERE table_schema = 'shared' AND table_name = 'setting_definition' AND column_name = 'guide') THEN
        RAISE EXCEPTION 'migration 583: shared.setting_definition.guide missing (apply 416 first)';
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
{"key": "cis.content.upload.near_duplicate_itinerary_min", "app": "cis", "area": "content", "label": "Import tours: same itinerary from this share", "description": "The share of common itinerary words (0.5 to 1) from which a row of an imported file waits in Duplicate Review as the tour it resembles, whatever its name, provider or number of days. It is compared with the tours of the same country and with the other rows of the file. Below it the row is saved as a new tour. A row with the name of an existing tour waits in Duplicate Review whatever this value is. Read once per file by services/ingestion/near_duplicate.py through services/ingestion/policy.py.", "value_type": "numeric", "unit": "share", "min_value": 0.5, "max_value": 1, "allowed_values": null, "default_value": 0.9, "scope_kind": "platform", "impact": "medium", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "How much of the itinerary wording two tours must share before an imported row waits for a person to decide in Duplicate Review.", "raise": "Fewer rows wait for a decision; a tour whose itinerary was lightly reworded can be saved as a second live tour.", "lower": "More rows wait for a decision, some of them only because two tours visit the same places.", "when": "Raise it when Duplicate Review fills with tours that are clearly different; lower it when the same tour is saved twice under two names.", "example": "With the default of 0.9, a renamed tour with one word added to its itinerary waits for a decision, while two different walks in one region are both saved."}, "vi": {"what": "Hai tour phải trùng bao nhiêu phần chữ trong lịch trình thì dòng nhập vào mới chờ người quyết định ở Duyệt trùng.", "raise": "Ít dòng phải chờ hơn; một tour chỉ sửa nhẹ lịch trình có thể được lưu thành tour thứ hai đang bán.", "lower": "Nhiều dòng phải chờ hơn, có dòng chỉ vì hai tour đi cùng những địa điểm.", "when": "Tăng khi Duyệt trùng đầy những tour rõ ràng khác nhau; giảm khi cùng một tour bị lưu hai lần dưới hai tên.", "example": "Với mặc định 0,9, tour đổi tên và thêm một chữ vào lịch trình sẽ chờ quyết định, còn hai chuyến đi bộ khác nhau trong cùng vùng đều được lưu."}}},
{"key": "cis.content.upload.near_duplicate_name_min", "app": "cis", "area": "content", "label": "Import tours: same name from this share", "description": "For a row that waits in Duplicate Review because of its itinerary: the share of common name words (0.5 to 1) from which the preview calls it the same tour instead of only the same itinerary. The provider must be the same and the number of days must not differ. It changes the reason and the message a person reads, and which tour is shown when several match; it never decides whether the row waits. Read once per file by services/ingestion/near_duplicate.py through services/ingestion/policy.py.", "value_type": "numeric", "unit": "share", "min_value": 0.5, "max_value": 1, "allowed_values": null, "default_value": 0.8, "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "How alike the names must be for the import preview to say 'the same tour' instead of 'the same itinerary'.", "raise": "More waiting rows are described as only the same itinerary, under another name.", "lower": "More waiting rows are described as the same tour, although the names differ.", "when": "Change it only when the reason shown on the preview misleads the content staff.", "example": "With the default of 0.8, a name that differs only in capitals or a stray character still reads as the same tour."}, "vi": {"what": "Tên phải giống nhau đến mức nào thì bản xem trước ghi là 'cùng tour' thay vì 'cùng lịch trình'.", "raise": "Nhiều dòng đang chờ hơn được mô tả là chỉ cùng lịch trình, tên khác.", "lower": "Nhiều dòng đang chờ hơn được mô tả là cùng tour, dù tên khác nhau.", "when": "Chỉ đổi khi lý do hiện trên bản xem trước làm nhân viên content hiểu nhầm.", "example": "Với mặc định 0,8, tên chỉ khác chữ hoa hoặc một ký tự thừa vẫn được coi là cùng tour."}}},
{"key": "cis.content.upload.variant_name_min", "app": "cis", "area": "content", "label": "Import tours: variant note from this share", "description": "The share of common name words (0.3 to 1) from which a new tour carries the note that it may be a variant of a tour of the same provider and country with another itinerary. The row is saved as a new tour either way; only the note on the preview changes. Read once per file by services/ingestion/near_duplicate.py through services/ingestion/policy.py.", "value_type": "numeric", "unit": "share", "min_value": 0.3, "max_value": 1, "allowed_values": null, "default_value": 0.6, "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "How alike the names must be before the import preview notes that a new tour may be a variant of an existing one.", "raise": "Fewer new tours carry the note; a shorter or longer version of a tour may be saved without a remark.", "lower": "More new tours carry the note, some of them for unrelated tours with a few common words.", "when": "Raise it when the notes are mostly noise; lower it when versions of one tour go unnoticed.", "example": "With the default of 0.6, the 6-day and the 10-day version of a tour with the same name are both saved, and the second one carries the note."}, "vi": {"what": "Tên phải giống nhau đến mức nào thì bản xem trước ghi chú rằng tour mới có thể là một biến thể của tour đã có.", "raise": "Ít tour mới có ghi chú hơn; bản ngắn hơn hoặc dài hơn của một tour có thể được lưu mà không có lời nhắc.", "lower": "Nhiều tour mới có ghi chú hơn, có ghi chú cho tour không liên quan chỉ trùng vài chữ.", "when": "Tăng khi ghi chú phần lớn là thừa; giảm khi các phiên bản của một tour bị bỏ sót.", "example": "Với mặc định 0,6, bản 6 ngày và bản 10 ngày của tour cùng tên đều được lưu, và bản thứ hai có ghi chú."}}}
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
         WHERE key IN ('cis.content.upload.near_duplicate_itinerary_min', 'cis.content.upload.near_duplicate_name_min',
                       'cis.content.upload.variant_name_min')
           AND app = 'cis' AND approval = 'single' AND enforced
           AND shared.setting_guide_complete(guide)) <> 3 THEN
        RAISE EXCEPTION 'migration 583: the three same-tour shares are not the rows of this file';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('583', now(), 'AA-1488: three settings of the import same-tour check (cis.content.upload.near_duplicate_'
                      'itinerary_min, near_duplicate_name_min, variant_name_min)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
