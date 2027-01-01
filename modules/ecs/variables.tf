# Existing variables (already in variables.tf)
variable "project" {
  type = string
}

variable "environment" {
  type = string
}

# New variables for ECS Service + ALB integration
variable "aws_region" {
  type    = string
  default = "us-west-1"
}

variable "private_subnet_ids" {
  type        = list(string)
  description = "Private subnets for ECS tasks"
}

# ADR 0004b (X1 S13c): one security group per caller. The shared app group these used to fall back to was removed
# in AA-1185 (S296), so both are required.
variable "sg_api_id" {
  type        = string
  description = "Security group of the api service (accounts/aa365 aws_security_group.cis_api)"
}

variable "sg_worker_id" {
  type        = string
  description = "Security group of the worker service (accounts/aa365 aws_security_group.cis_worker)"
}

variable "target_group_arn" {
  type        = string
  description = "ALB target group ARN"
}

variable "task_cpu" {
  type        = number
  default     = 512
  description = "Fargate task CPU units (256/512/1024/2048/4096)"
}

variable "task_memory" {
  type        = number
  default     = 1024
  description = "Fargate task memory in MB"
}

variable "service_desired_count" {
  type        = number
  default     = 1
  description = "Desired number of ECS tasks"
}

variable "secret_rds_arn" {
  type        = string
  description = "Secrets Manager ARN for DATABASE_URL"
}

variable "secret_openai_arn" {
  type        = string
  description = "Secrets Manager ARN for OPENAI_API_KEY"
}

# AA-23: removed
# variable "secret_langfuse_arn" {
#   type        = string
#   description = "Secrets Manager ARN for LANGFUSE_SECRET_KEY"
# }

variable "secret_admin_arn" {
  description = "ARN of Secrets Manager secret for ADMIN_SECRET"
  type        = string
}

variable "secret_jwt_arn" {
  description = "ARN of Secrets Manager secret for JWT_SECRET (AA-506 — no plaintext fallback allowed)"
  type        = string
}

# AA-23: removed
# variable "secret_langfuse_public_key_arn" {
#   description = "ARN of Langfuse public key secret"
#   type        = string
# }

# AA-23: removed
# variable "secret_langfuse_host_arn" {
#   description = "ARN of Langfuse host secret"
#   type        = string
# }

variable "secret_dataforseo_arn" {
  description = "ARN of Secrets Manager secret for DataForSEO credentials"
  type        = string
  default     = ""
}

variable "step_functions_arn" {
  description = "ARN of the pipeline Step Functions state machine"
  type        = string
  default     = ""
}

variable "execution_role_secrets_arn_pattern" {
  description = "ARN pattern granting the ECS execution role secretsmanager:GetSecretValue, needed to inject task-def secrets. Optional — leave null when the execution role already has this permission out-of-band."
  type        = string
  default     = null
}

variable "redis_host" {
  description = "Redis endpoint injected into container env as REDIS_HOST. Optional — omit to preserve existing behavior."
  type        = string
  default     = null
}

# AA-874 S5: the CIS api + worker on the TLS + AUTH replication group (AA-CIS-App shared/cache/redis_conn.py).
variable "redis_tls" {
  description = "AA-874: env REDIS_TLS=true on api and worker (rediss://, certificate + host name checked). Needs an AA-CIS-App image with shared/cache/redis_conn.py (#983)."
  type        = bool
  default     = false
  nullable    = false
}

variable "redis_auth_secret_arn" {
  description = "AA-874: Secrets Manager ARN of the Redis AUTH token, injected as the secret REDIS_AUTH_TOKEN on api and worker (execution role pattern aa-cis/<env>/*). Null = no AUTH."
  type        = string
  default     = null
  validation {
    # ElastiCache accepts AUTH only over TLS; the app would drop the token with an ERROR, so fail at plan.
    condition     = var.redis_auth_secret_arn == null || var.redis_tls
    error_message = "redis_auth_secret_arn needs redis_tls = true (ElastiCache AUTH works only over TLS)."
  }
}

