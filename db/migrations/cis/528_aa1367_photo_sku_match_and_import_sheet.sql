-- Migration 528: AA-1367 (S308; business owner meeting 04/12/2026, decisions D6, D7 and D13) — the photo sync matches a
-- Drive folder to its tour by the tour SKU, and the photo import sheet records what each photo is for (country cover,
-- tour cover, in-article) with its order, caption, place, source, author, licence, validity and whether a person can be
-- recognised. Four policy values of both in the platform settings registry.
--
-- Why. The photo sync (AA-708) matched a Drive folder to a tour by comparing the folder name with the tour name, which
-- breaks whenever a tour is renamed. The business owner decided (D6 = A, D7 = B) that the content staff rename every
-- tour folder to the tour SKU and that a folder whose name starts with a tour SKU matches that tour exactly (no fuzzy
-- match; a SKU two tours share is refused). The old name match stays as a fallback while the folders are renamed, and
-- the sync reports which folders matched by SKU, which by name only and which did not match. D13 = A: a standard
-- import sheet (template, dry run, idempotent import) says which synced photo is the country cover, the tour cover or
-- an in-article photo, in which order, with the credit and licence facts the owner listed.
--
-- What:
--   1. shared.place_photo, eleven nullable columns (no default, no backfill except 1b):
--        tour_match_rule      'sku' | 'name': how the sync matched the folder to the tour. NULL = no automatic match
--                             (unmatched, or a tour set by hand: match_source 'manual').
--        photo_kind           'country_cover' | 'tour_cover' | 'body' (an in-article photo), set by the import sheet.
--        sort_order           1-999, the order of an in-article photo within its tour (the sheet's Order column).
--        caption              <= 300 characters.
--        place_name           <= 200 characters, the place the sheet names (place_label stays the file-name label the
--                             sync writes on every run).
--        photo_source         <= 200 characters (where the photo comes from: AA shoot, a supplier, a stock site).
--        author               <= 200 characters (the photographer credit the sheet gives; credit stays the one read
--                             from the file's own metadata, CIS 505 / AA-1181 f).
--        licence              'aa_owned' | 'reuse_allowed' | 'no_reuse'; NULL = not stated.
--        valid_until          date the licence ends.
--        identifiable_person  true when a person in the photo can be recognised.
--        sheet_imported_at    when an import sheet last changed this row's sheet facts.
--      1b. Backfill: tour_match_rule = 'name' on every row the sync matched (match_source 'auto' with a tour): before
--      this file the name match was the only automatic rule. Dev, 08/12/2026: about 3,200 rows; one UPDATE.
--   2. Two partial UNIQUE indexes: one tour cover per tour, one country cover per country, rejected rows left out. No row
--      holds a photo_kind before this file, so the build cannot fail on existing data.
--   3. Four rows in shared.setting_definition (seed block below, read by scripts/settings/gen_compiled_defaults.py into
--      shared/settings/compiled_defaults.json in this PR), app cis, area content, scope platform, single approval, no
--      evidence, no env override, enforced (services/photos/policy.py names the keys):
--        cis.content.photo_sync.name_fallback        bool, default true (a folder that starts with no known SKU may
--                                                    still match a tour by its name; off once the rename is done)
--        cis.content.photo_import.max_rows           int rows, 10-5000, default 1000 (rows one import sheet may hold)
--        cis.content.photo_import.min_cover_width_px int px, 600-6000, default 1600 (narrowest country / tour cover)
--        cis.content.photo_import.min_body_width_px  int px, 400-6000, default 1000 (narrowest in-article photo)
--      Each seed row carries its plain label and its EN + VI operator guide (CIS 416 rule).
--   4. Register 528.
--
-- Not in this file (a later slice, recorded in docs/implementation-notes/AA-1367.md): the read side. The photo read
-- views (shared.v_tour_photos, the catalog views) do not read photo_kind, sort_order, licence, valid_until or
-- identifiable_person yet, so the tour cover a sheet names is not yet position 1 in the catalogue, and the owner's rules
-- (a recognisable person or a no-reuse licence keeps a photo off the agency channels, an expired photo is hidden) are
-- recorded but not yet applied. Those are view changes with their own guard (CIS 505 shape).
--
-- Behaviour on apply. None for running code until the AA-1367 code PR ships: nothing on main reads or writes the new
-- columns, the settings have no value row (the reader serves the compiled defaults), and the indexes cover no row.
--
-- PII (DM-6.1). author is a photographer's credit name, published with the photo like the existing credit column; no
-- contact data. identifiable_person is a flag about the picture, not a person's data. DM-7.1: no new table (the columns
-- follow shared.place_photo's retention).
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): additive columns, indexes and config rows.
-- MIG-4: the migration-only PR, applied on Dev by Infra Migration Apply when every job table is idle (root ADR 0017a),
-- then the code PR (readiness requires 528).
--
-- Number. 528 (assigned by the S308 orchestrator; 526 is the newest CIS file on main, 527 is held by another lane). If
-- the owner main max + 1 differs at merge, renumber: git grep '528_' and "'528'" (this file,
-- shared/settings/compiled_defaults.json's _generated line, tests/integration/test_aa1367_migration_528.py,
-- docs/implementation-notes/AA-1367.md, api/core/readiness.py, services/photos/policy.py).
--
-- Preflight (read-only; expected: table 1, new columns 0, rows that would be backfilled about 3,200 on Dev):
--   SELECT to_regclass('shared.place_photo') IS NOT NULL AS table_present,
--          (SELECT count(*) FROM information_schema.columns WHERE table_schema = 'shared'
--              AND table_name = 'place_photo' AND column_name IN ('tour_match_rule', 'photo_kind')) AS present,
--          (SELECT count(*) FROM shared.place_photo WHERE match_source = 'auto' AND tour_id IS NOT NULL) AS backfill;
--
-- Runner. No SET ROLE: DB Migrate runs cis/ files as cis_owner, the owner of shared.place_photo and of the settings
-- tables. No grant change: cis_app holds table-level grants on shared.place_photo, which cover new columns.
--
-- Locks. ALTER TABLE ... ADD COLUMN (nullable, no default: catalog only) takes ACCESS EXCLUSIVE on shared.place_photo
-- for milliseconds; the backfill UPDATE and the two CREATE UNIQUE INDEX (a few thousand rows, SHARE lock) hold it
-- until COMMIT, well under a second; photo reads (the /content/photos route, the catalog photo views) wait that long.
-- lock_timeout 10s: fail fast and re-run when idle. Idempotent (IF NOT EXISTS, guarded constraints, a backfill that
-- only fills NULLs, ON CONFLICT DO NOTHING), one transaction, self-registering.
--
-- Rollback (a NEW forward migration, after the code PR is reverted): DROP INDEX the two indexes; ALTER TABLE
-- shared.place_photo DROP COLUMN the eleven columns; DELETE the four keys' value rows, then the keys.

BEGIN;
SET LOCAL lock_timeout = '10s';

DO $$
BEGIN
    IF to_regclass('shared.place_photo') IS NULL THEN
        RAISE EXCEPTION 'migration 528: shared.place_photo missing (CIS 198)';
    END IF;
    IF to_regclass('shared.setting_definition') IS NULL THEN
        RAISE EXCEPTION 'migration 528: shared.setting_definition missing (apply 407 first)';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM information_schema.columns
                    WHERE table_schema = 'shared' AND table_name = 'setting_definition' AND column_name = 'guide') THEN
        RAISE EXCEPTION 'migration 528: shared.setting_definition.guide missing (apply 416 first)';
    END IF;
