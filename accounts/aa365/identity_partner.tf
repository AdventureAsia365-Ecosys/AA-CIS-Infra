# =============================================================================
# AA-939 (CRM-11) — the partner pool: agency people (CRM owners, agents, assistants; after P2b the Content studio
# users) sign in here, with two-step sign-in required. Root ADR 0006b decisions 1, 5 and 6 (accepted S247).
#
# WHAT THIS FILE ADDS:
#   - user pool aa-partner-<env>: Essentials tier, deletion protection ACTIVE, the immutable settings of ADR 0006
#     decision 1 (e-mail usernames, case-insensitive), ADMIN-CREATE ONLY (invitations, decision 5), account recovery
#     by verified e-mail (AA-1397, root ADR 0006b amendment A2: "Forgot your password?" on managed login; the
#     authenticator is still asked at the next sign-in), e-mail change only after verification, MFA REQUIRED ("ON") with TOTP (authenticator app), a
#     length-only password policy (14+, no character classes) and one-day temporary passwords (S294);
#   - one confidential app client, partner-web (the AA-Partner CRM web on the partner host): authorization code +
#     PKCE, scopes openid email profile (+ aws.cognito.signin.user.admin for the Your password step-up only, AA-1276,
#     root ADR 0006f), ALLOW_USER_AUTH only, refresh-token rotation, the same settings as the EXTERNAL
#     cis-portal client it replaces (30 min access / 168 h refresh: the CRM web session lasts 7 days);
#   - managed login v2 on a prefix domain (always) and the custom domain partner-auth.<zone> (with
#     identity_custom_domains_enabled, the ADR's "one more per region", 3 of the 4 allowed) on its OWN us-east-1
#     certificate, so the AA-818 auth certificate of auth. / staff-auth. is not replaced;
#   - a managed login branding style for every client of the pool (for_each over the client resource: the S249
#     guard tools/terraform/managed_login_branding.py fails CI for an interactive v2 client without one). Same
#     Adventure Asia look as EXTERNAL (local.id_branding_settings_external: no "Staff sign-in" header);
#   - the WAF association when identity_waf_enabled (identity.tf web ACL, off by default);
#   - the CRM API task role's partner-pool allow-list of decision 5 (AdminCreateUser, ListUsers, AdminDisableUser,
#     AdminUserGlobalSignOut on this pool only; S263 root ADR 0006b amendment A1: AdminDeleteUser for the clean-up of
#     never-signed-in accounts; AA-1397 amendment A2: AdminDeleteSoftwareToken for the authenticator reset by the
#     agency owner or AA support, in its own statement) and AA system mail (ses_send, transactional stream) for the invitation and
#     owner-recovery mails (crm_app.tf passes the pool, client, origin and sender to the task);
#   - two EventBridge -> SNS alerts on the partner pool (identity_alerts.tf topic): a change of the pool's MFA /
#     configuration by anyone but the Terraform apply role, and any admin call that bypasses the invitation +
#     authenticator model (password set or reset, MFA preference, user deletion by anyone but the CRM API,
#     AdminCreateUser by anyone but the CRM API);
#   - AA-1397: the audit trail of "Forgot your password?" (CloudTrail -> EventBridge -> log group
#     /aws/events/aa-identity-<env>-partner-password-reset, 365 days, no page), next to the alerts below. AA-1399:
#     that trail holds the code request only (managed login v2 records no event for the confirm step, S310); the
#     confirm step is logged by the post-confirmation trigger (identity.tf "partner-post-confirmation", log group
#     /aws/lambda/aa-identity-<env>-partner-post-confirmation, 365 days): one password_reset_completed line with the sub.
#   - AA-1399 (S311): Cognito session management on the pool (session tracking on; partner-web never answers silently
#     from a managed-login session): an authenticator reset's global sign-out also ends the managed-login session in
#     every browser, and every CRM token's auth_time is a real sign-in (section "Session management" below).
#
# PASSKEYS (deliberate, recorded in AA-Partner docs/implementation-notes/AA-939.md): the pool starts with password +
# authenticator (the ADR's "TOTP-only fallback"). AA-930 found that a passkey satisfies required MFA only with
# WebAuthn FactorConfiguration = MULTI_FACTOR_WITH_USER_VERIFICATION, and the pinned AWS provider (6.69) has no
# argument for it: web_authn_configuration here would fall back to SINGLE_FACTOR, which Cognito does not accept as a
# first factor while MFA is required. Passkeys are added (allowed_first_auth_factors + WEB_AUTHN, relying party =
# the custom domain) when the provider supports the factor configuration; the custom domain exists from day one so
# the relying-party id does not move later.
#
# SIGN-IN SWITCH (safe rollout): the CRM web keeps the EXTERNAL cis-portal client until
# var.crm_partner_signin_enabled = true (crm_web.tf). The API accepts both pairs on Dev meanwhile (ADR 0006b route
# classes; the cis-portal bridge is refused outside dev). Order: apply this file -> e2e users on the partner pool
# (tools/identity/crm_dev_identity.py e2e-users --pool partner --apply --write-secrets) -> seeder members with the
# partner issuer -> crm_partner_signin_enabled = true + apply -> crm_dev_identity.py web-secret --pool partner
# --apply -> Deploy Web Dev (a new task reads the new client id and secret together).
#
# COST (us-west-1, AWS list prices, est., D-19): pool $0 (Essentials, 10,000 MAU per month free across the account's
# pools; Dev has a handful of synthetic users), custom domain $0 (Cognito-managed CloudFront), ACM certificate $0,
# Route 53 records $0 (existing zone; queries are cents), EventBridge rules on CloudTrail management events $0,
# SES about $0.10 per 1,000 mails. Total about $0 per month. AA-1397: forgot-password codes are Cognito mails through
# the same SES identity (a handful a month: $0), AdminDeleteSoftwareToken calls are free, and the admin-bypass
# alert's extra events are CloudTrail management events ($0). Still about $0 per month. AA-1399: the post-confirmation
# trigger runs once per finished password reset (a handful a month: Lambda free tier, $0), its log group a few lines
# ($0), and its Errors alarm one standard alarm (about $0.10 per month). AA-1399 (S311): session management is part of
# the Essentials tier ($0) and its two Cloud Control resources cost nothing.
#
# APPLY: CI apply role (cicd_split.tf CognitoUserPoolManage, ACM, Route 53, EventBridgeIdentityRuleManage); no
# secret value is read on plan. MFA applies: none beyond the usual CI apply, except AA-1399's Cloud Control grant
# (cicd_sec.tf CloudControlCognitoSessionConfig, a bootstrap object: local MFA apply before the CI apply).
# =============================================================================

