# =============================================================================
# AA-CIS API Gateway Module — AA-13
# REST API; every route is NONE at the gateway (FastAPI checks JWT / admin secret). AA-750
# removed the old TOKEN authorizer.
# All other routes (admin, content, docs, auth, health) use NONE — FastAPI JWT.
# =============================================================================

# REST API
resource "aws_api_gateway_rest_api" "this" {
  name = "${var.project}-${var.environment}-api"
  endpoint_configuration {
    types = ["REGIONAL"]
  }
  # AA-1185: the default execute-api endpoint answers 403 once the stage is updated (deployment trigger below);
  # clients use the custom domains (aws_api_gateway_domain_name.api_cis below and the api-cis. host).
  disable_execute_api_endpoint = var.disable_execute_api_endpoint
  tags                         = var.tags
}

# AA-1111 (S284, ZAP baseline triage): the answers API Gateway gives itself (missing route 403 "Missing Authentication
# Token", throttling 429, integration 5xx) carry the headers the app adds to its own responses (FastAPI
# SecurityHeadersMiddleware): HSTS (two years, sub-domains, no preload, same value as every app) and nosniff. The body
# is the gateway's default JSON message, written out because a gateway response without a template answers an empty
# body. Part of the deployment hash below: a stage serves a frozen snapshot (the AA-432 trap).
locals {
  gateway_security_headers = {
    "gatewayresponse.header.Strict-Transport-Security" = "'max-age=63072000; includeSubDomains'"
    "gatewayresponse.header.X-Content-Type-Options"    = "'nosniff'"
  }
  gateway_default_message = { "application/json" = "{\"message\":$context.error.messageString}" }
}

resource "aws_api_gateway_gateway_response" "security_headers" {
  for_each = toset(["DEFAULT_4XX", "DEFAULT_5XX"])

  rest_api_id         = aws_api_gateway_rest_api.this.id
  response_type       = each.key
  response_parameters = local.gateway_security_headers
  response_templates  = local.gateway_default_message
}

# S294 (AA-1111): a request the WAF blocks at the stage gets the WAF's own 403, which already carries the security
# headers (modules/waf local.security_response_headers). Without this entry WAF_FILTERED falls under DEFAULT_4XX and
# the gateway adds HSTS and nosniff a second time (ZAP: "Strict-Transport-Security Multiple Header Entries").
# S295 (AA-1111): status_code is set to the WAF_FILTERED default (403). Left out, AWS still stores 403 and every plan
# showed "status_code 403 -> null" plus a redeployment of the stage (a diff that never converged).
resource "aws_api_gateway_gateway_response" "security_headers_waf_filtered" {
  rest_api_id        = aws_api_gateway_rest_api.this.id
  response_type      = "WAF_FILTERED"
  status_code        = "403"
  response_templates = local.gateway_default_message
}

# AA-750: the tenant-key TOKEN authorizer (X-API-Key) was removed with its Lambda. No method had
# used it since AA-432 (/v1/* is NONE; JWT is checked in FastAPI).

# Root (/) — NONE auth, passes through to ALB root
resource "aws_api_gateway_method" "root" {
  rest_api_id   = aws_api_gateway_rest_api.this.id
  resource_id   = aws_api_gateway_rest_api.this.root_resource_id
  http_method   = "ANY"
  authorization = "NONE"
}

resource "aws_api_gateway_integration" "root" {
  rest_api_id             = aws_api_gateway_rest_api.this.id
  resource_id             = aws_api_gateway_rest_api.this.root_resource_id
  http_method             = aws_api_gateway_method.root.http_method
  type                    = "HTTP_PROXY"
  integration_http_method = "ANY"
  connection_type         = "VPC_LINK"
  connection_id           = var.vpc_link_id
  uri                     = "http://${var.nlb_dns_name}"
}

# =============================================================================
# Public resources — NONE authorization (protected by FastAPI JWT middleware)
# =============================================================================

# /health — unauthenticated health check
resource "aws_api_gateway_resource" "health" {
  rest_api_id = aws_api_gateway_rest_api.this.id
  parent_id   = aws_api_gateway_rest_api.this.root_resource_id
  path_part   = "health"
}

resource "aws_api_gateway_method" "health" {
  rest_api_id   = aws_api_gateway_rest_api.this.id
  resource_id   = aws_api_gateway_resource.health.id
  http_method   = "GET"
  authorization = "NONE"
}

resource "aws_api_gateway_integration" "health" {
  rest_api_id             = aws_api_gateway_rest_api.this.id
  resource_id             = aws_api_gateway_resource.health.id
  http_method             = aws_api_gateway_method.health.http_method
  type                    = "HTTP_PROXY"
  integration_http_method = "GET"
  connection_type         = "VPC_LINK"
  connection_id           = var.vpc_link_id
  uri                     = "http://${var.nlb_dns_name}/health"
}

# /health/ready — unauthenticated readiness (DB + newest CIS migration, AA-884). Deploy Dev smoke calls it.
resource "aws_api_gateway_resource" "health_ready" {
  rest_api_id = aws_api_gateway_rest_api.this.id
  parent_id   = aws_api_gateway_resource.health.id
  path_part   = "ready"
}

resource "aws_api_gateway_method" "health_ready" {
  rest_api_id   = aws_api_gateway_rest_api.this.id
  resource_id   = aws_api_gateway_resource.health_ready.id
  http_method   = "GET"
  authorization = "NONE"
}

