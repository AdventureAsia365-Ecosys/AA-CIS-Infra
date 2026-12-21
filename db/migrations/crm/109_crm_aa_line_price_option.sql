-- Migration crm-109: AA-1456 (booking.b2b.v1 1.24, AA's several DMCs per tour) — the agency's pick of one of
-- the price options Booking offers it for a tour, kept on the AA line it asks for.
--
-- Owner: AA-Partner (api/migrations/109_crm_aa_line_price_option.sql). AA-CIS-Infra db/migrations/crm/ holds the
-- byte copy Migration Apply runs. The number is a placeholder that the root tools/github/mig_number.py sets at ship
-- (owner main max + 1): the file name, this header, the guards, the post-check, the registration and the test that
-- names it.
--
-- What:
--   1. crm.aa_line_request(..., p_price_option_ref text): a 14-argument overload of the crm-017 member path to an AA
--      line, the same checks and writes, plus the price option the agency picked. The ref is Booking's opaque
--      PriceOption.price_option_ref (never a DMC name, id or code: the contract's field policy); it is kept in the
--      line's aa_pax object under price_option_ref (the Booking sync sends it on every quote and re-quote of the
--      line, so a re-quote keeps the agency's pick). Only a trip plan line takes one (CRM33
--      aa_request_invalid:price_option otherwise), and it must read as a contract id (^[A-Za-z0-9:_.-]{1,64}$).
--      A NULL ref is the 13-argument call (Booking prices the line by the tour's default option).
--   2. Register crm-109.
--
-- Behaviour on apply: none for running code. The 13-argument crm-017 function is left as it is (the running code calls
-- it; the code PR calls the new overload only when the agency picked an option). No DEFAULT on the new parameter, so a
-- 13-argument call never becomes ambiguous.
--
-- Class: contract (a new SECURITY DEFINER function with a grant to crm_app; no '-- migrate:' directive).
-- Migration-only PR first (MIG-4); the code PR raises readiness to crm-109. No new table (no DM-7.1 row), no
-- personal data (an opaque price ref), no crm.erase_subject change (aa_pax goes with its line).
--
-- Rollback (a new forward migration, after the code is reverted): DROP FUNCTION crm.aa_line_request(uuid, text, text,
-- text, text, date, integer, integer, integer, integer, jsonb, text, numeric, text), as crm_owner.
--
-- Runs as crm_owner, one BEGIN … COMMIT block, no role DDL. Re-runnable (CREATE OR REPLACE, ON CONFLICT DO NOTHING).

BEGIN;

SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '1min';

-- ── Guard 0: runs as the owner, after crm-017 ────────────────────────────────────────────────────
DO $$
BEGIN
    IF current_user <> 'crm_owner' THEN
        RAISE EXCEPTION 'crm-109: must run as crm_owner (Migration Apply live-owner switch), runs as %',
            current_user;
    END IF;
    IF to_regprocedure('crm.aa_line_request(uuid,text,text,text,text,date,integer,integer,integer,integer,jsonb,text,numeric)') IS NULL THEN
        RAISE EXCEPTION 'crm-109: crm.aa_line_request (crm-017, AA-947) lands first';
    END IF;
    IF EXISTS (SELECT 1 FROM shared.schema_versions
                WHERE version = 'crm-109' AND description NOT LIKE 'AA-1456 AA line price option:%') THEN
        RAISE EXCEPTION 'crm-109: the key crm-109 is already held by another migration (not AA-1456): renumber one';
    END IF;
END $$;

-- ── 1. crm.aa_line_request with the agency's price option ───────────────────────────────────────
CREATE OR REPLACE FUNCTION crm.aa_line_request(p_trip uuid, p_source_id text, p_component_id text,
                                               p_component_kind text, p_departure_id text, p_service_date date,
                                               p_nights integer, p_adult integer, p_child integer, p_infant integer,
                                               p_rooms jsonb, p_currency text, p_sell numeric,
                                               p_price_option_ref text) RETURNS uuid
    LANGUAGE plpgsql
    SECURITY DEFINER
    SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_role text := COALESCE(current_setting('app.member_role', true), '');
    v_actor text := COALESCE(current_setting('app.actor', true), '');
    v_stage text;
    v_tour record;
    v_supplier uuid;
    v_line uuid;
    v_to date;
    v_title text;
BEGIN
    IF NOT (v_role IN ('owner', 'agent', 'assistant') OR (v_role = '' AND v_actor ~ '^(job|seed):')) THEN
        RAISE EXCEPTION 'crm: aa_request_invalid:actor (a member of the agency asks for AA lines)'
            USING ERRCODE = 'insufficient_privilege';
    END IF;
    IF p_sell IS NOT NULL AND NOT (v_role IN ('owner', 'agent') OR v_role = '') THEN
        RAISE EXCEPTION 'crm: margin_forbidden (only an owner or an agent sets a sell amount)'
            USING ERRCODE = 'insufficient_privilege';
    END IF;
    IF p_price_option_ref IS NOT NULL
       AND (p_component_kind IS DISTINCT FROM 'trip_plan' OR p_price_option_ref !~ '^[A-Za-z0-9:_.-]{1,64}$') THEN
        RAISE EXCEPTION 'crm: aa_request_invalid:price_option (a price option of the tour, on a trip plan line only)'
            USING ERRCODE = 'CRM33';
    END IF;
    SELECT t.stage INTO v_stage FROM crm.trip t WHERE t.trip_id = p_trip AND t.deleted_at IS NULL FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'crm: subject_not_found (trip %)', p_trip USING ERRCODE = 'CRM13';
    END IF;
    IF v_stage IN ('lost', 'cancelled', 'completed') THEN
        RAISE EXCEPTION 'crm: aa_request_invalid:trip_closed (a % trip takes no AA line)', v_stage
            USING ERRCODE = 'CRM33';
    END IF;
    IF p_component_kind = 'hotel_room' AND p_nights IS NULL THEN
        RAISE EXCEPTION 'crm: aa_request_invalid:nights (a hotel room needs its nights)' USING ERRCODE = 'CRM33';
    END IF;
    SELECT c.title, c.duration_days, c.served_state INTO v_tour
      FROM crm.aa_catalog_tour c WHERE c.source_system = 'cis' AND c.source_id = p_source_id;
    IF NOT FOUND OR v_tour.served_state <> 'served' THEN
        RAISE EXCEPTION 'crm: aa_tour_not_served (% is not in the AA catalog)', left(p_source_id, 128)
            USING ERRCODE = 'CRM34';
    END IF;
    v_to := CASE p_component_kind
                WHEN 'trip_plan' THEN p_service_date + GREATEST(COALESCE(v_tour.duration_days, 1), 1) - 1
                WHEN 'hotel_room' THEN p_service_date + p_nights
                ELSE p_service_date END;
    v_title := left(v_tour.title, 170) || CASE WHEN p_component_kind = 'trip_plan' THEN ''
                                               ELSE ' · ' || replace(p_component_kind, '_', ' ') END;
    v_supplier := crm.ensure_aa_supplier();
    BEGIN
        INSERT INTO crm.booking_line (trip_id, supplier_kind, agency_supplier_id, departure_id, status, aa_sub_status,
                                      title, service_from, service_to, aa_tour_source_id, aa_component_id,
                                      aa_component_kind, aa_currency, aa_pax)
        VALUES (p_trip, 'aa', v_supplier, p_departure_id, 'planning', 'pending', v_title, p_service_date, v_to,
                p_source_id, p_component_id, p_component_kind, p_currency,
                jsonb_strip_nulls(jsonb_build_object('adult', p_adult, 'child', p_child, 'infant', p_infant,
                                                     'nights', p_nights, 'rooms', p_rooms,
                                                     'price_option_ref', p_price_option_ref)))
        RETURNING booking_line_id INTO v_line;
        INSERT INTO crm.aa_request (trip_id, booking_line_id, kind, tour_source_id, component_id, component_kind,
                                    departure_id, service_date, nights, pax_adult, pax_child, pax_infant, rooms,
                                    currency, sell_amount)
        VALUES (p_trip, v_line, 'quote', p_source_id, p_component_id, p_component_kind, p_departure_id,
                p_service_date, p_nights, p_adult, p_child, p_infant, p_rooms, p_currency, round(p_sell, 2));
    EXCEPTION WHEN check_violation THEN
        RAISE EXCEPTION 'crm: aa_request_invalid:params (%)', SQLERRM USING ERRCODE = 'CRM33';
    END;
    INSERT INTO crm.booking_feed_state (tenant_id) VALUES (NULLIF(current_setting('app.tenant_id', true), '')::uuid)
    ON CONFLICT (tenant_id) DO NOTHING;
    RETURN v_line;
END;
$$;
REVOKE ALL ON FUNCTION crm.aa_line_request(uuid, text, text, text, text, date, integer, integer, integer, integer,
                                           jsonb, text, numeric, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION crm.aa_line_request(uuid, text, text, text, text, date, integer, integer, integer, integer,
                                              jsonb, text, numeric, text) TO crm_app;
COMMENT ON FUNCTION crm.aa_line_request(uuid, text, text, text, text, date, integer, integer, integer, integer, jsonb, text, numeric, text) IS 'AA-1456 (crm-109, booking.b2b.v1 1.24): the crm-017 member path to an AA line (same checks, same writes) plus the agency''s pick of one of the tour''s price options: Booking''s opaque price_option_ref (never a DMC''s identity), kept in aa_pax.price_option_ref and sent by the Booking sync on every quote and re-quote of the line. A trip plan line only, a contract id (CRM33 aa_request_invalid:price_option otherwise); NULL = the tour''s default option. SECURITY DEFINER (crm_owner); EXECUTE crm_app.';

-- ── Post-check ────────────────────────────────────────────────────────────────────────────────────
DO $$
BEGIN
    IF NOT has_function_privilege('crm_app',
            'crm.aa_line_request(uuid,text,text,text,text,date,integer,integer,integer,integer,jsonb,text,numeric,text)',
            'EXECUTE')
       OR NOT has_function_privilege('crm_app',
            'crm.aa_line_request(uuid,text,text,text,text,date,integer,integer,integer,integer,jsonb,text,numeric)',
            'EXECUTE') THEN
        RAISE EXCEPTION 'crm-109: crm_app cannot execute both crm.aa_line_request overloads';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('crm-109', now(), 'AA-1456 AA line price option: crm.aa_line_request overload with p_price_option_ref (the agency''s pick of a booking.b2b.v1 1.24 price option, kept in aa_pax)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