variable "identity_partner_domain_prefix" {
  description = "AA-939: Cognito prefix domain of the partner pool (<prefix>.auth.<region>.amazoncognito.com). Globally unique per region."
  type        = string
  default     = "aa365-partner-dev"
}

variable "identity_partner_custom_domain" {
  description = "AA-939 / ADR 0006b decision 1: the partner pool's managed login custom domain, used only when identity_custom_domains_enabled = true."
  type        = string
  default     = "partner-auth.lumiguides.it.com"
}

variable "identity_partner_client_urls" {
  description = "AA-939: callback and sign-out URLs per partner-pool app client key. partner-web = the AA-Partner CRM web on the partner host (/auth/callback, /signed-out) and its local development port 3005."
  type = map(object({
    callback_urls = list(string)
    logout_urls   = list(string)
  }))
  default = {
    "partner-web" = {
      # AA-979 P2b: + the agency host portal. (the web answers both hosts during the window, each host signs in
      # and out through its own URLs: the OAuth transaction cookie is host-only).
      callback_urls = ["https://partner-dev.lumiguides.it.com/auth/callback", "https://portal.lumiguides.it.com/auth/callback", "http://localhost:3005/auth/callback"]
      logout_urls   = ["https://partner-dev.lumiguides.it.com/signed-out", "https://portal.lumiguides.it.com/signed-out", "http://localhost:3005/signed-out"]
    }
  }
}

locals {
  idpartner_name = "aa-partner-${var.environment}"
  idpartner_tags = merge(local.id_tags, { Pool = "partner", Issue = "AA-939" })

  # ADR 0006b decision 6: one interactive client for the AA-Partner web. Lifetimes as cis-portal (crm_web.tf).
  # AA-1276 (root ADR 0006f): self_service = the client may hand out aws.cognito.signin.user.admin, which the CRM web
  # asks for only on the step-up sign-in of Settings > Your password (prompt=login + a server auth_time check; the
  # tokens stay sealed in a path-scoped cookie of the web server). The everyday CRM session keeps openid email profile.
  # AA-1399 (S311): sso_reuse_minutes = how long the client may answer an authorize request silently from a live
  # managed-login session (Cognito session management, SSOSession.MaxValidityMinutes; Cognito's default is 60). 0 for
  # partner-web: every CRM sign-in asks for the password and the authenticator, so every token's auth_time is a real
  # sign-in (the CRM API's session_revoked check and the Your password step-up rely on it).
  idpartner_clients = {
    "partner-web" = { access_minutes = 30, refresh_hours = 168, self_service = true, sso_reuse_minutes = 0 }
  }

  # AA-1399: Cognito session tracking's per-person token session cap (the least recently used session ends when a new
  # one would pass it). 20 is Cognito's own default, written out because the API requires a value.
  idpartner_token_sessions_per_user = 20

  idpartner_custom_host = var.identity_partner_custom_domain
  idpartner_issuer      = "https://${aws_cognito_user_pool.partner.endpoint}"
  idpartner_login_base  = local.id_custom_domains ? "https://${local.idpartner_custom_host}" : "https://${aws_cognito_user_pool_domain.partner_prefix.domain}.auth.${var.aws_region}.amazoncognito.com"

  # Who may change the pool's configuration without an alert (Terraform), and who may create users (the CRM API).
  idpartner_tf_apply_role_arn = "arn:aws:iam::${var.account_id}:role/${local.tf_apply_role_name}"
}

