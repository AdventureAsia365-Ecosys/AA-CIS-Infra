# =============================================================================
# AA-246 Track B — AA-CIS root module for account acc2 (aa365)
# Mirrors the architecture of the account-1 root module (../../main.tf) but
# wires ARNs through module outputs instead of literal account-1 ARNs.
# Scope (confirmed): VPC, RDS, ECS, ALB, S3, Secrets, API Gateway, WAF,
# EventBridge (AA-402, 2026-08-14). The CIS Lambdas, the Step Functions pipeline
# and its SQS queues were retired in AA-750 (#88); the STEP_FUNCTIONS_ARN env var
# still passed to the ECS task def below is kept on purpose (unused computed
# string; dropping it would change the task definitions, see AA-750 notes).
# AA-180 (ACPv1 orchestration epic) stays separate and deferred/dead — the
# eventbridge module below is ACPv2's own schedules (daily ingest, weekly
# export, Gate C veto window), not an AA-180 revival.
# AA-477 (2026-08-27): removed the other 2 ACP Lambdas (acp-s3-campaign-planner,
# acp-s4-evaluate) — 0 EventBridge rule, 0 resource policy, 0 invocation ever
# recorded, dead ACPv1 stage-chain source (services/acp_s3/, services/
# acp_s4_evaluate/ in AA-CIS-App). brand_brief_parser, the last "1 ACP" Lambda,
# was retired with the rest in AA-750.
# =============================================================================

locals {
  # Tagging standard (root docs/architecture/tagging-standard.md, FIN-03; S271). The provider default_tags
  # (versions.tf, local.tag_defaults) carry the keys every resource shares: Project, Environment, Owner, ManagedBy,
  # CostCenter and DataClassification (internal unless a resource says otherwise). App and Component are set here and
  # in the module tag maps, NOT in default_tags: a default App would silently bill every future resource that forgets
  # its own App to one app, and the Terraform Plan tag guard (tools/terraform/tag_guard.py) refuses a resource that
  # lacks either key. App is the cost allocation tag the per-App budgets filter on (observability.tf
  # aws_budgets_budget.per_app_monthly, AA-828 / DM-10.1). Resource-level tags win over default_tags for the same key,
  # so these maps never repeat Project, Environment or ManagedBy.
  common_tags = { App = "cis" }

  # Infrastructure used by more than one app: VPC/NAT/subnets, RDS, ALB + VPC-link NLB, WAF, the ECS
  # cluster, the account alert topic, CloudTrail and the AA-272 network diagnostics.
  shared_tags = { App = "shared" }

  cis_app_tags    = { App = "cis" }
  shared_app_tags = { App = "shared" }

  # Breaks the ECS <-> Step Functions mutual module dependency (ECS task def
  # embeds STEP_FUNCTIONS_ARN as an env var; the state machine definition
  # embeds the ECS cluster + task-definition ARNs). Both ARNs are fully
  # deterministic from name + account + region, so build them from vars
  # instead of module outputs — avoids a real dependency cycle without
  # hardcoding an account-specific literal (unlike the account-1 root, which
  # hardcodes the account-1 ARNs directly).
  name_prefix          = "${var.project}-${var.environment}"
  ecs_cluster_arn      = "arn:aws:ecs:${var.aws_region}:${var.account_id}:cluster/${local.name_prefix}-cluster"
  ecs_api_task_def_arn = "arn:aws:ecs:${var.aws_region}:${var.account_id}:task-definition/${local.name_prefix}-api"
  sfn_pipeline_arn     = "arn:aws:states:${var.aws_region}:${var.account_id}:stateMachine:${local.name_prefix}-pipeline"

  # AA-839: the Dev erasure drill switch, the ONLY line a drill PR changes. false = DRY RUN only
  # (ERASURE_APPLY_ENABLED=false). true = apply on, for the approved drill on a synthetic tenant only (root
  # docs/legal/dsar-erasure-runbook.md section 5). The retention window is the admin setting
  # cis.erasure.tenant_retention_days (seed 30 days): the drill sets 0 on Platform › Settings for its run and puts it
  # back after; no env var since AA-1096 l5 (CIS 424 retired the override ERASURE_TENANT_RETENTION_DAYS). A change reaches the tasks only after Terraform Apply AND a CIS Deploy Dev dispatch
  # (the services ignore task_definition; the deploy copies the latest revision and swaps the image).
  erasure_drill = false
}

