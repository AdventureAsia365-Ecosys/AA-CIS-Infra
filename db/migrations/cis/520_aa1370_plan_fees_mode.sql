-- Migration 520: AA-1370 (S303) — launch pricing: the setting cis.billing.plan_fees_mode (charge | reference_only,
-- default reference_only) and contract tenant.entitlements.v1 1.13: catalog.v_tenant_billing_v1.bill_free is true for
-- every non-internal tenant while the plan fees are reference only, and the view appends bill_free_reason.
--
-- Why. The business owner decided on 02/12/2026 that AA applies no plan price list at launch: agencies use the products
-- free so that real usage data can be collected, and the 16/11 list stays as a reference only. Until now the only free
-- path was the pilot flag (444: bill_free = is_pilot AND cis.billing.pilot_free), and at most one pilot tenant exists
-- (354, tenants_one_pilot_key), on Dev only. Every other agency gets a list-price software draft from Booking once its
-- trial ends. Whether plan fees are charged is a policy value (tech lead S279: never a code literal), so it is one
-- administrator-edited key; charging comes back by changing this key alone (the price list is untouched).
--
-- What:
--   1. One row in shared.setting_definition (seed block below, read by scripts/settings/gen_compiled_defaults.py into
--      shared/settings/compiled_defaults.json in this PR), app cis, area billing, scope platform, impact high,
--      maker-checker, no evidence, no env override, enforced (services/tenant_account/pricing_settings.py names the
--      key, the settings-lint reader check):
--        cis.billing.plan_fees_mode   enum, allowed ["charge", "reference_only"], default "reference_only"
--      It is a cis.billing.* key, so shared.v_setting_billing_effective (435) serves its value in force to the SQL
--      reader below.
--   2. catalog.v_tenant_billing_v1 (Booking only): 444's 30 columns in their order, then bill_free_reason text.
--        bill_free         = the pilot rule of 444 (is_pilot AND cis.billing.pilot_free, default on), OR the tenant is
--                            not internal and cis.billing.plan_fees_mode is reference_only (a missing value reads as
--                            charge, the 444 rule);
--        bill_free_reason  = 'pilot' when the pilot rule applies, else 'launch' when the launch rule applies, else NULL.
--      Internal tenants (AA itself) keep the 444 rule (Booking never drafts them anyway). Same rows as 377 / 438 / 444.
--   3. Register 520.
--
-- Behaviour on apply. With the default reference_only, every non-internal tenant reads bill_free true at once: the next
-- Booking SaaS run drafts it at zero with the list price in the line text (the 444 bill_free path). A Booking reader
-- that names the 444 columns keeps working unchanged (it labels every free line "pilot, free" until the AA-1370 Booking
-- PR reads bill_free_reason). The CIS quote, trial end and billing tick follow the same key after the AA-1370 CIS code
-- PR (until then they keep the 444 rule: a short window where the agency's Billing card still shows the list total).
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): a config row INSERTed into an existing table
-- and a replaced view in the hot schema catalog (the catalog.* recipe). MIG-4: the AA-1370 migration-only PR, applied
-- on Dev by Infra Migration Apply when every job table is idle (ADR 0017a), then the code PRs. No readiness raise: the
-- CIS code reads the key through shared.settings (a build whose compiled defaults lack it keeps the 444 rule).
-- DM-6.1: no personal data. DM-7.1: no new table.
--
-- Recipe. The X1 S22 catalog recipe (as 377 / 438 / 444): the seed as cis_owner, then GRANT CREATE ON SCHEMA catalog
-- TO catalog_owner; SET LOCAL ROLE catalog_owner; the view DDL; SET LOCAL ROLE cis_owner; REVOKE CREATE. Migration Apply /
-- DB Migrate runs the file as cis_owner (login db_migrator). Never RESET ROLE, no SECURITY DEFINER, no role DDL, no
-- dynamic SQL. The conftest replay runs only the settings-seed block (tests/integration/_replay_parts.py, the view needs
-- 377 / 438 / 444, skipped there); tests/integration/test_aa1370_migration_520.py applies the whole file the DB Migrate
-- way and undoes it.
--
-- Number. 520 (reserved for AA-1370 in S303; 519 is the newest CIS file on main). If the owner main max + 1 differs at
-- merge, renumber: git grep '520_' and "'520'" (this file, tests/integration/test_aa1370_migration_520.py,
-- tests/integration/_replay_parts.py, compiled_defaults.json's _generated line, docs/implementation-notes/AA-1370.md).
--
-- Locks. One INSERT ... ON CONFLICT of one row (the definition guard trigger allows the file's role, cis_owner) and one
-- CREATE OR REPLACE VIEW. lock_timeout 5s, statement_timeout 1min. Idempotent, one transaction, self-registering.
--
-- Rollback (a NEW forward migration under the same recipe, after the Booking reader is reverted): restate the 444 view
-- (a view loses an appended column only by DROP + CREATE), then DELETE the key's value rows and the key.

BEGIN;
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '1min';

-- ── Preconditions (as the file's role: cis_owner on Dev) ─────────────────────────────────────────────────────────
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM shared.schema_versions WHERE version = '444')
       OR NOT EXISTS (SELECT 1 FROM shared.schema_versions WHERE version = '435') THEN
        RAISE EXCEPTION 'migration 520: apply 435 and 444 first';
    END IF;
    IF (SELECT pg_get_userbyid(nspowner) FROM pg_namespace WHERE nspname = 'catalog') <> 'cis_owner' THEN
        RAISE EXCEPTION 'migration 520: schema catalog is not owned by cis_owner (apply 245 first)';
    END IF;
    IF NOT pg_catalog.has_table_privilege('catalog_owner', 'shared.v_setting_billing_effective', 'SELECT') THEN
        RAISE EXCEPTION 'migration 520: catalog_owner cannot read shared.v_setting_billing_effective (435)';
    END IF;
END $$;

-- ── 1. The setting ───────────────────────────────────────────────────────────────────────────────────────────────
-- settings-seed:begin (scripts/settings/gen_compiled_defaults.py reads the JSON array of the dollar-quoted seed)
INSERT INTO shared.setting_definition
    (key, app, area, label, description, value_type, unit, min_value, max_value, allowed_values, default_value,
     scope_kind, impact, approval, evidence_required, env_override, cache_s, enforced, guide)
SELECT s.key, s.app, s.area, s.label, s.description, s.value_type, s.unit, s.min_value, s.max_value, s.allowed_values,
       s.default_value, s.scope_kind, s.impact, s.approval, s.evidence_required, s.env_override, s.cache_s, s.enforced,
       s.guide
  FROM jsonb_to_recordset($seed$
[
{"key": "cis.billing.plan_fees_mode", "app": "cis", "area": "billing", "label": "Plan fees: charged or reference only", "description": "Whether agencies pay the plan price list (CIS Plans & add-ons). reference_only (launch pricing, business owner 02/12/2026): every agency that is not internal uses the products free; the list stays as a reference price. catalog.v_tenant_billing_v1.bill_free is true for it, so the Booking monthly software draft totals 0 with the list price in each line; the CIS quote (Tenant 360, the Content studio Billing card) totals 0 and shows Free at launch; an ended trial becomes active, not past_due. charge: the list is billed as before (a pilot stays free while Pilot agencies are not invoiced is on). AI budgets, plan limits, overrides and the trial AI share never depend on this value.", "value_type": "enum", "unit": null, "min_value": null, "max_value": null, "allowed_values": ["charge", "reference_only"], "default_value": "reference_only", "scope_kind": "platform", "impact": "high", "approval": "maker_checker", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "Whether agencies pay their plan fees. With reference only, every agency uses the products free and sees the list prices as reference prices with a total of 0 (Free at launch); with charge, the monthly software invoice drafts bill the list prices.", "raise": "charge (the stricter choice): the next monthly software draft of every agency bills its plan at the list price, discounts and agreed prices included, and an ended trial without a recorded payment becomes past due. Tell agencies before switching.", "lower": "reference_only (the looser choice): no agency is billed a plan fee; the drafts total 0 with the list price in each line, and an ended trial becomes active. AI budgets and plan limits stay exactly as they are.", "when": "Keep reference only during the launch, while usage data is collected; switch to charge only when the business owner decides the price list applies.", "example": "With the default reference_only, an agency on the Growth plan sees the Growth list price as a reference price, a monthly total of 0 and Free at launch, and its software invoice draft totals 0."}, "vi": {"what": "Đại lý có phải trả phí gói hay không. Chỉ tham khảo: mọi đại lý dùng sản phẩm miễn phí, thấy bảng giá là giá tham khảo với tổng 0 (Free at launch); thu phí: hoá đơn phần mềm nháp hằng tháng tính theo bảng giá.", "raise": "charge (lựa chọn chặt hơn): hoá đơn phần mềm nháp tháng sau của mọi đại lý tính gói theo bảng giá, kể cả giảm giá và giá thoả thuận, và đại lý hết dùng thử mà chưa ghi nhận thanh toán chuyển sang quá hạn. Cần báo trước cho đại lý.", "lower": "reference_only (lựa chọn nới hơn): không đại lý nào bị tính phí gói; hoá đơn nháp có tổng 0 và ghi giá niêm yết trong từng dòng, đại lý hết dùng thử chuyển sang hoạt động. Ngân sách AI và hạn mức gói giữ nguyên.", "when": "Giữ chỉ tham khảo trong giai đoạn ra mắt, khi đang thu số liệu dùng thật; chỉ chuyển sang thu phí khi chủ doanh nghiệp quyết định áp bảng giá.", "example": "Với mặc định reference_only (chỉ tham khảo), đại lý dùng gói Growth thấy giá Growth là giá tham khảo, tổng tháng 0 và Free at launch, và hoá đơn phần mềm nháp của họ có tổng 0."}}}
]
$seed$::jsonb) AS s (key text, app text, area text, label text, description text, value_type text, unit text,
                      min_value numeric, max_value numeric, allowed_values jsonb, default_value jsonb, scope_kind text,
                      impact text, approval text, evidence_required boolean, env_override text, cache_s integer,
                      enforced boolean, guide jsonb)