resource "aws_api_gateway_integration" "health_ready" {
  rest_api_id             = aws_api_gateway_rest_api.this.id
  resource_id             = aws_api_gateway_resource.health_ready.id
  http_method             = aws_api_gateway_method.health_ready.http_method
  type                    = "HTTP_PROXY"
  integration_http_method = "GET"
  connection_type         = "VPC_LINK"
  connection_id           = var.vpc_link_id
  uri                     = "http://${var.nlb_dns_name}/health/ready"
}

# /auth/{auth_proxy+} — login, refresh, verify (no API key required)
resource "aws_api_gateway_resource" "auth" {
  rest_api_id = aws_api_gateway_rest_api.this.id
  parent_id   = aws_api_gateway_rest_api.this.root_resource_id
  path_part   = "auth"
}

resource "aws_api_gateway_resource" "auth_proxy" {
  rest_api_id = aws_api_gateway_rest_api.this.id
  parent_id   = aws_api_gateway_resource.auth.id
  path_part   = "{auth_proxy+}"
}

resource "aws_api_gateway_method" "auth_any" {
  rest_api_id   = aws_api_gateway_rest_api.this.id
  resource_id   = aws_api_gateway_resource.auth_proxy.id
  http_method   = "ANY"
  authorization = "NONE"

  request_parameters = {
    "method.request.path.auth_proxy" = true
  }
}

resource "aws_api_gateway_integration" "auth" {
  rest_api_id             = aws_api_gateway_rest_api.this.id
  resource_id             = aws_api_gateway_resource.auth_proxy.id
  http_method             = aws_api_gateway_method.auth_any.http_method
  type                    = "HTTP_PROXY"
  integration_http_method = "ANY"
  connection_type         = "VPC_LINK"
  connection_id           = var.vpc_link_id
  uri                     = "http://${var.nlb_dns_name}/auth/{auth_proxy}"

  request_parameters = {
    "integration.request.path.auth_proxy" = "method.request.path.auth_proxy"
  }
}

# AA-876 — /auth/admin-login and /auth/tenant-login as their own resources (POST only), so the tight login
# throttle (aws_api_gateway_method_settings.login_throttle below) applies to exactly these two methods. A more
# specific resource wins over {auth_proxy+}, so every other /auth/* route (verify-admin, verify-tenant,
# booking-token, refresh, ...) stays on auth_any with the stage default: a throttle bucket is shared by all
# callers of a method, so a tight one on auth_any would let one client cut every BFF off session verification.
# Any other method on these two paths now gets API Gateway's 403 instead of FastAPI's 405 (no browser sends a
# preflight: the API has no CORS on Dev since AA-876).
# AA-1036 R3 slice 3: tenant API keys are gone and CIS answers POST /auth/tenant-login with 410 Gone for any body. The
# resource stays on purpose: an old caller keeps getting the 410 (under the tight throttle) instead of a different
# answer from {auth_proxy+}, and removing it would only churn the deployment.
locals {
  login_paths = toset(["admin-login", "tenant-login"])
}

resource "aws_api_gateway_resource" "login" {
  for_each = local.login_paths

  rest_api_id = aws_api_gateway_rest_api.this.id
  parent_id   = aws_api_gateway_resource.auth.id
  path_part   = each.key
}

resource "aws_api_gateway_method" "login" {
  for_each = local.login_paths

  rest_api_id   = aws_api_gateway_rest_api.this.id
  resource_id   = aws_api_gateway_resource.login[each.key].id
  http_method   = "POST"
  authorization = "NONE"
}

resource "aws_api_gateway_integration" "login" {
  for_each = local.login_paths

  rest_api_id             = aws_api_gateway_rest_api.this.id
  resource_id             = aws_api_gateway_resource.login[each.key].id
  http_method             = aws_api_gateway_method.login[each.key].http_method
  type                    = "HTTP_PROXY"
  integration_http_method = "POST"
  connection_type         = "VPC_LINK"
  connection_id           = var.vpc_link_id
  uri                     = "http://${var.nlb_dns_name}/auth/${each.key}"
}

# /admin/{admin_proxy+} — internal admin routes, protected by FastAPI JWT
resource "aws_api_gateway_resource" "admin" {
  rest_api_id = aws_api_gateway_rest_api.this.id
  parent_id   = aws_api_gateway_rest_api.this.root_resource_id
  path_part   = "admin"
}

resource "aws_api_gateway_resource" "admin_proxy" {
  rest_api_id = aws_api_gateway_rest_api.this.id
  parent_id   = aws_api_gateway_resource.admin.id
  path_part   = "{admin_proxy+}"
}

resource "aws_api_gateway_method" "admin_any" {
  rest_api_id   = aws_api_gateway_rest_api.this.id
  resource_id   = aws_api_gateway_resource.admin_proxy.id
  http_method   = "ANY"
  authorization = "NONE"

  request_parameters = {
    "method.request.path.admin_proxy" = true
  }
}

resource "aws_api_gateway_integration" "admin" {
  rest_api_id             = aws_api_gateway_rest_api.this.id
  resource_id             = aws_api_gateway_resource.admin_proxy.id
  http_method             = aws_api_gateway_method.admin_any.http_method
  type                    = "HTTP_PROXY"
  integration_http_method = "ANY"
  connection_type         = "VPC_LINK"
  connection_id           = var.vpc_link_id
  uri                     = "http://${var.nlb_dns_name}/admin/{admin_proxy}"

  request_parameters = {
    "integration.request.path.admin_proxy" = "method.request.path.admin_proxy"
  }
}