resource "aws_cognito_user_pool" "partner" {
  name                = local.idpartner_name
  user_pool_tier      = "ESSENTIALS"
  deletion_protection = "ACTIVE"

  username_attributes = ["email"]
  username_configuration {
    case_sensitive = false
  }
  auto_verified_attributes = ["email"]

  # Decision 5: people are created by the invitation flow only (AdminCreateUser, SUPPRESS), never by self sign-up.
  admin_create_user_config {
    allow_admin_create_user_only = true
  }

  # AA-1397 (root ADR 0006b amendment A2): "Forgot your password?" on managed login sends a code to the verified
  # e-mail address (every account is created with email_verified = true by the CRM claim). The pool still requires the
  # authenticator at sign-in, so the mailbox alone never signs anyone in. A lost authenticator is reset by the agency
  # owner in the CRM (or AA support through the L1 console), never by e-mail: the CRM API deletes the person's software
  # token and they enrol a new one at the next sign-in (MFA "ON": Cognito answers with MFA_SETUP). Email MFA stays off, so verified_email
  # alone is a valid recovery mechanism.
  account_recovery_setting {
    recovery_mechanism {
      name     = "verified_email"
      priority = 1
    }
  }

  # Decision 1: two-step sign-in REQUIRED for every user (Q1 3.13). TOTP (authenticator app); no SMS.
  mfa_configuration = "ON"
  software_token_mfa_configuration {
    enabled = true
  }

  # Length only, no character-class rules (S294 hardening, current password guidance: a long passphrase beats forced
  # classes). The temporary password is shown once on the CRM claim page and used at once for the first sign-in, so it
  # lives one day; an unused one is replaced by claiming a new invitation (AdminCreateUser RESEND).
  password_policy {
    minimum_length                   = 14
    require_lowercase                = false
    require_uppercase                = false
    require_numbers                  = false
    require_symbols                  = false
    temporary_password_validity_days = 1
  }

  # Password then the authenticator. An e-mail code is never enough here (OTP sign-in is incompatible with required
  # MFA). WEB_AUTHN joins when passkeys can satisfy MFA through Terraform (header).
  sign_in_policy {
    allowed_first_auth_factors = ["PASSWORD"]
  }

  user_attribute_update_settings {
    attributes_require_verification_before_update = ["email"]
  }

  # Cognito itself mails nothing in the normal flow (SUPPRESS); the forgot-password code (AA-1397) and an e-mail
  # change verification go through the AA SES identity like the other pools.
  email_configuration {
    email_sending_account = local.id_ses_enabled ? "DEVELOPER" : "COGNITO_DEFAULT"
    source_arn            = local.id_ses_enabled ? local.id_ses_identity_arn : null
    from_email_address    = local.id_ses_enabled ? var.identity_ses_from_address : null
    configuration_set     = local.id_ses_enabled ? local.id_ses_config_set["external"] : null
    # AA-1384 (D16): a reply to an agency member's sign-in or invitation e-mail reaches the agency role mailbox.
    reply_to_email_address = local.id_ses_enabled && var.identity_ses_reply_to_partner != "" ? var.identity_ses_reply_to_partner : null
  }

  # No custom attributes (ADR 0006 decision 1) and no sign-in trigger: no self sign-up to gate, no group or claim to add
  # (roles live in crm.member, ADR 0006b decision 4). AA-1399: one trigger that only logs, post confirmation, the audit
  # record of a finished "Forgot your password?" (managed login v2 records no CloudTrail event for that step; the
  # trigger fails open and never refuses anything; identity.tf id_triggers "partner-post-confirmation").
  lambda_config {
    post_confirmation = aws_lambda_alias.identity_trigger_live["partner-post-confirmation"].arn
  }

  tags = merge(local.idpartner_tags, { DataClassification = "restricted" })

  lifecycle {
    precondition {
      condition     = !local.id_ses_enabled || var.identity_ses_from_address != ""
      error_message = "identity_ses_enabled = true needs identity_ses_from_address (inside the AA-811 identity's domain)."
    }
  }
}

