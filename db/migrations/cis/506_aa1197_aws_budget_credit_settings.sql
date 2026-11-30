-- Migration 506: AA-1197 item 4 (S299) — the AWS budget and credit values of the Spend page and the money reports move
-- from env vars and code constants to three administrator-edited settings (area spend).
--
-- Why. api/services/cost_ops.py held the AWS budget per account and per App tag as code constants (a mirror of the
-- AWS Budgets in AA-CIS-Infra), each overridable by a worker env var, and the AWS credit balance (no AWS API reads it)
-- only in an env var set by hand on the worker. Tech lead S278 / S279: every threshold, limit, cap or policy value is
-- a setting an administrator edits, never a code literal or an env var alone. Changing a budget or updating the credit
-- left meant a Terraform change and a redeploy; now it is one approved change on Platform › Settings.
--
-- What:
--   1. Three rows in shared.setting_definition (seed block below, read by scripts/settings/gen_compiled_defaults.py
--      into shared/settings/compiled_defaults.json in this PR), app cis, area spend, scope platform, impact low, single
--      approval, no evidence, no env override, enforced (api/services/aws_budget_settings.py names the keys):
--        cis.spend.aws_monthly_budgets_usd      json {account: USD a month}, entries 0-100000,
--                                               default {"infra": 300, "llm_fallback": 100}
--        cis.spend.aws_app_monthly_budgets_usd  json {app tag: USD a month}, entries 0-100000, default {"cis": 90,
--                                               "tripplanner": 10, "booking": 25, "crm": 35, "identity": 10,
--                                               "shared": 120}
--        cis.spend.aws_credits_usd              json {account: {"usd", "expires_on"}}, default {}
--      The account keys are the logical keys of the monthly bills (infra, llm_fallback; never an AWS account ID). The
--      defaults equal the AWS Budget defaults in AA-CIS-Infra that the code constants mirrored (main account 300, App
--      budgets as before; no credit), never an env value. One difference from the old constant: the LLM fallback
--      account's AWS Budget has been 100 USD in Terraform since its cut from 250 (the constant still said 250; its pin
--      test only runs where the Infra checkout sits next to this repo), so the default is 100.
--      The shape beyond the generic json check (allowed account keys, tag names, the credit entry) is checked by the
--      API (api/services/aws_budget_settings.value_problem via settings_registry.shape_problem) and again by the reader.
--      Their plain labels and EN + VI operator guides ship on the seed rows (CIS 416 rule).
--   2. Register 506.
--
-- Behaviour on apply. None for running code: no value row is seeded, and the readers serve the compiled defaults (the
-- same numbers the code constants gave) until an administrator approves another value. No data changes. DM-6.1: no
-- personal data. DM-7.1: no new table.
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): config rows INSERTed into an existing table.
-- Applied on Dev by Infra Migration Apply when the job tables are idle (ADR 0017a). No readiness raise: the reader
-- serves the compiled defaults while the rows are missing, so the code of the same change may deploy first.
--
-- Number. 506 = CIS main max (505) + 1 on 30/11/2026. If the owner main max + 1 differs at merge, renumber: git grep
-- '506_' and "'506'" (this file, tests/integration/test_aa1197_migration_506.py, shared/settings/compiled_defaults.json's
-- _generated line, docs/implementation-notes/AA-1197.md, api/services/aws_budget_settings.py).
--
-- Locks. One INSERT ... ON CONFLICT of three rows (the definition guard trigger allows the file's role, cis_owner).
-- lock_timeout 5s. Re-runnable: ON CONFLICT DO NOTHING keeps rows an earlier run wrote. One transaction,
-- self-registering.
--
-- Rollback (a new forward migration, after the code is reverted): DELETE the keys' value rows first, then the keys.

BEGIN;
SET LOCAL lock_timeout = '5s';

-- settings-seed:begin (scripts/settings/gen_compiled_defaults.py reads the JSON array of the dollar-quoted seed)
INSERT INTO shared.setting_definition
    (key, app, area, label, description, value_type, unit, min_value, max_value, allowed_values, default_value,
     scope_kind, impact, approval, evidence_required, env_override, cache_s, enforced, guide)
SELECT s.key, s.app, s.area, s.label, s.description, s.value_type, s.unit, s.min_value, s.max_value, s.allowed_values,
       s.default_value, s.scope_kind, s.impact, s.approval, s.evidence_required, s.env_override, s.cache_s, s.enforced,
       s.guide
  FROM jsonb_to_recordset($seed$
[
{"key": "cis.spend.aws_monthly_budgets_usd", "app": "cis", "area": "spend", "label": "AWS budget per account (USD a month)", "description": "The monthly AWS budget of each ecosystem account, as {account: USD a month}, with the accounts infra (the main infrastructure account) and llm_fallback (the LLM fallback account). AI & spend > Spend > Forecast compares each account's month-end forecast with it (warn from 80 %, over above 100 %), and the weekly and monthly money reports use it for budget vs actual. It mirrors the AWS Budgets set in AA-CIS-Infra (presentation only): changing it here never changes an AWS Budget or its alert e-mails, so change both together. An account left out shows no budget. Each amount 0-100000.", "value_type": "json", "unit": "USD/month", "min_value": 0, "max_value": 100000, "allowed_values": null, "default_value": {"infra": 300, "llm_fallback": 100}, "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "The monthly AWS budget of each account that the Spend forecast and the money reports measure the AWS bill against.", "raise": "A higher budget: the forecast row turns amber or red later; an overspend shows up later on the page and in the reports.", "lower": "A lower budget: the row warns sooner; set too low, it is amber or red every month and the warning stops meaning anything.", "when": "Change it in the same week as the AWS Budget of that account in the infrastructure code, so the page and the AWS alert e-mails agree.", "example": "With the default {\"infra\": 300, \"llm_fallback\": 100}, a main account forecast of 250 USD shows amber (above 80 % of 300) and 310 USD shows over budget."}, "vi": {"what": "Ngân sách AWS hằng tháng của từng tài khoản, dùng để so hoá đơn AWS trong dự báo Spend và các báo cáo tiền.", "raise": "Ngân sách cao hơn: dòng dự báo chuyển vàng hoặc đỏ muộn hơn; vượt chi hiện ra muộn hơn trên trang và trong báo cáo.", "lower": "Ngân sách thấp hơn: cảnh báo sớm hơn; đặt quá thấp thì tháng nào cũng vàng hoặc đỏ và cảnh báo mất ý nghĩa.", "when": "Đổi cùng tuần với AWS Budget của tài khoản đó trong mã hạ tầng, để trang và e-mail cảnh báo của AWS khớp nhau.", "example": "Với mặc định {\"infra\": 300, \"llm_fallback\": 100}, dự báo 250 USD của tài khoản chính hiện vàng (trên 80 % của 300), 310 USD hiện vượt ngân sách."}}},
{"key": "cis.spend.aws_app_monthly_budgets_usd", "app": "cis", "area": "spend", "label": "AWS budget per app (USD a month)", "description": "The monthly AWS budget of each App cost-allocation tag on the main infrastructure account, as {app tag: USD a month} (lower-case tags such as cis, tripplanner, booking, crm, identity, shared). The monthly money report compares each app's AWS spend with it (amber from 80 %, red above 100 %) and sums it for the budget vs actual table. It mirrors the per-app AWS Budgets set in AA-CIS-Infra (presentation only): changing it here never changes an AWS Budget, so change both together. An app left out shows no budget; spend without a tag is always listed as untagged. At most 20 apps, each amount 0-100000.", "value_type": "json", "unit": "USD/month", "min_value": 0, "max_value": 100000, "allowed_values": null, "default_value": {"cis": 90, "tripplanner": 10, "booking": 25, "crm": 35, "identity": 10, "shared": 120}, "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "The monthly AWS budget of each app (its App cost tag) that the monthly money report measures the app's AWS spend against.", "raise": "A higher budget for an app: its row turns amber or red later in the report.", "lower": "A lower budget: the row warns sooner; set too low, the app is flagged every month.", "when": "Change it with the per-app AWS Budgets in the infrastructure code, or when an app starts or stops running on the platform.", "example": "With the default (cis 90, tripplanner 10, booking 25, crm 35, identity 10, shared 120 USD), a CIS month of 80 USD shows amber and 95 USD shows red."}, "vi": {"what": "Ngân sách AWS hằng tháng của từng app (theo thẻ chi phí App) mà báo cáo tiền hằng tháng dùng để so chi phí AWS của app.", "raise": "Ngân sách của một app cao hơn: dòng của app chuyển vàng hoặc đỏ muộn hơn trong báo cáo.", "lower": "Ngân sách thấp hơn: cảnh báo sớm hơn; đặt quá thấp thì app bị đánh dấu mọi tháng.", "when": "Đổi cùng lúc với AWS Budget theo app trong mã hạ tầng, hoặc khi một app bắt đầu hay ngừng chạy trên nền tảng.", "example": "Với mặc định (cis 90, tripplanner 10, booking 25, crm 35, identity 10, shared 120 USD), CIS tiêu 80 USD trong tháng hiện vàng, 95 USD hiện đỏ."}}},
{"key": "cis.spend.aws_credits_usd", "app": "cis", "area": "spend", "label": "AWS credits left per account", "description": "AWS credits that pay an account's bill before the card does (for example an AWS promotional credit), which no AWS API reads: {account: {\"usd\": remaining USD, \"expires_on\": \"YYYY-MM-DD\" (optional)}}, accounts infra and llm_fallback. The weekly and monthly money reports show the LLM fallback account's credit runway from it (remaining amount at the current burn, the amount left at expiry, and a flag when more than 50 USD would expire unused). Update the remaining amount by hand from the AWS Billing console's Credits page. Empty (the default): the reports say no credit balance is stored. Each amount 0-100000.", "value_type": "json", "unit": "USD", "min_value": null, "max_value": null, "allowed_values": null, "default_value": {}, "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "The AWS credit still left on each account and its expiry date, used for the credit runway in the money reports.", "raise": "A higher remaining amount: the reports show a longer runway and more credit left at expiry.", "lower": "A lower amount: the runway shortens; zero means the credit is used up and the card pays the bill.", "when": "Copy the remaining amount from the AWS Billing console's Credits page about once a month, and when a new credit is granted.", "example": "With the default (empty), no runway is shown; with {\"llm_fallback\": {\"usd\": 200, \"expires_on\": \"2026-12-31\"}} and a burn of 5 USD a day, the runway is 40 days."}, "vi": {"what": "Tín dụng AWS còn lại trên từng tài khoản và ngày hết hạn, dùng để tính số ngày tín dụng còn đủ trong báo cáo tiền.", "raise": "Số còn lại cao hơn: báo cáo hiện số ngày còn đủ dài hơn và tín dụng còn dư lúc hết hạn nhiều hơn.", "lower": "Số thấp hơn: số ngày còn đủ ngắn lại; bằng không nghĩa là tín dụng đã hết và thẻ trả hoá đơn.", "when": "Chép số còn lại từ trang Credits trong AWS Billing khoảng mỗi tháng một lần, và khi được cấp tín dụng mới.", "example": "Với mặc định (rỗng), báo cáo không hiện số ngày; với {\"llm_fallback\": {\"usd\": 200, \"expires_on\": \"2026-12-31\"}} và mức tiêu 5 USD một ngày, còn đủ 40 ngày."}}}
]
$seed$::jsonb) AS s (key text, app text, area text, label text, description text, value_type text, unit text,
                      min_value numeric, max_value numeric, allowed_values jsonb, default_value jsonb, scope_kind text,
                      impact text, approval text, evidence_required boolean, env_override text, cache_s integer,
                      enforced boolean, guide jsonb)
ON CONFLICT (key) DO NOTHING;
-- settings-seed:end

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('506', now(), 'AA-1197: AWS budget per account and per app, and AWS credits left, as cis.spend.* settings')
ON CONFLICT (version) DO NOTHING;

COMMIT;