ON CONFLICT (key) DO NOTHING;
-- settings-seed:end

GRANT CREATE ON SCHEMA catalog TO catalog_owner;
SET LOCAL ROLE catalog_owner;

-- ── 2. The Booking billing view: 444's columns, bill_free with the launch rule, then bill_free_reason ─────────────
CREATE OR REPLACE VIEW catalog.v_tenant_billing_v1 WITH (security_barrier = true) AS
SELECT b.tenant_id, b.name, b.kind, b.legal_entity_name, b.tax_id, b.billing_email, b.billing_address,
       b.billing_country, b.product, b.plan_key, b.plan_name, b.price_usd_monthly, b.price_unit, b.seats_included,
       b.price_extra_seat_usd, b.seats, b.subscription_status, b.billing_currency, b.price_vnd_monthly,
       b.price_extra_seat_vnd, b.seats_min, b.agreed_price_monthly, b.agreed_currency, b.agreed_until,
       b.billing_interval, b.trial_ends_at, b.is_pilot,
       b.pilot_free OR b.launch_free AS bill_free,
       b.discount_pct, b.discount_kind,
       -- 520: why the tenant is not billed (contract 1.13)
       CASE WHEN b.pilot_free THEN 'pilot' WHEN b.launch_free THEN 'launch' END AS bill_free_reason
  FROM (SELECT t.tenant_id,
               t.name::text AS name,
               t.kind,
               t.legal_entity_name,
               t.tax_id,
               t.billing_email,
               t.billing_address,
               t.billing_country,
               s.product,
               s.plan_key,
               p.name AS plan_name,
               p.price_usd_monthly,
               p.price_unit,
               p.seats_included,
               p.price_extra_seat_usd,
               s.seats,
               s.status AS subscription_status,
               t.billing_currency::text AS billing_currency,
               p.price_vnd_monthly,
               p.price_extra_seat_vnd,
               p.seats_min,
               s.agreed_price_monthly,
               s.agreed_currency::text AS agreed_currency,
               s.agreed_until,
               s.billing_interval,
               s.trial_ends_at,
               t.is_pilot,
               s.quote_discount_pct AS discount_pct,
               s.quote_discount_kind AS discount_kind,
               t.is_pilot AND coalesce(((SELECT v.value FROM shared.v_setting_billing_effective v
                                          WHERE v.key = 'cis.billing.pilot_free') #>> '{}')::boolean, true)
                   AS pilot_free,
               t.kind <> 'internal'
                   AND coalesce((SELECT v.value FROM shared.v_setting_billing_effective v
                                  WHERE v.key = 'cis.billing.plan_fees_mode') #>> '{}', 'charge') = 'reference_only'
                   AS launch_free
          FROM shared.tenants t
          LEFT JOIN shared.tenant_subscription s ON s.tenant_id = t.tenant_id
          LEFT JOIN shared.plan p ON p.plan_key = s.plan_key) AS b;

COMMENT ON VIEW catalog.v_tenant_billing_v1 IS
    'AA-1037 R4, AA-1116, AA-1370 (377, 438, 444, 520; contract tenant.entitlements.v1 1.13, root ADR 0019 d1 / d9): '
    'what AA-Booking invoices an agency for: one row per tenant and subscription (NULL subscription columns for a '
    'tenant without one) with the plan''s USD and VND list prices, unit, included seats, seat minimum and extra-seat '
    'prices, the agreed price per billed unit / currency / end (438), the billing interval, the trial end, the '
    'agency''s billing currency, the pilot flag, bill_free, the bill-to fields CIS holds, (444) the quote discount of '
    'the line (discount_pct of its amount, discount_kind founding | combo) and (520) bill_free_reason. bill_free: a '
    'pilot while cis.billing.pilot_free is on (reason pilot), or any tenant that is not internal while '
    'cis.billing.plan_fees_mode is reference_only (reason launch); a free tenant is drafted at zero with the list price '
    'in each line. Booking only. Contract v1: columns are only appended.';

GRANT SELECT ON catalog.v_tenant_billing_v1 TO booking;

-- ── Closing check as catalog_owner: the view answers ─────────────────────────────────────────────────────────────
DO $$
BEGIN
    RAISE NOTICE 'migration 520: as catalog_owner, billing % row(s), % free at launch',
        (SELECT count(*) FROM catalog.v_tenant_billing_v1),
        (SELECT count(*) FROM catalog.v_tenant_billing_v1 WHERE bill_free_reason = 'launch');
END $$;

SET LOCAL ROLE cis_owner;
REVOKE CREATE ON SCHEMA catalog FROM catalog_owner;

-- ── Closing check as cis_owner ───────────────────────────────────────────────────────────────────────────────────
DO $$
DECLARE
    r text;
    cols text;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM shared.setting_definition
                    WHERE key = 'cis.billing.plan_fees_mode' AND area = 'billing' AND approval = 'maker_checker'
                      AND value_type = 'enum' AND allowed_values = '["charge", "reference_only"]'::jsonb) THEN
        RAISE EXCEPTION 'migration 520: cis.billing.plan_fees_mode is not the enum of this file';
    END IF;
    IF (SELECT pg_get_userbyid(relowner) FROM pg_class WHERE oid = 'catalog.v_tenant_billing_v1'::regclass)
       <> 'catalog_owner' THEN
        RAISE EXCEPTION 'migration 520: catalog.v_tenant_billing_v1 is not catalog_owner''s';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_class WHERE oid = 'catalog.v_tenant_billing_v1'::regclass
                    AND 'security_barrier=true' = ANY(reloptions)) THEN
        RAISE EXCEPTION 'migration 520: catalog.v_tenant_billing_v1 is not security_barrier';
    END IF;
    IF EXISTS (SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = 'booking')
       AND NOT pg_catalog.has_table_privilege('booking', 'catalog.v_tenant_billing_v1', 'SELECT') THEN
        RAISE EXCEPTION 'migration 520: booking cannot read catalog.v_tenant_billing_v1';
    END IF;
    FOREACH r IN ARRAY ARRAY['tripplanner', 'aa_app_user', 'cis_app', 'crm_app'] LOOP
        IF EXISTS (SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = r)
           AND pg_catalog.has_table_privilege(r, 'catalog.v_tenant_billing_v1', 'SELECT') THEN
            RAISE EXCEPTION 'migration 520: % can read catalog.v_tenant_billing_v1 (booking only)', r;
        END IF;
    END LOOP;
    SELECT string_agg(a.attname || ' ' || format_type(a.atttypid, a.atttypmod), ', ' ORDER BY a.attnum) INTO cols
      FROM pg_attribute a WHERE a.attrelid = 'catalog.v_tenant_billing_v1'::regclass AND a.attnum > 0
       AND NOT a.attisdropped;
    IF cols IS DISTINCT FROM 'tenant_id uuid, name text, kind text, legal_entity_name text, tax_id text, '
                             'billing_email text, billing_address text, billing_country text, product text, '
                             'plan_key text, plan_name text, price_usd_monthly numeric(10,2), price_unit text, '
                             'seats_included integer, price_extra_seat_usd numeric(10,2), seats integer, '
                             'subscription_status text, billing_currency text, price_vnd_monthly numeric(14,0), '
                             'price_extra_seat_vnd numeric(14,0), seats_min integer, '
                             'agreed_price_monthly numeric(14,2), agreed_currency text, agreed_until date, '
                             'billing_interval text, trial_ends_at timestamp with time zone, is_pilot boolean, '
                             'bill_free boolean, discount_pct numeric(5,2), discount_kind text, '
                             'bill_free_reason text' THEN
        RAISE EXCEPTION 'migration 520: catalog.v_tenant_billing_v1 columns are %', cols;
    END IF;
    IF pg_catalog.has_column_privilege('catalog_owner', 'shared.tenant_subscription', 'billing_ref', 'SELECT') THEN
        RAISE EXCEPTION 'migration 520: catalog_owner reads tenant_subscription.billing_ref';
    END IF;
    IF pg_catalog.has_schema_privilege('catalog_owner', 'catalog', 'CREATE') THEN
        RAISE EXCEPTION 'migration 520: catalog_owner still has CREATE on schema catalog';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('520', now(), 'AA-1370: Plan fees mode setting (reference only by default) and contract 1.13, bill_free for '
                      'every non-internal tenant at launch + bill_free_reason on catalog.v_tenant_billing_v1')
ON CONFLICT (version) DO NOTHING;

COMMIT;