resource "aws_cognito_user_pool_client" "partner" {
  for_each     = local.idpartner_clients
  name         = "${local.idpartner_name}-${each.key}"
  user_pool_id = aws_cognito_user_pool.partner.id

  generate_secret                      = true
  allowed_oauth_flows                  = ["code"]
  allowed_oauth_flows_user_pool_client = true
  allowed_oauth_scopes                 = each.value.self_service ? ["openid", "email", "profile", "aws.cognito.signin.user.admin"] : ["openid", "email", "profile"]
  explicit_auth_flows                  = ["ALLOW_USER_AUTH"]
  supported_identity_providers         = ["COGNITO"]
  callback_urls                        = var.identity_partner_client_urls[each.key].callback_urls
  logout_urls                          = var.identity_partner_client_urls[each.key].logout_urls

  access_token_validity  = each.value.access_minutes
  id_token_validity      = each.value.access_minutes
  refresh_token_validity = each.value.refresh_hours
  token_validity_units {
    access_token  = "minutes"
    id_token      = "minutes"
    refresh_token = "hours"
  }
  refresh_token_rotation {
    feature                    = "ENABLED"
    retry_grace_period_seconds = 60
  }

  enable_token_revocation       = true
  prevent_user_existence_errors = "ENABLED"
  auth_session_validity         = 3

  read_attributes  = ["email", "email_verified", "name"]
  write_attributes = ["name"]

  lifecycle {
    # AA-1276: only the CRM web, which has the Your password page, holds the self-service scope (root ADR 0006f).
    precondition {
      condition     = !each.value.self_service || each.key == "partner-web"
      error_message = "AA-1276: only partner-web may hand out aws.cognito.signin.user.admin on the partner pool (root ADR 0006f)."
    }
  }
}

resource "aws_cognito_user_pool_domain" "partner_prefix" {
  domain                = var.identity_partner_domain_prefix
  user_pool_id          = aws_cognito_user_pool.partner.id
  managed_login_version = 2
}

# Its own us-east-1 certificate (Cognito custom domains need us-east-1, RSA 2048): adding a SAN to the AA-818 auth
# certificate would replace it under both existing custom domains.
resource "aws_acm_certificate" "partner_auth" {
  provider = aws.us_east_1

  domain_name       = local.idpartner_custom_host
  validation_method = "DNS"
  key_algorithm     = "RSA_2048"

  tags = merge(local.cd_tags, { Name = "aa-ecosys-dev-partner-auth-domain", Issue = "AA-939" })

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_route53_record" "partner_auth_acm_validation" {
  for_each = { for dvo in aws_acm_certificate.partner_auth.domain_validation_options : dvo.domain_name => dvo }

  zone_id = aws_route53_zone.lumiguides.zone_id
  name    = each.value.resource_record_name
  type    = each.value.resource_record_type
  ttl     = 300
  records = [each.value.resource_record_value]
}

resource "aws_acm_certificate_validation" "partner_auth" {
  count    = local.id_custom_domains ? 1 : 0
  provider = aws.us_east_1

  certificate_arn         = aws_acm_certificate.partner_auth.arn
  validation_record_fqdns = [for r in aws_route53_record.partner_auth_acm_validation : r.fqdn]
}

resource "aws_cognito_user_pool_domain" "partner_custom" {
  count                 = local.id_custom_domains ? 1 : 0
  domain                = local.idpartner_custom_host
  certificate_arn       = aws_acm_certificate_validation.partner_auth[0].certificate_arn
  user_pool_id          = aws_cognito_user_pool.partner.id
  managed_login_version = 2

  depends_on = [aws_route53_record.apex, time_sleep.wait_for_iam_propagation]
}

resource "aws_route53_record" "partner_auth_custom_domain" {
  count = local.id_custom_domains ? 1 : 0

  zone_id = aws_route53_zone.lumiguides.zone_id
  name    = aws_cognito_user_pool_domain.partner_custom[0].domain
  type    = "A"

  alias {
    name                   = aws_cognito_user_pool_domain.partner_custom[0].cloudfront_distribution
    zone_id                = aws_cognito_user_pool_domain.partner_custom[0].cloudfront_distribution_zone_id
    evaluate_target_health = false
  }
}

