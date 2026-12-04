# =============================================================================
# AA-1192 (S298) — the commercial site of the agency products (repo AA-Website): a private S3 bucket behind CloudFront,
# following photos_cdn.tf (origin access control, no public bucket), plus the GitHub OIDC role its deploy uses.
#
#   viewer -> https://partners.lumiguides.it.com (Route 53 alias, S298) -> CloudFront -> OAC SigV4 -> site bucket
#   AA-Website deploy.yml (main, environment dev) -> OIDC role aa-website-<env>-deploy -> s3 sync + invalidation
#
# - Bucket: Block Public Access fully on, BucketOwnerEnforced, SSE-S3, TLS only. Versioned, with noncurrent versions
#   expired after var.website_noncurrent_days: a bad deploy can be rolled back by restoring the previous versions,
#   without keeping every old page for ever. The bucket policy grants GetObject on the bucket's objects to the
#   CloudFront service principal for THIS distribution only (AWS:SourceArn). No ListBucket: a missing page is a 403
#   from S3, which the distribution answers as /404.html with status 404.
# - Distribution: default root object index.html, GET/HEAD only, redirect to HTTPS, HTTP/2 and HTTP/3, IPv6.
#   Cache key = path only (no query string, cookie or header); the TTLs follow the objects' Cache-Control (the
#   deploy writes 5 minutes for HTML, 1 hour for assets) inside var.website_cache_max_ttl, and every deploy
#   invalidates "/*".
# - Response headers policy, the apps' security headers (AA-CIS-App lib/securityHeaders.ts values): HSTS 2 years with
#   includeSubDomains (no preload), nosniff, X-Frame-Options DENY, Referrer-Policy strict-origin-when-cross-origin,
#   Permissions-Policy, COOP same-origin, and a strict CSP for a site that serves only its own files and takes no
#   input (no inline script or style: the AA-Website CI refuses them). X-Robots-Tag "noindex, nofollow" while
#   var.website_noindex (true until the legal pages exist; decision com-6 / advisory slice 5).
# - No WAF: a CloudFront-scope web ACL costs about 5 USD a month plus 1 USD per rule (AWS WAF pricing) and the site is
#   static with no form or API. CloudFront's built-in DDoS protection (AWS Shield Standard) applies at no cost.
# - No access logs (no cost, no personal data stored). CloudFront's own usage reports in the console are free.
#
# Host. var.website_domain picks the host; how its DNS is handled depends on where the name lives:
#   - In the public Route 53 zone of this account (var.dns_zone_name, lumiguides.it.com): everything in Terraform, in
#     one apply. The ACM certificate (us-east-1, DNS validation), its validation CNAME in the zone, the wait for
#     ISSUED, the alias on the distribution with that certificate (TLSv1.2_2021, SNI) and the alias A / AAAA records
#     to the distribution. Since S298 (tech lead, 29/11/2026): partners.lumiguides.it.com, noindex kept.
#   - Outside Route 53 (the company domain, decision com-2, DNS held outside AWS): two steps by hand.
#     1. var.website_domain = "<host>": creates the certificate and outputs the validation CNAME; the tech lead adds
#        it at the company DNS host.
#     2. once the certificate is ISSUED, var.website_domain_attach = true: the distribution carries the alias with
#        that certificate; then a CNAME <host> -> the distribution domain at the company DNS host.
#   Empty: the distribution's own *.cloudfront.net host with the default certificate.
#
# Deploy role. Created only once var.website_github_repo_id is set (fail closed: no trust before the repo exists).
# It trusts the immutable OIDC subject of AA-Website with that exact repo id, the `dev` environment, on
# refs/heads/main (same form as cicd_split.tf local.oidc_sub_cis_app). Grants: ListBucket on the site bucket,
# Put/DeleteObject on its objects, Create/GetInvalidation and GetDistribution on this distribution. Workload boundary
# like every CI-made role. Its ARN, the bucket and the distribution id go into the AA-Website `dev` environment
# SECRETS (public repo: a variable is printed in the run log).
#
# Apply. Nothing new for the CI apply role: S3 (AmazonS3FullAccess), the distribution, OAC, cache and response headers
# policies (cicd_split.tf PhotosCdnCloudFront), ACM (ACMCertManage), records in the zone (Route53ZoneManage), and IAM
# roles named aa-*-<env>-* with the workload boundary are all granted already. The distribution takes ~5-15 minutes
# to deploy; the certificate validation usually a few minutes once the CNAME is in the zone.
#
# Cost (us-east-1 pricing for CloudFront, us-west-1 for S3; the site is ~60 KB): CloudFront always-free tier 1 TB out
# + 10M requests a month (per payer: acc2's payer may have used it, then pay-as-you-go at a few thousand visits a
# month is well under 1 USD); S3 storage < 1 MB plus noncurrent copies ~0 USD; PUT/LIST per deploy ~100 requests;
# invalidations: the first 1,000 paths a month are free (one "/*" per deploy); ACM public certificate 0 USD; IAM
# 0 USD; Route 53: the zone already exists (no new zone fee), alias queries to CloudFront are free, the validation
# CNAME is a few queries a year. Estimate: 0-1 USD a month, under the 3 USD of the issue.
# =============================================================================