# /content/{content_proxy+} — content team routes, protected by FastAPI JWT
resource "aws_api_gateway_resource" "content" {
  rest_api_id = aws_api_gateway_rest_api.this.id
  parent_id   = aws_api_gateway_rest_api.this.root_resource_id
  path_part   = "content"
}

resource "aws_api_gateway_resource" "content_proxy" {
  rest_api_id = aws_api_gateway_rest_api.this.id
  parent_id   = aws_api_gateway_resource.content.id
  path_part   = "{content_proxy+}"
}

resource "aws_api_gateway_method" "content_any" {
  rest_api_id   = aws_api_gateway_rest_api.this.id
  resource_id   = aws_api_gateway_resource.content_proxy.id
  http_method   = "ANY"
  authorization = "NONE"

  request_parameters = {
    "method.request.path.content_proxy" = true
  }
}

resource "aws_api_gateway_integration" "content" {
  rest_api_id             = aws_api_gateway_rest_api.this.id
  resource_id             = aws_api_gateway_resource.content_proxy.id
  http_method             = aws_api_gateway_method.content_any.http_method
  type                    = "HTTP_PROXY"
  integration_http_method = "ANY"
  connection_type         = "VPC_LINK"
  connection_id           = var.vpc_link_id
  uri                     = "http://${var.nlb_dns_name}/content/{content_proxy}"

  request_parameters = {
    "integration.request.path.content_proxy" = "method.request.path.content_proxy"
  }
}

# /catalog/{catalog_proxy+} — AA-976: catalog.http.v1 for the partner CRM (service-to-service). NONE at the gateway
# like every other route: FastAPI verifies the aa-m2m client-credentials token (CRM client + scope cis.catalog/read,
# api/core/m2m_auth.py) and answers 401 / 403 itself.
resource "aws_api_gateway_resource" "catalog" {
  rest_api_id = aws_api_gateway_rest_api.this.id
  parent_id   = aws_api_gateway_rest_api.this.root_resource_id
  path_part   = "catalog"
}

resource "aws_api_gateway_resource" "catalog_proxy" {
  rest_api_id = aws_api_gateway_rest_api.this.id
  parent_id   = aws_api_gateway_resource.catalog.id
  path_part   = "{catalog_proxy+}"
}

resource "aws_api_gateway_method" "catalog_any" {
  rest_api_id   = aws_api_gateway_rest_api.this.id
  resource_id   = aws_api_gateway_resource.catalog_proxy.id
  http_method   = "ANY"
  authorization = "NONE"

  request_parameters = {
    "method.request.path.catalog_proxy" = true
  }
}

resource "aws_api_gateway_integration" "catalog" {
  rest_api_id             = aws_api_gateway_rest_api.this.id
  resource_id             = aws_api_gateway_resource.catalog_proxy.id
  http_method             = aws_api_gateway_method.catalog_any.http_method
  type                    = "HTTP_PROXY"
  integration_http_method = "ANY"
  connection_type         = "VPC_LINK"
  connection_id           = var.vpc_link_id
  uri                     = "http://${var.nlb_dns_name}/catalog/{catalog_proxy}"

  request_parameters = {
    "integration.request.path.catalog_proxy" = "method.request.path.catalog_proxy"
  }
}

# /learn/{learn_proxy+} — AA-1105 (root ADR 0022): the AA Academy learning API. /learn/v1/* is its own route class
# (FastAPI api/core/learn_identity.py verifies a WORKFORCE token of the academy-web client only and answers 401 / 403
# itself); /learn/public/v1/certificates/{code} is the public, app-rate-limited verify view. NONE at the gateway like
# every other route. The REST API has explicit per-prefix resources, so a new prefix needs this block.
resource "aws_api_gateway_resource" "learn" {
  rest_api_id = aws_api_gateway_rest_api.this.id
  parent_id   = aws_api_gateway_rest_api.this.root_resource_id
  path_part   = "learn"
}

resource "aws_api_gateway_resource" "learn_proxy" {
  rest_api_id = aws_api_gateway_rest_api.this.id
  parent_id   = aws_api_gateway_resource.learn.id
  path_part   = "{learn_proxy+}"
}

resource "aws_api_gateway_method" "learn_any" {
  rest_api_id   = aws_api_gateway_rest_api.this.id
  resource_id   = aws_api_gateway_resource.learn_proxy.id
  http_method   = "ANY"
  authorization = "NONE"

  request_parameters = {
    "method.request.path.learn_proxy" = true
  }
}

resource "aws_api_gateway_integration" "learn" {
  rest_api_id             = aws_api_gateway_rest_api.this.id
  resource_id             = aws_api_gateway_resource.learn_proxy.id
  http_method             = aws_api_gateway_method.learn_any.http_method
  type                    = "HTTP_PROXY"
  integration_http_method = "ANY"
  connection_type         = "VPC_LINK"
  connection_id           = var.vpc_link_id
  uri                     = "http://${var.nlb_dns_name}/learn/{learn_proxy}"

  request_parameters = {
    "integration.request.path.learn_proxy" = "method.request.path.learn_proxy"
  }
}