END $$;

-- ── 1. The columns ─────────────────────────────────────────────────────────────────────────────────────────────────
ALTER TABLE shared.place_photo
    ADD COLUMN IF NOT EXISTS tour_match_rule TEXT,
    ADD COLUMN IF NOT EXISTS photo_kind TEXT,
    ADD COLUMN IF NOT EXISTS sort_order SMALLINT,
    ADD COLUMN IF NOT EXISTS caption TEXT,
    ADD COLUMN IF NOT EXISTS place_name TEXT,
    ADD COLUMN IF NOT EXISTS photo_source TEXT,
    ADD COLUMN IF NOT EXISTS author TEXT,
    ADD COLUMN IF NOT EXISTS licence TEXT,
    ADD COLUMN IF NOT EXISTS valid_until DATE,
    ADD COLUMN IF NOT EXISTS identifiable_person BOOLEAN,
    ADD COLUMN IF NOT EXISTS sheet_imported_at TIMESTAMPTZ;

DO $$
DECLARE
    c record;
BEGIN
    FOR c IN SELECT * FROM (VALUES
        ('place_photo_tour_match_rule_check', 'CHECK (tour_match_rule IN (''sku'', ''name''))'),
        ('place_photo_photo_kind_check', 'CHECK (photo_kind IN (''country_cover'', ''tour_cover'', ''body''))'),
        ('place_photo_sort_order_check', 'CHECK (sort_order BETWEEN 1 AND 999)'),
        ('place_photo_sheet_text_check',
         'CHECK (char_length(caption) <= 300 AND char_length(place_name) <= 200 '
         'AND char_length(photo_source) <= 200 AND char_length(author) <= 200)'),
        ('place_photo_licence_check', 'CHECK (licence IN (''aa_owned'', ''reuse_allowed'', ''no_reuse''))')
    ) AS v(name, def) LOOP
        IF NOT EXISTS (SELECT 1 FROM pg_constraint
                        WHERE conname = c.name AND conrelid = 'shared.place_photo'::regclass) THEN
            EXECUTE format('ALTER TABLE shared.place_photo ADD CONSTRAINT %I %s', c.name, c.def);
        END IF;
    END LOOP;
