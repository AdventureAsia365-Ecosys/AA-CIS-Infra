-- Migration 584: AA-1492 (S328) — a net price never leaves CIS through the two views AA-Booking reads:
-- catalog.v_tour_price_reference_v2 (CIS 403) and its predecessor catalog.v_tour_price_reference_v1 (CIS 365).
--
-- Why. Both views serve the supplier's price text of every live tour as it is, and Booking parses that text itself when
-- CIS has no parsed value. A cell that says net, agent, B2B or not for publishing then reaches Booking, and its amount
-- can become a normal reference price.
--
-- What:
--   1. catalog.v_tour_price_reference_v2, same columns. A row is NET when its price text has net wording (the pattern
--      below) or its saved reference price carries the review reason net_price. For a net row:
--        price_raw           always NULL (a confirmed selling reference does not make the net text public);
--        reference_status    confirmed when a person entered a selling reference (origin staff or import) and the text
--                            has not changed since, else needs_review, also when nothing is saved: Booking parses the text itself when the
--                            status is NULL, and takes no amount when it is needs_review;
--        reference_amount, _currency, _basis   NULL until confirmed.
--      Every other row is as in 403.
--   2. catalog.v_tour_price_reference_v1, same columns: a net row is left out (Booking reads v1 only without v2, and v1
--      has no status to say "do not use").
--   3. Register 584.
--
-- The pattern is NET_PRICE_PATTERN of services/reference_price/parse.py (the import and the Reference prices page mark
-- the same cells net_price) with \y for Python's \b; a unit test of the code PR compares the two. It is in the view and
-- not only in the saved reason, so a tour whose price was never parsed has no gap.
--
-- Behaviour on apply. At the next catalogue sync Booking drops the text and the amount of the live tours with net
-- wording. No CIS code reads these views. DM-6.1: no personal data. DM-7.1: views, no new table.
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): a changed meaning under the catalog recipe. MIG-4:
-- migration-only PR; on Dev applied by Infra Migration Apply once every job table is idle (root ADR 0017a).
--
-- Guards (RAISE rolls the whole file back): before — both views present. After, as catalog_owner — no net wording in
-- either view and no value on an unconfirmed net row. After, as cis_owner — columns, owner, security_barrier and the
-- consumer grant of both views unchanged, catalog_owner has no CREATE on schema catalog.
--
-- Recipe. The X1 S22 catalog recipe, as 403. The conftest replay skips this file (it needs 253's _live_tour);
-- tests/integration/test_aa1492_net_price_views.py applies it the DB Migrate way and rolls back.
--
-- Number. Assigned at ship by tools/github/mig_number.py (root).
--
-- Locks. Two CREATE OR REPLACE VIEW. lock_timeout 5s, statement_timeout 1min. Idempotent, one transaction,
-- self-registering.
--
-- Rollback (a NEW forward migration under the same recipe): the view bodies of 365 and 403.

BEGIN;
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '1min';

DO $$
BEGIN
    IF to_regclass('catalog.v_tour_price_reference_v1') IS NULL
       OR to_regclass('catalog.v_tour_price_reference_v2') IS NULL THEN
        RAISE EXCEPTION 'migration 584: the price reference views are missing (apply 365 and 403 first)';
    END IF;
END $$;

GRANT CREATE ON SCHEMA catalog TO catalog_owner;
SET LOCAL ROLE catalog_owner;

-- ── 1. v2: a net row gives no text, and no value before a person confirmed a selling reference ───────────────────
CREATE OR REPLACE VIEW catalog.v_tour_price_reference_v2 WITH (security_barrier = true) AS
SELECT 'cis'::text AS source_system,
       s.source_id,
       CASE WHEN s.net THEN NULL ELSE NULLIF(btrim(s.price_raw), '') END AS price_raw,
       (CASE WHEN s.net AND NOT s.selling THEN NULL ELSE s.amount END)::numeric(12,2) AS reference_amount,
       CASE WHEN s.net AND NOT s.selling THEN NULL ELSE s.currency END AS reference_currency,
       CASE WHEN s.net AND NOT s.selling THEN NULL ELSE s.basis END AS reference_basis,
       CASE WHEN s.net AND NOT s.selling THEN 'needs_review' ELSE NULLIF(s.status, 'none') END
           AS reference_status,
       s.origin AS reference_origin,
       s.reviewed_at AS reference_reviewed_at,
       s.updated_at AS reference_updated_at
  FROM (SELECT l.source_id, r.price_raw, p.amount, p.currency, p.basis, p.origin, p.reviewed_at, p.updated_at,
               (COALESCE(r.price_raw, '') ~* n.pattern
                OR COALESCE('net_price' = ANY (p.review_reasons), false)) AS net,
               CASE
                   WHEN p.source_key IS NULL THEN 'none'
                   WHEN p.needs_review OR p.price_raw_seen IS DISTINCT FROM r.price_raw THEN 'needs_review'
                   WHEN p.reviewed_at IS NOT NULL THEN 'confirmed'
                   ELSE 'parsed'
               END AS status,
               -- a selling reference a person entered; the accepted parse of a net text is still the net amount
               COALESCE(p.reviewed_at IS NOT NULL AND NOT p.needs_review AND p.origin <> 'parsed'
                        AND p.price_raw_seen IS NOT DISTINCT FROM r.price_raw, false) AS selling
          FROM catalog._live_tour l
          JOIN silver_aa_internal.raw_tours r ON r.tour_id = l.tour_id
          LEFT JOIN silver_aa_internal.tour_reference_price p ON p.source_key = l.source_id
         CROSS JOIN (SELECT '\ynett?\y|\yb2b\y|\yagen(t|ts|cy|cies)\y|\y(not|never|cannot)[\s\u00a0\u2010-\u2015-]+((to[\s\u00a0\u2010-\u2015-]+)?be[\s\u00a0\u2010-\u2015-]+|for[\s\u00a0\u2010-\u2015-]+)(re-?)?publi|\y(not|never|cannot)[\s\u00a0\u2010-\u2015-]+(to[\s\u00a0\u2010-\u2015-]+)?(re-?)?publi(c|sh|shable)\y|\ynon([\s\u00a0\u2010-\u2015-]+)?publi|\y(do[\s\u00a0\u2010-\u2015-]+not|don.?t|no)[\s\u00a0\u2010-\u2015-]+(re-?)?publi(sh|cation)|\yfyi[\s\u00a0\u2010-\u2015-]+only\y|\yinternal[\s\u00a0\u2010-\u2015-]+(use|only)\y|\yconfidential\y|\ywholesale\y|\ycommission|\y(trade|contract|contracted|buying|cost|internal)[\s\u00a0\u2010-\u2015-]+(rate|price|tariff)s?\y'::text
                            AS pattern) n) s;

COMMENT ON VIEW catalog.v_tour_price_reference_v2 IS
    'AA-1091 (403, root ADR 0005 d7), AA-1492 (584): per live published tour (catalog key of catalog.tour.v1), the '
    'source price text and the structured reference price staff review in CIS (silver_aa_internal.tour_reference_price, '
    '402): amount, currency, basis, status confirmed | needs_review | parsed. A net, agent, B2B or not-for-publishing '
    'price gives no text ever, and no amount before a person confirms a selling reference (status needs_review). '
    'Reference only, never a selling price. Booking only. Contract v2: columns are only appended.';

-- ── 2. v1: no net row ────────────────────────────────────────────────────────────────────────────────────────────
CREATE OR REPLACE VIEW catalog.v_tour_price_reference_v1 WITH (security_barrier = true) AS
SELECT 'cis'::text AS source_system,
       l.source_id,
       r.price_raw
  FROM catalog._live_tour l
  JOIN silver_aa_internal.raw_tours r ON r.tour_id = l.tour_id
  LEFT JOIN silver_aa_internal.tour_reference_price p ON p.source_key = l.source_id
 WHERE r.price_raw IS NOT NULL AND btrim(r.price_raw) <> ''
   AND r.price_raw !~* '\ynett?\y|\yb2b\y|\yagen(t|ts|cy|cies)\y|\y(not|never|cannot)[\s\u00a0\u2010-\u2015-]+((to[\s\u00a0\u2010-\u2015-]+)?be[\s\u00a0\u2010-\u2015-]+|for[\s\u00a0\u2010-\u2015-]+)(re-?)?publi|\y(not|never|cannot)[\s\u00a0\u2010-\u2015-]+(to[\s\u00a0\u2010-\u2015-]+)?(re-?)?publi(c|sh|shable)\y|\ynon([\s\u00a0\u2010-\u2015-]+)?publi|\y(do[\s\u00a0\u2010-\u2015-]+not|don.?t|no)[\s\u00a0\u2010-\u2015-]+(re-?)?publi(sh|cation)|\yfyi[\s\u00a0\u2010-\u2015-]+only\y|\yinternal[\s\u00a0\u2010-\u2015-]+(use|only)\y|\yconfidential\y|\ywholesale\y|\ycommission|\y(trade|contract|contracted|buying|cost|internal)[\s\u00a0\u2010-\u2015-]+(rate|price|tariff)s?\y'
   AND NOT COALESCE('net_price' = ANY (p.review_reasons), false);

-- ── Closing check as catalog_owner ───────────────────────────────────────────────────────────────────────────────
DO $$
DECLARE
    pattern constant text := '\ynett?\y|\yb2b\y|\yagen(t|ts|cy|cies)\y|\y(not|never|cannot)[\s\u00a0\u2010-\u2015-]+((to[\s\u00a0\u2010-\u2015-]+)?be[\s\u00a0\u2010-\u2015-]+|for[\s\u00a0\u2010-\u2015-]+)(re-?)?publi|\y(not|never|cannot)[\s\u00a0\u2010-\u2015-]+(to[\s\u00a0\u2010-\u2015-]+)?(re-?)?publi(c|sh|shable)\y|\ynon([\s\u00a0\u2010-\u2015-]+)?publi|\y(do[\s\u00a0\u2010-\u2015-]+not|don.?t|no)[\s\u00a0\u2010-\u2015-]+(re-?)?publi(sh|cation)|\yfyi[\s\u00a0\u2010-\u2015-]+only\y|\yinternal[\s\u00a0\u2010-\u2015-]+(use|only)\y|\yconfidential\y|\ywholesale\y|\ycommission|\y(trade|contract|contracted|buying|cost|internal)[\s\u00a0\u2010-\u2015-]+(rate|price|tariff)s?\y';
BEGIN
    IF EXISTS (SELECT 1 FROM catalog.v_tour_price_reference_v2 WHERE price_raw ~* pattern)
       OR EXISTS (SELECT 1 FROM catalog.v_tour_price_reference_v1 WHERE price_raw ~* pattern) THEN
        RAISE EXCEPTION 'migration 584: a price reference view still serves a net price text';
    END IF;
    IF EXISTS (SELECT 1 FROM catalog.v_tour_price_reference_v2 v
                 JOIN catalog._live_tour l ON l.source_id = v.source_id
                 JOIN silver_aa_internal.raw_tours r ON r.tour_id = l.tour_id
                WHERE r.price_raw ~* pattern
                  AND (v.reference_status IS NULL
                       OR (v.reference_status <> 'confirmed' AND v.reference_amount IS NOT NULL))) THEN
        RAISE EXCEPTION 'migration 584: an unconfirmed net price still has an amount or no status';
    END IF;
    RAISE NOTICE 'migration 584: as catalog_owner, % live tour(s), % with net wording',
        (SELECT count(*) FROM catalog.v_tour_price_reference_v2),
        (SELECT count(*) FROM catalog._live_tour l
           JOIN silver_aa_internal.raw_tours r ON r.tour_id = l.tour_id WHERE r.price_raw ~* pattern);
END $$;

SET LOCAL ROLE cis_owner;
REVOKE CREATE ON SCHEMA catalog FROM catalog_owner;

-- ── Closing check as cis_owner: columns, owner, barrier, exact consumer grant ────────────────────────────────────
DO $$
DECLARE
    v text;
    r text;
    cols text;
BEGIN
    FOREACH v IN ARRAY ARRAY['catalog.v_tour_price_reference_v1', 'catalog.v_tour_price_reference_v2'] LOOP
        IF NOT EXISTS (SELECT 1 FROM pg_class WHERE oid = v::regclass AND pg_get_userbyid(relowner) = 'catalog_owner'
                          AND 'security_barrier=true' = ANY (reloptions)) THEN
            RAISE EXCEPTION 'migration 584: % is not catalog_owner''s with security_barrier', v;
        END IF;
        IF EXISTS (SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = 'booking')
           AND NOT pg_catalog.has_table_privilege('booking', v, 'SELECT') THEN
            RAISE EXCEPTION 'migration 584: booking cannot read %', v;
        END IF;
        FOREACH r IN ARRAY ARRAY['tripplanner', 'aa_app_user', 'cis_app', 'crm_app'] LOOP
            IF EXISTS (SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = r)
               AND pg_catalog.has_table_privilege(r, v, 'SELECT') THEN
                RAISE EXCEPTION 'migration 584: % can read % (booking only)', r, v;
            END IF;
        END LOOP;
    END LOOP;
    SELECT string_agg(a.attname, ',' ORDER BY a.attnum) INTO cols
      FROM pg_attribute a WHERE a.attrelid = 'catalog.v_tour_price_reference_v2'::regclass
       AND a.attnum > 0 AND NOT a.attisdropped;
    IF cols IS DISTINCT FROM 'source_system,source_id,price_raw,reference_amount,reference_currency,reference_basis,'
                             'reference_status,reference_origin,reference_reviewed_at,reference_updated_at' THEN
        RAISE EXCEPTION 'migration 584: v2 columns are %', cols;
    END IF;
    IF pg_catalog.has_schema_privilege('catalog_owner', 'catalog', 'CREATE') THEN
        RAISE EXCEPTION 'migration 584: catalog_owner still has CREATE on schema catalog';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('584', now(), 'AA-1492: the price reference views give Booking no net price text and no unconfirmed net amount')
ON CONFLICT (version) DO NOTHING;

COMMIT;