# /workqueue/v1/counts — AA-1389 (root ADR 0025 decision 6, contract workqueue.counts.v1): the cross-app open-item
# counts the Booking and CRM Today relays read with the person's own WORKFORCE token. GET only (any other method gets
# the gateway's 403, the FastAPI route answers 405 behind it), exactly one resource, no proxy: the route class
# `workqueue` has one path. NONE at the gateway: FastAPI (api/core/workqueue_identity.py) verifies the booking-staff /
# crm-staff token and answers 401 / 403 itself. Its own method throttle (aws_api_gateway_method_settings.
# workqueue_throttle below), caching off there, and a plan-time precondition that the stage has no cache cluster
# (no-store, ADR 0025 6.5, threat T8).
resource "aws_api_gateway_resource" "workqueue" {
  rest_api_id = aws_api_gateway_rest_api.this.id
  parent_id   = aws_api_gateway_rest_api.this.root_resource_id
  path_part   = "workqueue"
}

resource "aws_api_gateway_resource" "workqueue_v1" {
  rest_api_id = aws_api_gateway_rest_api.this.id
  parent_id   = aws_api_gateway_resource.workqueue.id
  path_part   = "v1"
}

resource "aws_api_gateway_resource" "workqueue_counts" {
  rest_api_id = aws_api_gateway_rest_api.this.id
  parent_id   = aws_api_gateway_resource.workqueue_v1.id
  path_part   = "counts"
}

resource "aws_api_gateway_method" "workqueue_counts_get" {
  rest_api_id   = aws_api_gateway_rest_api.this.id
  resource_id   = aws_api_gateway_resource.workqueue_counts.id
  http_method   = "GET"
  authorization = "NONE"
}

resource "aws_api_gateway_integration" "workqueue_counts" {
  rest_api_id             = aws_api_gateway_rest_api.this.id
  resource_id             = aws_api_gateway_resource.workqueue_counts.id
  http_method             = aws_api_gateway_method.workqueue_counts_get.http_method
  type                    = "HTTP_PROXY"
  integration_http_method = "GET"
  connection_type         = "VPC_LINK"
  connection_id           = var.vpc_link_id
  uri                     = "http://${var.nlb_dns_name}/workqueue/v1/counts"
}

# /tenant/membership/{membership_proxy+} — AA-978: tenant.membership.v1 for the partner CRM (service-to-service; the
# CRM worker's crm_membership_pull). Only the membership subtree is routed, not /tenant/* (AA-1028 adds /tenant/v1
# below, the only other /tenant subtree the public edge should reach). NONE at the gateway like /catalog: FastAPI verifies the aa-m2m token (CRM client
# + scope cis.tenant/read, api/core/m2m_auth.py) and answers 401 / 403 itself.
resource "aws_api_gateway_resource" "tenant" {
  rest_api_id = aws_api_gateway_rest_api.this.id
  parent_id   = aws_api_gateway_rest_api.this.root_resource_id
  path_part   = "tenant"
}

resource "aws_api_gateway_resource" "tenant_membership" {
  rest_api_id = aws_api_gateway_rest_api.this.id
  parent_id   = aws_api_gateway_resource.tenant.id
  path_part   = "membership"
}

resource "aws_api_gateway_resource" "membership_proxy" {
  rest_api_id = aws_api_gateway_rest_api.this.id
  parent_id   = aws_api_gateway_resource.tenant_membership.id
  path_part   = "{membership_proxy+}"
}

resource "aws_api_gateway_method" "membership_any" {
  rest_api_id   = aws_api_gateway_rest_api.this.id
  resource_id   = aws_api_gateway_resource.membership_proxy.id
  http_method   = "ANY"
  authorization = "NONE"

  request_parameters = {
    "method.request.path.membership_proxy" = true
  }
}

resource "aws_api_gateway_integration" "membership" {
  rest_api_id             = aws_api_gateway_rest_api.this.id
  resource_id             = aws_api_gateway_resource.membership_proxy.id
  http_method             = aws_api_gateway_method.membership_any.http_method
  type                    = "HTTP_PROXY"
  integration_http_method = "ANY"
  connection_type         = "VPC_LINK"
  connection_id           = var.vpc_link_id
  uri                     = "http://${var.nlb_dns_name}/tenant/membership/{membership_proxy}"

  request_parameters = {
    "integration.request.path.membership_proxy" = "method.request.path.membership_proxy"
  }
}

# /tenant/v1/{tenant_v1_proxy+} — AA-1028 R1: tenant.entitlements.v1 (root ADR 0019 d2) for the other apps
# (service-to-service: the CRM's crm_entitlement_pull, later Booking's bk_tenant_pull): GET tenants/{id}/account and
# GET account-events. Only this subtree is routed, under the same /tenant resource as the membership feed. NONE at the
# gateway like /tenant/membership: FastAPI verifies the aa-m2m token (CRM client + scope cis.tenant/read,
# api/core/m2m_auth.py) and answers 401 / 403 itself.
resource "aws_api_gateway_resource" "tenant_v1" {
  rest_api_id = aws_api_gateway_rest_api.this.id
  parent_id   = aws_api_gateway_resource.tenant.id
  path_part   = "v1"
}

resource "aws_api_gateway_resource" "tenant_v1_proxy" {
  rest_api_id = aws_api_gateway_rest_api.this.id
  parent_id   = aws_api_gateway_resource.tenant_v1.id
  path_part   = "{tenant_v1_proxy+}"
}

resource "aws_api_gateway_method" "tenant_v1_any" {
  rest_api_id   = aws_api_gateway_rest_api.this.id
  resource_id   = aws_api_gateway_resource.tenant_v1_proxy.id
  http_method   = "ANY"
  authorization = "NONE"

  request_parameters = {
    "method.request.path.tenant_v1_proxy" = true
  }
}

