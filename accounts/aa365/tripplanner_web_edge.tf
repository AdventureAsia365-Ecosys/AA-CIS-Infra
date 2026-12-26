# =============================================================================
# AA-1038 R5 hosting (root ADR 0019 d23, S265 tech-lead decision: one Fargate Spot task + CloudFront + WAF; the
# Fargate and WAF cost yeses are in the AA-1038 description; S272 tech-lead decision: the WAF rules move into the ALB
# web ACL, about 9.5 USD a month in all) — the edge of the TripPlanner frontend on ECS
# (modules/environment/tripplanner_web.tf).
#
#   viewer -> CloudFront tripplanner.<zone>  (viewer-request function: + x-aa-viewer-ip; + X-AA-Origin: <the
#             crm_edge.tf secret>)
#          -> the shared VPC origin on the internal NLB (crm_edge.tf) -> ALB :80, its web ACL aa-<env>-waf (the
#             TripPlanner rules below), then the listener rules (alb_rules.tf order)
#             tripplanner_web  (Host + secret, any path) -> the TripPlanner web service
#             crm_origin_deny  (crm_edge.tf)             -> 403 for anything else that came through CloudFront
#
# The VPC origin and the origin-verify secret are the ones every CloudFront host of this ALB uses (crm_edge.tf): the
# secret proves "came through one of our distributions"; the Host rule picks the service, and CloudFront only accepts a
# viewer Host that is an alias of the distribution. The regional web ACL on the ALB inspects these requests with its
# CommonRuleSet, then the TripPlanner rules, then lets them past its rate and geo rules (CloudFrontOriginAllow,
# modules/waf).
#
# Caching: pages and /api/* are never cached at the edge (CachingDisabled: the guest cookie of /plan, per-traveller
# answers; the task serves pages from its own ISR cache, which the CIS purge notice drops). The immutable build chunks
# (/_next/static/*, content-hashed paths) use CachingOptimized. The photo proxy (/photo-cdn/*) uses its own policy
# (tripplanner_web_photos): CachingOptimized's compression plus ?v= in the cache key, because a photo file is
# versioned by its query (AA-TripPlanner-Web lib/photoResolve.ts), not by its path; CachingOptimized drops the query
# and would serve the old file for a new ?v= (review S272). A copy lives here for one day at most (AA-1480 slice 5b): a
# photo rejected in CIS is closed and invalidated on the photos CDN only, so a copy already in THIS cache is served
# until it expires, up to a day after the reject; then CloudFront asks again and gets the refusal. To take a photo off
# at once, the runbook names the invalidation of this distribution.
#
# Bot and abuse rules: three rules in the EXISTING regional web ACL of the ALB, aa-<env>-waf (modules/waf, input
# tripplanner_web of module "waf" in main.tf). S272 tech-lead decision (cost): no CLOUDFRONT-scope web ACL of its own
# (was aa-tripplanner-<env>-web: 5 USD/month fixed) and no Bot Control. AWS WAF returns a JavaScript integration URL
# (challenge.js) only for a web ACL with a paid intelligent-threat group (Bot Control / ATP / ACFP), so the planner's
# background token never existed; the app now opens the planner with a full page load instead (AA-TripPlanner-Web).
# Each rule is scoped to Host tripplanner.<zone> AND the exact origin secret, and runs after CommonRuleSet and before
# VpcLinkInternalAllow / CloudFrontOriginAllow (modules/waf local.rule_priorities); no other host is touched.
#   2 TripPlannerRateLimitPerIp       per viewer address, var.tripplanner_web_rate_limit per 5 minutes -> 429 JSON
#   3 TripPlannerRateLimitModelPaths  the protected paths (local.tp_web_protected_paths): GET /api/browse/search,
#                                     POST /api/trip/narrate and POST /api/trip/chat (the calls that reach a model;
#                                     chat: AA-1041) and POST /api/trip/send ("Send to advisor": stores a traveller's
#                                     contact for an agency),
#                                     per viewer address, var.tripplanner_web_model_rate_limit -> 429
#   4 TripPlannerChallengePlanner     Challenge (silent JavaScript proof, no puzzle) on a document navigation of a
#                                     planner page (GET with sec-fetch-dest: document on /plan, /{tenant}/plan and
#                                     below) and on the protected paths. Every in-site link into the planner is a full
#                                     document load (AA-TripPlanner-Web), so the browser gets its aws-waf-token on that
#                                     load; a script without the token gets HTTP 202 + x-amzn-waf-action: challenge and
#                                     never reaches the app. On a challenged model call the planner reloads itself
#                                     once (then shows its bot-check notice); a challenged send keeps the form and
#                                     asks the traveller to reload. Home, destination and tour pages never see an
#                                     interstitial. The app answers the older spellings of the three calls 404
#                                     (AA-TripPlanner-Web lib/edgeGate.ts, task env TP_EDGE_GATE=on), so no model call
#                                     and no lead passes outside rules 3 and 4. On ECS these rules are the whole bot
#                                     check of the three calls (Vercel BotID left with the Vercel project, AA-1038).
#   Every path match of rules 3 and 4 runs URL_DECODE then NORMALIZE_PATH (local.tp_web_path_normalize), and a
#   protected path matches with CONTAINS, so a dot-segment spelling (/api/browse/%2e/search, /api/trip/./narrate,
#   /x/../api/trip/send, and a LEADING one: /%2e%2e/api/trip/send, /../api/browse/search, /./api/trip/narrate), which
#   the app resolves to the protected route, is rate-limited and challenged like the plain path. NORMALIZE_PATH keeps a
#   back-reference at the start of the path, so EXACTLY let the leading spellings through (review S272).
#   Token: the ALB web ACL issues it for the request's host (tripplanner.<zone>, the Host CloudFront forwards), so no
#   token domain list is needed; lifetime var.tripplanner_web_challenge_immunity_s (default 4 h), set on the rule, so
#   the ACL default stays as it is for the other hosts.
#   Viewer address: at the ALB the source address is CloudFront's. The viewer-request function below writes the
#   viewer's own address into local.tp_web_viewer_ip_header on every request (over any value the viewer sent); the
#   two rate rules key on that header (FORWARDED_IP). Not X-Forwarded-For: AWS WAF takes its first address, which the
#   viewer writes. The rules see only the requests that reach the ALB (CloudFront serves cached build chunks and
#   photos itself), so the per-IP limit counts pages, BFF calls and cache misses.
#   No extra WAF log: the ACL's log keeps the requests a rule acted on (30 days, modules/waf).