# One style per client of the pool (the whole client map, so a key added later is covered automatically).
resource "aws_cognito_managed_login_branding" "partner" {
  for_each = aws_cognito_user_pool_client.partner

  user_pool_id = aws_cognito_user_pool.partner.id
  client_id    = each.value.id
  settings     = jsonencode(local.id_branding_settings_external)

  dynamic "asset" {
    for_each = local.id_branding_assets_external
    content {
      bytes      = filebase64("${local.id_branding_assets_dir}/${asset.value.file}")
      category   = asset.value.category
      color_mode = "LIGHT"
      extension  = asset.value.extension
    }
  }
}

resource "aws_wafv2_web_acl_association" "identity_partner" {
  count        = var.identity_waf_enabled ? 1 : 0
  resource_arn = aws_cognito_user_pool.partner.arn
  web_acl_arn  = aws_wafv2_web_acl.identity[0].arn
}

# -----------------------------------------------------------------------------
# AA-1399 (S311): Cognito session management on the partner pool, so an authenticator reset really ends every session.
#
# The S311 live test: after the owner reset a member's authenticator, a browser that still held the managed-login
# session cookie (its CRM cookies cleared) signed in again with no password and no new authenticator, and the token
# Cognito issued silently carried an auth_time AFTER the reset, so the CRM's auth_time check let it in. Managed login
# ignores factor changes for that cookie (AWS developer guide, managed login: "Changes to user attributes or
# authentication factors have no effect on their ability to sign in again with their browser cookie").
#
#   1. Session tracking ON: AdminUserGlobalSignOut (the CRM API calls it on every authenticator reset) then also
#      revokes the person's SSO sessions (the managed-login cookie, in every browser) and token sessions, not only
#      the refresh tokens. Tokens carry a `sid` claim; the CRM API and the Your password step-up refuse a token
#      without one where they rely on auth_time (AA-Partner session_revocation / passwordStepUp).
#   2. partner-web never reuses an SSO session silently (sso_reuse_minutes = 0): every authorize asks for the password
#      and the authenticator, so a client that strips prompt=login gains nothing and auth_time is always a real
#      sign-in, whether or not the global sign-out of a reset succeeded.
#
# Terraform: the pinned AWS provider (6.69) has no argument for these settings (released 11/2026), so they go through
# the provider's generic Cloud Control resource with two CloudFormation types (FULLY_MUTABLE; their handlers call
# Set/GetUserPool[Client]SessionConfiguration with the caller's own credentials):
#   AWS::Cognito::UserPoolSessionConfigurationAttachment, AWS::Cognito::UserPoolClientSessionConfigurationAttachment. Destroying them puts Cognito's
# defaults back (tracking off, 60 minutes). Replace with native arguments once the provider has them.
# Requires the Essentials tier (the pool is). Cost $0 (included in the Essentials MAU price; Cloud Control calls free).
# APPLY: the apply role's Cloud Control grant is a bootstrap object (cicd_sec.tf CloudControlCognitoSessionConfig):
# apply it locally with the MFA admin profile BEFORE the CI apply of this file.
# -----------------------------------------------------------------------------
resource "aws_cloudcontrolapi_resource" "partner_session_tracking" {
  type_name = "AWS::Cognito::UserPoolSessionConfigurationAttachment"
  desired_state = jsonencode({
    UserPoolId          = aws_cognito_user_pool.partner.id
    UserSessionTracking = "ENABLED"
    TokenSession        = { MaxPerUser = local.idpartner_token_sessions_per_user }
  })
}

resource "aws_cloudcontrolapi_resource" "partner_client_session" {
  for_each  = aws_cognito_user_pool_client.partner
  type_name = "AWS::Cognito::UserPoolClientSessionConfigurationAttachment"
  desired_state = jsonencode({
    UserPoolId = aws_cognito_user_pool.partner.id
    ClientId   = each.value.id
    SSOSession = { MaxValidityMinutes = local.idpartner_clients[each.key].sso_reuse_minutes }
  })

  # Cognito refuses a client session configuration while the pool's session tracking is off.
  depends_on = [aws_cloudcontrolapi_resource.partner_session_tracking]
}

