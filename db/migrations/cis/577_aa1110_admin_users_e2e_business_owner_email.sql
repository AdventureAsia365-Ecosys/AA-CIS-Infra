-- Migration 577: AA-1110 (S326, A10j) — TEMPORARY exception in shared.admin_users.admin_users_email_chk: the
-- Dev-only E2E business owner mailbox, a CIS admin without a custom role, never an owner and never the holder of the
-- business-owner marker. Removal is tracked with A10 .. A10i (see "Removal").
--
-- Why. The business owner may add staff and lock or unlock ordinary accounts (staff.add_lock, root ADR 0006a A16). One
-- row may hold her marker (admin_users_one_business_owner_key) and that is the real person, so nobody could exercise the
-- right live. Tech lead decision 28/12/2026: a permanent test account. Root ADR 0006a A10j: one more WORKFORCE E2E
-- address, e2e-business-owner@e2e-mail.lumiguides.it.com, groups exactly cis-admin, Dev only, read-only with the five
-- add / lock routes as its write allow-list, on synthetic rows and E2E accounts only. The code accepts the address in
-- place of the marker, so the marker, its unique index and shared.v_staff_booking_grant are not touched.
--
-- What.
--   1. admin_users_email_chk is replaced (one ALTER TABLE: drop + add, same name) by the 554 rule, byte for byte, OR the
--      one exact A10j address together with its scope: role 'admin', no custom role, NOT an owner, NOT the business
--      owner, no password (a Cognito-only row). No pattern, no other address.
--      A CHECK cannot see the environment. The code refuses the address everywhere ENVIRONMENT is not exactly "dev"
--      (api/core/staff_identity.py, api/services/staff_directory.py, api/services/staff_e2e_business_owner.py), and the
--      WORKFORCE pre token trigger issues its token only with exactly cis-admin and only where
--      E2E_DEV_ONLY_STAFF_ENABLED is exactly "true" (Terraform: dev only, with a precondition).
--   2. COMMENT ON CONSTRAINT says every exception is temporary (it shows in the schema reference dump).
--   3. Register 577.
--   No row is written: the E2E owner (A10h) adds the account on Platform > Staff after the apply.
--
-- Guards (RAISE on failure, nothing changes):
--   0. before: shared.admin_users exists and the runner owns it or is a member of its owner.
--   1. after: admin_users_email_chk exists, is validated, still names the seven 554 E2E addresses, the company domain
--      rule and is_business_owner, no 'reviewer', and names the A10j address; the A10j branch says NOT is_owner and NOT
--      is_business_owner.
--
-- Class: contract (root ADR 0017 d3: a replaced CHECK on an existing table), so there is no migrate directive line. Not
-- destructive: the new CHECK is a superset of the 554 one, so every existing row passes. Migration-only PR (MIG-4); the
-- code PR needs no readiness raise (no code path reads the new branch; only the live Staff > Add of the A10j row does,
-- after the apply). Applied on Dev by AA-CIS-Infra Migration Apply once every job table is idle (root ADR 0017a).
--
-- Locks. ADD CONSTRAINT CHECK scans the handful of rows under ACCESS EXCLUSIVE for milliseconds; lock_timeout 5s.
-- Re-running is a no-op in effect (drop + add the same definition, ON CONFLICT DO NOTHING).
--
-- X1. One BEGIN … COMMIT block, no role switch. No catalog.* view is touched. The SQL applied to Dev is the copy in
-- AA-CIS-Infra db/migrations/cis/; keep the two byte-identical.
--
-- Removal (end of project code, with A10 .. A10i, AA-1054; or at once if the tech lead drops A10j): disable the user on
-- Platform > Staff, delete its row (DRY RUN procedure) and its Cognito user, then a NEW migration restores the 554
-- rule; it RAISEs while a row still uses the address. The code constants and guards in AA-CIS-App and the Infra
-- trigger entry and receipt rule recipient go in the same cleanup.
--
-- Rollback (a new forward migration, after the code is reverted and the A10j row is deleted): put back the 554
-- admin_users_email_chk.
BEGIN;

SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '1min';

-- ── Guard 0: the directory exists and the runner may alter it ────────────────────────────────────────────────────
DO $$
DECLARE
    owner_name text;
BEGIN
    IF to_regclass('shared.admin_users') IS NULL THEN
        RAISE EXCEPTION 'migration 577: shared.admin_users does not exist (migration 074)';
    END IF;
    SELECT pg_catalog.pg_get_userbyid(relowner) INTO owner_name
      FROM pg_catalog.pg_class WHERE oid = 'shared.admin_users'::regclass;
    IF NOT pg_catalog.pg_has_role(current_user, owner_name, 'MEMBER') THEN
        RAISE EXCEPTION 'migration 577: shared.admin_users is owned by %, not by the runner % (ALTER TABLE needs the owner)',
            owner_name, current_user;
    END IF;
END $$;