variable "redis_cluster_id" {
  description = "AA-874: env REDIS_CLUSTER_ID on api and worker, the cache cluster GET /admin/infra/status describes (the replication group's member, <group>-001). Null = the app default (the old node id)."
  type        = string
  default     = null
}

variable "s1_writer_v2_enabled" {
  description = "AA-645: env S1_WRITER_V2 (on/off) on the worker, the S1 writer v2 switch for the A1 admin rewrite (AA-CIS-App services/content_generation/s1_writer_v2_live.py, default off). In Terraform so a template revision from any apply touching this module keeps the live value (lesson S250)."
  type        = bool
  default     = false
  nullable    = false
}

variable "bronze_bucket_name" {
  description = "S3 bronze bucket name for presigned upload URLs (admin_pipeline.py BRONZE_BUCKET env var)"
  type        = string
}

# ── AA-651 — worker ECS service sizing ────────────────────────
# The job runner is I/O-bound (it mostly waits on Bedrock/TypeSafe/DataForSEO), so it needs far
# less CPU than its wall-clock time suggests. 512 matches the api task, which today also
# carries the in-process worker, so this is not a reduction in headroom.
# 01/01/2027: 1024 was too little. The worker sat at 91-99 % during the India wave and was OOM-killed (exit 137).
variable "worker_task_cpu" {
  description = "AA-651 — Fargate CPU units for the worker task (I/O-bound job runner)"
  type        = number
  default     = 512
}

variable "worker_task_memory" {
  description = "AA-651 — Fargate memory (MiB) for the worker task"
  type        = number
  default     = 2048
}

variable "worker_desired_count" {
  description = "AA-651 — baseline worker task count (autoscaling min)"
  type        = number
  default     = 1
}

variable "worker_max_count" {
  description = "AA-651 — autoscaling max worker task count"
  type        = number
  default     = 3
}

variable "permissions_boundary_arn" {
  description = "AA-806 step 4: ARN of the permissions boundary set on every IAM role this module creates (accounts/aa365 passes aa-workload-boundary). Null leaves the roles unbounded."
  type        = string
  default     = null
}

variable "tags" {
  description = "AA-828: tags merged into every taggable resource of this module (the root passes App = \"cis\", DM-10.1). Provider default_tags still add Project/Environment/ManagedBy/Account."
  type        = map(string)
  default     = {}
}

variable "cluster_tags" {
  description = "AA-828: tags merged over var.tags on the ECS cluster only (the root passes App = \"shared\": the AA-Booking service runs in this cluster too)."
  type        = map(string)
  default     = {}
}

# ── AA-828 — operator alert e-mail (SES, accounts/aa365/ses.tf) ──
variable "ops_alert_email" {
  description = "AA-828 — operator mailbox for CIS alert e-mails (ALERT_EMAIL_TO; spend budget crossings). Empty = the app sends no e-mail."
  type        = string
  default     = ""
}

variable "ses_from_address" {
  description = "AA-828 — SES_FROM_ADDRESS; must equal the ses:FromAddress the task role may send as (accounts/aa365 var.ses_from_address)."
  type        = string
  default     = ""
}

variable "ses_configuration_set" {
  description = "AA-828 — SES_CONFIGURATION_SET; the transactional stream the task role may send through (ses.tf)."
  type        = string
  default     = ""
}

# ── AA-913 — alert recipients managed from the CIS admin page (accounts/aa365/alert_recipients.tf) ──
variable "alerts_topic_arn" {
  description = "AA-913 — ALERTS_TOPIC_ARN: the alerts topic whose e-mail subscriptions the admin page manages; empty = page read-only/not configured."
  type        = string
  default     = ""
}

variable "alert_bootstrap_email" {
  description = "AA-913 — ALERT_BOOTSTRAP_EMAIL: the Terraform-managed subscription of the alerts topic, shown locked in the admin page."
  type        = string
  default     = ""
}