resource "aws_api_gateway_integration" "tenant_v1" {
  rest_api_id             = aws_api_gateway_rest_api.this.id
  resource_id             = aws_api_gateway_resource.tenant_v1_proxy.id
  http_method             = aws_api_gateway_method.tenant_v1_any.http_method
  type                    = "HTTP_PROXY"
  integration_http_method = "ANY"
  connection_type         = "VPC_LINK"
  connection_id           = var.vpc_link_id
  uri                     = "http://${var.nlb_dns_name}/tenant/v1/{tenant_v1_proxy}"

  request_parameters = {
    "integration.request.path.tenant_v1_proxy" = "method.request.path.tenant_v1_proxy"
  }
}

# /docs — FastAPI Swagger UI (no auth)
resource "aws_api_gateway_resource" "docs" {
  rest_api_id = aws_api_gateway_rest_api.this.id
  parent_id   = aws_api_gateway_rest_api.this.root_resource_id
  path_part   = "docs"
}

resource "aws_api_gateway_method" "docs" {
  rest_api_id   = aws_api_gateway_rest_api.this.id
  resource_id   = aws_api_gateway_resource.docs.id
  http_method   = "GET"
  authorization = "NONE"
}

resource "aws_api_gateway_integration" "docs" {
  rest_api_id             = aws_api_gateway_rest_api.this.id
  resource_id             = aws_api_gateway_resource.docs.id
  http_method             = aws_api_gateway_method.docs.http_method
  type                    = "HTTP_PROXY"
  integration_http_method = "GET"
  connection_type         = "VPC_LINK"
  connection_id           = var.vpc_link_id
  uri                     = "http://${var.nlb_dns_name}/docs"
}

# /openapi.json — FastAPI OpenAPI schema (no auth)
resource "aws_api_gateway_resource" "openapi" {
  rest_api_id = aws_api_gateway_rest_api.this.id
  parent_id   = aws_api_gateway_rest_api.this.root_resource_id
  path_part   = "openapi.json"
}

resource "aws_api_gateway_method" "openapi" {
  rest_api_id   = aws_api_gateway_rest_api.this.id
  resource_id   = aws_api_gateway_resource.openapi.id
  http_method   = "GET"
  authorization = "NONE"
}

resource "aws_api_gateway_integration" "openapi" {
  rest_api_id             = aws_api_gateway_rest_api.this.id
  resource_id             = aws_api_gateway_resource.openapi.id
  http_method             = aws_api_gateway_method.openapi.http_method
  type                    = "HTTP_PROXY"
  integration_http_method = "GET"
  connection_type         = "VPC_LINK"
  connection_id           = var.vpc_link_id
  uri                     = "http://${var.nlb_dns_name}/openapi.json"
}

# /redoc — FastAPI ReDoc UI (no auth)
resource "aws_api_gateway_resource" "redoc" {
  rest_api_id = aws_api_gateway_rest_api.this.id
  parent_id   = aws_api_gateway_rest_api.this.root_resource_id
  path_part   = "redoc"
}

resource "aws_api_gateway_method" "redoc" {
  rest_api_id   = aws_api_gateway_rest_api.this.id
  resource_id   = aws_api_gateway_resource.redoc.id
  http_method   = "GET"
  authorization = "NONE"
}

resource "aws_api_gateway_integration" "redoc" {
  rest_api_id             = aws_api_gateway_rest_api.this.id
  resource_id             = aws_api_gateway_resource.redoc.id
  http_method             = aws_api_gateway_method.redoc.http_method
  type                    = "HTTP_PROXY"
  integration_http_method = "GET"
  connection_type         = "VPC_LINK"
  connection_id           = var.vpc_link_id
  uri                     = "http://${var.nlb_dns_name}/redoc"
}

# /docs/oauth2-redirect — FastAPI Swagger OAuth2 redirect helper (no auth)
resource "aws_api_gateway_resource" "docs_oauth2_redirect" {
  rest_api_id = aws_api_gateway_rest_api.this.id
  parent_id   = aws_api_gateway_resource.docs.id
  path_part   = "oauth2-redirect"
}

resource "aws_api_gateway_method" "docs_oauth2_redirect" {
  rest_api_id   = aws_api_gateway_rest_api.this.id
  resource_id   = aws_api_gateway_resource.docs_oauth2_redirect.id
  http_method   = "GET"
  authorization = "NONE"
}

resource "aws_api_gateway_integration" "docs_oauth2_redirect" {
  rest_api_id             = aws_api_gateway_rest_api.this.id
  resource_id             = aws_api_gateway_resource.docs_oauth2_redirect.id
  http_method             = aws_api_gateway_method.docs_oauth2_redirect.http_method
  type                    = "HTTP_PROXY"
  integration_http_method = "GET"
  connection_type         = "VPC_LINK"
  connection_id           = var.vpc_link_id
  uri                     = "http://${var.nlb_dns_name}/docs/oauth2-redirect"
}

