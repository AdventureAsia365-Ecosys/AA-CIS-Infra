"""AA-1192 (S298): offline guards for the commercial site edge (accounts/aa365/website_edge.tf).

What they hold:
  - the bucket stays private: Block Public Access fully on, owner enforced, SSE-S3, TLS only, and its policy grants
    GetObject to the CloudFront service principal of THIS distribution only (AWS:SourceArn), no ListBucket and no
    public principal on an Allow;
  - the distribution reads the bucket through origin access control (no public website endpoint), serves
    index.html as the root object, GET/HEAD only, redirects to HTTPS, and answers a missing key (S3 403) as /404.html
    with status 404;
  - the response headers policy carries the apps' security headers (HSTS 2 years with includeSubDomains, no preload;
    nosniff; frame DENY; the apps' Permissions-Policy; COOP), a CSP that allows the site's own files only and no
    'unsafe-inline', and X-Robots-Tag noindex behind var.website_noindex (default true);
  - no WAF web ACL on the distribution (a CloudFront web ACL is not free);
  - the deploy role exists only with the repo id, trusts the immutable subject with the `dev` environment on main,
    carries the workload boundary and grants only list / put / delete on this bucket and invalidation + read on this
    distribution;
  - the tunables are variables (TTL, rollback window, price class), never literals in the resources; a host in the
    Route 53 zone (S298: partners.lumiguides.it.com) gets its certificate validation record and alias A / AAAA
    records here and is attached in one apply, a host outside the zone (the company domain) stays two steps;
    App = website is an allowed tag value.

Offline: reads the .tf files; no Terraform, no AWS. Run from the repo root:
    python3 -m pytest -p no:cacheprovider -q tools/terraform/tests/test_aa1192_website_edge.py
"""
from __future__ import annotations

import json
import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
EDGE = (ROOT / "accounts" / "aa365" / "website_edge.tf").read_text(encoding="utf-8")
TAG_POLICY = json.loads((ROOT / "tools" / "terraform" / "tag_policy.json").read_text(encoding="utf-8"))


def _code(text: str) -> str:
    return "\n".join(line.split("#", 1)[0].rstrip() for line in text.splitlines())


CODE = _code(EDGE)


def _block_after(text: str, start: int) -> str:
    i = text.index("{", start)
    depth = 0
    for j in range(i, len(text)):
        if text[j] == "{":
            depth += 1
        elif text[j] == "}":
            depth -= 1
            if depth == 0:
                return text[i : j + 1]
    raise AssertionError("unbalanced braces")


def _resource(rtype: str, name: str, kind: str = "resource") -> str:
    return _block_after(CODE, CODE.index(f'{kind} "{rtype}" "{name}"'))


def _statement(doc: str, sid: str) -> str:
    at = doc.index(f'sid       = "{sid}"')
    return _block_after(doc, doc.rindex("statement {", 0, at))


def _variable(name: str) -> str:
    return _block_after(CODE, CODE.index(f'variable "{name}"'))


def test_bucket_is_private_encrypted_and_tls_only():
    bpa = _resource("aws_s3_bucket_public_access_block", "website")
    for key in ("block_public_acls", "block_public_policy", "ignore_public_acls", "restrict_public_buckets"):
        assert re.search(rf"{key}\s*=\s*true", bpa), key
    assert 'object_ownership = "BucketOwnerEnforced"' in _resource("aws_s3_bucket_ownership_controls", "website")
    assert 'sse_algorithm = "AES256"' in _resource("aws_s3_bucket_server_side_encryption_configuration", "website")
    assert 'status = "Enabled"' in _resource("aws_s3_bucket_versioning", "website")
    lifecycle = _resource("aws_s3_bucket_lifecycle_configuration", "website")
    assert "noncurrent_days = var.website_noncurrent_days" in lifecycle
    assert "abort_incomplete_multipart_upload" in lifecycle


def test_bucket_policy_reads_for_this_distribution_only():
    doc = _resource("aws_iam_policy_document", "website_bucket", kind="data")
    allow = _statement(doc, "AllowSiteCloudFrontRead")
    assert 'actions   = ["s3:GetObject"]' in allow
    assert 'identifiers = ["cloudfront.amazonaws.com"]' in allow
    assert 'variable = "AWS:SourceArn"' in allow
    assert "values   = [aws_cloudfront_distribution.website[0].arn]" in allow
    assert "s3:ListBucket" not in doc
    deny = _statement(doc, "DenyInsecureTransport")
    assert 'effect    = "Deny"' in deny and 'variable = "aws:SecureTransport"' in deny
    # The only "*" principal is on the Deny.
    assert doc.count('identifiers = ["*"]') == 1
    policy = _resource("aws_s3_bucket_policy", "website")
    assert "depends_on = [aws_s3_bucket_public_access_block.website]" in policy


