# =============================================================================
# AA-1173 follow-up (S307): read-only root filesystem for the main container of this module's ECS workloads.
# The why, the switch keys and the rollout are in accounts/aa365 ecs_readonly_rootfs.tf; the write-path inventory per
# image is in docs/implementation-notes/AA-1173.md (S307 part).
#
# Every image here runs as uid 10001 (USER in the Dockerfile). A Fargate bind volume is created root:root 0755, which
# that user cannot write, so the app's scratch paths are tmpfs mounts (no mode option: 1777, the kernel default).
# The sizes are hard caps, counted in the task memory only while used. Write paths found per image:
#   - Booking api (booking.tf): none at runtime (no tempfile, PYTHONDONTWRITEBYTECODE=1); /tmp is still mounted for
#     ECS exec scripts (tools/ecs/ecsx_runner.py writes /tmp/ecsx-*) and any library spool.
#   - CRM api (crm_app.tf): /tmp (app/mail/history_import.py writes the uploaded mbox, at most 25 MiB, to a temp file;
#     ECS exec scripts).
#   - Next.js standalone servers (staff_web.tf, crm_web.tf, tripplanner_web.tf): /app/.next/cache (image optimizer,
#     fetch / ISR data cache; a failed write there is caught by Next and served from memory, the mount keeps the disk
#     cache working) and /tmp (libraries, ECS exec scripts on the CRM web).
#     S308 check (Next 16.4 file-system-cache.js): the regenerated HTML / RSC of an ISR page (TripPlanner home,
#     destination and tour pages, `revalidate`) is written under /app/.next/server, which no mount can cover without
#     hiding the built pages. Next puts the new page in its memory cache first, then the disk write fails with EROFS
#     and Next logs one warning "Failed to update prerender cache" per revalidation; pages stay correct. The app-side
#     fix is `experimental.isrFlushToDisk = false` in the TripPlanner next.config (no disk write at all).
# Services with ECS Exec (Booking api, CRM api, CRM web) also get bind volumes at /var/lib/amazon and /var/log/amazon:
# the SSM agent always runs as root and writes there.
# The WordPress test sidecar of the Booking admin task (test_wp.tf) is left as it is: test-only, off outside a window.
# =============================================================================

variable "ecs_readonly_root_filesystem" {
  description = "AA-1173 (S307): per workload switch map of the account root (accounts/aa365 ecs_readonly_rootfs.tf). This module reads booking_api, cis_admin, booking_admin, crm_api, crm_web and tripplanner_web; a missing key is false (task definition unchanged)."
  type        = map(bool)
  default     = {}
}

locals {
  readonly_root = {
    for k in ["booking_api", "cis_admin", "booking_admin", "crm_api", "crm_web", "tripplanner_web"] :
    k => lookup(var.ecs_readonly_root_filesystem, k, false)
  }

  # Task volumes for the SSM agent of ECS Exec (bind volumes on the task ephemeral storage).
  readonly_root_exec_volumes = ["ecs-exec-var-lib-amazon", "ecs-exec-var-log-amazon"]
  readonly_root_exec_mounts = [
    { sourceVolume = "ecs-exec-var-lib-amazon", containerPath = "/var/lib/amazon", readOnly = false },
    { sourceVolume = "ecs-exec-var-log-amazon", containerPath = "/var/log/amazon", readOnly = false },
  ]

  # tmpfs mounts (MiB). nosuid + nodev: nothing there needs set-uid binaries or device files.
  readonly_root_tmpfs_tmp_python = { containerPath = "/tmp", size = 64, mountOptions = ["nosuid", "nodev"] }
  readonly_root_tmpfs_tmp_web    = { containerPath = "/tmp", size = 32, mountOptions = ["nosuid", "nodev"] }
  readonly_root_tmpfs_next_cache = { containerPath = "/app/.next/cache", size = 64, mountOptions = ["nosuid", "nodev"] }

  # What each switch merges into its main container definition. The list is empty while the switch is off, so the
  # rendered JSON stays byte-identical to the definition before AA-1173 (no new revision).
  readonly_root_python_exec_container = {
    readonlyRootFilesystem = true
    mountPoints            = local.readonly_root_exec_mounts
    linuxParameters        = { tmpfs = [local.readonly_root_tmpfs_tmp_python] }
  }
  readonly_root_web_container = {
    readonlyRootFilesystem = true
    linuxParameters        = { tmpfs = [local.readonly_root_tmpfs_tmp_web, local.readonly_root_tmpfs_next_cache] }
  }
  readonly_root_web_exec_container = merge(local.readonly_root_web_container, {
    mountPoints = local.readonly_root_exec_mounts
  })

  readonly_root_booking_api = [for c in [local.readonly_root_python_exec_container] : c if local.readonly_root.booking_api]
  readonly_root_crm_api     = [for c in [local.readonly_root_python_exec_container] : c if local.readonly_root.crm_api]
  readonly_root_crm_web     = [for c in [local.readonly_root_web_exec_container] : c if local.readonly_root.crm_web]
  readonly_root_tp_web      = [for c in [local.readonly_root_web_container] : c if local.readonly_root.tripplanner_web]
  # staff_web.tf apps are keyed cis / booking.
  readonly_root_staff_web = {
    cis     = [for c in [local.readonly_root_web_container] : c if local.readonly_root.cis_admin]
    booking = [for c in [local.readonly_root_web_container] : c if local.readonly_root.booking_admin]
  }
}
