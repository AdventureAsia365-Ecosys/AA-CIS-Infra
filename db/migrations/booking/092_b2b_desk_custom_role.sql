-- Migration bk-092: AA-1393 (S308) — the Booking custom role "B2B desk": Sales without bill.read.
--
-- Owner: AA-Booking (key bk-NNN). AA-CIS-Infra Migration Sync copies it byte for byte to
-- db/migrations/booking/092_b2b_desk_custom_role.sql and Migration Apply applies it on Dev as bk_owner once every job
-- table is idle (root ADR 0017a). Never run it from a laptop.
--
-- Why: the staff member who writes tours and looks after B2B bookings needs the B2B desk, trip cases, customers and
-- supplier requests (the built-in Sales role), but never supplier bills, payouts or supplier bank accounts (Sales holds
-- bill.read, which shows bills and payouts). The masked bank account list was open to supply.read alone; the code of
-- the same PR (app.suppliers.bank_accounts.LIST_NEEDS_ANY) now also needs bill.read or a supplier_bank.* capability, so
-- this role gets 403 there too. The CIS preset "Content + B2B desk" (CIS 532) grants this role through the CIS Staff
-- page (shared.staff_app_grant.role = the code below; WORKFORCE group booking-custom; resolved by
-- app.auth.custom_roles). Ship order: deploy the Booking code before an owner applies the preset (the row alone grants
-- nothing until then, but with the old code the role would read the masked bank list).
--
-- What:
--   1. booking.staff_role custom_b2b_desk "B2B desk", based_on sales.
--   2. Its 19 capabilities: exactly what PERMISSIONS gives the built-in sales role (app/auth/staff.py, 08/12/2026)
--      minus bill.read: trip_case.read/write/assign, version.write, customer.read/write, staff.directory,
--      pricing.read, pricing_policy.read, supply.read, addon.read, catalog.read, b2b_desk.read/write/book, ops.read,
--      ops.write, billing.read, billing.write. No approve class (the bk-062 CHECK refuses it anyway), no bill.*,
--      payout.*, supplier_bank.*, agency_billing.*, profit.read. The unit test tests/unit/test_aa1393_b2b_desk_role.py
--      keeps this list equal to PERMISSIONS["sales"] minus bill.read.
--
-- Class: contract by the house rule for seeds (root ADR 0017 d3: rows a code path reads; no new object). No migrate
-- directive. No readiness raise: no code depends on the row until an owner applies the CIS preset.
-- DM-6.1: no personal data (code, label, capability names; actors are migration tags).
-- Number: bk-091 is the newest Booking migration on main (08/12/2026), so this is bk-092. If another lane takes bk-092
-- first, renumber to main max + 1 at merge (git grep '092_' and "'bk-092'").
-- Locks: inserts into two small tables. lock_timeout 5s. Re-runnable (ON CONFLICT DO NOTHING).
-- Undo (a later bk- file): archive the role (booking.staff_role.archived = true; rows are kept for history).

BEGIN;

SET LOCAL lock_timeout = '5s';

DO $$
BEGIN
    IF to_regclass('booking.staff_role') IS NULL OR to_regclass('booking.staff_role_capability') IS NULL THEN
        RAISE EXCEPTION 'bk-092: booking.staff_role / staff_role_capability do not exist (bk-062)';
    END IF;
END $$;

INSERT INTO booking.staff_role (code, label, based_on, created_by, updated_by)
VALUES ('custom_b2b_desk', 'B2B desk', 'sales', 'migration:bk-092', 'migration:bk-092')
ON CONFLICT (code) DO NOTHING;

INSERT INTO booking.staff_role_capability (role_code, capability, created_by)
SELECT 'custom_b2b_desk', c, 'migration:bk-092'
  FROM unnest(ARRAY[
      'trip_case.read', 'trip_case.write', 'trip_case.assign', 'version.write', 'customer.read', 'customer.write',
      'staff.directory', 'pricing.read', 'pricing_policy.read', 'supply.read', 'addon.read', 'catalog.read',
      'b2b_desk.read', 'b2b_desk.write', 'b2b_desk.book', 'ops.read', 'ops.write', 'billing.read', 'billing.write'
  ]) AS c
ON CONFLICT (role_code, capability) DO NOTHING;

-- ── Guards: what this file promises ──────────────────────────────────────────────────────────────────────────────
DO $$
DECLARE
    n integer;
BEGIN
    SELECT count(*) INTO n FROM booking.staff_role_capability WHERE role_code = 'custom_b2b_desk';
    IF n <> 19 THEN
        RAISE EXCEPTION 'bk-092: the B2B desk role holds % capabilities, expected 19', n;
    END IF;
    SELECT count(*) INTO n FROM booking.staff_role_capability
     WHERE role_code = 'custom_b2b_desk'
       AND (capability LIKE 'bill.%' OR capability LIKE 'payout.%' OR capability LIKE 'supplier_bank.%'
            OR capability LIKE 'agency_billing.%' OR capability = 'profit.read');
    IF n > 0 THEN
        RAISE EXCEPTION 'bk-092: the B2B desk role holds % supplier bill, payout, bank or agency billing capability(ies)', n;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM booking.staff_role
                    WHERE code = 'custom_b2b_desk' AND based_on = 'sales' AND NOT archived) THEN
        RAISE EXCEPTION 'bk-092: the B2B desk role is missing, archived or not based on sales';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('bk-092', now(), 'AA-1393: Booking custom role custom_b2b_desk (B2B desk = Sales without bill.read)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