def test_distribution_uses_oac_and_serves_the_404_page():
    dist = _resource("aws_cloudfront_distribution", "website")
    assert 'default_root_object = "index.html"' in dist
    assert "origin_access_control_id = aws_cloudfront_origin_access_control.website[0].id" in dist
    assert "bucket_regional_domain_name" in dist and "website_endpoint" not in dist
    assert 'viewer_protocol_policy     = "redirect-to-https"' in dist
    assert 'allowed_methods            = ["GET", "HEAD"]' in dist
    assert "response_headers_policy_id = aws_cloudfront_response_headers_policy.website[0].id" in dist
    for code in ("403", "404"):
        at = dist.index(f"error_code            = {code}")
        block = _block_after(dist, dist.rindex("custom_error_response {", 0, at))
        assert "response_code         = 404" in block
        assert 'response_page_path    = "/404.html"' in block
        assert "error_caching_min_ttl = var.website_error_cache_ttl" in block
    assert "web_acl_id" not in dist, "no WAF: a CloudFront web ACL is not free (AA-1192 cost rule)"
    assert "price_class         = var.website_price_class" in dist
    oac = _resource("aws_cloudfront_origin_access_control", "website")
    assert 'signing_behavior                  = "always"' in oac


def test_cache_policy_is_path_only_and_tunable():
    cache = _resource("aws_cloudfront_cache_policy", "website")
    assert "default_ttl = var.website_cache_default_ttl" in cache
    assert "max_ttl     = var.website_cache_max_ttl" in cache
    for kind in ("cookie_behavior", "header_behavior", "query_string_behavior"):
        assert re.search(rf'{kind}\s*=\s*"none"', cache), kind


def test_security_headers():
    headers = _resource("aws_cloudfront_response_headers_policy", "website")
    assert "access_control_max_age_sec = 63072000" in headers
    assert "include_subdomains         = true" in headers
    assert "preload                    = false" in headers
    assert 'frame_option = "DENY"' in headers
    assert 'referrer_policy = "strict-origin-when-cross-origin"' in headers
    assert "content_type_options" in headers
    assert '"camera=(), microphone=(), geolocation=(), payment=(), usb=()"' in headers
    assert 'header   = "Cross-Origin-Opener-Policy"' in headers
    noindex = _block_after(headers, headers.index('dynamic "items"'))
    assert "for_each = var.website_noindex ? [1] : []" in noindex
    assert 'value    = "noindex, nofollow"' in noindex
    assert "default     = true" in _variable("website_noindex")


def test_csp_allows_own_files_only():
    csp_block = CODE[CODE.index("website_csp = join") :]
    csp_block = csp_block[csp_block.index("[") : csp_block.index("])") + 1]
    directives = re.findall(r'"([^"]+)"', csp_block)
    assert directives[0] == "default-src 'none'"
    joined = "; ".join(directives)
    assert "unsafe-inline" not in joined and "unsafe-eval" not in joined
    assert "http" not in joined, "no other origin in slice 1"
    for d in ("script-src 'self'", "style-src 'self'", "frame-ancestors 'none'", "form-action 'none'",
              "base-uri 'none'", "object-src 'none'"):
        assert d in directives, d


def test_deploy_role_is_gated_pinned_and_narrow():
    assert 'website_deploy_on = var.website_enabled && var.website_github_repo_id != "" ? 1 : 0' in CODE
    assert ('website_oidc_sub    = "repo:AdventureAsia365-Ecosys@276539096/AA-Website@'
            '${var.website_github_repo_id}:environment:${var.environment}"') in CODE
    role = _resource("aws_iam_role", "website_deploy")
    assert "count                = local.website_deploy_on" in role
    assert "permissions_boundary = aws_iam_policy.workload_boundary.arn" in role
    assert '"token.actions.githubusercontent.com:sub" = local.website_oidc_sub' in role
    assert '"token.actions.githubusercontent.com:ref" = "refs/heads/main"' in role
    assert '"token.actions.githubusercontent.com:aud" = "sts.amazonaws.com"' in role
    assert "StringLike" not in role, "exact subject only"
    assert 'website_deploy_role = "${local.website_name_prefix}-deploy"' in CODE
    policy = _resource("aws_iam_role_policy", "website_deploy")
    actions = sorted(set(re.findall(r'"((?:s3|cloudfront):[A-Za-z]+)"', policy)))
    assert actions == [
        "cloudfront:CreateInvalidation", "cloudfront:GetDistribution", "cloudfront:GetInvalidation",
        "s3:DeleteObject", "s3:ListBucket", "s3:PutObject",
    ]
    assert '"*"' not in policy, "no wildcard resource"
    assert "s3:GetObject" not in policy