variable "website_enabled" {
  description = "AA-1192: create the commercial site bucket, its CloudFront distribution and the bucket policy."
  type        = bool
  default     = true
}

variable "website_github_repo_id" {
  description = "AA-1192: numeric GitHub repository id of AdventureAsia365-Ecosys/AA-Website (`gh api repos/AdventureAsia365-Ecosys/AA-Website --jq .id`). Empty: no deploy role (fail closed). Set: the role trusts only the immutable OIDC subject with this id."
  type        = string
  default     = ""

  validation {
    condition     = var.website_github_repo_id == "" || can(regex("^[0-9]+$", var.website_github_repo_id))
    error_message = "website_github_repo_id must be empty or a numeric GitHub repository id."
  }
}

variable "website_domain" {
  description = "AA-1192: the site's host. Inside var.dns_zone_name (Route 53 here): certificate, validation, alias and A/AAAA records all in Terraform. Outside it (the company domain, decision com-2): certificate only, then var.website_domain_attach after the validation CNAME is added by hand. Empty: no certificate; the distribution's *.cloudfront.net host."
  type        = string
  default     = ""

  validation {
    condition     = var.website_domain == "" || can(regex("^([a-z0-9-]+\\.)+[a-z]{2,}$", var.website_domain))
    error_message = "website_domain must be empty or a lower-case host name."
  }
}

variable "website_domain_attach" {
  description = "AA-1192: for a var.website_domain OUTSIDE Route 53 only: put it on the distribution with its certificate. Set true only after the certificate's validation CNAME is at the company DNS host and the certificate is ISSUED (the apply waits for it). A host inside var.dns_zone_name is attached without it."
  type        = bool
  default     = false
}

variable "website_noindex" {
  description = "AA-1192: send X-Robots-Tag: noindex, nofollow on every response. Keep true until the site's legal pages exist (advisory slice 5)."
  type        = bool
  default     = true
}

variable "website_price_class" {
  description = "AA-1192: CloudFront price class. PriceClass_200 adds the Asia edges (the agencies the site sells to are mostly in Asia)."
  type        = string
  default     = "PriceClass_200"

  validation {
    condition     = contains(["PriceClass_100", "PriceClass_200", "PriceClass_All"], var.website_price_class)
    error_message = "website_price_class must be PriceClass_100, PriceClass_200 or PriceClass_All."
  }
}

variable "website_cache_default_ttl" {
  description = "AA-1192: edge TTL in seconds for an object without Cache-Control (the deploy always sets one)."
  type        = number
  default     = 300
}

variable "website_cache_max_ttl" {
  description = "AA-1192: the longest an object's Cache-Control may keep it at the edge, in seconds. Every deploy invalidates /* anyway."
  type        = number
  default     = 86400
}

variable "website_error_cache_ttl" {
  description = "AA-1192: seconds a 403/404 answer (served as /404.html) stays cached at the edge."
  type        = number
  default     = 60
}

variable "website_noncurrent_days" {
  description = "AA-1192: days a replaced or deleted site object version is kept (the rollback window of a bad deploy)."
  type        = number
  default     = 30

  validation {
    condition     = var.website_noncurrent_days >= 1
    error_message = "website_noncurrent_days must be at least 1."
  }
}