-- ── 1. The 554 rule, plus the A10j E2E business owner address with its scope ─────────────────────────────────────
ALTER TABLE shared.admin_users
    DROP CONSTRAINT IF EXISTS admin_users_email_chk,
    ADD CONSTRAINT admin_users_email_chk CHECK (
        email IS NULL
        OR (email = lower(email) AND email ~ '^[^@[:space:]]+@adventure[.]asia$')
        OR (email = 'e2e@e2e-mail.lumiguides.it.com' AND role = 'content' AND NOT is_owner
            AND NOT is_business_owner AND password_hash IS NULL)
        OR (email = 'e2e-cis-admin@e2e-mail.lumiguides.it.com' AND role = 'admin' AND NOT is_owner
            AND NOT is_business_owner AND password_hash IS NULL)
        OR (email = 'e2e-cis-cs@e2e-mail.lumiguides.it.com' AND role = 'customer_success' AND NOT is_owner
            AND NOT is_business_owner AND password_hash IS NULL)
        OR (email = 'e2e-cis-content-lead@e2e-mail.lumiguides.it.com' AND role = 'content_lead'
            AND custom_role IS NULL AND NOT is_owner AND NOT is_business_owner AND password_hash IS NULL)
        OR (email = 'e2e-custom-maker@e2e-mail.lumiguides.it.com' AND role = 'content_lead' AND NOT is_owner
            AND NOT is_business_owner AND password_hash IS NULL)
        OR (email = 'e2e-owner@e2e-mail.lumiguides.it.com' AND role = 'admin' AND custom_role IS NULL
            AND NOT is_business_owner AND password_hash IS NULL)
        OR (email = 'e2e-cis-content@e2e-mail.lumiguides.it.com' AND role = 'content' AND custom_role IS NULL
            AND NOT is_owner AND NOT is_business_owner AND password_hash IS NULL)
        OR (email = 'e2e-business-owner@e2e-mail.lumiguides.it.com' AND role = 'admin' AND custom_role IS NULL
            AND NOT is_owner AND NOT is_business_owner AND password_hash IS NULL));

-- ── 2. Say it is temporary ───────────────────────────────────────────────────────────────────────────────────────
COMMENT ON CONSTRAINT admin_users_email_chk ON shared.admin_users IS
    'AA-816 (247, 250, 283), AA-1035 (363, 375, 378), AA-1155 (462), AA-1176 (473), AA-1429 (554), AA-1110 (577): lower-cased @adventure.asia only. TEMPORARY (250, root ADR 0006a A10): also the E2E test mailbox e2e@e2e-mail.lumiguides.it.com, as content. TEMPORARY (283, A10b, Dev only by code): also e2e-cis-admin@e2e-mail.lumiguides.it.com, as an admin. TEMPORARY (378, A10d, Dev only by code): also e2e-cis-cs@e2e-mail.lumiguides.it.com, as customer_success. TEMPORARY (462, A10f / A10g, Dev only by code): also e2e-cis-content-lead@e2e-mail.lumiguides.it.com as content_lead without a custom role, and e2e-custom-maker@e2e-mail.lumiguides.it.com as content_lead with a custom role. None of those an owner. TEMPORARY (473, A10h, Dev only by code): also e2e-owner@e2e-mail.lumiguides.it.com as an admin without a custom role that may hold the owner marker. TEMPORARY (554, A10i, Dev only by code): also e2e-cis-content@e2e-mail.lumiguides.it.com as content without a custom role, not an owner. TEMPORARY (577, A10j, Dev only by code): also e2e-business-owner@e2e-mail.lumiguides.it.com as an admin without a custom role, not an owner. None the business owner, none with a password. All removed at the end of project code.';

-- ── Guard 1: the constraint is the one this file promises ────────────────────────────────────────────────────────
DO $$
DECLARE
    def text;
    branch text;
BEGIN
    SELECT pg_catalog.pg_get_constraintdef(oid) INTO def
      FROM pg_catalog.pg_constraint
     WHERE conrelid = 'shared.admin_users'::regclass AND conname = 'admin_users_email_chk'
       AND contype = 'c' AND convalidated;
    IF def IS NULL THEN
        RAISE EXCEPTION 'migration 577: shared.admin_users has no validated admin_users_email_chk';
    END IF;
    IF position('''e2e@e2e-mail.lumiguides.it.com''' IN def) = 0
       OR position('''e2e-cis-admin@e2e-mail.lumiguides.it.com''' IN def) = 0
       OR position('''e2e-cis-cs@e2e-mail.lumiguides.it.com''' IN def) = 0
       OR position('''e2e-cis-content-lead@e2e-mail.lumiguides.it.com''' IN def) = 0
       OR position('''e2e-custom-maker@e2e-mail.lumiguides.it.com''' IN def) = 0
       OR position('''e2e-owner@e2e-mail.lumiguides.it.com''' IN def) = 0
       OR position('''e2e-cis-content@e2e-mail.lumiguides.it.com''' IN def) = 0
       OR position('''e2e-business-owner@e2e-mail.lumiguides.it.com''' IN def) = 0
       OR position('is_business_owner' IN def) = 0 OR position('reviewer' IN def) > 0
       OR position('adventure[.]asia' IN def) = 0 THEN
        RAISE EXCEPTION 'migration 577: admin_users_email_chk is not the expected rule: %', def;
    END IF;
    -- The A10j branch never admits an owner or the business owner (the text after the address, before the next OR).
    branch := split_part(split_part(def, '''e2e-business-owner@e2e-mail.lumiguides.it.com''', 2), ' OR ', 1);
    IF position('NOT is_owner' IN branch) = 0 OR position('NOT is_business_owner' IN branch) = 0
       OR position('custom_role IS NULL' IN branch) = 0 OR position('password_hash IS NULL' IN branch) = 0 THEN
        RAISE EXCEPTION 'migration 577: the A10j branch of admin_users_email_chk is wider than promised: %', def;
    END IF;
END $$;

-- ── 3. Register ──────────────────────────────────────────────────────────────────────────────────────────────────
INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('577', now(), 'AA-1110 A10j: admin_users_email_chk also allows the Dev-only E2E business owner mailbox address (admin, no custom role, never an owner, never the business-owner marker, no password); temporary')
ON CONFLICT (version) DO NOTHING;

COMMIT;