def test_role_name_matches_the_ci_managed_pattern():
    # cicd_split.tf tf_managed_role_arns: aa-*-<env>-* (the CI apply role may create it, with the boundary).
    assert 'website_name_prefix = "aa-website-${var.environment}"' in CODE


def test_company_domain_is_two_step():
    assert 'website_cert_on = var.website_enabled && var.website_domain != "" ? 1 : 0' in CODE
    assert ("website_attach_on = local.website_cert_on == 1 && (var.website_domain_attach || local.website_dns_managed)"
            " ? 1 : 0") in CODE
    assert "default     = false" in _variable("website_domain_attach")
    assert 'default     = ""' in _variable("website_domain")
    cert = _resource("aws_acm_certificate", "website")
    assert "provider = aws.us_east_1" in cert and "count    = local.website_cert_on" in cert
    validation = _resource("aws_acm_certificate_validation", "website")
    assert "count    = local.website_attach_on" in validation
    dist = _resource("aws_cloudfront_distribution", "website")
    assert "aliases             = local.website_attach_on == 1 ? [var.website_domain] : []" in dist
    assert "cloudfront_default_certificate = local.website_attach_on == 0" in dist
    assert '"TLSv1.2_2021"' in dist


def test_route53_host_is_managed_here():
    """A host in var.dns_zone_name: validation CNAME + alias A/AAAA in the zone, the validation waits on that record."""
    managed = CODE[CODE.index("website_dns_managed = ") :]
    managed = managed[: managed.index(")") + 1]
    assert "local.website_cert_on == 1" in managed
    assert 'endswith(var.website_domain, ".${var.dns_zone_name}")' in managed
    rec = _resource("aws_route53_record", "website_acm_validation")
    assert "for_each = local.website_dns_managed ?" in rec
    assert "zone_id = aws_route53_zone.lumiguides.zone_id" in rec
    validation = _resource("aws_acm_certificate_validation", "website")
    assert ("validation_record_fqdns = local.website_dns_managed ? "
            "[for r in aws_route53_record.website_acm_validation : r.fqdn] : null") in validation
    alias = _resource("aws_route53_record", "website")
    assert 'for_each = local.website_attach_on == 1 && local.website_dns_managed ? toset(["A", "AAAA"]) : toset([])' in alias
    assert "zone_id = aws_route53_zone.lumiguides.zone_id" in alias
    assert "name    = var.website_domain" in alias
    assert "name                   = aws_cloudfront_distribution.website[0].domain_name" in alias
    assert "zone_id                = aws_cloudfront_distribution.website[0].hosted_zone_id" in alias
    assert "evaluate_target_health = false" in alias


def test_host_is_the_approved_dev_subdomain_and_stays_noindex():
    tfvars = (ROOT / "accounts" / "aa365" / "terraform.tfvars").read_text(encoding="utf-8")
    assert re.search(r'(?m)^website_domain\s*=\s*"partners\.lumiguides\.it\.com"\s*$', tfvars)
    assert not re.search(r"(?m)^website_noindex\s*=", tfvars), "noindex stays on (default true)"
    assert not re.search(r"(?m)^website_domain_attach\s*=", tfvars), "a Route 53 host needs no attach flag"


def test_tags_and_tag_policy():
    assert 'website_tags = { App = "website", DataClassification = "public", Issue = "AA-1192" }' in CODE
    assert "website" in TAG_POLICY["mandatory"]["App"]["values"]
    for name in ("aws_s3_bucket", "aws_cloudfront_distribution", "aws_iam_role"):
        block = _resource(name, "website" if name != "aws_iam_role" else "website_deploy")
        assert "local.website_tags" in block and "Component = " in block, name
    allowed = set(TAG_POLICY["mandatory"]["Component"]["values"])
    assert set(re.findall(r'Component = "([a-z]+)"', CODE)) <= allowed


def test_no_literal_account_id():
    assert not re.search(r"(?<!\d)\d{12}(?!\d)", EDGE)
