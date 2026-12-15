-- Migration 542: AA-1413 (S312; tech lead 12/12/2026: "do it all, fully, with a plan for scale-up and new countries")
-- — the three scale settings of the source-by-source photo sync, seeded in the platform settings registry (CIS 407;
-- tech lead S279: every threshold is a setting on Platform › Settings, never a code literal).
--
-- Why. The AA-1413 code PR syncs one Drive source per photo_sync job (CIS 541: shared.drive_source) and walks its whole
-- tree. How many sources run at once, how many new files one run downloads and how deep a walk descends are limits;
-- each is a setting. They were first seeded in 541; a settings seed ships with the code that reads it (root
-- tools/github/migration_only.py, GRD-18: the Settings Lint reads a seeded key without its reader as a dead setting),
-- so they moved here, next to their readers.
--
-- What:
--   1. Three rows in shared.setting_definition (seed block below, read by scripts/settings/gen_compiled_defaults.py
--      into shared/settings/compiled_defaults.json in this PR), app cis, area content, scope platform, single
--      approval, no evidence, no env override, enforced (services/photos/policy.py names the keys, the settings-lint
--      reader check):
--        cis.photos.sync_max_parallel_sources  int 1-6, default 2 (photo_sync jobs, one per source, running at once)
--        cis.photos.sync_max_new_per_run       int 1-20000, default 600 (new downloads one source run may make; the
--                                              rest waits for the next run, so a new country fills over a few nights)
--        cis.photos.sync_walk_max_depth        int 2-32, default 12 (folder levels a walk descends; a deeper folder
--                                              is counted and reported, and the walk is not complete)
--      Each seed row carries its plain label and its EN + VI operator guide (CIS 416 rule).
--   2. A post-check of the three rows, and register 542.
--
-- Behaviour on apply. None for running code: the readers ship with this file in the AA-1413 code PR and serve the
-- compiled defaults (2, 600, 12) until the rows exist; an administrator's value applies once the rows are here. No
-- data changes. DM-6.1: no personal data. DM-7.1: no new table.
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): config rows INSERTed into an existing table
-- and a DO post-check, which the expand lint of AA-CIS-Infra db/run_migration.py refuses ("writes rows of a table this
-- file does not create (config and routing rows included: contract)"; "DO blocks ... drop the expand header").
-- Applied on Dev by Infra Migration Apply when every job table is idle (root ADR 0017a). Shipped WITH its readers in
-- the AA-1413 code PR (CIS 458 / 539 / 540 pattern of a settings seed: the readers fall back to the compiled defaults,
-- so no readiness raise to 542; readiness requires 541, the migration-only PR applied first under MIG-4).
--
-- Number. 542 on 15/12/2026: CIS main max is 540 (AA-1406), 541 is the AA-1413 migration-only PR. If the owner main
-- max + 1 differs at merge, renumber: git grep '542_' and "'542'" (this file, compiled_defaults.json's _generated
-- line, services/photos/policy.py, docs/implementation-notes/AA-1413-sync.md,
-- tests/integration/test_aa1413_migration_542.py).
--
-- Locks. One INSERT ... ON CONFLICT of three rows (the definition guard trigger allows the file's role, cis_owner).
-- lock_timeout 5s. Idempotent, one transaction, self-registering.
--
-- Rollback (a NEW forward migration, after the readers are reverted): remove the three keys' value rows, then the keys.

BEGIN;
SET LOCAL lock_timeout = '5s';

DO $$
BEGIN
    IF to_regclass('shared.setting_definition') IS NULL THEN
        RAISE EXCEPTION 'migration 542: shared.setting_definition missing (apply 407 first)';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM information_schema.columns
                    WHERE table_schema = 'shared' AND table_name = 'setting_definition' AND column_name = 'guide') THEN
        RAISE EXCEPTION 'migration 542: shared.setting_definition.guide missing (apply 416 first)';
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
{"key": "cis.photos.sync_max_parallel_sources", "app": "cis", "area": "content", "label": "Photo sync: Drive sources synced at once", "description": "How many photo_sync jobs (one per Drive source of Content > Photos > Sources) the job worker runs at the same time. The daily run queues one job per active source; the worker claims up to this many at once and the rest wait in the queue. Each running source downloads at most one file every half second from Drive, so a higher value finishes the night sooner but sends Drive more downloads at once (Drive slows a busy address down for a while). Read by the job worker when it claims jobs (shared/jobs/worker.py, services/photos/policy.py).", "value_type": "int", "unit": "sources", "min_value": 1, "max_value": 6, "allowed_values": null, "default_value": 2, "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "How many Drive photo folders are synced at the same time.", "raise": "The nightly photo sync finishes sooner when there are many folders; Drive receives more downloads at once and may slow them down for a while.", "lower": "Folders are synced one after another; the night run takes longer but Drive is asked less at once.", "when": "Raise it when many countries are added and the night run ends after the working day starts; lower it when the sync reports many Drive download errors.", "example": "With the default of 2 and twelve folders, two folders sync at a time and the rest wait their turn."}, "vi": {"what": "Số thư mục ảnh Drive được đồng bộ cùng một lúc.", "raise": "Lượt đồng bộ ảnh ban đêm xong sớm hơn khi có nhiều thư mục; Drive nhận nhiều lượt tải cùng lúc hơn và có thể tạm làm chậm.", "lower": "Các thư mục đồng bộ lần lượt; lượt ban đêm lâu hơn nhưng Drive bị hỏi ít hơn cùng lúc.", "when": "Tăng khi thêm nhiều nước và lượt ban đêm kết thúc sau giờ làm việc; giảm khi lượt đồng bộ báo nhiều lỗi tải từ Drive.", "example": "Với mặc định 2 và mười hai thư mục, mỗi lần hai thư mục được đồng bộ và các thư mục còn lại chờ đến lượt."}}},
{"key": "cis.photos.sync_max_new_per_run", "app": "cis", "area": "content", "label": "Photo sync: new photos downloaded per source run", "description": "The most new photo files one photo_sync run of one Drive source downloads from Drive. A file whose bytes are already stored (same Drive md5) is not downloaded and does not count. Past this number the remaining new files are left for the next run (counted as deferred in the source's counts), so a new country of thousands of photos fills over a few nights instead of one long job. Read by services/photos/sync.py through services/photos/policy.py.", "value_type": "int", "unit": "photos", "min_value": 1, "max_value": 20000, "allowed_values": null, "default_value": 600, "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "How many new photos one nightly sync of one Drive folder may download.", "raise": "A newly added country is fully copied in fewer nights; each run takes longer and keeps the job worker busy longer.", "lower": "Each run is short; a large new folder takes more nights to arrive in full.", "when": "Raise it for a one-off catch-up of a big new country; lower it when the night run must finish quickly.", "example": "With the default of 600, a new folder of 2,000 different photos is copied over four nights (600, 600, 600, then 200)."}, "vi": {"what": "Một lượt đồng bộ ban đêm của một thư mục Drive được tải tối đa bao nhiêu ảnh mới.", "raise": "Một nước mới thêm được chép đủ sau ít đêm hơn; mỗi lượt chạy lâu hơn và giữ máy chạy job lâu hơn.", "lower": "Mỗi lượt ngắn; một thư mục mới lớn cần nhiều đêm hơn để vào đủ.", "when": "Tăng khi cần chép một lần một nước mới lớn; giảm khi lượt ban đêm phải xong nhanh.", "example": "Với mặc định 600, một thư mục mới có 2.000 ảnh khác nhau được chép trong bốn đêm (600, 600, 600, rồi 200)."}}},
{"key": "cis.photos.sync_walk_max_depth", "app": "cis", "area": "content", "label": "Photo sync: folder levels read below a source", "description": "How many folder levels below a Drive source the photo walk (the sync and the Preview of Content > Photos > Sources) descends. A folder deeper than this is not read: it is counted as depth_limit in the source's counts, shown on the Sources page, and the walk is not complete, so no file of the source is marked gone after it. The deepest folders of the content team's sources on 12/12/2026 are 4 levels down. Read by services/photos/drive.py through services/photos/policy.py.", "value_type": "int", "unit": "levels", "min_value": 2, "max_value": 32, "allowed_values": null, "default_value": 12, "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "How deep inside a Drive folder the photo sync looks for photos.", "raise": "Photos in very deep folders are read too; a tree with a folder loop or a huge archive takes longer to read.", "lower": "Deep folders are skipped and reported on the Sources page; files in them are never marked as deleted.", "when": "Raise it only when the Sources page reports folders skipped by depth that hold real photos.", "example": "With the default of 12, a folder like Country > Products > Type > Group > Tour (4 levels) is read in full."}, "vi": {"what": "Lượt đồng bộ ảnh tìm ảnh sâu đến mấy tầng bên trong một thư mục Drive.", "raise": "Ảnh trong thư mục rất sâu cũng được đọc; một cây có vòng lặp thư mục hay kho lưu trữ lớn mất nhiều thời gian đọc hơn.", "lower": "Thư mục sâu bị bỏ qua và được báo trên trang Sources; file trong đó không bao giờ bị đánh dấu là đã xoá.", "when": "Chỉ tăng khi trang Sources báo có thư mục bị bỏ vì quá sâu mà trong đó có ảnh thật.", "example": "Với mặc định 12, một thư mục như Nước > Sản phẩm > Loại > Nhóm > Tour (4 tầng) được đọc đủ."}}}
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
         WHERE key IN ('cis.photos.sync_max_parallel_sources', 'cis.photos.sync_max_new_per_run',
                       'cis.photos.sync_walk_max_depth')
           AND app = 'cis' AND area = 'content' AND value_type = 'int' AND approval = 'single' AND enforced
           AND shared.setting_guide_complete(guide)) <> 3 THEN
        RAISE EXCEPTION 'migration 542: the three photo sync settings are not the rows of this file';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('542', now(), 'AA-1413: three photo sync scale settings (cis.photos.sync_max_parallel_sources, '
                      'sync_max_new_per_run, sync_walk_max_depth)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