# =============================================================================
# /v1/{v1_proxy+} — B2B tenant routes.
#
# AA-432: was CUSTOM (tenant_key TOKEN authorizer, X-API-Key gate) — removed
# 22/08/2026. STEP0 (docs/claude_audit/AA-432-api-gateway-401-step0.md, AA-CIS-App
# repo) confirmed the FE tenant-portal BFF proxy never sent X-API-Key (only
# `Authorization: Bearer <JWT>`), so every /v1/* call 401'd at the gateway edge
# before FastAPI ever ran. Confirmed separately (same report, §5) that
# api/routers/v1_tours.py's get_tenant() decodes the JWT itself and never reads
# any tenant context the authorizer would have attached — so the gateway's
# X-API-Key check was a redundant coarse edge gate, not the real source of
# per-tenant auth. JWT (verified in FastAPI) is now the only auth boundary for
# /v1/*, matching NONE at the gateway for /admin, /auth, /content already.
# Per-tenant rate-limit/revoke moves to the app layer (Redis, api/main.py) —
# see get_tenant() in v1_tours.py. The `tenant_key` authorizer resource above is
# deliberately left declared (not deleted) — nothing else references it, but
# removing the Lambda/authorizer itself is a separate cleanup task, out of
# scope here (task instruction: don't delete the Lambda in this change).
# =============================================================================

resource "aws_api_gateway_resource" "v1" {
  rest_api_id = aws_api_gateway_rest_api.this.id
  parent_id   = aws_api_gateway_rest_api.this.root_resource_id
  path_part   = "v1"
}

resource "aws_api_gateway_resource" "v1_proxy" {
  rest_api_id = aws_api_gateway_rest_api.this.id
  parent_id   = aws_api_gateway_resource.v1.id
  path_part   = "{v1_proxy+}"
}

resource "aws_api_gateway_method" "v1_any" {
  rest_api_id   = aws_api_gateway_rest_api.this.id
  resource_id   = aws_api_gateway_resource.v1_proxy.id
  http_method   = "ANY"
  authorization = "NONE"

  request_parameters = {
    "method.request.path.v1_proxy" = true
  }
}

resource "aws_api_gateway_integration" "v1" {
  rest_api_id             = aws_api_gateway_rest_api.this.id
  resource_id             = aws_api_gateway_resource.v1_proxy.id
  http_method             = aws_api_gateway_method.v1_any.http_method
  type                    = "HTTP_PROXY"
  integration_http_method = "ANY"
  connection_type         = "VPC_LINK"
  connection_id           = var.vpc_link_id
  uri                     = "http://${var.nlb_dns_name}/v1/{v1_proxy}"

  # AA-465 — TEMPORARY patch, parallel to AA-466 (real fix: move /goal + /write to async).
  # Raised from the AWS default 29000 after real measurement (AA-453 STEP0 + AA-465):
  # /goal 30.29s, /write worst-case (2-attempt retry, CloudWatch-confirmed) 57.16s,
  # /s1-from-atom/.../generate 48.13s all real-exceed or approach 29s. 90000 = ~58% margin
  # over the highest real measurement (57.16s), deliberately not maxed to the ~300000
  # ceiling — this single integration is a catch-all for ALL of /v1/*, including
  # latency-sensitive polling routes (execution/{id}, slot-grid, requests/{id}) that
  # should still fail fast on a real backend hang, not just LLM-writing routes.
  # Requires Service Quota L-E5AE38E3 raised first (requested 26/08/2026, PENDING as of
  # this commit) — this value has no effect above 29000 until that quota is approved.
  timeout_milliseconds = 90000

  request_parameters = {
    "integration.request.path.v1_proxy" = "method.request.path.v1_proxy"
  }
}

# =============================================================================
# Deployment — force redeploy whenever any integration URI, authorizer, or
# method authorization setting changes.
#
# AA-432: the hash previously only covered integration URIs + the authorizer
# resource's own id — never any method's `authorization`/`authorizer_id`
# attribute. A stage always serves a frozen deployment snapshot; changing a
# method (e.g. v1_any CUSTOM -> NONE) edits the live REST API definition but
# does NOT retarget the stage unless this trigger hash actually changes too.
# Caught this live: the AA-432 plan showed a clean 1-attribute method update
# with nothing here changing, which would have applied "successfully" while
# leaving the dev stage pinned to the OLD deployment — the 401 bug this
# change exists to fix would NOT have actually gone away. Added the 4 gated
# methods' authorization + authorizer_id (coalesced, since NONE leaves
# authorizer_id null and join() can't take a null) so any future change to
# either forces a fresh deployment the same way an integration/authorizer
# change already does.
# =============================================================================