variable "page_topic_arn" {
  description = "AA-1171 (D5) — PAGE_TOPIC_ARN: the page-severity topic whose e-mail subscriptions the admin page manages next to the alerts topic; empty = only the alerts topic is managed."
  type        = string
  default     = ""
}

variable "mgmt_account_id" {
  description = "AA-1171 (D7) — AWS_MGMT_ACCOUNT_ID: the AA management account ID, shown on the alerts catalogue's static budget rows; empty = not configured."
  type        = string
  default     = ""
}

variable "bedrock_acct_primary" {
  description = "AA-902: acc3 (the only Bedrock satellite, AA-998) account ID, env BEDROCK_ACCT_PRIMARY on api and worker"
  type        = string
  default     = ""
}

variable "bedrock_acct_payer" {
  description = "AA-1095: acc1 (serves Bedrock chat models while acc3 is blocked; root ADR 0001a Note S278) account ID, env BEDROCK_ACCT_PAYER on api and worker"
  type        = string
  default     = ""
}

variable "place_shapes_enabled" {
  description = "AA-847: env PLACE_SHAPES_ENABLED (on/off) on api and worker, the place_shape job's kill switch (default off)."
  type        = bool
  default     = false
}

variable "place_pipeline_auto" {
  description = "AA-905/AA-989: env PLACE_PIPELINE_AUTO (on/off) on api and worker. On = automatic place_extract also for sources with no place build (paid, cents per tour); off (default) = only already-built sources are re-synced."
  type        = bool
  default     = false
}

variable "llm_daily_probe" {
  description = "AA-1018: env LLM_DAILY_PROBE (on/off) on api and worker, the daily LLM connection probe switch (AA-CIS-App services/jobs/llm_probe_job.py; one tiny paid call per enabled text deployment a day). Default off."
  type        = bool
  default     = false
  nullable    = false
}

variable "segment_gc_mode" {
  description = "AA-988: env SEGMENT_GC_MODE on api and worker for the recompute job's segment_gc stage: report (default), apply or off."
  type        = string
  default     = "report"
  validation {
    condition     = contains(["report", "apply", "off"], var.segment_gc_mode)
    error_message = "segment_gc_mode must be report, apply or off."
  }
}

variable "erasure_apply_enabled" {
  description = "AA-839: env ERASURE_APPLY_ENABLED (true/false) on api and worker. The data_erasure apply runs only when true; default false (DRY RUN only)."
  type        = bool
  default     = false
}

variable "t9_faq_llm_filter" {
  description = "AA-779: env T9_FAQ_LLM_FILTER on the worker — off (no model call), shadow (record the LLM verdicts, deliver the deterministic list) or on (deliver the LLM-kept list; needs CIS ADR 0011 accepted)."
  type        = string
  default     = "off"
  validation {
    condition     = contains(["off", "shadow", "on"], var.t9_faq_llm_filter)
    error_message = "t9_faq_llm_filter must be off, shadow or on."
  }
}

variable "t2_orchestrator" {
  description = "AA-1049 (CIS ADR 0020): env T2_ORCHESTRATOR on the worker — linear (the small linear T2 orchestrator, services/content_generation/t2_orchestrator.py) or graph (main's LangGraph + T3 path). null = not set (the app default, graph); no env on the task definition."
  type        = string
  default     = null

  validation {
    condition     = var.t2_orchestrator == null ? true : contains(["linear", "graph"], var.t2_orchestrator)
    error_message = "t2_orchestrator must be null, linear or graph."
  }
}

variable "t9_seo_builder" {
  description = "AA-1049 (CIS ADR 0020): env T9_SEO_BUILDER on the worker — on (code composes the T9 meta and slug first, services/acp_content_writing/seo_builder.py) or off (main's SEO fit call). null = not set (the app default, off); no env on the task definition."
  type        = string
  default     = null

  validation {
    condition     = var.t9_seo_builder == null ? true : contains(["on", "off"], var.t9_seo_builder)
    error_message = "t9_seo_builder must be null, on or off."
  }
}

