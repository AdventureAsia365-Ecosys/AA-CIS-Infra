-- Migration 544: AA-1413 follow-up (S313, live: the CIS worker was OOM-killed twice, exit 137, while photo_sync walked
-- the Laos source of 2,070 photos, files up to 32.6 MB) — the two memory bounds of a photo download, seeded in the
-- platform settings registry (CIS 407; tech lead S279: every threshold is a setting on Platform › Settings, never a
-- code literal).
--
-- Why. A camera JPEG with an embedded preview opens in Pillow as format MPO, which the reduced JPEG decode skipped:
-- one 8000x6000 file took ~600 MB while its renditions were cut, and two sources sync at once on a 1 GB task. The code
-- PR streams each download to a temporary file, decodes every JPEG-family file at a reduced scale and shrinks any
-- other large decode once. Two numbers bound what is left; each is a setting:
--
-- What:
--   1. Two rows in shared.setting_definition (seed block below, read by scripts/settings/gen_compiled_defaults.py into
--      shared/settings/compiled_defaults.json in this PR), app cis, area content, scope platform, single approval, no
--      evidence, no env override, enforced (services/photos/policy.py names the keys, the settings-lint reader check):
--        cis.photos.sync_max_file_mb        int 1-500, default 40 (MiB; a larger photo file is not downloaded: counted
--                                           as too_large on the Sources page, no row; 40 is the ceiling the code had)
--        cis.photos.sync_decode_budget_mb   int 32-2048, default 256 (MiB of image memory the worker decodes at once
--                                           across every photo_sync job, each file's cost estimated from its header;
--                                           a file whose cost is at least the budget is decoded alone)
--      Each seed row carries its plain label and its EN + VI operator guide (CIS 416 rule).
--   2. A post-check of the two rows, and register 544.
--
-- Behaviour on apply. None for running code: the readers ship with this file in the code PR and serve the compiled
-- defaults (40, 256) until the rows exist; an administrator's value applies once the rows are here. No data changes.
-- DM-6.1: no personal data. DM-7.1: no new table.
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): config rows INSERTed into an existing table
-- and a DO post-check, which the expand lint of AA-CIS-Infra db/run_migration.py refuses. Applied on Dev by Infra
-- Migration Apply when every job table is idle (root ADR 0017a). Shipped WITH its readers in the code PR (CIS 458 /
-- 539 / 540 / 542 pattern of a settings seed: the readers fall back to the compiled defaults, so no readiness raise).
--
-- Number. 544 on 15/12/2026: CIS main max is 543 (AA-1410). If the owner main max + 1 differs at merge, renumber:
-- git grep '544_' and "'544'" (this file, compiled_defaults.json's _generated line, api/core/readiness.py,
-- docs/implementation-notes/AA-1413-memory.md, tests/integration/test_aa1413_migration_544.py).
--
-- Locks. One INSERT ... ON CONFLICT of two rows (the definition guard trigger allows the file's role, cis_owner).
-- lock_timeout 5s. Idempotent, one transaction, self-registering.
--
-- Rollback (a NEW forward migration, after the readers are reverted): remove the two keys' value rows, then the keys.

BEGIN;
SET LOCAL lock_timeout = '5s';

DO $$
BEGIN
    IF to_regclass('shared.setting_definition') IS NULL THEN
        RAISE EXCEPTION 'migration 544: shared.setting_definition missing (apply 407 first)';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM information_schema.columns
                    WHERE table_schema = 'shared' AND table_name = 'setting_definition' AND column_name = 'guide') THEN
        RAISE EXCEPTION 'migration 544: shared.setting_definition.guide missing (apply 416 first)';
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
{"key": "cis.photos.sync_max_file_mb", "app": "cis", "area": "content", "label": "Photo sync: largest photo file copied", "description": "The largest photo file (in MiB) the photo_sync job copies from Drive. A larger file is not downloaded: it gets no photo row, is counted as too_large in the source's counts on Content > Photos > Sources, and is looked at again on every run, so raising this value brings it in on the next sync. The size Drive reports is checked before the download and the bytes actually received during it. Read by services/photos/sync.py through services/photos/policy.py.", "value_type": "int", "unit": "MiB", "min_value": 1, "max_value": 500, "allowed_values": null, "default_value": 40, "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "The biggest photo file the nightly sync copies from Drive.", "raise": "Very large photo files (scans, panoramas, uncompressed exports) are copied too; each one takes longer to download and store.", "lower": "Very large files are left in Drive and listed as too large on the Sources page; nothing else changes.", "when": "Raise it when the Sources page lists too-large files that the team needs; lower it if huge files slow the night run down.", "example": "With the default of 40, a 33 MB camera photo is copied and a 60 MB panorama is listed as too large."}, "vi": {"what": "File ảnh lớn nhất mà lượt đồng bộ ban đêm chép từ Drive.", "raise": "File ảnh rất lớn (bản quét, ảnh toàn cảnh, bản xuất không nén) cũng được chép; mỗi file tải và lưu lâu hơn.", "lower": "File rất lớn được để lại trên Drive và hiện là quá lớn trên trang Sources; ngoài ra không đổi gì.", "when": "Tăng khi trang Sources liệt kê file quá lớn mà nhóm cần; giảm nếu file khổng lồ làm lượt ban đêm chậm.", "example": "Với mặc định 40, một ảnh máy ảnh 33 MB được chép, còn một ảnh toàn cảnh 60 MB hiện là quá lớn."}}},
{"key": "cis.photos.sync_decode_budget_mb", "app": "cis", "area": "content", "label": "Photo sync: image memory used at once", "description": "How much memory (in MiB) the job worker may spend at the same time opening photos to cut their web sizes, across every photo_sync job running at once. Each file's need is estimated from its header before it is opened (a camera JPEG is opened at a reduced scale and needs little; a large PNG, TIFF or HEIC is opened at full size). A file waits until its need fits next to the files already being opened, and a file that needs at least this much is opened alone. The worker task has 1 GB in total, shared with everything else it runs. Read by services/photos/sync.py through services/photos/policy.py.", "value_type": "int", "unit": "MiB", "min_value": 32, "max_value": 2048, "allowed_values": null, "default_value": 256, "scope_kind": "platform", "impact": "medium", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "How much memory the photo sync may use at once to open photos, across all folders being synced.", "raise": "Several large photos are processed side by side, so the night run is a little faster; the job worker can run out of memory and stop.", "lower": "Large photos are processed one after another; the night run takes a little longer and the worker stays well inside its memory.", "when": "Lower it if the job worker is stopped for lack of memory during a photo sync; raise it only after the worker has been given more memory.", "example": "With the default of 256, about ten camera photos can be opened at once, while a 48-megapixel PNG is opened on its own."}, "vi": {"what": "Lượt đồng bộ ảnh được dùng bao nhiêu bộ nhớ cùng lúc để mở ảnh, tính trên mọi thư mục đang đồng bộ.", "raise": "Nhiều ảnh lớn được xử lý song song nên lượt ban đêm nhanh hơn một chút; máy chạy job có thể hết bộ nhớ và dừng.", "lower": "Ảnh lớn được xử lý lần lượt; lượt ban đêm lâu hơn một chút và máy chạy job luôn đủ bộ nhớ.", "when": "Giảm nếu máy chạy job bị dừng vì thiếu bộ nhớ khi đồng bộ ảnh; chỉ tăng sau khi máy đã được cấp thêm bộ nhớ.", "example": "Với mặc định 256, khoảng mười ảnh máy ảnh được mở cùng lúc, còn một ảnh PNG 48 megapixel được mở riêng."}}}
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
         WHERE key IN ('cis.photos.sync_max_file_mb', 'cis.photos.sync_decode_budget_mb')
           AND app = 'cis' AND area = 'content' AND value_type = 'int' AND approval = 'single' AND enforced
           AND shared.setting_guide_complete(guide)) <> 2 THEN
        RAISE EXCEPTION 'migration 544: the two photo sync memory settings are not the rows of this file';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('544', now(), 'AA-1413: two photo sync memory settings (cis.photos.sync_max_file_mb, '
                      'sync_decode_budget_mb)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