resource "aws_api_gateway_deployment" "this" {
  rest_api_id = aws_api_gateway_rest_api.this.id
  depends_on = [
    aws_api_gateway_integration.root,
    aws_api_gateway_integration.health,
    aws_api_gateway_integration.health_ready,
    aws_api_gateway_integration.auth,
    aws_api_gateway_integration.login, # AA-876
    aws_api_gateway_method.login,      # AA-876
    aws_api_gateway_integration.admin,
    aws_api_gateway_integration.content,
    aws_api_gateway_integration.catalog,          # AA-976
    aws_api_gateway_integration.membership,       # AA-978
    aws_api_gateway_integration.tenant_v1,        # AA-1028
    aws_api_gateway_integration.learn,            # AA-1105
    aws_api_gateway_integration.workqueue_counts, # AA-1389
    aws_api_gateway_integration.docs,
    aws_api_gateway_integration.openapi,
    aws_api_gateway_integration.redoc,
    aws_api_gateway_integration.docs_oauth2_redirect,
    aws_api_gateway_integration.v1,
    aws_api_gateway_gateway_response.security_headers,              # AA-1111
    aws_api_gateway_gateway_response.security_headers_waf_filtered, # S294 (AA-1111)
  ]
  triggers = {
    redeployment = sha1(join(",", [
      # AA-1185: switching the default endpoint off (or back on) takes effect only when the stage is updated
      # (API Gateway docs, "Disable the default endpoint for REST APIs"): a new deployment does that.
      tostring(aws_api_gateway_rest_api.this.disable_execute_api_endpoint),
      # AA-1111: the gateway responses' headers and bodies (a change must redeploy the stage, AA-432 trap).
      jsonencode({ for k, r in aws_api_gateway_gateway_response.security_headers : k => [r.response_parameters, r.response_templates] }),
      # S295: hash only the attributes set in config. response_parameters is unset here: planned as null when the
      # response is created and read back as {} afterwards, so hashing it changed the hash once more after the apply.
      jsonencode([aws_api_gateway_gateway_response.security_headers_waf_filtered.status_code, aws_api_gateway_gateway_response.security_headers_waf_filtered.response_templates]), # S294
      aws_api_gateway_integration.root.uri,
      aws_api_gateway_integration.health.uri,
      aws_api_gateway_integration.health_ready.uri, # AA-884: new resource must redeploy the stage
      aws_api_gateway_integration.auth.uri,
      aws_api_gateway_integration.admin.uri,
      aws_api_gateway_integration.content.uri,
      aws_api_gateway_integration.catalog.uri,          # AA-976: new resource must redeploy the stage (AA-432/AA-583 trap)
      aws_api_gateway_integration.membership.uri,       # AA-978: same trap
      aws_api_gateway_integration.tenant_v1.uri,        # AA-1028: same trap
      aws_api_gateway_integration.learn.uri,            # AA-1105: same trap
      aws_api_gateway_integration.workqueue_counts.uri, # AA-1389: same trap
      aws_api_gateway_integration.docs.uri,
      aws_api_gateway_integration.openapi.uri,
      # AA-583: added when /redoc + /docs/oauth2-redirect resources were created — same
      # AA-432/AA-465 trap otherwise recurs (new resource/integration added but stage
      # never redeploys because the trigger hash didn't change).
      aws_api_gateway_integration.redoc.uri,
      aws_api_gateway_integration.docs_oauth2_redirect.uri,
      aws_api_gateway_integration.v1.uri,
      # AA-465: same trap AA-432 already caught for authorization — this hash only covers
      # .uri by default, so a timeout_milliseconds-only change on the v1 integration would
      # NOT force a new deployment on its own, leaving the stage silently pinned to the old
      # snapshot (still 29000ms) even after `terraform apply` "succeeds". Added explicitly.
      tostring(aws_api_gateway_integration.v1.timeout_milliseconds),
      aws_api_gateway_method.v1_any.authorization,
      coalesce(aws_api_gateway_method.v1_any.authorizer_id, "none"),
      aws_api_gateway_method.admin_any.authorization,
      aws_api_gateway_method.auth_any.authorization,
      aws_api_gateway_method.content_any.authorization,
      aws_api_gateway_method.catalog_any.authorization,          # AA-976
      aws_api_gateway_method.membership_any.authorization,       # AA-978
      aws_api_gateway_method.tenant_v1_any.authorization,        # AA-1028
      aws_api_gateway_method.learn_any.authorization,            # AA-1105
      aws_api_gateway_method.workqueue_counts_get.authorization, # AA-1389
      # AA-876: the two explicit login resources — without these the stage keeps the old snapshot and the
      # login throttle overrides point at methods the live deployment does not have (AA-432/AA-465/AA-583 trap).
      join(",", [for k in sort(tolist(local.login_paths)) : aws_api_gateway_integration.login[k].uri]),
      join(",", [for k in sort(tolist(local.login_paths)) : aws_api_gateway_method.login[k].authorization]),
    ]))
  }
  lifecycle {
    create_before_destroy = true
  }
}

# Stage
resource "aws_api_gateway_stage" "dev" {
  deployment_id = aws_api_gateway_deployment.this.id
  rest_api_id   = aws_api_gateway_rest_api.this.id
  stage_name    = var.environment

  # AA-828: API Gateway REST cost is allocated by the STAGE's tags, not the rest_api's.
  tags = var.tags
}

# AA-876 — stage-wide method defaults (`*/*`): throttling for every method, plus the AA-272 execution logging
# when var.enable_execution_logging is on (requires the account's aws_api_gateway_account.cloudwatch_role_arn).
# Detailed (per resource-method) metrics follow var.enable_detailed_metrics, default off (S300): they were tied to
# the logging flag and cost ~9.6 USD a month in November 2026, growing with every route (S299 cost history 4.5).
# The API-level metrics (ApiName + Stage) that the CIS ops pages read are free and stay on either way.
# The default applies to each method separately (its own token bucket), shared by all callers of that method.
# Was `diagnostic_logging` (count = 0/1, logging only); the moved block keeps the existing object.
resource "aws_api_gateway_method_settings" "stage_defaults" {
  rest_api_id = aws_api_gateway_rest_api.this.id
  stage_name  = aws_api_gateway_stage.dev.stage_name
  method_path = "*/*"

  settings {
    throttling_rate_limit  = var.stage_throttle_rate_limit
    throttling_burst_limit = var.stage_throttle_burst_limit
    logging_level          = var.enable_execution_logging ? "INFO" : "OFF"
    data_trace_enabled     = false
    metrics_enabled        = var.enable_detailed_metrics
  }
}