variable "s1_control" {
  description = "AA-1049 (CIS ADR 0020, S1 train): env S1_CONTROL on the worker — contract (the S1 train: code-composed contract fields, the s1 route rows, the deterministic local fix, the class router; services/content_generation/s1_train.py) or graph (main's A1 path). null = not set (the app default, graph); no env on the task definition."
  type        = string
  default     = null

  validation {
    condition     = var.s1_control == null ? true : contains(["contract", "graph"], var.s1_control)
    error_message = "s1_control must be null, contract or graph."
  }
}

variable "tripplanner_revalidate_url" {
  description = "AA-1038: TRIPPLANNER_REVALIDATE_URL of the CIS api and worker (the TripPlanner catalog purge endpoint). null = not set (the app default, the public TripPlanner host since the Vercel retirement); the root sets the public host of its zone. Never empty (\"\" switches delivery off)."
  type        = string
  default     = null

  validation {
    condition     = var.tripplanner_revalidate_url == null || can(regex("^https://[a-z0-9.-]+/api/revalidate/catalog$", var.tripplanner_revalidate_url))
    error_message = "tripplanner_revalidate_url must be null or https://<host>/api/revalidate/catalog."
  }
}

variable "tripplanner_custom_domains_enabled" {
  description = "AA-1090: turn the CIS custom-domain grant and env on (the root sets it with the TripPlanner edge); a plan-time boolean so count never waits on a distribution ARN."
  type        = bool
  default     = false
}

variable "tripplanner_agency_distribution_arn" {
  description = "AA-1090 R8: ARN of the TripPlanner AGENCY CloudFront distribution (accounts/aa365/tripplanner_web_edge.tf, aws_cloudfront_distribution.tripplanner_agency: agency domains only, never the public TripPlanner host). Gives the CIS task role the tripplanner_custom_domain policy (tagged ACM certificates in us-east-1, Get / UpdateDistribution on this distribution only) and the CIS api + worker the env TP_AGENCY_DISTRIBUTION_ID (the agency-domain job). Empty = custom domains off: no grant, no env."
  type        = string
  default     = ""

  validation {
    condition     = var.tripplanner_agency_distribution_arn == "" || can(regex("^arn:aws:cloudfront::[0-9]{12}:distribution/[A-Z0-9]+$", var.tripplanner_agency_distribution_arn))
    error_message = "tripplanner_agency_distribution_arn must be a CloudFront distribution ARN or empty."
  }
}

variable "tripplanner_custom_domain_protected_cert_arns" {
  description = "AA-1090 R8: us-east-1 ACM certificates the agency-domain job may never tag, untag or delete (an explicit Deny on top of the ManagedBy = terraform Deny), e.g. the wildcard the public TripPlanner host serves. At least one when custom domains are on (an empty Resource list is not a valid policy)."
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for a in var.tripplanner_custom_domain_protected_cert_arns : can(regex("^arn:aws:acm:us-east-1:[0-9]{12}:certificate/", a))])
    error_message = "tripplanner_custom_domain_protected_cert_arns must hold us-east-1 ACM certificate ARNs."
  }
}

variable "photos_cdn_distribution_arn" {
  description = "AA-835: ARN of the photos CloudFront distribution (accounts/aa365/photos_cdn.tf). Gives the CIS task role cloudfront:CreateInvalidation on it and the api and worker env PHOTO_CDN_DISTRIBUTION_ID (the supply_media_purge job; AA-1480: rejected photos). Empty = CDN gated off: no grant, no env."
  type        = string
  default     = ""
}