module "vpc" {
  source = "../../modules/vpc"

  project              = var.project
  environment          = var.environment
  vpc_cidr             = var.vpc_cidr
  availability_zones   = var.availability_zones
  public_subnet_cidrs  = var.public_subnet_cidrs
  private_subnet_cidrs = var.private_subnet_cidrs
  db_subnet_cidrs      = var.db_subnet_cidrs

  # AA-806 step 4: aa-cis-nat-instance-role is in local.tf_managed_role_arns, so it carries the
  # workload boundary like every other role the CI apply role may write.
  permissions_boundary_arn = aws_iam_policy.workload_boundary.arn

  # ADR 0004b (X1 S11): one source group per DB caller (app_security_groups.tf).
  rds_ingress_sg_ids = local.rds_ingress_sg_ids

  # AA-911 (staff_web_edge.tf): browsers reach the ALB's :443 for the staff frontends.
  alb_public_https_cidrs = local.staff_web_public_https_cidrs

  tags = merge(local.shared_app_tags, { Component = "network" }) # AA-828: VPC, subnets, NAT instance + EIP, route tables, SGs
  # S271: the NAT root volume takes volume_tags, which the provider default_tags never reach.
  volume_default_tags = local.tag_defaults
}

module "rds" {
  source = "../../modules/rds"

  project              = var.project
  environment          = var.environment
  db_username          = var.db_username
  db_subnet_group_name = module.vpc.db_subnet_group_name
  sg_rds_id            = module.vpc.sg_rds_id
  apply_immediately    = var.rds_apply_immediately
  # AA-1265: the exported postgresql log may hold row values written before log_error_verbosity = terse (DETAIL
  # lines), so on Dev it follows the erasure promise (30 days, root DM-7.1 row "CloudWatch postgresql log export")
  # instead of the 365-day security class (the module default, which a prod root decides on its own).
  log_retention_days = 30

  # AA-828 / DM-10.3: one instance for CIS + TripPlanner + Booking, owned by Infra. Tag change is
  # AddTagsToResource only (no ModifyDBInstance, no reboot); copy_tags_to_snapshot carries it to
  # new snapshots.
  tags = merge(local.shared_app_tags, { Component = "db", DataClassification = "restricted" })

  depends_on = [module.vpc]
}

module "s3" {
  source = "../../modules/s3"

  project           = var.project
  environment       = var.environment
  allowed_role_arns = var.s3_allowed_role_arns
  tags              = merge(local.common_tags, { Component = "storage", DataClassification = "confidential" })

  # AA-844 (photos_cdn.tf): one bucket-policy statement for the photos CDN's OAC, photos/* only.
  # null while the CDN is gated off. No cycle: bucket -> distribution -> this policy statement.
  bronze_cloudfront_read = local.photos_cdn_on == 1 ? {
    distribution_arn = aws_cloudfront_distribution.photos_cdn[0].arn
    prefix           = local.photos_cdn_prefix
    deny_tag         = local.photos_cdn_reject_tag # AA-1480: a rejected photo is unreadable through the CDN
  } : null
}

module "secrets" {
  source = "../../modules/secrets"

  project     = var.project
  environment = var.environment
  tags        = merge(local.cis_app_tags, { Component = "api", DataClassification = "restricted" })
}

module "elasticache" {
  source = "../../modules/elasticache"