END $$;

-- 1b. Every automatic tour match before this file was a name match.
UPDATE shared.place_photo SET tour_match_rule = 'name'
 WHERE match_source = 'auto' AND tour_id IS NOT NULL AND tour_match_rule IS NULL;

COMMENT ON COLUMN shared.place_photo.tour_match_rule IS
    'AA-1367 (CIS 528): how the photo sync matched the Drive folder to tour_id. sku = the folder name starts with the '
    'tour SKU (exact, D7); name = the folder name matched the tour name (fallback while folders are renamed, setting '
    'cis.content.photo_sync.name_fallback); NULL = no automatic match (unmatched, or set by hand: match_source manual).';
COMMENT ON COLUMN shared.place_photo.photo_kind IS
    'AA-1367 (CIS 528): set by the photo import sheet. country_cover (one per country), tour_cover (one per tour), '
    'body (an in-article photo of the tour, ordered by sort_order). NULL = not classified.';
COMMENT ON COLUMN shared.place_photo.licence IS
    'AA-1367 (CIS 528): from the photo import sheet. aa_owned, reuse_allowed, no_reuse (kept off the agency channels '
    'once the read side applies D13); NULL = not stated.';
COMMENT ON COLUMN shared.place_photo.identifiable_person IS
    'AA-1367 (CIS 528): from the photo import sheet. true = a person can be recognised (not handed to agencies by '
    'default once the read side applies D13).';
COMMENT ON COLUMN shared.place_photo.sheet_imported_at IS
    'AA-1367 (CIS 528): when a photo import sheet last changed this row''s sheet facts (photo_kind .. '
    'identifiable_person).';

-- ── 2. One tour cover per tour, one country cover per country ──────────────────────────────────────────────────────
CREATE UNIQUE INDEX IF NOT EXISTS place_photo_one_tour_cover_idx ON shared.place_photo (tour_id)
    WHERE photo_kind = 'tour_cover' AND status <> 'rejected';
CREATE UNIQUE INDEX IF NOT EXISTS place_photo_one_country_cover_idx ON shared.place_photo (country)
    WHERE photo_kind = 'country_cover' AND status <> 'rejected';

-- ── 3. The settings ────────────────────────────────────────────────────────────────────────────────────────────────
-- settings-seed:begin (scripts/settings/gen_compiled_defaults.py reads the JSON array of the dollar-quoted seed)
INSERT INTO shared.setting_definition
    (key, app, area, label, description, value_type, unit, min_value, max_value, allowed_values, default_value,
     scope_kind, impact, approval, evidence_required, env_override, cache_s, enforced, guide)