# -----------------------------------------------------------------------------
# The CRM API's partner-pool allow-list (ADR 0006b decision 5) and AA system mail.
# -----------------------------------------------------------------------------
resource "aws_iam_role_policy" "crm_ecs_task_partner_pool" {
  name = "${local.crm_name_prefix}-ecs-task-partner-pool"
  role = module.environment.crm_ecs_task_role_id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      # Invitation claim (create or find the account), member removal (sign out), owner recovery notice (address of
      # an owner). AdminDisableUser is allowed by the ADR but not called by the app today (a person may belong to
      # several agencies). S263 (root ADR 0006b amendment A1, AA-939 follow-up): AdminDeleteUser, used only by the
      # partner-account clean-up (AA-Partner app/members/accounts.py, job crm_partner_accounts) for an account that
      # never signed in (FORCE_CHANGE_PASSWORD, re-read right before the delete) and that no member, live invitation
      # or Content studio invitation needs; the app audits each delete in the agency's log. Worst case with a
      # compromised CRM API: partner accounts deleted (denial of service), never a takeover. No password or attribute
      # writes; the one MFA write (a software token delete) is the AA-1397 statement below.
      Sid      = "PartnerPoolInvitationAllowList"
      Effect   = "Allow"
      Action   = ["cognito-idp:AdminCreateUser", "cognito-idp:ListUsers", "cognito-idp:AdminDisableUser", "cognito-idp:AdminUserGlobalSignOut", "cognito-idp:AdminDeleteUser"]
      Resource = aws_cognito_user_pool.partner.arn
      }, {
      # AA-1397 (root ADR 0006b amendment A2): the authenticator reset. The agency owner (Team page, own agency only,
      # never oneself) or AA support (L1 console, crm-platform-admin, with a ticket) asks the CRM API to delete the
      # member's software token (AdminDeleteSoftwareToken: AdminSetUserMFAPreference cannot turn TOTP off while the
      # pool requires MFA); Cognito then answers the next sign-in, after the person's own password, with MFA_SETUP and
      # managed login enrols a new authenticator. The API then signs them out everywhere and writes one agency audit
      # row. Still no password, attribute, e-mail or MFA-preference write. Every call pages
      # (identity_partner_admin_bypass lists AdminDeleteSoftwareToken for every caller).
      Sid      = "PartnerPoolAuthenticatorReset"
      Effect   = "Allow"
      Action   = ["cognito-idp:AdminDeleteSoftwareToken"]
      Resource = aws_cognito_user_pool.partner.arn
    }]
  })
}

resource "aws_iam_role_policy" "crm_ecs_task_ses_send" {
  name   = "${local.crm_name_prefix}-ecs-ses-send"
  role   = module.environment.crm_ecs_task_role_id
  policy = data.aws_iam_policy_document.ses_send.json
}

# -----------------------------------------------------------------------------
# Alerts (CloudTrail -> EventBridge -> the alerts topic; rule names aa-identity-<env>-*, already allowed by the topic
# policy and the CI apply role). Cost $0 (management events, none expected).
# -----------------------------------------------------------------------------
resource "aws_cloudwatch_event_rule" "identity_partner_pool_config" {
  name        = "${local.id_prefix}-partner-pool-config"
  description = "AA-939: partner pool configuration or MFA changed by anyone but the Terraform apply role (required MFA could be turned off).${local.runbook_suffix.incident}"
  state       = "ENABLED"

  event_pattern = jsonencode({
    source        = ["aws.cognito-idp"]
    "detail-type" = ["AWS API Call via CloudTrail"]
    detail = {
      eventSource = ["cognito-idp.amazonaws.com"]
      # AA-1399: + the session configuration (session tracking off, or SSO reuse back on, reopens silent re-entry).
      eventName = ["SetUserPoolMfaConfig", "UpdateUserPool", "UpdateUserPoolClient", "DeleteUserPool", "DeleteUserPoolClient", "SetUserPoolSessionConfiguration", "SetUserPoolClientSessionConfiguration"]
      requestParameters = {
        userPoolId = [aws_cognito_user_pool.partner.id]
      }
      userIdentity = {
        sessionContext = {
          sessionIssuer = {
            # exists=false: a call without a role session (an IAM user's static key, root) has no
            # sessionIssuer at all, and anything-but alone would not match it (AA-939 review).
            arn = [{ "anything-but" = [local.idpartner_tf_apply_role_arn] }, { exists = false }]
          }
        }
      }
    }
  })

  tags = merge(local.idpartner_tags, local.alert_tags.page_locked) # AA-1171: page, identity: partner pool configuration changed
}

resource "aws_cloudwatch_event_target" "identity_partner_pool_config" {
  rule      = aws_cloudwatch_event_rule.identity_partner_pool_config.name
  target_id = "alerts-sns"
  arn       = aws_sns_topic.alerts.arn

  input_transformer {
    input_paths = {
      principal = "$.detail.userIdentity.arn"
      event     = "$.detail.eventName"
      time      = "$.detail.eventTime"
      error     = "$.detail.errorCode"
    }
    input_template = "\"[aa-identity] PARTNER pool ${aws_cognito_user_pool.partner.id}: <event> by <principal> at <time> (errorCode: <error>). The pool's configuration (required MFA, clients) is changed only by Terraform; check describe-user-pool, get-user-pool-mfa-config and the session configuration (session tracking on, partner-web SSO reuse 0; AA-1399), and re-apply Terraform if it drifted (root ADR 0006b decision 1).${local.runbook_suffix.incident}\""
  }
}

