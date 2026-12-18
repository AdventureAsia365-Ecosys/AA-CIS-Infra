-- Migration 554: AA-1429 (S315, A10i) — TEMPORARY exception in shared.admin_users.admin_users_email_chk: the Dev-only
-- E2E Content Team mailbox, the built-in content role without a custom role, never an owner. Removal is tracked with
-- A10 .. A10h (see "Removal").
--
-- Why. AA-1429 (owner meeting 17/12/2026): anyone without content.publish sends a tour for approval, the built-in
-- content role ("Content Team") included. Its live proof needs an E2E account with exactly that role; no E2E identity
-- holds it in a form fit for writes (A10 e2e@ is the CI sign-in account, A10f holds content_lead, A10g a custom role).
-- Root ADR 0006a A10i: one more WORKFORCE E2E address, e2e-cis-content@e2e-mail.lumiguides.it.com, groups exactly
-- cis-content, Dev only, read-only with a two-route write allow-list (save and send a SYNTHETIC tour's draft), its
-- sign-in codes in the mailbox prefix only the MFA admin role reads (AA-CIS-Infra e2e_mailbox.tf, rule
-- e2e-cognito-admin, prefix inbound-admin/). The 473 CHECK refuses the address, so its directory row cannot be stored.
--
-- What.
--   1. admin_users_email_chk is replaced (one ALTER TABLE: drop + add, same name) by the 473 rule, byte for byte, OR the
--      one exact A10i address together with its scope: role 'content', no custom role, NOT an owner, NOT the business
--      owner, no password (a Cognito-only row). No pattern, no other address.
--      A CHECK cannot see the environment. The code refuses the address everywhere ENVIRONMENT is not exactly "dev"
--      (api/core/e2e_staff.py, api/core/staff_identity.py, api/services/staff_directory.py), and the WORKFORCE pre
--      token trigger issues its token only with exactly cis-content and only where E2E_DEV_ONLY_STAFF_ENABLED is
--      exactly "true" (Terraform: dev only, with a precondition).
--   2. COMMENT ON CONSTRAINT says every exception is temporary (it shows in the schema reference dump).
--   3. Register 554.
--   No row is written: the E2E owner (A10h) adds the account on Platform > Staff after the apply (the directory creates
--   the Cognito user with AdminCreateUser, no password).
--
-- Guards (RAISE on failure, nothing changes):
--   0. before: shared.admin_users exists and the runner owns it or is a member of its owner (ALTER TABLE needs the
--      owner; DB Migrate runs cis/ files as cis_owner since X1 245).
--   1. after: admin_users_email_chk exists, is validated, still names the six 473 E2E addresses, the company domain rule
--      and is_business_owner, no 'reviewer', and names the A10i address; the A10i branch says NOT is_owner and NOT
--      is_business_owner.
--
-- Class: contract (root ADR 0017 d3: a replaced CHECK on an existing table). No migrate directive line. Not
-- destructive: the new CHECK is a superset of the 473 one, so every existing row passes. Migration-only PR (MIG-4); the
-- code PR needs no readiness raise (no code path reads the new branch; only the live Staff > Add of the A10i row
-- does, after the apply). Applied on Dev by AA-CIS-Infra Migration Apply once every job table is idle (root ADR 0017a).
--
-- Number. 554 is a placeholder: tools/github/mig_number.py gives the owner main max + 1 at ship (the file name, the
-- schema_versions row and these comments).
--
-- Locks. ADD CONSTRAINT CHECK scans the handful of rows under ACCESS EXCLUSIVE for milliseconds; the table is read on
-- every staff verify (60 s cache). lock_timeout 5s. Re-running is a no-op in effect (drop + add the same definition,
-- ON CONFLICT DO NOTHING).
--
-- X1. One BEGIN … COMMIT block, no role switch (role lint from 243, AA-CIS-Infra db/owners.yaml). No catalog.* view
-- is touched.
--
-- The SQL that is applied to Dev is the copy in AA-CIS-Infra db/migrations/cis/; keep the two byte-identical. After
-- apply: the DB Schema Dump workflow regenerates docs/architecture/db-schema-reference.md; expect the new
-- admin_users_email_chk definition.
--
-- Removal (end of project code, with A10 .. A10h, AA-1054; or at once if the tech lead drops A10i): disable the user on
-- Platform > Staff, delete its row (DRY RUN procedure) and its Cognito user, then a NEW migration restores the 473
-- rule; it RAISEs while a row still uses the address. The code constants and guards in AA-CIS-App and the Infra
-- trigger entry and receipt rule recipient go in the same cleanup.
--
-- Rollback (a new forward migration, after the code is reverted and the A10i row is deleted): put back the 473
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
        RAISE EXCEPTION 'migration 554: shared.admin_users does not exist (migration 074)';
    END IF;
    SELECT pg_catalog.pg_get_userbyid(relowner) INTO owner_name
      FROM pg_catalog.pg_class WHERE oid = 'shared.admin_users'::regclass;
    IF NOT pg_catalog.pg_has_role(current_user, owner_name, 'MEMBER') THEN
        RAISE EXCEPTION 'migration 554: shared.admin_users is owned by %, not by the runner % (ALTER TABLE needs the owner)',
            owner_name, current_user;
    END IF;
END $$;

-- ── 1. The 473 rule, plus the A10i Content Team address with its scope ───────────────────────────────────────────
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
            AND NOT is_owner AND NOT is_business_owner AND password_hash IS NULL));

