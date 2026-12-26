-- Migration 572: AA-1480 slice 5b — shared.place_photo.cdn_in_sync: which photos to check against the photos CDN.
--
-- Why. A rejected photo becomes unreadable through the photos CDN by an S3 object tag that the bucket policy denies
-- (root docs/architecture/photo-delivery.md 3.4). The tag is written after the reject is committed, so an S3 or
-- CloudFront failure must be found again and retried, and photos of the same bytes share their files. S3 cannot list
-- objects by tag; this column is what the database knows about them.
--
-- What. One nullable boolean column, no default, no index (a few thousand rows, read once per photo sync), no CHECK.
--   false = something changed (a reject, its undo, gone from Google Drive or back, other files): check the photo's files
--   true  = checked: the files agreed with the statuses of all their photos when it was written, and since then any
--           change that matters marked a photo that uses the file
--   NULL  = never marked: the files carry no tag. Right for every photo but a rejected one (rejected before this slice),
--           which is to check like false.
-- The writers and the rule: AA-CIS-App services/photos/cdn_state.py.
-- No data change. No grant change: cis_app holds table-level grants on shared.place_photo, which cover a new column.
-- DM-6.1: no personal data. DM-7.1: no new table.
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): it alters an existing table. Applied on Dev by
-- Infra Migration Apply when every job table is idle (root ADR 0017a), BEFORE the code that names the column deploys.
--
-- Number. Assigned at ship by tools/github/mig_number.py (root).
--
-- Locks. ADD COLUMN (nullable, no default: catalog only) takes ACCESS EXCLUSIVE on shared.place_photo for a moment;
-- lock_timeout 5s. Idempotent, one transaction, self-registering.
--
-- Rollback (a NEW forward migration, after the code that names the column is reverted):
--   ALTER TABLE shared.place_photo DROP COLUMN cdn_in_sync;

BEGIN;

SET LOCAL lock_timeout = '5s';

ALTER TABLE shared.place_photo ADD COLUMN IF NOT EXISTS cdn_in_sync boolean;

COMMENT ON COLUMN shared.place_photo.cdn_in_sync IS
    'AA-1480 (CIS 572): do the S3 tags of this photo''s files agree with the photo statuses on the photos CDN? false: to '
    'check. true: checked (S3 and CloudFront answered). NULL: never marked, so to check only when the photo is rejected. '
    'Every change of a status or a file writes false; only services/photos/reject_tag.py writes true.';

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('572', now(), 'AA-1480: shared.place_photo.cdn_in_sync (which photos to check against the photos CDN)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
