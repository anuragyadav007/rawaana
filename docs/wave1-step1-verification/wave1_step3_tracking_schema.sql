\set ON_ERROR_STOP on
-- Step 3.4: replace authentication and authorization only; privacy body copied verbatim from Step 2.5.
BEGIN;
GRANT EXECUTE ON FUNCTION identity.verify_session_scoped(UUID) TO owner_telemetry;
GRANT USAGE ON SCHEMA telemetry TO svc_order;
SET LOCAL ROLE owner_telemetry;
CREATE OR REPLACE FUNCTION telemetry.get_tracking_response(
    p_order_id UUID, p_order_item_id UUID, p_session_token UUID
) RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = telemetry, custody, identity, public, pg_temp AS $$
DECLARE
    v_principal RECORD;
    v_order RECORD;
    v_auth_via TEXT := NULL;
    v_grant BOOLEAN;
    v_hub_match BOOLEAN;
    v_piece_count INT;
    v_piece RECORD;
    v_assignment RECORD;
    v_event RECORD;
    v_gate INT;
    v_dist DOUBLE PRECISION;
    v_obs_lat DECIMAL(9,6);
    v_obs_lng DECIMAL(9,6);
    v_obs_at TIMESTAMPTZ;
    v_seed INT;
    v_radius DOUBLE PRECISION;
    v_azimuth DOUBLE PRECISION;
    v_fuzzed GEOGRAPHY;
BEGIN
    -- 1. Authenticate the actual principal and record its credential type.
    SELECT * INTO v_principal FROM identity.verify_session_scoped(p_session_token);
    IF NOT FOUND THEN RAISE EXCEPTION 'invalid_session'; END IF;

    SELECT * INTO v_order FROM custody.orders WHERE id = p_order_id;
    IF NOT FOUND THEN RAISE EXCEPTION 'order_not_found'; END IF;

    -- 2. A credential type unlocks only its corresponding authorization path.
    IF v_principal.auth_method = 'MERCHANT_API' THEN
        IF v_order.merchant_business_id = v_principal.user_id THEN
            v_auth_via := 'MERCHANT';
        END IF;
    ELSIF v_principal.auth_method = 'INTERACTIVE' THEN
        IF v_order.sender_user_id = v_principal.user_id THEN
            v_auth_via := 'SENDER';
        ELSE
            SELECT EXISTS (
                SELECT 1 FROM identity.verification_grants
                WHERE order_id = p_order_id AND granted_to_user_id = v_principal.user_id
                  AND expires_at > NOW()
            ) INTO v_grant;
            IF v_grant THEN
                v_auth_via := 'RECEIVER_GRANT';
            ELSE
                SELECT EXISTS (
                    SELECT 1 FROM identity.user_positions up
                    JOIN identity.positions p ON p.id = up.position_id
                    WHERE up.user_id = v_principal.user_id AND up.revoked_at IS NULL
                      AND p.scope_geo->>'type' = 'HUB'
                      AND v_order.current_hub_id IS NOT NULL
                      AND p.scope_geo->>'value' = v_order.current_hub_id::text
                ) INTO v_hub_match;
                IF v_hub_match THEN v_auth_via := 'HUB_MANAGER'; END IF;
            END IF;
        END IF;
    END IF;

    IF v_auth_via IS NULL THEN RAISE EXCEPTION 'unauthorized_tracking_access'; END IF;
    -- 3. Privacy tiers
    IF v_order.sensitivity_tier = 'SENSITIVE' AND v_auth_via <> 'HUB_MANAGER' THEN
        RETURN jsonb_build_object('waybill', v_order.waybill_number, 'status', v_order.status,
               'tier', 'HIDDEN', 'current_location', NULL, 'eta_utc', NULL);
    END IF;
    IF v_order.sensitivity_tier = 'HIGH_VALUE' AND v_auth_via IN ('MERCHANT','SENDER') THEN
        RETURN jsonb_build_object('waybill', v_order.waybill_number, 'status', v_order.status,
               'tier', 'HIDDEN', 'current_location', NULL, 'eta_utc', NULL);
    END IF;

    -- 4. Piece selection (multi-piece requires an explicit piece)
    SELECT count(*) INTO v_piece_count FROM custody.order_items WHERE order_id = p_order_id;
    IF v_piece_count > 1 AND p_order_item_id IS NULL THEN
        RAISE EXCEPTION 'ambiguous_piece_specify_order_item_id';
    END IF;
    IF p_order_item_id IS NOT NULL THEN
        SELECT * INTO v_piece FROM custody.order_items
        WHERE id = p_order_item_id AND order_id = p_order_id;
        IF NOT FOUND THEN RAISE EXCEPTION 'piece_not_found'; END IF;
    ELSE
        SELECT * INTO v_piece FROM custody.order_items WHERE order_id = p_order_id;
    END IF;

    -- 5. Receiver exact last-mile (single ACTIVE assignment guaranteed by index)
    IF v_auth_via = 'RECEIVER_GRANT' AND v_piece.status = 'OUT_FOR_DELIVERY' THEN
        SELECT * INTO v_assignment FROM custody.dispatch_assignments
        WHERE order_item_id = v_piece.id AND status = 'ACTIVE';
        IF FOUND
           AND v_assignment.rider_last_ping_at IS NOT NULL
           AND v_assignment.rider_last_ping_at > NOW() - INTERVAL '5 minutes'
           AND v_order.delivery_lat IS NOT NULL AND v_order.delivery_lng IS NOT NULL THEN
            SELECT proximity_gate_meters INTO v_gate
            FROM identity.country_configs WHERE country_code = v_order.destination_country;
            v_dist := ST_Distance(
                ST_SetSRID(ST_MakePoint(v_assignment.rider_last_lng, v_assignment.rider_last_lat), 4326)::geography,
                ST_SetSRID(ST_MakePoint(v_order.delivery_lng, v_order.delivery_lat), 4326)::geography);
            IF v_dist <= COALESCE(v_gate, 500) THEN
                RETURN jsonb_build_object('waybill', v_order.waybill_number, 'status', v_order.status,
                    'tier', 'EXACT_LAST_MILE',
                    'current_location', jsonb_build_object(
                        'lat', v_assignment.rider_last_lat, 'lng', v_assignment.rider_last_lng,
                        'fuzzed_radius_meters', 0, 'observed_at', v_assignment.rider_last_ping_at),
                    'eta_utc', v_order.eta_utc);
            END IF;
        END IF;
    END IF;

    -- 6. Coarse position from an AUTHORIZED shipment observation only.
    --    Only these custody event types are genuine piece-location observations.
    --    The coordinates AND observed_at come from that SAME event — never paired
    --    across events, never derived from the delivery pin.
    IF v_obs_at IS NULL THEN
        SELECT location_lat, location_lng, occurred_at INTO v_event
        FROM custody.custody_events
        WHERE order_item_id = v_piece.id
          AND location_lat IS NOT NULL AND location_lng IS NOT NULL
          AND event_type IN (SELECT jsonb_array_elements_text(platform.value('tracking.observation_event_types', v_order.destination_country)))
        ORDER BY occurred_at DESC
        LIMIT 1;
        IF FOUND THEN
            v_obs_lat := v_event.location_lat;
            v_obs_lng := v_event.location_lng;
            v_obs_at  := v_event.occurred_at;
        END IF;
    END IF;

    -- No authorized observation: null location, no fabricated timestamp.
    IF v_obs_at IS NULL THEN
        RETURN jsonb_build_object('waybill', v_order.waybill_number, 'status', v_order.status,
            'tier', 'FUZZED', 'current_location', NULL, 'eta_utc', v_order.eta_utc,
            'intercept_available', FALSE);
    END IF;

    -- Deterministic displacement in meters (provable bound, latitude-independent)
    v_seed := abs(('x' || substr(md5(v_order.waybill_number || v_order.fuzz_salt), 1, 7))::bit(28)::int);
    v_radius := platform.int_value('tracking.fuzz_radius_min_meters', v_order.destination_country) +
        (v_seed % (platform.int_value('tracking.fuzz_radius_max_meters', v_order.destination_country) -
                   platform.int_value('tracking.fuzz_radius_min_meters', v_order.destination_country) + 1));
    v_azimuth := ((v_seed::numeric / 268435455.0) * 2.0 * pi())::double precision;
    v_fuzzed := ST_Project(ST_SetSRID(ST_MakePoint(v_obs_lng, v_obs_lat), 4326)::geography,
                           v_radius, v_azimuth);

    RETURN jsonb_build_object(
        'waybill', v_order.waybill_number, 'status', v_order.status, 'tier', 'FUZZED',
        'current_location', jsonb_build_object(
            'lat', round(ST_Y(v_fuzzed::geometry)::numeric, 6),
            'lng', round(ST_X(v_fuzzed::geometry)::numeric, 6),
            'fuzzed_radius_meters', v_radius::int,
            'observed_at', v_obs_at),
        'eta_utc', v_order.eta_utc,
        'intercept_available',
            (v_order.status IN ('IN_TRANSIT','AT_DESTINATION_HUB')
             AND v_auth_via IN ('SENDER','MERCHANT','RECEIVER_GRANT')));