  project            = var.project
  environment        = var.environment
  vpc_id             = module.vpc.vpc_id
  private_subnet_ids = module.vpc.private_subnet_ids
  ingress_sg_ids     = local.redis_ingress_sg_ids                                                              # ADR 0004b (X1 S11), app_security_groups.tf
  tags               = merge(local.cis_app_tags, { Component = "cache", DataClassification = "confidential" }) # only the CIS api reads REDIS_HOST

  depends_on = [module.vpc]
}

# module "efs" (aa-cis-dev-efs: file system, mount targets, chromadb + langgraph access points and its
# security group) is removed (S257, AA-697 drift finding): no task definition mounted it since the
# ChromaDB / LangGraph SqliteSaver era ended, and no app code reads it.

module "alb" {
  source = "../../modules/alb"

  project             = var.project
  environment         = var.environment
  vpc_id              = module.vpc.vpc_id
  public_subnet_ids   = module.vpc.public_subnet_ids
  sg_alb_id           = module.vpc.sg_alb_id
  acm_certificate_arn = var.acm_certificate_arn
  private_subnet_ids  = module.vpc.private_subnet_ids
  vpc_cidr_block      = var.vpc_cidr
  access_logs_bucket  = aws_s3_bucket.diag_alb_logs.id                       # AA-272 diagnostic only
  tags                = merge(local.shared_app_tags, { Component = "edge" }) # AA-828: CIS + Booking (/booking/* rule) behind it

  # AA-931 (crm_edge.tf): CloudFront VPC origin on the NLB -> prefix-list ingress on the NLB
  # group + a second ALB group admitting the NLB group. Plain bool from variables (no resource ref).
  cloudfront_vpc_origin_enabled = local.crm_edge_on == 1

  depends_on = [module.vpc, aws_s3_bucket_policy.diag_alb_logs]
}

module "ecs" {
  source = "../../modules/ecs"

  project     = var.project
  environment = var.environment
  aws_region  = var.aws_region

  private_subnet_ids = module.vpc.private_subnet_ids
  # ADR 0004b (X1 S13c): api and worker on their own groups (app_security_groups.tf).
  sg_api_id    = aws_security_group.cis_api.id
  sg_worker_id = aws_security_group.cis_worker.id

  # AA-1173 (S307): read-only root filesystem switches (ecs_readonly_rootfs.tf).
  readonly_root_filesystem_api    = lookup(var.ecs_readonly_root_filesystem, "cis_api", false)
  readonly_root_filesystem_worker = lookup(var.ecs_readonly_root_filesystem, "cis_worker", false)

  target_group_arn = module.alb.target_group_arn

  # AA-874 S5: the TLS + AUTH replication group (modules/elasticache), the only CIS cache since S6 removed the
  # old plain node. A task-definition change here ships with the next CIS deploy-dev (services ignore
  # task_definition).
  redis_host            = module.elasticache.tls_primary_endpoint
  redis_tls             = true
  redis_auth_secret_arn = module.elasticache.auth_secret_arn
  redis_cluster_id      = module.elasticache.member_cluster_id

  # AA-902: satellite account ID as env (the public CIS repo no longer carries it); acc3 only (AA-998)
  bedrock_acct_primary = local.bedrock_acct_primary
  # AA-1095: acc1 serves Bedrock chat models while acc3 is blocked (CIS connection acc1); reaches the tasks on the next
  # CIS Deploy Dev (the deploy copies the latest task-def revision).
  bedrock_acct_payer = local.bedrock_acct_payer