# DNS (root runbook docs/ops/runbooks/tripplanner-web-ecs-cutover.md): tripplanner.<zone> is a CNAME to the distribution.
# The cut-over switch and its Vercel rollback target were removed at the Vercel retirement (runbook section 4, S272):
# the aa-tripplanner Vercel project is gone, so a CNAME to Vercel would be a takeover risk. Rollback from here is a
# redeploy of the ECS service, not a DNS change. var.tripplanner_web_dns_switch_window keeps the 60 s TTL option for a
# later move of this host (off since the retirement: 300 s). The record moved here from custom_domains.tf
# (vercel_frontend["tripplanner"]) with a moved block: the same Route 53 record, never destroyed.
#
# Certificate: the us-east-1 wildcard *.<zone> of crm_agency_edge.tf (chosen while tripplanner. still CNAMEd to Vercel:
# a certificate naming it would have failed CAA, critic C1). A certificate can serve several distributions.
#
# AA-1090 R8 (root ADR 0019 b4; tech lead S278 D10 / D13 NEW-D) — an agency's own domain for its planner. Agency domains
# live on a SECOND distribution, aws_cloudfront_distribution.tripplanner_agency (same origin, behaviours, function and
# headers as tripplanner_web; no alias of its own; the CloudFront default certificate), so the public host keeps its
# Terraform wildcard and is never on a certificate that depends on an agency's DNS. The CIS job tripplanner_custom_domain
# (AA-CIS-App services/jobs/tripplanner_custom_domain_job.py) requests a host's ACM certificate in us-east-1, waits for
# the agency's validation record, then keeps ONE edge certificate on the agency distribution naming every attached host
# and swaps its aliases and viewer certificate in one UpdateDistribution; a host whose validation record disappears is
# detached by the job (pending-certificate guard, daily renewal check) so the other agencies keep a valid certificate.
# So, from the first apply of this change:
#   * the public distribution tripplanner_web stays fully Terraform's (aliases = local.tp_web_host, the wildcard);
#   * on tripplanner_agency, aliases and viewer_certificate are the job's (lifecycle ignore_changes there); with no
#     agency host left the job puts back no alias and the default certificate, the values Terraform set;
#   * every alias reaches the TripPlanner web service: both distributions add the site header
#     local.tp_web_site_header_name = a random secret (origin custom header: CloudFront overwrites a viewer's value)
#     and the ALB rule tripplanner_web_alias forwards on that header + the origin secret, whatever the Host (the
#     Host rule tripplanner_web stays for the public host);
#   * the three TripPlanner WAF rules match the site header instead of the Host (module "waf" input
#     tripplanner_site_header), so the rate limits and the Challenge carry over to every agency domain;
#   * the CIS task role gets exactly the edge rights on the agency distribution (modules/ecs policy
#     tripplanner_custom_domain) and the CIS api and worker the env TP_AGENCY_DISTRIBUTION_ID (main.tf module "ecs").
# Apply order (CloudFront takes minutes to deploy the origin header): 1. -target the public distribution, the
# site-header secret and the alias rule; 2. the rest (agency distribution, WAF scope, IAM, ECS env). Applying everything
# at once only leaves the WAF rules unmatched for the few minutes the public distribution is deploying (fail open on
# the rate limit, never a 403).
# Cost of R8 (est., docs/audits/2026-11-15-S281-tp-custom-domain in the root repo): the second distribution has no fixed
# fee (CloudFront pay-as-you-go bills requests and data only, in the always-free tier on Dev), ACM public certificates
# 0 USD, alternate domain names 0 USD (SNI), the ALB rule inside the LCU rule allowance, the site header and the policy
# 0, the job's API calls free (ACM / CloudFront control plane); agency traffic is billed like the public host's.
# About 0 USD a month.
#
# Cost (us-west-1 / global, est., D-19): 3 rules x 1 USD/month in the existing ALB web ACL (no web ACL fee: that ACL
# is paid already) + 0.60 USD per million requests it inspects; Challenge responses are billed per attempt (AWS WAF
# pricing, CAPTCHA / Challenge), cents at Dev volume; the viewer-request function: CloudFront Functions 0.10 USD per
# million invocations after the always-free 2M a month (shared with crm_edge.tf), 0 on Dev; the photo cache policy
# costs nothing; CloudFront and the VPC origin inside the always-free tier (1 TB, 10M requests); ACM, Route 53 alias
# queries 0; one ALB rule inside the LCU rule allowance. ~ 3.1 USD/month for the edge (was ~ 8.5 with the CLOUDFRONT
# web ACL); with the task (tripplanner_web.tf, ~ 6 USD) ~ 9.5 USD/month on Dev. Vercel Hobby cost nothing, so the
# delta of the move is the same figure.
# =============================================================================

