# AA-1038 — R5 hosting slice: TripPlanner frontend on ECS behind CloudFront + a CLOUDFRONT-scope web ACL

> **S272 follow-up (tech-lead cost decision):** the CLOUDFRONT web ACL and the JavaScript integration are gone; the
> three rules live in the ALB web ACL `aa-<env>-waf`. See `AA-1038-waf-on-alb.md`. Bullets below marked
> *superseded* describe the first design.

Root ADR 0019 d23 and the S265 tech-lead decision (one Fargate Spot task + CloudFront + a CLOUDFRONT-scope WAF, about
13-15 USD/month on Dev; the Fargate and WAF cost yeses are in the AA-1038 description). Companion PRs: root runbook
`docs/ops/runbooks/tripplanner-web-ecs-cutover.md` + secrets register (merged first), AA-TripPlanner-Web image and
`deploy-web-dev.yml` (merged after this apply).

## Decisions

- **Service like the staff admins, edge like the CRM hosts.** `modules/environment/tripplanner_web.tf` copies the
  `staff_web.tf` / `crm_web.tf` shape (IMMUTABLE ECR, secret shell without a version, desired 0 at create,
  `ignore_changes = [desired_count, task_definition]`, ECS Exec off, no task role, one execution role reading only its
  own secrets). The edge copies `crm_agency_edge.tf`: the same VPC origin on the internal NLB, the same origin-verify
  secret, an ALB :80 host rule below `crm_origin_deny`, the us-east-1 wildcard certificate. No new NLB, VPC origin or
  certificate.
- **Size 0.5 vCPU / 1 GB, not 0.25 / 0.5.** The TripPlanner server renders the catalog pages and keeps the ISR cache
  in process; the staff admins' size leaves no headroom. ~ +2.5 USD/month on Spot.
- *Superseded (rules now in the ALB web ACL):* **Web ACL, three rules (3 USD), first terminating action wins:** `RateLimitPerIp` (3000 / 5 min / viewer IP, 429
  JSON), `RateLimitModelPaths` (100 / 5 min on `/api/browse/search` + `/api/trip/narrate`, 429), `ChallengePlanner`
  (Challenge on a GET with `sec-fetch-dest: document` of a planner page, `/plan`, `/{tenant}/plan` and below, OR a
  model path). The model paths are called only from the planner (AA-TripPlanner-Web `lib/api.ts`), so home,
  destination and tour pages never see an interstitial. A script without the token gets 202 +
  `x-amzn-waf-action: challenge`. Token immunity 4 h (variable). curl health checks send no `sec-fetch-dest`, so they
  are never challenged.
- *Superseded (no integration URL without a paid Bot Control / ATP / ACFP group; full page loads instead):* **The planner's token comes from the AWS WAF JavaScript integration (review S272).** Most ways into the planner are
  client-side Next navigations (header link, home search, tour and destination CTAs): an RSC fetch with
  `sec-fetch-dest: empty`, never challenged, so the document arm alone left those travellers without a token and their
  search and narration got the 202. The output `tripplanner_web_edge.waf_integration_url` (the web ACL's
  `application_integration_url`, a public value) becomes the TripPlanner repository variable
  `TP_WAF_INTEGRATION_URL`, a build arg of the image; the planner loads `challenge.js` from it and gets / refreshes the
  token in the background (also after the 4 h immunity). The document arm stays as the fallback (the planner reloads
  itself once on a challenged call when the integration is missing). A build arg, not a task env: the URL is fixed per
  web ACL and the pages that need it may be prerendered.
- **Every WAF path match URL-decodes, then normalizes (review S272).** CloudFront passes the raw path to the web ACL,
  and the app (Next, WHATWG `new URL`) resolves `%2e` / `%2E` as a dot segment: `/api/browse/%2e/search` and
  `/api/trip/%2e/narrate` reach the model routes, and the app's own edge gate sees the resolved path too. With
  transformation `NONE` those spellings matched neither model rule, so they skipped the model rate and the Challenge.
  Every `uri_path` match in rule 1 and 2 now runs `URL_DECODE` (priority 0) then `NORMALIZE_PATH` (priority 1)
  (`local.tp_web_path_normalize`), so `/./`, `/x/../`, `//` and the encoded dots match the protected path. No extra
  "block `/.`" rule: normalizing matches what the app routes to, and a block would also hit legitimate paths such as
  `/.well-known/`. A `%2f` spelling now matches too (challenged, harmless): the app keeps `%2f` encoded and 404s it.