  # AA-847 lines: the place_shape job (line geometry, Geoapify credits). The flip is false -> true in its own PR;
  # it reaches the tasks on the next CIS Deploy Dev (the deploy copies the latest task-def revision).
  place_shapes_enabled = true
  # AA-988: delete zero-reference orphan segments in every platform recompute (S252: backfill of 7,671 done by the
  # runbook with a snapshot + restore file; DRY RUN after = 0 deletable). Rollback: "report".
  segment_gc_mode = "apply"
  # AA-905 / AA-989: automatic place pipeline for new sources (audit S252 §6 item 8, approved after the AA-905 place
  # backfill finished at $4.31). About $0.006-0.019 per new tour (S252 re-sync + 30-day stage costs). Rollback: false.
  place_pipeline_auto = true
  # AA-779: on since S247 (shadow verdicts read on real blogs first; ADR 0011 in AA-CIS-App). Rollback: "shadow".
  t9_faq_llm_filter = "on"
  # AA-645: S1 writer v2 on the worker, on since S248 (set by hand until S250, now carried here so a template
  # revision keeps it). Rollback to writer v1: false, apply, then CIS deploy-dev.
  s1_writer_v2_enabled = true
  # AA-1049 W3 (S275, tech lead: trial-then-on): the T2 linear orchestrator (Dev trial 5/5 succeeded, linear path,
  # final contract agrees, 0 block codes, 0.17 USD) and the T9 SEO builder (Dev trial 3/3 approved, 0 meta-length
  # holds, 0.21 USD), worker only. T9_REGRESSION_GUARD_MODE stays off. Rollback: null (or "graph" / "off"), apply,
  # then CIS deploy-dev.
  t2_orchestrator = "linear"
  t9_seo_builder  = "on"
  # AA-1049 W3 S1 train (S276, tech lead: "do the smoke, then keep it on"): free replay over 817 stored S1 Masters
  # showed 0 undeclared diffs (D-s1-compose 280, D-s1-status 1); the ~1 USD S1 smoke runs with it on. Rollback: null
  # (or "graph"), apply, then CIS deploy-dev.
  s1_control = "contract"
  # AA-1081 / AA-1077 (S277): the T7 Blog minimum seed (600 words) is the admin-editable setting
  # cis.t7.blog_min_seed_words since S279 (CIS 407, seeded 600); the worker no longer reads T7_BLOG_MIN_SEED_WORDS, so
  # the variable is gone (AA-1096 L6).
  # AA-1018: the daily LLM connection probe (gateway design decision 2, S261: under 1 USD a month). Catalog estimate
  # with every enabled text deployment answering: about 0.0063 USD a day (acc3 9 models 0.0049, acc2 5 candidates
  # 0.00095, openai-direct 2 models 0.0004), about 0.20 USD a month; a refused call costs 0. Rollback: false.
  llm_daily_probe = true

  # AA-1038: the CIS catalog purge notice goes to the public TripPlanner host, served by ECS behind CloudFront
  # (tripplanner_web_edge.tf). The same value as the app default since the Vercel retirement; set here so the target
  # follows var.dns_zone_name.
  tripplanner_revalidate_url = "https://${local.tp_web_host}/api/revalidate/catalog"
  # AA-835 (S6 review): the supply_media_purge job invalidates withdrawn Booking photo copies on the photos CDN.
  photos_cdn_distribution_arn = local.photos_cdn_on == 1 ? aws_cloudfront_distribution.photos_cdn[0].arn : ""
  # AA-1090 R8 (tripplanner_web_edge.tf): the CIS job tripplanner_custom_domain attaches agency domains to the TripPlanner
  # AGENCY distribution (never the public host's). The wildcard the public host serves is on the job's explicit Deny
  # list, on top of the ManagedBy = terraform Deny. "" = custom domains off (no grant, no env).
  tripplanner_custom_domains_enabled            = local.tp_web_edge_on == 1
  tripplanner_agency_distribution_arn           = local.tp_web_edge_on == 1 ? aws_cloudfront_distribution.tripplanner_agency[0].arn : ""
  tripplanner_custom_domain_protected_cert_arns = [aws_acm_certificate.crm_agency.arn]
  # AA-839: data_erasure apply switch, driven by local.erasure_drill above (the retention window is a CIS setting).
  erasure_apply_enabled = local.erasure_drill