variable "tripplanner_web_edge_enabled" {
  description = "AA-1038: create the TripPlanner web edge (CloudFront distribution and its viewer-request function, the three TripPlanner rules in the ALB web ACL, ALB host rule). Needs the CRM edge (crm_edge_enabled and custom_domains_enabled): it reuses its VPC origin, origin secret and wildcard certificate."
  type        = bool
  default     = true
}

variable "tripplanner_web_dns_switch_window" {
  description = "AA-1038: true gives tripplanner.<zone> a 60 s TTL (300 s otherwise) while a move of this host and its rollback are possible. Apply it at least 30 minutes before the record changes. Off since the Vercel retirement (S272)."
  type        = bool
  default     = false
}

variable "tripplanner_web_rate_limit" {
  description = "AA-1038: requests per 5 minutes per viewer IP on the TripPlanner host (WAF rule TripPlannerRateLimitPerIp in the ALB web ACL): pages, BFF calls and the cache misses of chunks and photos that reach the ALB."
  type        = number
  default     = 3000

  validation {
    condition     = var.tripplanner_web_rate_limit >= 100
    error_message = "tripplanner_web_rate_limit must be at least 100 (the AWS WAF rate-based minimum is 10; a page load is dozens of requests)."
  }
}

variable "tripplanner_web_model_rate_limit" {
  description = "AA-1038: requests per 5 minutes per viewer IP on the protected paths, the model calls and Send to advisor (WAF rule TripPlannerRateLimitModelPaths in the ALB web ACL). The app's own per-session / per-IP / per-agency limits and the daily spend cap stay underneath."
  type        = number
  default     = 100

  validation {
    condition     = var.tripplanner_web_model_rate_limit >= 10
    error_message = "tripplanner_web_model_rate_limit must be at least 10 (the AWS WAF rate-based minimum)."
  }
}

