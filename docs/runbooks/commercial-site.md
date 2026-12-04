# Commercial site (AA-Website) — runbook

Terraform: `accounts/aa365/website_edge.tf` (AA-1192). Site source and deploy: repo `AA-Website`
(`.github/workflows/deploy.yml`).

```
viewer --HTTPS--> partners.lumiguides.it.com (Route 53 alias A/AAAA, ACM us-east-1) --> CloudFront
  headers policy: HSTS, nosniff, frame DENY, strict CSP, Permissions-Policy, COOP, X-Robots-Tag noindex
  --OAC SigV4--> s3://aa-website-dev-site-<account>/ (private, versioned)
AA-Website deploy.yml (main, environment dev) --OIDC--> aa-website-dev-deploy --> s3 sync + invalidation "/*"
```

## Rules that must not be broken

- The bucket stays private: never turn on S3 static website hosting or a public bucket policy. CloudFront reads it
  through the origin access control; the bucket policy names this distribution only.
- No inline script or style on the site: the edge CSP has no `'unsafe-inline'`. The AA-Website CI refuses them.
- Keep `website_noindex = true` until the legal pages exist (advisory slice 5).
- No WAF on this distribution unless the cost is approved (a CloudFront web ACL is about 5 USD a month plus 1 USD a
  rule).

## First setup (once)

1. The orchestrator creates the public repo `AdventureAsia365-Ecosys/AA-Website`, checks that it uses the immutable
   OIDC subject like the other repos (`gh api repos/AdventureAsia365-Ecosys/AA-Website/actions/oidc/customization/sub`
   answers `use_immutable_subject: true`; otherwise turn on "Use immutable subject claim" in the repo's Actions OIDC
   settings), and reads the repo id: `gh api repos/AdventureAsia365-Ecosys/AA-Website --jq .id`.
2. Set `website_github_repo_id = "<id>"` in `accounts/aa365/terraform.tfvars` (same PR or a follow-up PR).
3. Terraform Apply (CI, `terraform-apply.yml`). The distribution takes 5-15 minutes.
4. Read the output (single line):
   `terraform -chdir=accounts/aa365 output -json website_edge`
   and set the three AA-Website `dev` environment secrets: `WEBSITE_DEPLOY_ROLE_ARN`, `WEBSITE_BUCKET`,
   `WEBSITE_DISTRIBUTION_ID`. Limit the `dev` environment to the `main` branch.
5. Run the AA-Website Deploy workflow (or push to main). It ends with a live check.

## Checks (read-only, single-line commands)

Host: `https://partners.lumiguides.it.com` (since S298); the distribution's `domain_name` still answers too.

1. `curl -sSI https://partners.lumiguides.it.com/` answers `200` with `x-robots-tag: noindex, nofollow`,
   `content-security-policy: default-src 'none'; ...`, `strict-transport-security: max-age=63072000; includeSubDomains`,
   `x-content-type-options: nosniff`, `x-frame-options: DENY`.
2. `curl -sS -o /dev/null -w '%{http_code}' https://partners.lumiguides.it.com/no-such-page` answers `404`.
3. `aws s3api get-public-access-block --bucket aa-website-dev-site-<account> --profile aa365-admin --region us-west-1`
   shows all four settings true.
4. `aws s3 ls s3://aa-website-dev-site-<account>/ --profile aa365-admin --region us-west-1` lists `index.html`,
   `404.html`, `robots.txt`, `assets/` (since site v2: `assets/img/adventure-asia-logo.png`, `assets/fonts/*.woff2`,
   `assets/js/site.js`, `assets/js/theme.js`, `assets/css/*.css`, `assets/kit/tokens.css`).
5. `dig +short partners.lumiguides.it.com A` answers CloudFront addresses, and the certificate is `ISSUED`:
   `aws acm list-certificates --region us-east-1 --profile aa365-admin --query "CertificateSummaryList[?DomainName=='partners.lumiguides.it.com'].Status"`

## Roll back a bad deploy

Preferred: revert the commit in AA-Website; the deploy publishes the previous page. Without a deploy: the bucket is
versioned and keeps replaced versions for `website_noncurrent_days` (30): copy the previous version of each file over
the current one (`aws s3api list-object-versions`, then `aws s3api copy-object --copy-source "<bucket>/<key>?versionId=<id>"`),
then `aws cloudfront create-invalidation --distribution-id <id> --paths "/*" --profile aa365-admin`.

## Host in the lumiguides.it.com zone (S298)

`website_domain = "partners.lumiguides.it.com"` in `terraform.tfvars`. The name is in this account's public Route 53
zone (`var.dns_zone_name`), so one apply makes the certificate, its validation CNAME, waits for `ISSUED`, puts the
alias and the certificate on the distribution (in-place update) and adds the alias A / AAAA records. No hand step,
no `website_domain_attach`. Another name in the same zone works the same way.

## Move to the company domain (decision com-2)

The company domain's DNS is outside Route 53, so this stays two steps:

1. Set `website_domain = "<host>"`, apply. The output `website_edge.certificate_validation` lists one CNAME: the tech
   lead adds it at the company DNS host.
2. When `aws acm describe-certificate --certificate-arn <arn> --profile aa365-admin --region us-east-1 --query Certificate.Status`
   is `ISSUED`, set `website_domain_attach = true` and apply.
3. At the company DNS host: CNAME `<host>` -> the distribution `domain_name`. Check with `curl -sSI https://<host>/`.

## Cost

0-1 USD a month at today's traffic: CloudFront always-free tier (1 TB, 10M requests; per payer), S3 < 1 MB, the first
1,000 invalidation paths a month free, ACM and IAM free, Route 53 alias queries to CloudFront free (the zone already
exists).