  task_cpu              = var.task_cpu
  task_memory           = var.task_memory
  service_desired_count = var.service_desired_count

  # Wired via module outputs (no hardcoded account-1 ARNs) — the two
  # exceptions are ecs_cluster/task_def <-> step_functions, see locals above.
  # X1 S18 (AA-860): api + worker DATABASE_URL = the cis_app DSN (db_migrator.tf). Was the RDS master
  # (aa-cis/dev/rds). AA-1182: the master is RDS-managed now and never an app login; there is no way back to it here.
  secret_rds_arn        = aws_secretsmanager_secret.rds_cis_app.arn
  secret_openai_arn     = var.secret_openai_arn
  secret_admin_arn      = var.secret_admin_arn
  secret_jwt_arn        = var.secret_jwt_arn
  secret_dataforseo_arn = module.secrets.dataforseo_secret_arn
  bronze_bucket_name    = module.s3.bronze_bucket_name
  # AA-1182: the task role's S3 object grant is the bronze and gold buckets only, plus a read of Booking's supplier
  # photos; secrets and Bedrock providers keep the module defaults (inventory: docs/implementation-notes/AA-1182.md).
  gold_bucket_name                 = module.s3.gold_bucket_name
  booking_supply_media_bucket_name = module.environment.booking_supply_media_bucket

  step_functions_arn = local.sfn_pipeline_arn
  # AA-1096 L6: SF_BATCH_THRESHOLD (15) is gone, no app reads it.

  # AmazonECSTaskExecutionRolePolicy alone doesn't grant secretsmanager:GetSecretValue —
  # account 1's execution role has this attached out-of-band; account 2 needs it explicit.
  execution_role_secrets_arn_pattern = "arn:aws:secretsmanager:${var.aws_region}:${var.account_id}:secret:${var.project}/${var.environment}/*"

  # AA-806 step 4: workload boundary on the CIS execution + task roles (cicd_split.tf).
  permissions_boundary_arn = aws_iam_policy.workload_boundary.arn

  # AA-828: App = "cis" on the api/worker services (propagated to their Fargate tasks), task
  # definitions, ECR repo, log group and roles; the cluster is shared with aws_ecs_service.booking.
  tags         = merge(local.cis_app_tags, { Component = "api" }) # the worker service and task definition say worker (module)
  cluster_tags = merge(local.shared_app_tags, { Component = "compute" })

  # AA-828: operator alert e-mail env (api + worker). Send permission: aws_iam_role_policy
  # .cis_ecs_task_ses_send in ses.tf (only this From, only the transactional configuration set).
  ops_alert_email       = var.cis_ops_alert_email
  ses_from_address      = var.ses_from_address
  ses_configuration_set = aws_sesv2_configuration_set.stream["transactional"].configuration_set_name

  # AA-913: the admin page manages the e-mail subscriptions of this topic (grant: alert_recipients.tf)
  # and shows var.alert_email (the Terraform bootstrap subscription) locked. ALERT_EMAIL_TO above stays
  # the ops-mail fallback.
  alerts_topic_arn      = aws_sns_topic.alerts.arn
  alert_bootstrap_email = var.alert_email
  # AA-1171 (D5): the page topic (alert_severity.tf), managed on the same admin page.
  page_topic_arn = aws_sns_topic.page.arn
  # AA-1171 (D7): the management account ID (repo secret MGMT_ACCOUNT_ID, org_access.tf); "" when unset.
  mgmt_account_id = var.org_management_account_id == null ? "" : var.org_management_account_id

  depends_on = [module.vpc, module.alb]
}

module "eventbridge" {
  source = "../../modules/eventbridge"

  project     = var.project
  environment = var.environment
  aws_region  = var.aws_region
  account_id  = var.account_id
  tags        = merge(local.common_tags, { Component = "jobs" })