resource "aws_cloudwatch_event_rule" "identity_partner_admin_bypass" {
  name        = "${local.id_prefix}-partner-admin-bypass"
  description = "AA-939: a partner pool admin call outside the invitation + authenticator model (password set/reset, MFA preference, software token delete, or AdminCreateUser / AdminDeleteUser by anyone but the CRM API).${local.runbook_suffix.incident}"
  state       = "ENABLED"

  event_pattern = jsonencode({
    source        = ["aws.cognito-idp"]
    "detail-type" = ["AWS API Call via CloudTrail"]
    detail = {
      eventSource = ["cognito-idp.amazonaws.com"]
      requestParameters = {
        userPoolId = [aws_cognito_user_pool.partner.id]
      }
      "$or" = [
        { eventName = ["AdminSetUserPassword", "AdminResetUserPassword", "AdminSetUserMFAPreference", "AdminDeleteSoftwareToken", "AdminDeleteUserAttributes", "AdminUpdateUserAttributes", "AdminEnableUser", "AdminLinkProviderForUser"] },
        {
          # S263 (root ADR 0006b amendment A1): the CRM API deletes never-signed-in accounts and audits each delete
          # in the agency's log; only that role is excluded, every other caller (a person, the e2e identity tool,
          # any other role or a static key) still alerts.
          eventName = ["AdminCreateUser", "AdminDeleteUser"]
          userIdentity = {
            sessionContext = {
              sessionIssuer = {
                arn = [{ "anything-but" = [module.environment.crm_ecs_task_role_arn] }, { exists = false }]
              }
            }
          }
        },
      ]
    }
  })

  tags = merge(local.idpartner_tags, local.alert_tags.page_locked) # AA-1171: page, identity: partner pool admin bypass
}

resource "aws_cloudwatch_event_target" "identity_partner_admin_bypass" {
  rule      = aws_cloudwatch_event_rule.identity_partner_admin_bypass.name
  target_id = "alerts-sns"
  arn       = aws_sns_topic.alerts.arn

  input_transformer {
    input_paths = {
      principal = "$.detail.userIdentity.arn"
      event     = "$.detail.eventName"
      time      = "$.detail.eventTime"
      error     = "$.detail.errorCode"
    }
    input_template = "\"[aa-identity] PARTNER pool ${aws_cognito_user_pool.partner.id}: <event> by <principal> at <time> (errorCode: <error>). Agency people are created only by the CRM invitation flow, deleted (never signed in) only by the CRM API's account clean-up, and their authenticator is reset (AdminDeleteSoftwareToken) only by the CRM API when an agency owner or AA support asks (AA-1397: the agency's access log has a member_mfa_reset row at the same time). Unless this was that, the lost-factor runbook or the e2e identity tool, find the user (ListUsers by time), disable it and sign it out everywhere.${local.runbook_suffix.incident}\""
  }
}

# -----------------------------------------------------------------------------
# AA-1397 (root ADR 0006b amendment A2): the audit trail of "Forgot your password?".
#
# A password reset by e-mail happens entirely on Cognito's managed login: the CRM never sees it, so the agency's access
# log cannot have a row for it. CloudTrail records it (organization trail, management events read + write): managed
# login writes an AwsServiceEvent ("forgotPassword_POST" on managed login v2, which this pool uses; the classic hosted
# UI names are listed too), a direct API call an AwsApiCall (ForgotPassword / ConfirmForgotPassword, which needs the
# partner-web client secret). This rule copies each of those events into one log group, so the evidence of every
# code request (time, source IP, user agent, app client, error code) is in one place for 365 days instead of the
# 90-day CloudTrail event history. It does not page: a reset is a normal, expected action; the authenticator is still
# asked at the next sign-in.
#
# AA-1399 (checked on Dev, S310): managed login v2 writes forgotPassword_POST for the CODE REQUEST only, and that
# event names no person (no sub: the person is not known yet); the confirm step (new password set) leaves NO
# CloudTrail event at all. The record of who reset a password is the post-confirmation trigger's
# password_reset_completed line (identity.tf "partner-post-confirmation", its 365-day log group). The rule keeps the
# API and classic names for a direct ConfirmForgotPassword call.
#
# Matching by event name only: Cognito documents no user pool id on managed-login events, and a filter on a field
# that is absent would match nothing. The partner pool is the only pool of this account with self-service recovery
# (WORKFORCE and the M2M pool stay admin_only, tools/terraform/tests/test_aa1397_partner_member_recovery.py), so in
# practice every event here is a partner reset; a refused call on another pool is recorded too, with its error code.
# Read-only events: the state ENABLED_WITH_ALL_CLOUDTRAIL_MANAGEMENT_EVENTS lets the rule see them as well.
#
# Retention 365 days: security/audit class (root DM-7.1 row "CloudWatch security/audit logs", S241 D-09), exempt from
# the 30-day backup ceiling (DM-9.7, tools/terraform/backup_retention_stores.json): CloudTrail fields only (sub, IP,
# user agent, time), no tenant content, no e-mail address (Cognito logs the sub, not the user name).
# Cost: the rule $0 (AWS service events), log ingestion of a few events a month $0.
# Apply: CI (rule aa-identity-* in EventBridgeIdentityRuleManage; log group and resource policy in CloudWatchFullAccess).
# -----------------------------------------------------------------------------
locals {
  idpartner_reset_log_group = "/aws/events/${local.id_prefix}-partner-password-reset"
}

