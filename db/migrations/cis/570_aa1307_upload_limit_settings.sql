-- Migration 570: AA-1307 (S322) — the three limits of Import tours as settings (CIS 407; tech lead S279: a limit is a
-- setting on Platform › Settings, never a code literal or an env var alone).
--
-- Why. The import page carried 50 MB per file, 50 tours at first and 1 to 500 tours per file as literals, and the API
-- enforced none of them.
--
-- What:
--   1. Three rows in shared.setting_definition (seed block below, read by scripts/settings/gen_compiled_defaults.py into
--      shared/settings/compiled_defaults.json in this PR), app cis, area content, scope platform, single approval, no
--      evidence, no env override, enforced (services/ingestion/policy.py names the keys), with today's values:
--        cis.content.upload.max_file_mb     int 1-100, default 50
--        cis.content.upload.default_tours   int 1-1000, default 50
--        cis.content.upload.max_tours       int 1-1000, default 500
--      Each row carries its plain label and its EN + VI operator guide (CIS 416 rule).
--   2. A post-check of the three rows, and register 570.
--
-- Behaviour on apply. None for running code: the compiled defaults ship in this PR. No data changes. DM-6.1: no personal
-- data. DM-7.1: no new table.
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): config rows INSERTed into an existing table and a
-- DO post-check. A settings seed ships with the code that reads it (the CIS 559 / 561 / 568 precedent), so no readiness
-- raise. Applied on Dev by Infra Migration Apply when every job table is idle (root ADR 0017a).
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
        RAISE EXCEPTION 'migration 570: shared.setting_definition missing (apply 407 first)';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM information_schema.columns
                    WHERE table_schema = 'shared' AND table_name = 'setting_definition' AND column_name = 'guide') THEN
        RAISE EXCEPTION 'migration 570: shared.setting_definition.guide missing (apply 416 first)';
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
{"key": "cis.content.upload.max_file_mb", "app": "cis", "area": "content", "label": "Import tours: largest file", "description": "The largest Excel file, in MB, that Import tours takes. The page checks it before the upload and the API checks the stored file before it reads it, for the preview and for the save (413). Read by services/ingestion/upload_limits.py.", "value_type": "int", "unit": "MB", "min_value": 1, "max_value": 100, "allowed_values": null, "default_value": 50, "scope_kind": "platform", "impact": "medium", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "The largest Excel file a person may import, in MB.", "raise": "Larger files are taken; reading one takes longer and uses more memory of the CIS service.", "lower": "Large files are refused with a message that names the limit; people split the file.", "when": "Raise it when a real supplier file is refused and cannot be split; lower it if large files slow the service down.", "example": "With the default of 50, a file of 62 MB is refused before it is read; with 80 it is imported."}, "vi": {"what": "Tệp Excel lớn nhất mà một người được nhập, tính bằng MB.", "raise": "Nhận tệp lớn hơn; đọc lâu hơn và dùng nhiều bộ nhớ của dịch vụ CIS hơn.", "lower": "Tệp lớn bị từ chối kèm thông báo nêu rõ giới hạn; người dùng phải tách tệp.", "when": "Tăng khi một tệp thật của nhà cung cấp bị từ chối mà không tách được; giảm nếu tệp lớn làm dịch vụ chậm.", "example": "Với mặc định 50, tệp 62 MB bị từ chối trước khi đọc; với 80 thì tệp đó được nhập."}}},
{"key": "cis.content.upload.default_tours", "app": "cis", "area": "content", "label": "Import tours: tours checked per file at first", "description": "The number of tours per file the Import tours page fills in for the preview; the person may change it up to cis.content.upload.max_tours. It sets how many tours the preview checks, not how many are saved: a save always takes every tour of the chosen tabs. Read by services/ingestion/upload_limits.py.", "value_type": "int", "unit": "tours", "min_value": 1, "max_value": 1000, "allowed_values": null, "default_value": 50, "scope_kind": "platform", "impact": "medium", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "How many tours of each file the preview checks when a person does not change the number.", "raise": "More tours are checked at once; the preview of a long file takes longer.", "lower": "The preview is faster but checks fewer tours; the page says how many tours it did not check.", "when": "Change it when most files hold clearly more or fewer tours than the number.", "example": "With the default of 50, a file of 80 tours shows the first 50 in the preview; saving still imports all 80."}, "vi": {"what": "Số tour của mỗi tệp mà bản xem trước kiểm khi người dùng không đổi con số.", "raise": "Kiểm nhiều tour hơn một lúc; bản xem trước của tệp dài chạy lâu hơn.", "lower": "Bản xem trước nhanh hơn nhưng kiểm ít tour hơn; trang nói rõ còn bao nhiêu tour chưa kiểm.", "when": "Đổi khi phần lớn tệp có số tour nhiều hơn hoặc ít hơn hẳn con số này.", "example": "Với mặc định 50, tệp 80 tour hiện 50 tour đầu trong bản xem trước; khi lưu vẫn nhập đủ 80."}}},
{"key": "cis.content.upload.max_tours", "app": "cis", "area": "content", "label": "Import tours: most tours per file", "description": "The highest number of tours a person may ask for per file in Import tours, and the most tours one file may save. The API refuses a higher number and a save of a file with more tours (422). A lower value than cis.content.upload.default_tours also lowers the number the page fills in. Read by services/ingestion/upload_limits.py.", "value_type": "int", "unit": "tours", "min_value": 1, "max_value": 1000, "allowed_values": null, "default_value": 500, "scope_kind": "platform", "impact": "medium", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "The most tours one file may bring in with one import.", "raise": "Longer files are saved in one go; a very long one can outlast the time the page waits for an answer.", "lower": "Shorter files only: a longer file is refused before anything is saved, and people choose fewer tabs or split it.", "when": "Raise it when a real file is refused and cannot be split; lower it if long imports time out.", "example": "With the default of 500, a file of 620 tours is refused and nothing is saved; with 700 it is imported."}, "vi": {"what": "Số tour nhiều nhất một tệp được đưa vào trong một lần nhập.", "raise": "Tệp dài hơn được lưu trong một lần; tệp quá dài có thể vượt thời gian trang chờ trả lời.", "lower": "Chỉ nhận tệp ngắn hơn: tệp dài hơn bị từ chối trước khi lưu gì, người dùng chọn ít trang tính hơn hoặc tách tệp.", "when": "Tăng khi một tệp thật bị từ chối mà không tách được; giảm nếu lần nhập dài bị quá thời gian.", "example": "Với mặc định 500, tệp 620 tour bị từ chối và không lưu gì; với 700 thì tệp đó được nhập."}}}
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
         WHERE key IN ('cis.content.upload.max_file_mb', 'cis.content.upload.default_tours', 'cis.content.upload.max_tours')
           AND app = 'cis' AND approval = 'single' AND enforced
           AND shared.setting_guide_complete(guide)) <> 3 THEN
        RAISE EXCEPTION 'migration 570: the three import limits are not the rows of this file';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('570', now(), 'AA-1307: three settings of Import tours (cis.content.upload.max_file_mb, '
                      'cis.content.upload.default_tours, cis.content.upload.max_tours)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