# ── AA-1182 (S296, S295 security audit SA-05 + SA-66): the task role's S3, Secrets Manager and Bedrock grants
# (ecs_task_data_access, a customer managed policy) name what the CIS code calls instead of "*". Each list below is the
# inventory in docs/implementation-notes/AA-1182.md (code path per entry); a new bucket, secret or Bedrock provider the
# CIS code starts to use needs a line here first, applied locally with the MFA admin profile (bootstrap object).
variable "gold_bucket_name" {
  description = "AA-1182: the CIS gold bucket (modules/s3). The task role reads and writes only its tenant backup prefix exports/tenants/ (AA-CIS-App services/tenant_backup/store.py) and may list it; published-tour and webhook objects stay out of reach."
  type        = string
}

variable "booking_supply_media_bucket_name" {
  description = "AA-1182: the Booking supply-media bucket (modules/environment booking_media.tf). CIS reads supplier photos there (AA-CIS-App services/supply_content/photos.py); the bucket policy grants the same read and denies every CIS write. Empty = no grant."
  type        = string
  default     = ""
}

variable "runtime_secret_names" {
  description = "AA-1182: secrets under <project>/<environment>/ the CIS code reads by name at run time with the task role (GetSecretValue). Values injected by the task definition (DATABASE_URL, JWT_SECRET, ADMIN_SECRET, OPENAI_API_KEY, DATAFORSEO_*, REDIS_AUTH_TOKEN) are read by the execution role and are not listed. Code path per name: docs/implementation-notes/AA-1182.md."
  type        = list(string)
  default = [
    "rds-app-user",                # api/core/aa544_tenant_pool.py (tenant pool, aa_app_user)
    "admin-secret-preview",        # api/core/staff_credential.py (deleted secret: kept so the read stays ResourceNotFound, not AccessDenied)
    "typesafe",                    # shared/secrets.py + shared/llm_client/connections.py (provider kind)
    "dataforseo",                  # shared/llm_client/connections.py (provider kind)
    "geoapify",                    # shared/secrets.py + shared/llm_client/connections.py (provider kind)
    "gdrive-photo-reader",         # services/photos/drive.py
    "sentry-dsn-api",              # shared/sentry_init.py
    "tripplanner-revalidate-hmac", # services/jobs/tripplanner_purge_job.py
  ]

  validation {
    condition     = alltrue([for n in var.runtime_secret_names : can(regex("^[a-z0-9][a-z0-9-]*$", n)) && !contains(["rds", "db-migrator"], n)])
    error_message = "runtime_secret_names are bare secret names (lower case, digits, dashes); never rds or db-migrator (the master and migrator DSNs stay denied)."
  }
}

variable "bedrock_invoke_providers" {
  description = "AA-1182 (SA-66): Bedrock model providers the CIS task role may invoke on this account directly (the acc2 rows of shared.llm_model_deployment and the embedding models: Amazon Nova / Titan, Anthropic, Cohere Embed v4, Meta Llama 4, Moonshot Kimi). The grant covers their foundation models in any region and this account's cross-region inference profiles (us. / global.) of them. Chat on acc1 / acc3 goes through the satellite roles and is not limited here."
  type        = list(string)
  default     = ["amazon", "anthropic", "cohere", "meta", "moonshotai"]

  validation {
    condition     = length(var.bedrock_invoke_providers) > 0 && alltrue([for p in var.bedrock_invoke_providers : can(regex("^[a-z0-9-]+$", p))])
    error_message = "bedrock_invoke_providers are lower-case provider prefixes of Bedrock model ids (e.g. cohere), at least one."
  }
}

variable "readonly_root_filesystem_api" {
  description = "AA-1173 (S307): true runs the api container with a read-only root filesystem, a bind volume at /tmp and the two ECS Exec agent volumes (accounts/aa365 ecs_readonly_rootfs.tf, key cis_api). False renders the task definition exactly as before."
  type        = bool
  default     = false
}

variable "readonly_root_filesystem_worker" {
  description = "AA-1173 (S307): the same for the worker container (key cis_worker)."
  type        = bool
  default     = false
}