variable "tripplanner_web_challenge_immunity_s" {
  description = "AA-1038: seconds a solved Challenge (the aws-waf-token) stays valid. A traveller who stays on the planner longer gets a challenged model call until the next page load."
  type        = number
  default     = 14400

  validation {
    condition     = var.tripplanner_web_challenge_immunity_s >= 300 && var.tripplanner_web_challenge_immunity_s <= 259200
    error_message = "tripplanner_web_challenge_immunity_s must be between 300 and 259200 (AWS WAF limits)."
  }
}

locals {
  tp_web_edge_on   = var.tripplanner_web_edge_enabled && local.crm_edge_on == 1 ? 1 : 0
  tp_web_host      = "tripplanner.${var.dns_zone_name}"
  tp_web_edge_tags = merge(local.tp_tags, { Component = "edge", Issue = "AA-1038" })

  # The header the viewer-request function writes with the viewer's address: the key of the two WAF rate rules.
  tp_web_viewer_ip_header = "x-aa-viewer-ip"

  # The protected BFF paths (AA-TripPlanner-Web lib/botCheck.ts SEARCH_PATH / NARRATE_PATH / SEND_PATH / CHAT_PATH):
  # the calls that reach a model (search, narration and, AA-1041, the planning chat) and "Send to advisor", which
  # stores a traveller's contact for an agency (review S272: on Vercel BotID guarded it; on ECS only these rules do). Rate rule 3 and the Challenge rule 4 match a path that CONTAINS one
  # of these after the transformations below (a leading /../ survives NORMALIZE_PATH; review S272).
  tp_web_protected_paths = ["/api/browse/search", "/api/trip/narrate", "/api/trip/send", "/api/trip/chat"]

  # Text transformations on every uri_path match of the TripPlanner WAF rules, in this order (priority = index):
  # URL_DECODE, then NORMALIZE_PATH (drops /./, resolves /x/../, folds //; a leading /../ or /./ stays). CloudFront
  # passes the raw path and the app (Next, WHATWG new URL) resolves %2e / %2E as a dot segment, so
  # /api/browse/%2e/search reaches the search route; with NONE that spelling matched neither model rule and skipped the
  # Challenge and the model rate (review S272). Matching the path the app routes to is the point: the rules see the
  # same path the route handler sees, up to a leading back-reference, which the CONTAINS match covers.
  tp_web_path_normalize = ["URL_DECODE", "NORMALIZE_PATH"]

  # Cached at the edge, each with its cache policy; everything else is CachingDisabled.
  tp_web_static_path = "/_next/static/*"
  tp_web_photo_path  = "/photo-cdn/*"

  # AA-1090 R8: the header the distribution adds to every origin request (value: random_password.tp_web_site_marker).
  # The ALB alias rule and the three WAF rules match it, so every alias of this distribution is the TripPlanner web.
  tp_web_site_header_name = "x-aa-tp-site"

  # TTL of the tripplanner. record: 60 s during a switch window, else the 300 s it had in custom_domains.tf.
  tp_web_dns_ttl = var.tripplanner_web_dns_switch_window ? 60 : 300
}