END;
$$;
GRANT EXECUTE ON FUNCTION telemetry.get_tracking_response(UUID,UUID,UUID) TO svc_order;
SET LOCAL ROLE owner_order;
CREATE OR REPLACE FUNCTION order_billing.resolve_merchant_order_id(
    p_merchant_session UUID, p_waybill VARCHAR
) RETURNS UUID
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = order_billing, pg_temp AS $$
DECLARE v_principal RECORD; v_order RECORD;
BEGIN
    SELECT * INTO v_principal FROM identity.verify_session_scoped(p_merchant_session);
    IF NOT FOUND THEN RAISE EXCEPTION 'invalid_session'; END IF;
    IF v_principal.auth_method <> 'MERCHANT_API' THEN RAISE EXCEPTION 'wrong_auth_method'; END IF;
    SELECT id, merchant_business_id INTO v_order
    FROM custody.orders WHERE waybill_number = p_waybill;
    IF NOT FOUND THEN RAISE EXCEPTION 'order_not_found'; END IF;
    IF v_order.merchant_business_id IS DISTINCT FROM v_principal.user_id THEN
        RAISE EXCEPTION 'order_not_owned';
    END IF;
    RETURN v_order.id;
END;
$$;
REVOKE ALL ON FUNCTION order_billing.resolve_merchant_order_id(UUID,VARCHAR) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION order_billing.resolve_merchant_order_id(UUID,VARCHAR) TO svc_order;
COMMIT;