  # AA-402: same IAM propagation race as AA-287 — this module's event bus,
  # scheduler role, and schedule group needed aa-cis-dev-role's (retired, AA-806) newly-added
  # events:*/scheduler:*/iam:TagRole statements to actually be authorized
  # before they're created. A module-level depends_on was tried first but
  # cascaded to every resource/data-source inside the module (including the
  # DLQ policy, unrelated to these statements), producing a false diff on
  # an already-applied resource — this narrower, variable-gated dependency
  # only touches the 3 resources that actually need it (see
  # modules/eventbridge/variables.tf's iam_propagation_gate).
  iam_propagation_gate = time_sleep.wait_for_iam_propagation.id

  # AA-806 step 4: workload boundary on the ACP scheduler role (cicd_split.tf).
  permissions_boundary_arn = aws_iam_policy.workload_boundary.arn
}

# S263 alert diet (AA-1025): module "monitoring" (the aa-cis-dev-pipeline CloudWatch dashboard, ~2.3 USD/month) is
# removed; the admin overview shows the same ECS numbers.

module "waf" {
  source = "../../modules/waf"

  project        = var.project
  environment    = var.environment
  alb_arn        = module.alb.alb_arn
  rate_limit     = var.waf_rate_limit # AA-1096 L6: was the literal 1000 (rule RateLimit1000 keeps its name)
  vpc_allow_cidr = var.vpc_cidr

  # AA-911 (staff_web_edge.tf): the staff hosts get their own rate rule instead of RateLimit1000.
  staff_web_hosts      = values(local.staff_web_hosts)
  staff_web_rate_limit = var.staff_web_rate_limit

  # S263 alert diet (AA-1025): Dev keeps the WAF log 30 days and only the requests a rule acted on.
  log_retention_days = 30
  log_only_acted_on  = true

  # AA-931: CloudFront VPC-origin requests carry the origin secret; rule CloudFrontOriginAllow lets them
  # past rate + geo (their source is a CloudFront edge address, not the viewer). null = no rule.
  origin_verify_header = local.crm_edge_on == 1 ? {
    name  = local.alb_origin_header_name
    value = random_password.crm_origin_verify[0].result
  } : null

  # AA-1038 (tripplanner_web_edge.tf, S272 cost decision): the TripPlanner web rules live in this ACL (no CLOUDFRONT
  # web ACL of their own), scoped to the TripPlanner host and the origin secret. null while the edge is off.
  tripplanner_web = local.tp_web_edge_on == 1 ? {
    host                 = local.tp_web_host
    viewer_ip_header     = local.tp_web_viewer_ip_header
    rate_limit           = var.tripplanner_web_rate_limit
    model_rate_limit     = var.tripplanner_web_model_rate_limit
    challenge_immunity_s = var.tripplanner_web_challenge_immunity_s
    protected_paths      = local.tp_web_protected_paths
    path_transformations = local.tp_web_path_normalize
  } : null

  # AA-1090 R8 (tripplanner_web_edge.tf): the TripPlanner rules match the distribution's site header instead of the
  # Host, so they cover every agency domain of the planner. null while the edge is off.
  tripplanner_site_header = local.tp_web_edge_on == 1 ? {
    name  = local.tp_web_site_header_name
    value = random_password.tp_web_site_marker[0].result
  } : null

  # AA-1165 (crm_edge.tf): per-viewer rate rule CloudFrontViewerRateLimit on the CloudFront path (CRM partner, agency,
  # client), keyed on the header the CRM viewer-request functions write. null while the edge is off.
  cloudfront_viewer_rate = local.crm_edge_on == 1 ? {
    viewer_ip_header = local.crm_viewer_ip_header
    limit            = var.crm_edge_rate_limit
    count_only       = var.crm_edge_rate_count_only
  } : null

  tags = merge(local.shared_tags, { Component = "edge" }) # AA-828: on the ALB and on the CIS + Booking REST API stages

