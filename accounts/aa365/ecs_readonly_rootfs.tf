# =============================================================================
# AA-1173 follow-up (S307): read-only root filesystem for the ECS containers of this cluster (Prowler check
# ecs_task_definitions_containers_readonly_access, S306 triage).
#
# One switch per workload, so the rollout goes one service at a time (canary first) and a rollback is one tfvars line.
# Keys (the only ones accepted):
#   cis_api, cis_worker          modules/ecs aws_ecs_task_definition.api / .worker (CIS image, runs as root)
#   booking_api                  modules/environment booking.tf (uid 10001)
#   cis_admin, booking_admin     modules/environment staff_web.tf (Next.js standalone, uid 10001)
#   crm_api, crm_web             modules/environment crm_app.tf / crm_web.tf (uid 10001)
#   tripplanner_web              modules/environment tripplanner_web.tf (Next.js standalone, uid 10001)
#   db_migrate                   db_migrator.tf below in this root (CIS image, runs as root, one-off task)
# A missing key is false: the task definition renders exactly as before (same JSON, no new revision).
#
# What a true switch adds to the MAIN container (never to the WordPress test sidecar of the Booking admin task):
#   - readonlyRootFilesystem = true;
#   - every path the process writes at runtime, as a writable scratch mount that lives and dies with the task:
#       * root containers (CIS api / worker, DB Migrate): Fargate bind volumes (task ephemeral storage, disk) at /tmp.
#         A bind volume is created root:root 0755, which only a root process can write; the CIS image has no USER.
#       * uid 10001 containers: tmpfs (memory, Fargate since 01/2026) at /tmp, plus /app/.next/cache for Next.js. A
#         tmpfs mount without a mode option is 1777 (kernel default), so the non-root app can write it; its size is a
#         hard cap counted in the task memory only while used.
#   - ECS Exec (services with enable_execute_command): the SSM agent (always root, even in a uid 10001 container)
#     writes /var/lib/amazon and /var/log/amazon; both get a bind volume. AWS documents ECS Exec with a read-only root
#     as unsupported (the agent needs those paths writable); writable volumes on exactly those paths is the pattern
#     AWS container specialists publish and is the canary's ECS Exec check (live steps of the PR).
# The full write-path inventory per image is in docs/implementation-notes/AA-1173.md (S307 part).
#
# Deploy flow (unchanged): an apply registers a new revision that the services ignore (lifecycle ignore_changes); each
# app's deploy copies the family's LATEST revision with only the image swapped, so the switch reaches the task on the
# next deploy of that app. Rollback: set the key back to false and apply (the next deploy copies a writable
# revision), or point the service at the previous revision directly.
# Cost: 0 USD (bind volumes use the 20 GiB ephemeral storage every Fargate task already has; tmpfs uses task memory).
# =============================================================================

variable "ecs_readonly_root_filesystem" {
  description = "AA-1173 (S307): per ECS workload, true runs its main container with a read-only root filesystem plus the writable scratch mounts of its image. Keys: cis_api, cis_worker, booking_api, cis_admin, booking_admin, crm_api, crm_web, tripplanner_web, db_migrate; a missing key is false."
  type        = map(bool)
  default     = {}

  validation {
    condition = alltrue([for k in keys(var.ecs_readonly_root_filesystem) : contains([
      "cis_api", "cis_worker", "booking_api", "cis_admin", "booking_admin", "crm_api", "crm_web", "tripplanner_web",
      "db_migrate",
    ], k)])
    error_message = "ecs_readonly_root_filesystem keys: cis_api, cis_worker, booking_api, cis_admin, booking_admin, crm_api, crm_web, tripplanner_web, db_migrate."
  }
}

locals {
  # DB Migrate (db_migrator.tf): root process, no ECS Exec (run-task without --enable-execute-command); a run-script
  # may write temporary files, so /tmp is a bind volume.
  db_migrate_readonly_root = lookup(var.ecs_readonly_root_filesystem, "db_migrate", false)

  # Merged into the container definition: an empty list while the switch is off, so the rendered JSON stays
  # byte-identical to the definition before AA-1173 (no new revision).
  db_migrate_readonly_root_container = [for c in [{
    readonlyRootFilesystem = true
    mountPoints            = [{ sourceVolume = "tmp", containerPath = "/tmp", readOnly = false }]
  }] : c if local.db_migrate_readonly_root]
}