- **The app must not leave a side door.** A WAF rule sees the path only; the BFF's older spellings of the same calls
  would bypass the Challenge, so the task env `TP_EDGE_GATE=on` makes the BFF refuse them (AA-TripPlanner-Web
  `lib/edgeGate.ts`, 404 `use_protected_path`). `TP_CLIENT_IP_SOURCE=cloudfront`: the app keys its per-IP AI limits on
  `CloudFront-Viewer-Address` (forwarded by `Managed-AllViewerAndCloudFrontHeaders-2022-06`).
- **Caching:** default behaviour `Managed-CachingDisabled` (pages carry the guest cookie on /plan and the BFF answers
  are per traveller; the task's ISR cache serves the pages and the CIS purge notice drops it). `/_next/static/*` uses
  `Managed-CachingOptimized` (content-hashed paths). `/photo-cdn/*` uses its own cache policy
  `aa-tripplanner-<env>-web-photos` (review S272): CachingOptimized's compression plus `?v=` in the cache key, kept one
  day at most (AA-1480: a rejected photo leaves this cache by its TTL),
  because the photo file is versioned by its query (AA-TripPlanner-Web `lib/photoResolve.ts`) and CachingOptimized
  leaves the query out (a new `?v=` would hit the old object for up to a year). Same shape as `photos_cdn.tf`. The
  apply role already holds `cloudfront:*CachePolicy*` (`cicd_split.tf` PhotosCdnCloudFront), so no new grant.
- **DNS:** the `tripplanner.` record moved from `custom_domains.tf` (`vercel_frontend["tripplanner"]`) to
  `aws_route53_record.tripplanner_web[0]` with a moved block (same record, in-place updates only). A CNAME on both sides
  of the switch; `tripplanner_web_dns_on_cloudfront` default false (Vercel target kept as
  `tripplanner_web_vercel_target`); `tripplanner_web_dns_switch_window` default true (TTL 300 -> 60 at the first apply,
  so the window is open long before the switch PR). A precondition refuses the switch without the edge.
- **CIS catalog purge follows the switch:** the CIS api and worker get `TRIPPLANNER_REVALIDATE_URL` =
  `https://tripplanner.<zone>/api/revalidate/catalog` only when the switch is on (`modules/ecs`
  `tripplanner_revalidate_url`, null = the app default, the Vercel host, which is the live host until then). Never "",
  which switches delivery off. It reaches the CIS tasks on the next CIS deploy after the switch apply.
- **Secrets:** `tripplanner/<env>/web` {session_secret, catalog_revalidate_secret, sentry_dsn} filled by
  `tools/identity/tripplanner_web_secret.py` (a new session key: the Vercel copy is a "sensitive" env that cannot be
  read back; the purge key copied from the CIS secret; the web Sentry DSN given on the command line). The edge key
  `tripplanner/<env>/api-key` and the two traveller identity keys (`identity.tf`, each only while it exists) are mapped
  by ARN.
- **ECR create grant:** the apply role may create `aa-booking-*` and `aa-crm-*` repositories only. One more resource ARN
  (`aa-tripplanner-<env>-web`, exact) in `cicd_crm.tf` `CrmEcrRepoManage` (a customer managed policy, its own 6,144
  limit), not in `cicd.tf` (the inline policy is near its 10,240 limit). Bootstrap object: local MFA apply.

## Changed

- New: `modules/environment/tripplanner_web.tf`, `accounts/aa365/tripplanner_web_edge.tf`,
  `tools/identity/tripplanner_web_secret.py` (+ tests), `tools/terraform/tests/test_aa1038_tripplanner_web.py`.
- `accounts/aa365`: `alb_rules.tf` (priority 13), `app_security_groups.tf` (`sg-tp-web`), `environment.tf` (four module
  inputs), `custom_domains.tf` / `custom_domains_variables.tf` (tripplanner. left the Vercel map; listed with the
  frontends), `cicd_crm.tf` (ECR grant), `main.tf` (`tripplanner_revalidate_url` of module ecs).
- `modules/ecs`: `tripplanner_revalidate_url` variable + env on api and worker (empty list while null: no plan change).
- Tests adjusted: `test_aa911_staff_web.py` (the Vercel label parser reads the new variable and ignores
  `description`), `test_aa1004_environment_moves.py` (the AA-1038 module inputs and root-only edge settings).
- `CONTEXT.md`, `tools/identity/README.md`.

## Tradeoffs

- One Spot task: an interruption or a deploy is a short 503 on Dev (circuit breaker + min healthy 100 % keep deploys
  zero-downtime when capacity allows). Prod sizing is a later decision (S265: prod sized later).
- No WAF log group (cost): metrics per rule and sampled requests in the console. Add one (30 days) if the cut-over
  watch needs per-request detail.
- The regional web ACL on the ALB still runs its CommonRuleSet on these requests before `CloudFrontOriginAllow` lets
  them past rate and geo; a false positive there shows as a 403 from the ALB (WAF log `aws-waf-logs-aa-cis-dev`).
- Pages are not cached at CloudFront (the Vercel CDN cached them by `s-maxage`): one small origin hop per page view.

## Should know

### Apply order (orchestrator; step 2 needs the tech lead's MFA window)

1. Root runbook PR merged (secrets register rows). Merge this PR.
2. Local MFA, from `accounts/aa365` on main: `terraform plan -target=aws_iam_policy.tf_apply_crm` then `apply` the same
   target. Expect: 1 in-place update (a new policy version with the extra repository ARN), nothing else.
3. Terraform Apply workflow (CI). Read the plan: creates for the web ACL (us-east-1), the distribution (5-15 min), the
   ALB rule, `sg-tp-web`, ECR repo + lifecycle policy, secret shell, log group, execution role + policy, task
   definition, target group, service, alarm, the deploy role's `app-deploy-web` policy and the CachingOptimized data
   source, the photo cache policy; `aws_route53_record.vercel_frontend["tripplanner"]` has moved to `aws_route53_record.tripplanner_web[0]`
   with ONE in-place change, ttl 300 -> 60 (the target stays the Vercel name). No destroy; the CIS task definitions
   unchanged (the revalidate URL is null until the switch).
4. `python3 tools/identity/tripplanner_web_secret.py --apply --sentry-dsn "<TripPlanner web DSN>"` (MFA admin).
5. *Superseded (no such variable any more):* AA-TripPlanner-Web settings (`TP_WAF_INTEGRATION_URL` = `terraform output -json tripplanner_web_edge` →
   `waf_integration_url`), then its PR (runbook section 1).
- A photo withdrawn from the photos CDN at the same path and `?v=` stays in this distribution's cache too, up to a day
  (AA-1480; the CIS purge invalidates the photos CDN only). To take it off at once the runbook names the invalidation of this distribution, with a trailing
  `*` (`/photo-cdn/<path>*`) because `v` is in the photo cache key: a path with no query and no wildcard does not
  match the objects cached as `/photo-cdn/<path>?v=<hash>`.

### Cost (D-19)

*Superseded, see `AA-1038-waf-on-alb.md` (~ 9.5 USD/month running):* Task 0.5 vCPU / 1 GB Fargate Spot ARM64 ~ 5.0 USD; web ACL 5 + 3 rules 3 + requests (0.60 USD per million) ~ 8.1 USD;
Challenge attempts at Dev volume: cents (to read on the first bill); secret 0.40; alarm 0.10; logs < 0.50; ECR < 0.10;
CloudFront inside the always-free tier. **~ 14.5 USD/month running** (S265 estimate 13-15), ~ 9.5 USD/month at desired
0 (the web ACL bills by the month). The issue's cost Done-when reads Cost Explorer for the first days after the move.