SELECT s.key, s.app, s.area, s.label, s.description, s.value_type, s.unit, s.min_value, s.max_value, s.allowed_values,
       s.default_value, s.scope_kind, s.impact, s.approval, s.evidence_required, s.env_override, s.cache_s, s.enforced,
       s.guide
  FROM jsonb_to_recordset($seed$
[
{"key": "cis.content.photo_sync.name_fallback", "app": "cis", "area": "content", "label": "Photo sync: match a folder by tour name when it has no SKU", "description": "The photo sync (job photo_sync, Content > Photos) matches a Google Drive folder to a tour by the tour SKU first: a folder whose name starts with the SKU of exactly one active tour belongs to that tour. When this is on, a folder that starts with no known SKU may still match a tour by comparing its name with the tour name (the old rule, kept while the content staff rename the folders). When off, such a folder stays unmatched until it is renamed or assigned by hand. A folder that starts with a SKU two tours share is never matched. Read by services/photos/policy.py.", "value_type": "bool", "unit": null, "min_value": null, "max_value": null, "allowed_values": null, "default_value": true, "scope_kind": "platform", "impact": "medium", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "Whether a photo folder that is not named after a tour SKU yet may still be matched to a tour by its name.", "raise": "On: folders that still carry the trip name keep their photos on their tours while the rename goes on, but a name match can pick the wrong tour when two tours have similar names.", "lower": "Off: only folders named after a SKU match; every folder not renamed yet loses its automatic tour at the next sync and shows under 'Matched by name or not matched' until it is renamed or assigned by hand.", "when": "Keep it on while the content staff rename the old folders; switch it off when the rename report on Content > Photos > Import sheet lists no folder matched by name.", "example": "With the default (on): a folder named 'Best of Bhutan - 9 days' still matches the tour of that name, and the report lists it as matched by name so staff know to rename it."}, "vi": {"what": "Thư mục ảnh chưa được đặt tên theo SKU của tour có còn được khớp với tour theo tên hay không.", "raise": "Bật: các thư mục còn mang tên chuyến đi vẫn giữ ảnh trên tour của chúng trong lúc đổi tên, nhưng khớp theo tên có thể chọn nhầm tour khi hai tour có tên gần giống nhau.", "lower": "Tắt: chỉ thư mục đặt tên theo SKU mới khớp; mọi thư mục chưa đổi tên sẽ mất tour tự động ở lần đồng bộ sau và hiện trong mục 'Khớp theo tên hoặc chưa khớp' cho tới khi được đổi tên hoặc gán tay.", "when": "Giữ bật trong lúc nhân viên nội dung đổi tên các thư mục cũ; tắt khi báo cáo đổi tên ở Content > Photos > Import sheet không còn thư mục nào khớp theo tên.", "example": "Với mặc định (bật): thư mục 'Best of Bhutan - 9 days' vẫn khớp với tour cùng tên, và báo cáo ghi là khớp theo tên để nhân viên biết cần đổi tên."}}},
{"key": "cis.content.photo_import.max_rows", "app": "cis", "area": "content", "label": "Photo import sheet: rows per file", "description": "The most photo rows one photo import sheet (Content > Photos > Import sheet) may hold. A larger file is refused before any row is checked; split it by country. Read by services/photos/policy.py. 10-5000.", "value_type": "int", "unit": "rows", "min_value": 10, "max_value": 5000, "allowed_values": null, "default_value": 1000, "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "How many photo rows one import sheet may contain.", "raise": "Higher: a whole large country fits in one file, but the check takes longer and its result list is longer to read.", "lower": "Lower: short files that are quick to check; staff split a big country into several files.", "when": "Raise it if staff often have to split one country's sheet; lower it if checks of large sheets are slow.", "example": "With the default of 1000: a sheet with 1,200 photo rows is refused with a message to split it."}, "vi": {"what": "Một file nhập ảnh được chứa tối đa bao nhiêu dòng ảnh.", "raise": "Cao hơn: cả một nước lớn nằm gọn trong một file, nhưng bước kiểm lâu hơn và danh sách kết quả dài hơn.", "lower": "Thấp hơn: file ngắn, kiểm nhanh; nhân viên chia một nước lớn thành nhiều file.", "when": "Tăng nếu nhân viên hay phải chia file của một nước; giảm nếu kiểm file lớn bị chậm.", "example": "Với mặc định 1000: file có 1.200 dòng ảnh bị từ chối kèm lời nhắc chia nhỏ."}}},
{"key": "cis.content.photo_import.min_cover_width_px", "app": "cis", "area": "content", "label": "Photo import sheet: narrowest cover photo (pixels)", "description": "The narrowest a photo named as a country cover or a tour cover in a photo import sheet may be, in pixels of its original width (as the photo sync measured it). A narrower cover is an error of the dry run and the sheet cannot be applied until it is replaced. Covers are shown large (TripPlanner hero, agency catalogue header). Read by services/photos/policy.py. 600-6000.", "value_type": "int", "unit": "pixels", "min_value": 600, "max_value": 6000, "allowed_values": null, "default_value": 1600, "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "The smallest width, in pixels, a country or tour cover photo may have.", "raise": "Higher: covers stay sharp on large screens, but fewer photos qualify and staff must find bigger originals.", "lower": "Lower: more photos can be covers, but a small one looks blurred in a wide header.", "when": "Raise it if covers look soft on desktop; lower it only for a country whose best photos are small.", "example": "With the default of 1600: a cover photo 1200 pixels wide is refused by the dry run."}, "vi": {"what": "Chiều rộng tối thiểu (pixel) của ảnh bìa quốc gia hoặc ảnh bìa tour.", "raise": "Cao hơn: ảnh bìa nét trên màn hình lớn, nhưng ít ảnh đạt hơn và nhân viên phải tìm ảnh gốc lớn hơn.", "lower": "Thấp hơn: nhiều ảnh làm bìa được hơn, nhưng ảnh nhỏ bị mờ ở phần đầu trang rộng.", "when": "Tăng nếu ảnh bìa bị mờ trên máy tính; chỉ giảm cho nước có ảnh đẹp nhất nhưng kích thước nhỏ.", "example": "Với mặc định 1600: ảnh bìa rộng 1200 pixel bị bước kiểm thử từ chối."}}},
{"key": "cis.content.photo_import.min_body_width_px", "app": "cis", "area": "content", "label": "Photo import sheet: narrowest in-article photo (pixels)", "description": "The narrowest a photo named as an in-article photo in a photo import sheet may be, in pixels of its original width (as the photo sync measured it). A narrower photo is an error of the dry run and the sheet cannot be applied until it is replaced. Read by services/photos/policy.py. 400-6000.", "value_type": "int", "unit": "pixels", "min_value": 400, "max_value": 6000, "allowed_values": null, "default_value": 1000, "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "The smallest width, in pixels, an in-article photo may have.", "raise": "Higher: every photo in a tour article stays sharp, but fewer photos qualify.", "lower": "Lower: more photos can be used in articles, but small ones look blurred on large screens.", "when": "Raise it if in-article photos look soft; lower it for a tour whose only photos are small.", "example": "With the default of 1000: an in-article photo 800 pixels wide is refused by the dry run."}, "vi": {"what": "Chiều rộng tối thiểu (pixel) của ảnh trong bài.", "raise": "Cao hơn: mọi ảnh trong bài tour đều nét, nhưng ít ảnh đạt hơn.", "lower": "Thấp hơn: dùng được nhiều ảnh hơn trong bài, nhưng ảnh nhỏ bị mờ trên màn hình lớn.", "when": "Tăng nếu ảnh trong bài bị mờ; giảm cho tour chỉ có ảnh nhỏ.", "example": "Với mặc định 1000: ảnh trong bài rộng 800 pixel bị bước kiểm thử từ chối."}}}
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
         WHERE key IN ('cis.content.photo_sync.name_fallback', 'cis.content.photo_import.max_rows',
                       'cis.content.photo_import.min_cover_width_px', 'cis.content.photo_import.min_body_width_px')
           AND approval = 'single' AND enforced) <> 4 THEN
        RAISE EXCEPTION 'migration 528: the four photo sync / import keys are not the rows of this file';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('528', now(), 'AA-1367: photo sync matches folders by tour SKU (place_photo.tour_match_rule) and the photo '
                      'import sheet facts (photo_kind, order, caption, place, source, author, licence, valid until, '
                      'identifiable person); one cover per tour / country; four settings')
ON CONFLICT (version) DO NOTHING;

COMMIT;