-- ── 2. Say it is temporary ───────────────────────────────────────────────────────────────────────────────────────
COMMENT ON CONSTRAINT admin_users_email_chk ON shared.admin_users IS
    'AA-816 (247, 250, 283), AA-1035 (363, 375, 378), AA-1155 (462), AA-1176 (473), AA-1429 (554): lower-cased @adventure.asia only. TEMPORARY (250, root ADR 0006a A10): also the E2E test mailbox e2e@e2e-mail.lumiguides.it.com, as content. TEMPORARY (283, A10b, Dev only by code): also e2e-cis-admin@e2e-mail.lumiguides.it.com, as an admin. TEMPORARY (378, A10d, Dev only by code): also e2e-cis-cs@e2e-mail.lumiguides.it.com, as customer_success. TEMPORARY (462, A10f / A10g, Dev only by code): also e2e-cis-content-lead@e2e-mail.lumiguides.it.com as content_lead without a custom role, and e2e-custom-maker@e2e-mail.lumiguides.it.com as content_lead with a custom role. None of those an owner. TEMPORARY (473, A10h, Dev only by code): also e2e-owner@e2e-mail.lumiguides.it.com as an admin without a custom role that may hold the owner marker. TEMPORARY (554, A10i, Dev only by code): also e2e-cis-content@e2e-mail.lumiguides.it.com as content without a custom role, not an owner. None the business owner, none with a password. All removed at the end of project code.';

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
        RAISE EXCEPTION 'migration 554: shared.admin_users has no validated admin_users_email_chk';
    END IF;
    IF position('''e2e@e2e-mail.lumiguides.it.com''' IN def) = 0
       OR position('''e2e-cis-admin@e2e-mail.lumiguides.it.com''' IN def) = 0
       OR position('''e2e-cis-cs@e2e-mail.lumiguides.it.com''' IN def) = 0
       OR position('''e2e-cis-content-lead@e2e-mail.lumiguides.it.com''' IN def) = 0
       OR position('''e2e-custom-maker@e2e-mail.lumiguides.it.com''' IN def) = 0
       OR position('''e2e-owner@e2e-mail.lumiguides.it.com''' IN def) = 0
       OR position('''e2e-cis-content@e2e-mail.lumiguides.it.com''' IN def) = 0
       OR position('is_business_owner' IN def) = 0 OR position('reviewer' IN def) > 0
       OR position('adventure[.]asia' IN def) = 0 THEN
        RAISE EXCEPTION 'migration 554: admin_users_email_chk is not the expected rule: %', def;
    END IF;
    -- The A10i branch never admits an owner or the business owner (the text after the address, before the next OR).
    branch := split_part(split_part(def, '''e2e-cis-content@e2e-mail.lumiguides.it.com''', 2), ' OR ', 1);
    IF position('NOT is_owner' IN branch) = 0 OR position('NOT is_business_owner' IN branch) = 0
       OR position('custom_role IS NULL' IN branch) = 0 OR position('password_hash IS NULL' IN branch) = 0 THEN
        RAISE EXCEPTION 'migration 554: the A10i branch of admin_users_email_chk is wider than promised: %', def;
    END IF;
END $$;

-- ── 3. Register ──────────────────────────────────────────────────────────────────────────────────────────────────
INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('554', now(), 'AA-1429 A10i: admin_users_email_chk also allows the Dev-only E2E Content Team mailbox address (content, no custom role, never an owner or the business owner, no password); temporary')
ON CONFLICT (version) DO NOTHING;

COMMIT;
