# AA-1040 — S304 WordPress test window for the live AI-mark publish check (Infra)

Lane l5-wp-window-ai-marks of S304 (ops calendar OC-050). The AI marks are live on every surface; the one proof left
is a live publish to the WordPress test site. The site is off outside a test window (AA-1185), so this lane prepares
the window: three Infra PRs (open, attach, close) and one root PR pair (exception row in, row out).

## Decisions

- **Pin moves to the newest index digest of the tag** (`7aa67f56…`, read 04/12 from public.ecr.aws). Its linux/arm64
  and linux/amd64 image manifests are the same as the old pin's (arm64 `0263eb6f…`, built 24/11): upstream re-pushed
  the index, it did not rebuild the image. Every apache tag (7.1.5-php8.4/8.5/8.3-apache, latest) is still the 24/11
  build. The runbook says to follow the newest digest, so the pin moves; the content is unchanged.
- **Dated exception, not a skipped scan.** Trivy 0.70.0 (`image --platform linux/arm64`, the CI pin) on the new digest:
  3 CRITICAL / 165 HIGH in total, but only one fixable at the gate severity, CVE-2026-124851 (libzstd1, fixed in
  1.5.7+dfsg-1+deb13u1). The nightly Image Scan runs at 05:37 UTC (12:37 ICT), inside a same-day window, so the window
  carries the root register row + the `.trivyignore` mirror, both expiring 2026-12-05.
- **Window line in tfvars + window-aware test.** The AA-1185 test asserted both switches false and no libzstd1 entry,
  which a window PR cannot pass. It now reads one dated line `# Test window: opened <d>, closes by <d>` while the site
  is on: at most 2 days, and every `.trivyignore` entry must expire by the close date. Off, the old assertions hold
  and no window line may remain, so the closing PR has to remove it.
- **Stacked branches, rebased before each push.** PR 1, 2 and 3 change neighbouring lines of `terraform.tfvars`;
  a merge of main into a stacked branch conflicts on them (checked in a scratch repo), a `git rebase origin/main`
  drops the already-squashed commit cleanly. PR 3 cannot start from main at all (main has both switches false).

## Changed

- `accounts/aa365/terraform.tfvars`: `test_wp_enabled = true` + the window line (PR 1); `test_wp_service_attached =
  true` (PR 2); both false, window line gone (PR 3).
- `modules/environment/test_wp.tf`: `test_wp_image` pin + comment (PR 1).
- `.trivyignore`: `CVE-2026-124851 exp:2026-12-05` (PR 1), removed (PR 3).
- `tools/terraform/tests/test_aa1060_test_wp.py`: window-aware off-by-default test, parser test.
- `docs/runbooks/test-wp-window.md`: the window line, the stacked-PR rebase, what the closing PR removes.

## Tradeoffs

- Keeping the old pin would have been the same image; moving it costs one comment and follows the runbook literally.
- A date check against today in the test would force a close, but would turn unrelated PRs red after the date; the
  nightly Image Scan (exception expiry 05/12) already fails loudly if the window outlives its row.

## Should know

- No cost: the sidecar shares the Booking admin task (runbook).
- The exception row needs the tech lead's approval like every register row (approved_by names the role).
- **Order: the root register row is on root master before PR 1 merges.** The nightly Image Scan reads the exception
  register from root master only (`image-scan.yml` step 3; `image_scan.py` hands Trivy an empty ignore file, so the
  `.trivyignore` line of PR 1 is only the mirror). Without the root row, the 12:37 ICT run during the window fails on
  CVE-2026-124851 as soon as the Booking admin deploy starts the sidecar.
- Close the same day: PR 3 + its Terraform Apply + a Booking admin deploy, then the root row drop, strictly after the
  deploy has stopped the WordPress container (one container on the Booking admin task).

## PR 2 (attach)

- Only `test_wp_service_attached = true`: the service registers the sidecar in its target group. Merge only after the
  Booking admin deploy put a revision with the container on the service (ECS refuses it before).

## PR 3 (close)

- Both switches back to false, the window line and the libzstd1 `.trivyignore` entry removed; the pin stays on the
  new digest (the next window reads the newest digest again). Then a Booking admin deploy stops the container, and the
  root PR drops the register row.