# AA-1090 R8: the site header's value. A secret like the origin secret (crm_edge.tf): it is the only proof, at the ALB,
# that a request came through THIS distribution, whatever its Host.
resource "random_password" "tp_web_site_marker" {
  count   = local.tp_web_edge_on
  length  = 40
  special = false
}

data "aws_cloudfront_cache_policy" "caching_optimized" {
  count = local.tp_web_edge_on
  name  = "Managed-CachingOptimized"
}

# /photo-cdn/*: CachingOptimized's TTLs (1 s / 1 day / 1 year, on the origin's Cache-Control) and compression, plus the
# photo version ?v= in the cache key. Only v: any other query is neither a key nor forwarded (the CDN file needs none).
# CreateCachePolicy: cicd_split.tf PhotosCdnCloudFront (cloudfront:*CachePolicy*).
resource "aws_cloudfront_cache_policy" "tripplanner_web_photos" {
  count = local.tp_web_edge_on

  name        = "aa-tripplanner-${var.environment}-web-photos"
  comment     = "AA-1038: TripPlanner /photo-cdn/* proxy, kept one day at most, cache key = path + ?v="
  min_ttl     = 1
  default_ttl = 86400
  max_ttl     = 86400 # the files say max-age one year; a rejected photo must leave this cache within a day (AA-1480)

  parameters_in_cache_key_and_forwarded_to_origin {
    cookies_config {
      cookie_behavior = "none"
    }
    headers_config {
      header_behavior = "none"
    }
    query_strings_config {
      query_string_behavior = "whitelist"
      query_strings {
        items = ["v"]
      }
    }
    enable_accept_encoding_gzip   = true
    enable_accept_encoding_brotli = true
  }
}

# -----------------------------------------------------------------------------
# Viewer-request function: writes the viewer's address into local.tp_web_viewer_ip_header (the WAF rate key, see the
# header). On every behaviour: a cache miss of a chunk or a photo reaches the ALB too and must carry the key.
# CreateFunction: cicd_crm.tf CrmCloudFrontEdge (cloudfront:*Function*).
# -----------------------------------------------------------------------------
resource "aws_cloudfront_function" "tripplanner_web_viewer_ip" {
  count = local.tp_web_edge_on

  name    = "aa-tripplanner-${var.environment}-web-viewer-ip"
  runtime = "cloudfront-js-2.0"
  comment = "AA-1038: viewer address header for the WAF rate rules"
  publish = true
  code = templatefile("${path.module}/cloudfront_functions/tripplanner_web_viewer_ip.js", {
    header_name = local.tp_web_viewer_ip_header
  })

  tags = local.tp_web_edge_tags
}