  # S235 Phase 0: CommonRuleSet started in observe mode (whole group COUNT); enforced since
  # AA-806 S239 (var.waf_common_rules_count_only = false) after the count review + pre-flip test.
  common_rules_count_only = var.waf_common_rules_count_only

  # AA-1092: on the REST API stages every server-to-server call (CRM, staff web -> api-cis / api-booking) leaves through
  # the NAT instance EIP, so RateLimit1000 scopes that one address out; the API hosts are scoped out of GeoBlock
  # (travellers anywhere load catalogue images from api-cis; partner agencies are not limited to the staff list).
  rate_limit_exempt_cidrs = ["${module.vpc.nat_instance_eip}/32"]
  # AA-1111 S2 (root ADR 0006c, tech lead S285): the staff web hosts (CIS admin, Booking admin) leave GeoBlock too, once
  # the CIS, Booking and CRM administrator MFA switches are on (docs/runbooks/staff-admin-mfa.md section D): every
  # administrator session then needs password + TOTP, so the country list no longer guards them (staff travel and use
  # VPNs). The rest of the ACL (CommonRuleSet, rate limits, StaffWebRateLimit) still applies to them.
  geo_exempt_hosts = concat(
    ["api-cis.${var.dns_zone_name}", var.domain_name, local.cd_booking_api_host],
    values(local.staff_web_hosts),
  )

  # S235 Phase 0: same web ACL on the CIS and Booking REST API stages (real client IP -> rate + geo
  # actually apply). The apply role holds apigateway:SetWebACL (cicd_split.tf APIGatewaySetWebACL). AA-1092 (S278
  # audit M24) turns it on in terraform.tfvars, with the two scope-outs above; see var.waf_protect_rest_api_stages.
  rest_api_stage_arns = var.waf_protect_rest_api_stages ? {
    cis     = module.api_gateway.stage_arn
    booking = module.environment.booking_stage_arn
  } : {}

  depends_on = [module.alb]
}

module "api_gateway" {
  source = "../../modules/api_gateway"

  project     = var.project
  environment = var.environment
  aws_region  = var.aws_region
  account_id  = var.account_id
  tags        = merge(local.common_tags, { Component = "edge" })

  alb_dns_name             = module.alb.alb_dns_name
  nlb_dns_name             = module.alb.nlb_dns_name
  vpc_link_id              = module.alb.vpc_link_id
  acm_cert_arn_us_east1    = var.acm_certificate_arn
  domain_name              = var.domain_name
  enable_execution_logging = true # AA-272 diagnostic only
  # S300: per-method detailed metrics off (~9.6 USD/month, grew with every route); API-level metrics stay on.
  enable_detailed_metrics = false
  # AA-1185: the default execute-api endpoint is off; clients use api-cis.<zone> (and the second CIS host).
  disable_execute_api_endpoint = var.api_default_endpoints_disabled

  # AA-876 — throttling without the WAF (deferred per S241). Sized from 14 days of execution logs (21/10/2026):
  # busiest second per method — /content 100, other /auth 20, the two login routes 6. Stage default 50/100 per
  # method; logins 3x their peak; /content 3x its peak (TripPlanner cover images). AA-1096 L6: root variables
  # (variables.tf cis_api_*_throttle_*, same values), published read-only in output platform_limits.
  stage_throttle_rate_limit    = var.cis_api_stage_throttle_rate_limit
  stage_throttle_burst_limit   = var.cis_api_stage_throttle_burst_limit
  login_throttle_rate_limit    = var.cis_api_login_throttle_rate_limit
  login_throttle_burst_limit   = var.cis_api_login_throttle_burst_limit
  content_throttle_rate_limit  = var.cis_api_content_throttle_rate_limit
  content_throttle_burst_limit = var.cis_api_content_throttle_burst_limit

  depends_on = [module.alb, aws_api_gateway_account.this]
}