locals {
  website_on      = var.website_enabled ? 1 : 0
  website_cert_on = var.website_enabled && var.website_domain != "" ? 1 : 0
  # The host is a name in this account's public zone: validation and alias records are made here, no hand step.
  website_dns_managed = local.website_cert_on == 1 && (
    var.website_domain == var.dns_zone_name || endswith(var.website_domain, ".${var.dns_zone_name}")
  )
  website_attach_on = local.website_cert_on == 1 && (var.website_domain_attach || local.website_dns_managed) ? 1 : 0
  website_deploy_on = var.website_enabled && var.website_github_repo_id != "" ? 1 : 0

  website_name_prefix = "aa-website-${var.environment}"
  website_bucket      = "${local.website_name_prefix}-site-${var.account_id}"
  website_deploy_role = "${local.website_name_prefix}-deploy"
  website_oidc_sub    = "repo:AdventureAsia365-Ecosys@276539096/AA-Website@${var.website_github_repo_id}:environment:${var.environment}"

  website_tags = { App = "website", DataClassification = "public", Issue = "AA-1192" }

  # The site serves only its own files and takes no input. Slice 2 (the CRM business-inquiry form in an iframe) adds
  # frame-src for the CRM client host here.
  website_csp = join("; ", [
    "default-src 'none'",
    "script-src 'self'",
    "style-src 'self'",
    "img-src 'self' data:",
    "font-src 'self'",
    "connect-src 'none'",
    "manifest-src 'self'",
    "base-uri 'none'",
    "form-action 'none'",
    "frame-ancestors 'none'",
    "object-src 'none'",
    "upgrade-insecure-requests",
  ])
}

# -----------------------------------------------------------------------------
# Bucket (private)
# -----------------------------------------------------------------------------
resource "aws_s3_bucket" "website" {
  count  = local.website_on
  bucket = local.website_bucket

  tags = merge(local.website_tags, { Component = "storage", Name = local.website_bucket })
}