# -----------------------------------------------------------------------------
# CloudFront distribution: the shared VPC origin (crm_edge.tf), the wildcard certificate (crm_agency_edge.tf).
# -----------------------------------------------------------------------------
resource "aws_cloudfront_distribution" "tripplanner_web" {
  count = local.tp_web_edge_on

  enabled         = true
  comment         = "AA-1038 TripPlanner web on ECS (VPC origin on the NLB, ALB host rule)"
  aliases         = [local.tp_web_host]
  price_class     = var.crm_cdn_price_class
  http_version    = "http2and3"
  is_ipv6_enabled = true

  origin {
    origin_id   = local.crm_origin_id
    domain_name = module.alb.nlb_dns_name

    vpc_origin_config {
      vpc_origin_id            = aws_cloudfront_vpc_origin.crm[0].id
      origin_read_timeout      = 60
      origin_keepalive_timeout = 60
    }

    custom_header {
      name  = local.alb_origin_header_name
      value = random_password.crm_origin_verify[0].result
    }

    # AA-1090 R8: the site header (see the header of this file).
    custom_header {
      name  = local.tp_web_site_header_name
      value = random_password.tp_web_site_marker[0].result
    }
  }

  # Pages and /api/*: never cached at the edge (header). Every viewer header (the Host the ALB rule matches, cookies)
  # plus CloudFront-Viewer-Address (the app's client address, TP_CLIENT_IP_SOURCE=cloudfront) reach the task.
  default_cache_behavior {
    target_origin_id         = local.crm_origin_id
    viewer_protocol_policy   = "redirect-to-https"
    allowed_methods          = ["GET", "HEAD", "OPTIONS", "PUT", "POST", "PATCH", "DELETE"]
    cached_methods           = ["GET", "HEAD"]
    compress                 = false # nothing is cached; keep streamed SSR chunks unbuffered
    cache_policy_id          = data.aws_cloudfront_cache_policy.caching_disabled[0].id
    origin_request_policy_id = data.aws_cloudfront_origin_request_policy.all_viewer_and_cf_headers[0].id

    function_association {
      event_type   = "viewer-request"
      function_arn = aws_cloudfront_function.tripplanner_web_viewer_ip[0].arn
    }
  }

  # Immutable build chunks (content-hashed paths): cached on the origin's Cache-Control, query not in the key.
  ordered_cache_behavior {
    path_pattern             = local.tp_web_static_path
    target_origin_id         = local.crm_origin_id
    viewer_protocol_policy   = "redirect-to-https"
    allowed_methods          = ["GET", "HEAD", "OPTIONS"]
    cached_methods           = ["GET", "HEAD"]
    compress                 = true
    cache_policy_id          = data.aws_cloudfront_cache_policy.caching_optimized[0].id
    origin_request_policy_id = data.aws_cloudfront_origin_request_policy.all_viewer_and_cf_headers[0].id

    function_association {
      event_type   = "viewer-request"
      function_arn = aws_cloudfront_function.tripplanner_web_viewer_ip[0].arn
    }
  }

  # The photo proxy: versioned by ?v=, so the version is in the cache key (tripplanner_web_photos).
  ordered_cache_behavior {
    path_pattern             = local.tp_web_photo_path
    target_origin_id         = local.crm_origin_id
    viewer_protocol_policy   = "redirect-to-https"
    allowed_methods          = ["GET", "HEAD", "OPTIONS"]
    cached_methods           = ["GET", "HEAD"]
    compress                 = true
    cache_policy_id          = aws_cloudfront_cache_policy.tripplanner_web_photos[0].id
    origin_request_policy_id = data.aws_cloudfront_origin_request_policy.all_viewer_and_cf_headers[0].id

    function_association {
      event_type   = "viewer-request"
      function_arn = aws_cloudfront_function.tripplanner_web_viewer_ip[0].arn
    }
  }

  restrictions {
    geo_restriction {
      restriction_type = "none"
    }
  }

  viewer_certificate {
    acm_certificate_arn      = aws_acm_certificate_validation.crm_agency[0].certificate_arn
    ssl_support_method       = "sni-only"
    minimum_protocol_version = "TLSv1.2_2021"
  }

  tags = merge(local.tp_web_edge_tags, { Name = "aa-tripplanner-${var.environment}-web-cdn" })
}