moved {
  from = aws_api_gateway_method_settings.diagnostic_logging[0]
  to   = aws_api_gateway_method_settings.stage_defaults
}

# AA-876 — tight throttle on the two password/API-key login methods only. A method override replaces the whole
# settings block for that method, so logging is repeated here. Detailed metrics stay OFF on purpose: each
# resource-method with metrics_enabled is ~5 CloudWatch custom metrics (~0.30 USD each per month); the API-level
# metrics still count these calls. The per-IP limit and per-user backoff live in the CIS app
# (api/core/login_throttle.py); this is the global ceiling while the WAF is deferred.
resource "aws_api_gateway_method_settings" "login_throttle" {
  for_each = local.login_paths

  rest_api_id = aws_api_gateway_rest_api.this.id
  stage_name  = aws_api_gateway_stage.dev.stage_name
  method_path = "${trimprefix(aws_api_gateway_resource.login[each.key].path, "/")}/${aws_api_gateway_method.login[each.key].http_method}"

  settings {
    throttling_rate_limit  = var.login_throttle_rate_limit
    throttling_burst_limit = var.login_throttle_burst_limit
    logging_level          = var.enable_execution_logging ? "INFO" : "OFF"
    data_trace_enabled     = false
    metrics_enabled        = false
  }

  # Stage settings are one document: write the `*/*` default first, then the overrides, never in parallel.
  depends_on = [aws_api_gateway_method_settings.stage_defaults]
}

# AA-876 — optional higher throttle on /content/{content_proxy+} (photos and public content). TripPlanner list
# pages load cover images from here with plain <img>, one request per card, so a few concurrent visitors burst
# well above the stage default. Created only when var.content_throttle_rate_limit is set.
resource "aws_api_gateway_method_settings" "content_throttle" {
  count = var.content_throttle_rate_limit == null ? 0 : 1

  rest_api_id = aws_api_gateway_rest_api.this.id
  stage_name  = aws_api_gateway_stage.dev.stage_name
  # A method-setting path must name one HTTP method: ANY and * are both rejected for a single
  # resource. /content traffic is GET (photos, tour reads); other methods keep the stage default.
  method_path = "${trimprefix(aws_api_gateway_resource.content_proxy.path, "/")}/GET"

  settings {
    throttling_rate_limit  = var.content_throttle_rate_limit
    throttling_burst_limit = coalesce(var.content_throttle_burst_limit, var.content_throttle_rate_limit * 2)
    logging_level          = var.enable_execution_logging ? "INFO" : "OFF"
    data_trace_enabled     = false
    metrics_enabled        = var.enable_detailed_metrics
  }

  depends_on = [aws_api_gateway_method_settings.login_throttle]
}

# AA-1389 (root ADR 0025 6.5, threat T12) — the method throttle of GET /workqueue/v1/counts: one shared bucket for every
# caller of this method (20 rps, burst 40 by default). Accepted: unauthenticated junk can drain it and make the CIS
# chips "unavailable" for a while (no data exposure). The per-person and per-peer-client limits live in the CIS app.
resource "aws_api_gateway_method_settings" "workqueue_throttle" {
  rest_api_id = aws_api_gateway_rest_api.this.id
  stage_name  = aws_api_gateway_stage.dev.stage_name
  method_path = "${trimprefix(aws_api_gateway_resource.workqueue_counts.path, "/")}/GET"

  settings {
    throttling_rate_limit  = var.workqueue_throttle_rate_limit
    throttling_burst_limit = var.workqueue_throttle_burst_limit
    logging_level          = var.enable_execution_logging ? "INFO" : "OFF"
    data_trace_enabled     = false
    metrics_enabled        = false
    # ADR 0025 6.5 / threat T8: counts are per person and per token, never cached at the edge (no-store end to end).
    caching_enabled = false
  }

  lifecycle {
    # T8 (the "Infra asserts no edge or API Gateway cache" control): a stage cache cluster would let one person's
    # counts answer another's request if any method ever turned caching on; refuse it at plan time.
    precondition {
      condition     = !coalesce(aws_api_gateway_stage.dev.cache_cluster_enabled, false)
      error_message = "AA-1389 (root ADR 0025 T8): the CIS API stage must have no cache cluster; /workqueue/v1/counts answers per person."
    }
  }

  depends_on = [aws_api_gateway_method_settings.content_throttle]
}

# =============================================================================
# Usage plans: none. AA-1096 L6 (S279 thresholds audit, defect 4): the four plans starter / growth / business /
# internal (1-100 rps, monthly quotas) were attached to no API key and no method required a key, so nothing ever
# enforced them; the plan limits live in the CIS plans (shared.plan_feature, admin page Tenants > Plans & add-ons).
# =============================================================================

# =============================================================================
# Custom Domain + Base Path Mapping
# =============================================================================

resource "aws_api_gateway_domain_name" "api_cis" {
  domain_name              = var.domain_name
  regional_certificate_arn = var.acm_cert_arn_us_east1
  endpoint_configuration {
    types = ["REGIONAL"]
  }
  tags = var.tags
}

resource "aws_api_gateway_base_path_mapping" "this" {
  api_id      = aws_api_gateway_rest_api.this.id
  stage_name  = aws_api_gateway_stage.dev.stage_name
  domain_name = aws_api_gateway_domain_name.api_cis.domain_name
}