resource "aws_s3_bucket_public_access_block" "website" {
  count                   = local.website_on
  bucket                  = aws_s3_bucket.website[0].id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_ownership_controls" "website" {
  count  = local.website_on
  bucket = aws_s3_bucket.website[0].id

  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "website" {
  count  = local.website_on
  bucket = aws_s3_bucket.website[0].id

  # SSE-S3: CloudFront's OAC reads it without a KMS grant, and the content is public by design.
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_versioning" "website" {
  count  = local.website_on
  bucket = aws_s3_bucket.website[0].id

  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "website" {
  count  = local.website_on
  bucket = aws_s3_bucket.website[0].id

  rule {
    id     = "expire-noncurrent-site-versions"
    status = "Enabled"

    filter {}

    noncurrent_version_expiration {
      noncurrent_days = var.website_noncurrent_days
    }

    expiration {
      expired_object_delete_marker = true
    }

    abort_incomplete_multipart_upload {
      days_after_initiation = 1
    }
  }

  depends_on = [aws_s3_bucket_versioning.website]
}

data "aws_iam_policy_document" "website_bucket" {
  count = local.website_on

  statement {
    sid       = "AllowSiteCloudFrontRead"
    actions   = ["s3:GetObject"]
    resources = ["${aws_s3_bucket.website[0].arn}/*"]

    principals {
      type        = "Service"
      identifiers = ["cloudfront.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "AWS:SourceArn"
      values   = [aws_cloudfront_distribution.website[0].arn]
    }
  }

  statement {
    sid       = "DenyInsecureTransport"
    effect    = "Deny"
    actions   = ["s3:*"]
    resources = [aws_s3_bucket.website[0].arn, "${aws_s3_bucket.website[0].arn}/*"]

    principals {
      type        = "AWS"
      identifiers = ["*"]
    }

    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }
}

resource "aws_s3_bucket_policy" "website" {
  count  = local.website_on
  bucket = aws_s3_bucket.website[0].id
  policy = data.aws_iam_policy_document.website_bucket[0].json

  depends_on = [aws_s3_bucket_public_access_block.website]
}

# -----------------------------------------------------------------------------
# Certificate for the company sub-domain (us-east-1), only when var.website_domain is set
# -----------------------------------------------------------------------------
resource "aws_acm_certificate" "website" {
  count    = local.website_cert_on
  provider = aws.us_east_1

  domain_name       = var.website_domain
  validation_method = "DNS"
  key_algorithm     = "RSA_2048"

  tags = merge(local.website_tags, { Component = "edge", Name = "${local.website_name_prefix}-site" })

  lifecycle {
    create_before_destroy = true
  }
}

# Validation CNAME in the zone, only for a host inside var.dns_zone_name (separate from the other certificates'
# validation records, so theirs are untouched).
resource "aws_route53_record" "website_acm_validation" {
  for_each = local.website_dns_managed ? {
    for dvo in aws_acm_certificate.website[0].domain_validation_options : dvo.domain_name => dvo
  } : {}

  zone_id = aws_route53_zone.lumiguides.zone_id
  name    = each.value.resource_record_name
  type    = each.value.resource_record_type
  ttl     = 300
  records = [each.value.resource_record_value]
}

# Waits (up to 75 minutes) for ISSUED, so it exists only when the distribution is to carry the host. For a host in
# the zone it names the validation record above; for a host outside Route 53 the CNAME from the output is added by
# hand before website_domain_attach is set.
resource "aws_acm_certificate_validation" "website" {
  count    = local.website_attach_on
  provider = aws.us_east_1

  certificate_arn         = aws_acm_certificate.website[0].arn
  validation_record_fqdns = local.website_dns_managed ? [for r in aws_route53_record.website_acm_validation : r.fqdn] : null
}

# -----------------------------------------------------------------------------
# Origin access control + cache / response headers policies
# -----------------------------------------------------------------------------
resource "aws_cloudfront_origin_access_control" "website" {
  count                             = local.website_on
  name                              = "${local.website_name_prefix}-site-oac"
  description                       = "AA-1192: commercial site -> private site bucket (SigV4)"
  origin_access_control_origin_type = "s3"
  signing_behavior                  = "always"
  signing_protocol                  = "sigv4"
}

resource "aws_cloudfront_cache_policy" "website" {
  count       = local.website_on
  name        = "${local.website_name_prefix}-site-cache"
  comment     = "AA-1192: path-only cache key, TTL from the objects' Cache-Control"
  min_ttl     = 0
  default_ttl = var.website_cache_default_ttl
  max_ttl     = var.website_cache_max_ttl

  parameters_in_cache_key_and_forwarded_to_origin {
    cookies_config {
      cookie_behavior = "none"
    }
    headers_config {
      header_behavior = "none"
    }
    query_strings_config {
      query_string_behavior = "none"
    }
    enable_accept_encoding_gzip   = true
    enable_accept_encoding_brotli = true
  }
}

resource "aws_cloudfront_response_headers_policy" "website" {
  count   = local.website_on
  name    = "${local.website_name_prefix}-site-headers"
  comment = "AA-1192: the apps' security headers, strict CSP, noindex while the legal pages are missing"

  security_headers_config {
    content_security_policy {
      content_security_policy = local.website_csp
      override                = true
    }
    content_type_options {
      override = true
    }
    frame_options {
      frame_option = "DENY"
      override     = true
    }
    referrer_policy {
      referrer_policy = "strict-origin-when-cross-origin"
      override        = true
    }
    strict_transport_security {
      access_control_max_age_sec = 63072000
      include_subdomains         = true
      preload                    = false
      override                   = true
    }
  }

  custom_headers_config {
    items {
      header   = "Permissions-Policy"
      value    = "camera=(), microphone=(), geolocation=(), payment=(), usb=()"
      override = true
    }
    items {
      header   = "Cross-Origin-Opener-Policy"
      value    = "same-origin"
      override = true
    }
    dynamic "items" {
      for_each = var.website_noindex ? [1] : []
      content {
        header   = "X-Robots-Tag"
        value    = "noindex, nofollow"
        override = true
      }
    }
  }
}

# -----------------------------------------------------------------------------
# Distribution
# -----------------------------------------------------------------------------
resource "aws_cloudfront_distribution" "website" {
  count = local.website_on

  enabled             = true
  comment             = "AA-1192 commercial site (AA-Website, private bucket via OAC)"
  aliases             = local.website_attach_on == 1 ? [var.website_domain] : []
  price_class         = var.website_price_class
  http_version        = "http2and3"
  is_ipv6_enabled     = true
  default_root_object = "index.html"

  origin {
    origin_id                = "website-bucket"
    domain_name              = aws_s3_bucket.website[0].bucket_regional_domain_name
    origin_access_control_id = aws_cloudfront_origin_access_control.website[0].id
  }

  default_cache_behavior {
    target_origin_id           = "website-bucket"
    viewer_protocol_policy     = "redirect-to-https"
    allowed_methods            = ["GET", "HEAD"]
    cached_methods             = ["GET", "HEAD"]
    compress                   = true
    cache_policy_id            = aws_cloudfront_cache_policy.website[0].id
    response_headers_policy_id = aws_cloudfront_response_headers_policy.website[0].id
  }

  # S3 answers 403 for a key that does not exist (no ListBucket for CloudFront): the visitor gets the site's 404 page
  # with status 404, cached for var.website_error_cache_ttl only.
  custom_error_response {
    error_code            = 403
    response_code         = 404
    response_page_path    = "/404.html"
    error_caching_min_ttl = var.website_error_cache_ttl
  }

  custom_error_response {
    error_code            = 404
    response_code         = 404
    response_page_path    = "/404.html"
    error_caching_min_ttl = var.website_error_cache_ttl
  }

  restrictions {
    geo_restriction {
      restriction_type = "none"
    }
  }

  viewer_certificate {
    cloudfront_default_certificate = local.website_attach_on == 0
    acm_certificate_arn            = local.website_attach_on == 1 ? aws_acm_certificate_validation.website[0].certificate_arn : null
    ssl_support_method             = local.website_attach_on == 1 ? "sni-only" : null
    minimum_protocol_version       = local.website_attach_on == 1 ? "TLSv1.2_2021" : "TLSv1"
  }

  tags = merge(local.website_tags, { Component = "cdn", Name = "${local.website_name_prefix}-site" })
}

# Alias records host -> distribution, only for a host inside var.dns_zone_name once the distribution carries it.
resource "aws_route53_record" "website" {
  for_each = local.website_attach_on == 1 && local.website_dns_managed ? toset(["A", "AAAA"]) : toset([])

  zone_id = aws_route53_zone.lumiguides.zone_id
  name    = var.website_domain
  type    = each.key

  alias {
    name                   = aws_cloudfront_distribution.website[0].domain_name
    zone_id                = aws_cloudfront_distribution.website[0].hosted_zone_id
    evaluate_target_health = false
  }
}

# -----------------------------------------------------------------------------
# Deploy role (GitHub OIDC, AA-Website deploy.yml), only once the repo id is known
# -----------------------------------------------------------------------------
resource "aws_iam_role" "website_deploy" {
  count                = local.website_deploy_on
  name                 = local.website_deploy_role
  description          = "AA-1192: AA-Website deploy.yml on main (environment dev) syncs the site bucket and invalidates the distribution"
  permissions_boundary = aws_iam_policy.workload_boundary.arn
  max_session_duration = 3600

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Federated = aws_iam_openid_connect_provider.github_actions.arn }
      Action    = "sts:AssumeRoleWithWebIdentity"
      Condition = {
        StringEquals = {
          "token.actions.githubusercontent.com:aud" = "sts.amazonaws.com"
          "token.actions.githubusercontent.com:sub" = local.website_oidc_sub
          "token.actions.githubusercontent.com:ref" = "refs/heads/main"
        }
      }
    }]
  })

  tags = merge(local.website_tags, { Component = "cicd", DataClassification = "internal" })

  depends_on = [time_sleep.wait_for_iam_propagation]
}