# -----------------------------------------------------------------------------
# AA-1090 R8: the agency distribution. A copy of tripplanner_web (origin, headers, behaviours, function) without the
# public alias: the CIS job attaches agency domains here, so an agency's certificate can never touch the public host's.
# -----------------------------------------------------------------------------
resource "aws_cloudfront_distribution" "tripplanner_agency" {
  count = local.tp_web_edge_on

  enabled         = true
  comment         = "AA-1090 TripPlanner agency domains (aliases and certificate managed by the CIS job)"
  aliases         = []
  price_class     = var.crm_cdn_price_class
  http_version    = "http2and3"
  is_ipv6_enabled = true

  origin {
    origin_id   = local.crm_origin_id
    domain_name = module.alb.nlb_dns_name

    vpc_origin_config {
      vpc_origin_id            = aws_cloudfront_vpc_origin.crm[0].id
      origin_read_timeout      = 60
      origin_keepalive_timeout = 60
    }

    custom_header {
      name  = local.alb_origin_header_name
      value = random_password.crm_origin_verify[0].result
    }

    # AA-1090 R8: the site header (see the header of this file).
    custom_header {
      name  = local.tp_web_site_header_name
      value = random_password.tp_web_site_marker[0].result
    }
  }

  # Pages and /api/*: never cached at the edge (header). Every viewer header (the Host the ALB rule matches, cookies)
  # plus CloudFront-Viewer-Address (the app's client address, TP_CLIENT_IP_SOURCE=cloudfront) reach the task.
  default_cache_behavior {
    target_origin_id         = local.crm_origin_id
    viewer_protocol_policy   = "redirect-to-https"
    allowed_methods          = ["GET", "HEAD", "OPTIONS", "PUT", "POST", "PATCH", "DELETE"]
    cached_methods           = ["GET", "HEAD"]
    compress                 = false # nothing is cached; keep streamed SSR chunks unbuffered
    cache_policy_id          = data.aws_cloudfront_cache_policy.caching_disabled[0].id
    origin_request_policy_id = data.aws_cloudfront_origin_request_policy.all_viewer_and_cf_headers[0].id

    function_association {
      event_type   = "viewer-request"
      function_arn = aws_cloudfront_function.tripplanner_web_viewer_ip[0].arn
    }
  }

  # Immutable build chunks (content-hashed paths): cached on the origin's Cache-Control, query not in the key.
  ordered_cache_behavior {
    path_pattern             = local.tp_web_static_path
    target_origin_id         = local.crm_origin_id
    viewer_protocol_policy   = "redirect-to-https"
    allowed_methods          = ["GET", "HEAD", "OPTIONS"]
    cached_methods           = ["GET", "HEAD"]
    compress                 = true
    cache_policy_id          = data.aws_cloudfront_cache_policy.caching_optimized[0].id
    origin_request_policy_id = data.aws_cloudfront_origin_request_policy.all_viewer_and_cf_headers[0].id

    function_association {
      event_type   = "viewer-request"
      function_arn = aws_cloudfront_function.tripplanner_web_viewer_ip[0].arn
    }
  }

  # The photo proxy: versioned by ?v=, so the version is in the cache key (tripplanner_web_photos).
  ordered_cache_behavior {
    path_pattern             = local.tp_web_photo_path
    target_origin_id         = local.crm_origin_id
    viewer_protocol_policy   = "redirect-to-https"
    allowed_methods          = ["GET", "HEAD", "OPTIONS"]
    cached_methods           = ["GET", "HEAD"]
    compress                 = true
    cache_policy_id          = aws_cloudfront_cache_policy.tripplanner_web_photos[0].id
    origin_request_policy_id = data.aws_cloudfront_origin_request_policy.all_viewer_and_cf_headers[0].id

    function_association {
      event_type   = "viewer-request"
      function_arn = aws_cloudfront_function.tripplanner_web_viewer_ip[0].arn
    }
  }

  restrictions {
    geo_restriction {
      restriction_type = "none"
    }
  }

  # No agency host: the CloudFront default certificate. The job replaces it with the edge certificate of the attached
  # hosts (sni-only, TLSv1.2_2021) and puts it back when the last host is removed.
  viewer_certificate {
    cloudfront_default_certificate = true
  }

  tags = merge(local.tp_web_edge_tags, { Name = "aa-tripplanner-${var.environment}-agency-cdn", Issue = "AA-1090" })

  # The CIS job tripplanner_custom_domain owns the aliases and the viewer certificate (agency domains and the edge
  # certificate naming them). Everything else here must stay in step with tripplanner_web (the offline test
  # tools/terraform/tests/test_aa1090_tp_custom_domain.py compares the two).
  lifecycle {
    ignore_changes = [aliases, viewer_certificate]
  }
}

# -----------------------------------------------------------------------------
# ALB :80 host rule (priority in alb_rules.tf; host + secret, below crm_origin_deny 20). CreateRule: cicd.tf
# BookingAlbListenerRuleManage (every listener of the shared ALB).
# -----------------------------------------------------------------------------
resource "aws_lb_listener_rule" "tripplanner_web" {
  count = local.tp_web_edge_on

  listener_arn = module.alb.http_listener_arn
  priority     = local.alb_http_rule_priorities.tripplanner_web

  action {
    type             = "forward"
    target_group_arn = module.environment.tripplanner_web_target_group_arn
  }

  condition {
    host_header {
      values = [local.tp_web_host]
    }
  }

  condition {
    http_header {
      http_header_name = local.alb_origin_header_name
      values           = [random_password.crm_origin_verify[0].result]
    }
  }

  tags = local.tp_web_edge_tags
}