resource "aws_cloudwatch_log_group" "identity_partner_password_reset" {
  name              = local.idpartner_reset_log_group
  retention_in_days = 365 # security/audit class (CloudTrail-derived sign-in events), DM-7.1 / S241 D-09
  tags              = merge(local.idpartner_tags, { Issue = "AA-1397", Component = "security" })
}

# EventBridge needs a CloudWatch Logs resource policy to deliver to a log group (one account-wide policy per name).
data "aws_iam_policy_document" "identity_partner_password_reset_logs" {
  statement {
    sid       = "EventBridgeToPartnerPasswordResetLog"
    actions   = ["logs:CreateLogStream", "logs:PutLogEvents"]
    resources = ["${aws_cloudwatch_log_group.identity_partner_password_reset.arn}:*"]
    principals {
      type        = "Service"
      identifiers = ["events.amazonaws.com", "delivery.logs.amazonaws.com"]
    }
    condition {
      test     = "ArnEquals"
      variable = "aws:SourceArn"
      values   = [aws_cloudwatch_event_rule.identity_partner_password_reset.arn]
    }
  }
}

resource "aws_cloudwatch_log_resource_policy" "identity_partner_password_reset" {
  policy_name     = "${local.id_prefix}-partner-password-reset-events"
  policy_document = data.aws_iam_policy_document.identity_partner_password_reset_logs.json
}

resource "aws_cloudwatch_event_rule" "identity_partner_password_reset" {
  name        = "${local.id_prefix}-partner-password-reset"
  description = "AA-1397: every Cognito forgot-password event (managed login or API) to ${local.idpartner_reset_log_group}, the audit trail of partner password resets (root ADR 0006b A2). No page."
  state       = "ENABLED_WITH_ALL_CLOUDTRAIL_MANAGEMENT_EVENTS"

  event_pattern = jsonencode({
    source        = ["aws.cognito-idp"]
    "detail-type" = ["AWS API Call via CloudTrail", "AWS Service Event via CloudTrail"]
    detail = {
      eventSource = ["cognito-idp.amazonaws.com"]
      eventName = [
        "ForgotPassword", "ConfirmForgotPassword",                                 # API (AwsApiCall)
        "forgotPassword_POST",                                                     # managed login v2
        "ForgotPassword_POST", "ConfirmForgotPassword_POST", "ResetPassword_POST", # hosted UI (classic)
      ]
    }
  })

  tags = merge(local.idpartner_tags, { Issue = "AA-1397", Component = "security" })
}

resource "aws_cloudwatch_event_target" "identity_partner_password_reset" {
  rule      = aws_cloudwatch_event_rule.identity_partner_password_reset.name
  target_id = "password-reset-log"
  arn       = aws_cloudwatch_log_group.identity_partner_password_reset.arn

  depends_on = [aws_cloudwatch_log_resource_policy.identity_partner_password_reset]
}

output "identity_partner_pool_id" {
  description = "AA-939: the partner pool (agency people, MFA required)."
  value       = aws_cognito_user_pool.partner.id
}

output "identity_partner_issuer" {
  value = local.idpartner_issuer
}

output "identity_partner_client_ids" {
  value = { for k, c in aws_cognito_user_pool_client.partner : k => c.id }
}

output "identity_partner_managed_login_base_url" {
  description = "AA-939: the partner pool's managed login (custom domain when on, else the prefix domain); the CRM web's COGNITO_DOMAIN after the switch."
  value       = local.idpartner_login_base
}

output "identity_partner_branding_ids" {
  value = { for k, b in aws_cognito_managed_login_branding.partner : k => b.managed_login_branding_id }
}