resource "aws_iam_role_policy" "website_deploy" {
  count = local.website_deploy_on
  name  = "${local.website_deploy_role}-policy"
  role  = aws_iam_role.website_deploy[0].id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "ListSiteBucket"
        Effect   = "Allow"
        Action   = ["s3:ListBucket"]
        Resource = aws_s3_bucket.website[0].arn
      },
      {
        Sid      = "WriteSiteObjects"
        Effect   = "Allow"
        Action   = ["s3:PutObject", "s3:DeleteObject"]
        Resource = "${aws_s3_bucket.website[0].arn}/*"
      },
      {
        Sid      = "InvalidateSiteDistribution"
        Effect   = "Allow"
        Action   = ["cloudfront:CreateInvalidation", "cloudfront:GetInvalidation", "cloudfront:GetDistribution"]
        Resource = aws_cloudfront_distribution.website[0].arn
      },
    ]
  })
}

output "website_edge" {
  description = "AA-1192: the commercial site's bucket, distribution, host and deploy role (AA-Website `dev` environment secrets WEBSITE_BUCKET, WEBSITE_DISTRIBUTION_ID, WEBSITE_DEPLOY_ROLE_ARN), and the certificate validation record (made in Route 53 for a host in var.dns_zone_name; to add at the company DNS host otherwise). null while gated off."
  value = local.website_on == 1 ? {
    bucket          = aws_s3_bucket.website[0].id
    distribution_id = aws_cloudfront_distribution.website[0].id
    domain_name     = aws_cloudfront_distribution.website[0].domain_name
    host            = local.website_attach_on == 1 ? var.website_domain : aws_cloudfront_distribution.website[0].domain_name
    price_class     = aws_cloudfront_distribution.website[0].price_class
    dns_in_route53  = local.website_dns_managed
    noindex         = var.website_noindex
    deploy_role_arn = local.website_deploy_on == 1 ? aws_iam_role.website_deploy[0].arn : null
    certificate_validation = local.website_cert_on == 1 ? [
      for dvo in aws_acm_certificate.website[0].domain_validation_options : {
        name  = dvo.resource_record_name
        type  = dvo.resource_record_type
        value = dvo.resource_record_value
      }
    ] : []
  } : null
}