# AA-1090 R8: every alias of the distribution (an agency's own domain): the site header + the origin secret, any Host,
# any path -> the TripPlanner web service. Below the deny rule like every origin-header rule; the app answers a Host
# it does not know with a 404 (AA-TripPlanner-Web lib/tenantHost.ts).
resource "aws_lb_listener_rule" "tripplanner_web_alias" {
  count = local.tp_web_edge_on

  listener_arn = module.alb.http_listener_arn
  priority     = local.alb_http_rule_priorities.tripplanner_web_alias

  action {
    type             = "forward"
    target_group_arn = module.environment.tripplanner_web_target_group_arn
  }

  condition {
    http_header {
      http_header_name = local.tp_web_site_header_name
      values           = [random_password.tp_web_site_marker[0].result]
    }
  }

  condition {
    http_header {
      http_header_name = local.alb_origin_header_name
      values           = [random_password.crm_origin_verify[0].result]
    }
  }

  tags = merge(local.tp_web_edge_tags, { Issue = "AA-1090" })
}

# -----------------------------------------------------------------------------
# DNS: tripplanner.<zone> -> the distribution. Moved from custom_domains.tf (vercel_frontend["tripplanner"]): the same
# Route 53 record, updated in place (TTL and target at the cut-over, TTL back to 300 s at the Vercel retirement), never
# destroyed.
# -----------------------------------------------------------------------------
moved {
  from = aws_route53_record.vercel_frontend["tripplanner"]
  to   = aws_route53_record.tripplanner_web[0]
}

resource "aws_route53_record" "tripplanner_web" {
  count = var.custom_domains_enabled ? 1 : 0

  zone_id = aws_route53_zone.lumiguides.zone_id
  name    = local.tp_web_host
  type    = "CNAME"
  ttl     = local.tp_web_dns_ttl
  records = [one(aws_cloudfront_distribution.tripplanner_web[*].domain_name)]

  lifecycle {
    precondition {
      condition     = local.tp_web_edge_on == 1
      error_message = "tripplanner.<zone> points at the TripPlanner web distribution: it needs the TripPlanner web edge (tripplanner_web_edge_enabled and the CRM edge)."
    }
  }
}

# -----------------------------------------------------------------------------
# Outputs (no secret values).
# -----------------------------------------------------------------------------
output "tripplanner_web_edge" {
  description = "AA-1038: the public host, the distribution (its domain is the --resolve target of the pre-switch checks and the repository variable TP_WEB_CLOUDFRONT_DNS), the web ACL that holds the TripPlanner rules (the ALB one) with their rule names, and where the host points (always the distribution)."
  value = local.tp_web_edge_on == 1 ? {
    host                = local.tp_web_host
    distribution_id     = aws_cloudfront_distribution.tripplanner_web[0].id
    distribution_domain = aws_cloudfront_distribution.tripplanner_web[0].domain_name
    distribution_arn    = aws_cloudfront_distribution.tripplanner_web[0].arn
    web_acl_name        = module.waf.web_acl_name
    waf_rules           = module.waf.tripplanner_web_rule_names
    dns_target          = aws_cloudfront_distribution.tripplanner_web[0].domain_name
    ecs_service         = module.environment.tripplanner_web_ecs_service_name
    ecr_repository_url  = module.environment.tripplanner_web_ecr_repository_url
    secret_name         = module.environment.tripplanner_web_secret_name
  } : null
}

output "tripplanner_agency_edge" {
  description = "AA-1090 R8: the TripPlanner agency distribution. Agency domains CNAME to its domain (Tenant 360 shows it); the CIS job tripplanner_custom_domain edits its aliases and viewer certificate."
  value = local.tp_web_edge_on == 1 ? {
    distribution_id     = aws_cloudfront_distribution.tripplanner_agency[0].id
    distribution_domain = aws_cloudfront_distribution.tripplanner_agency[0].domain_name
  } : null
}
