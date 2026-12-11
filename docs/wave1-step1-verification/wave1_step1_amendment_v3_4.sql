-- ============================================================
-- RAWAANA WAVE 1 STEP 1 — AMENDMENT v3.4
-- Fixes session app-boundary, allocator authz/idempotency,
-- tracking observation integrity. Run as superuser after v3.3.
-- ============================================================

-- ---------- FIX 2a. Allocation result store (must precede allocator) ----------
CREATE TABLE IF NOT EXISTS custody.allocation_results (
    alloc_request_id UUID PRIMARY KEY,
    order_item_id UUID NOT NULL REFERENCES custody.order_items(id),
    actor_user_id UUID NOT NULL REFERENCES identity.users(id),
    barcode_serial VARCHAR(20) NOT NULL REFERENCES custody.barcodes(serial_number),
    result JSONB NOT NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
ALTER TABLE custody.allocation_results OWNER TO owner_custody;

-- ---------- FIX 1. Session issuance cannot cross the app boundary ----------
DROP FUNCTION IF EXISTS identity.issue_session(UUID, VARCHAR(50), VARCHAR(50), INT);

CREATE FUNCTION identity.issue_session(
    p_user_id UUID,
    p_app_client_id VARCHAR(50),
    p_device_id VARCHAR(50),
    p_ttl_minutes INT
) RETURNS UUID
LANGUAGE plpgsql SECURITY DEFINER SET search_path = identity, pg_temp AS $$
DECLARE
    v_token UUID := gen_random_uuid();
    v_user RECORD;
BEGIN
    IF p_ttl_minutes IS NULL OR p_ttl_minutes <= 0 THEN
        RAISE EXCEPTION 'invalid_ttl';
    END IF;

    SELECT id, app_client_id, status INTO v_user
    FROM identity.users WHERE id = p_user_id;
    IF NOT FOUND THEN RAISE EXCEPTION 'user_not_found'; END IF;
    IF v_user.status <> 'ACTIVE' THEN RAISE EXCEPTION 'user_not_active'; END IF;

    -- App-boundary enforcement: the session audience MUST equal the user's own
    -- app partition. Issuing a Rider-audience session for a Customer account fails.
    IF v_user.app_client_id IS DISTINCT FROM p_app_client_id THEN
        RAISE EXCEPTION 'app_client_mismatch';
    END IF;

    INSERT INTO identity.active_sessions (id_digest, user_id, app_client_id, device_id, expires_at)
    VALUES (public.digest(v_token::text, 'sha256'), p_user_id, v_user.app_client_id, p_device_id,
            NOW() + make_interval(mins => p_ttl_minutes));
    RETURN v_token;
END;
$$;

REVOKE ALL ON FUNCTION identity.issue_session(UUID, VARCHAR(50), VARCHAR(50), INT) FROM PUBLIC;
ALTER FUNCTION identity.issue_session(UUID, VARCHAR(50), VARCHAR(50), INT) OWNER TO owner_identity;
GRANT EXECUTE ON FUNCTION identity.issue_session(UUID, VARCHAR(50), VARCHAR(50), INT) TO svc_identity;

-- ---------- FIX 2b. Authenticated, idempotent barcode allocator ----------
DROP FUNCTION IF EXISTS custody.allocate_barcode(UUID);

CREATE FUNCTION custody.allocate_barcode(
    p_order_item_id UUID,
    p_alloc_request_id UUID,
    p_session_token UUID
) RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = custody, identity, pg_temp AS $$
DECLARE
    v_principal RECORD;
    v_existing RECORD;
    v_base BIGINT;
    v_9 VARCHAR;
    v_serial VARCHAR;
    v_digit INT;
    v_result JSONB;
BEGIN
    -- 1. Authenticate + audience (booking channels that may allocate labels)
    SELECT * INTO v_principal FROM identity.verify_session(p_session_token);
    IF NOT FOUND THEN RAISE EXCEPTION 'invalid_session'; END IF;
    IF v_principal.app_client_id NOT IN
       ('RAWAANA_CUSTOMER','RAWAANA_HUB','RAWAANA_FRANCHISE','RAWAANA_ADMIN') THEN
        RAISE EXCEPTION 'wrong_audience';
    END IF;

    -- 2. Allocation namespace: an alloc_request_id succeeds at most once, across all pieces.
    SELECT * INTO v_existing FROM custody.allocation_results WHERE alloc_request_id = p_alloc_request_id;
    IF FOUND THEN
        IF v_existing.order_item_id = p_order_item_id
           AND v_existing.actor_user_id = v_principal.user_id THEN
            RETURN v_existing.result || jsonb_build_object('replay', TRUE);
        END IF;
        RAISE EXCEPTION 'alloc_request_conflict';
    END IF;

    -- 3. Serialize allocations for this piece, including exact concurrent replays.
    PERFORM 1 FROM custody.order_items WHERE id = p_order_item_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'piece_not_found'; END IF;

    SELECT * INTO v_existing FROM custody.allocation_results
    WHERE alloc_request_id = p_alloc_request_id;
    IF FOUND THEN
        IF v_existing.order_item_id = p_order_item_id
           AND v_existing.actor_user_id = v_principal.user_id THEN
            RETURN v_existing.result || jsonb_build_object('replay', TRUE);
        END IF;
        RAISE EXCEPTION 'alloc_request_conflict';
    END IF;

    -- 4. One active barcode per piece (index is the race backstop)
    IF EXISTS (
        SELECT 1 FROM custody.barcodes
        WHERE order_item_id = p_order_item_id AND status IN ('RESERVED','BOUND')
    ) THEN
        RAISE EXCEPTION 'piece_already_has_active_barcode';
    END IF;

    -- 5. Allocate from the on-demand sequence (disjoint from preprinted ranges)
    v_base := nextval('custody.barcode_ondemand_seq');
    v_9 := lpad(v_base::text, 9, '0');
    v_digit := custody.luhn_check_digit(v_9);
    v_serial := v_9 || v_digit::text;

    v_result := jsonb_build_object(
        'barcode_serial', v_serial,
        'order_item_id', p_order_item_id,
        'allocated_by_user_id', v_principal.user_id,
        'allocated_at', NOW(),
        'status', 'RESERVED');

    -- 6. Create the barcode before the result that references it. The block
    -- rolls both inserts back if a competing request claims the allocation ID.
    BEGIN
        INSERT INTO custody.barcodes (serial_number, check_digit, order_item_id, status, source_type)
        VALUES (v_serial, v_digit, p_order_item_id, 'RESERVED', 'ON_DEMAND');

        INSERT INTO custody.allocation_results
            (alloc_request_id, order_item_id, actor_user_id, barcode_serial, result)
        VALUES
            (p_alloc_request_id, p_order_item_id, v_principal.user_id, v_serial, v_result);
    EXCEPTION WHEN unique_violation THEN
        SELECT * INTO v_existing FROM custody.allocation_results WHERE alloc_request_id = p_alloc_request_id;
        IF FOUND AND v_existing.order_item_id = p_order_item_id
           AND v_existing.actor_user_id = v_principal.user_id THEN
            RETURN v_existing.result || jsonb_build_object('replay', TRUE);
        END IF;
        IF FOUND THEN RAISE EXCEPTION 'alloc_request_conflict'; END IF;
        RAISE EXCEPTION 'piece_already_has_active_barcode';
    END;

    RETURN v_result || jsonb_build_object('replay', FALSE);
END;
$$;

REVOKE ALL ON FUNCTION custody.allocate_barcode(UUID, UUID, UUID) FROM PUBLIC;
ALTER FUNCTION custody.allocate_barcode(UUID, UUID, UUID) OWNER TO owner_custody;
GRANT EXECUTE ON FUNCTION custody.allocate_barcode(UUID, UUID, UUID) TO svc_custody;

-- ---------- FIX 3. Tracking: authorized observation allow-list + timestamp integrity ----------
DROP FUNCTION IF EXISTS telemetry.get_tracking_response(UUID, UUID, UUID);

CREATE FUNCTION telemetry.get_tracking_response(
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
    -- 1. Authenticate the actual principal
    SELECT * INTO v_principal FROM identity.verify_session(p_session_token);
    IF NOT FOUND THEN RAISE EXCEPTION 'invalid_session'; END IF;

    SELECT * INTO v_order FROM custody.orders WHERE id = p_order_id;
    IF NOT FOUND THEN RAISE EXCEPTION 'order_not_found'; END IF;

    -- 2. Authorize against the order (no caller-supplied role is ever read)
    IF v_order.sender_user_id = v_principal.user_id THEN v_auth_via := 'SENDER';
    ELSIF v_order.merchant_business_id = v_principal.user_id THEN v_auth_via := 'MERCHANT';
    END IF;

    IF v_auth_via IS NULL THEN
        SELECT EXISTS (
            SELECT 1 FROM identity.verification_grants
            WHERE order_id = p_order_id AND granted_to_user_id = v_principal.user_id
              AND expires_at > NOW()
        ) INTO v_grant;
        IF v_grant THEN v_auth_via := 'RECEIVER_GRANT'; END IF;
    END IF;

    IF v_auth_via IS NULL THEN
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
          AND event_type = ANY(ARRAY[
                'SCAN_BIND','HUB_INTAKE','LOAD_VEHICLE','UNLOAD_VEHICLE',
                'HANDOVER_TO_RIDER','DELIVERY_ATTEMPT'])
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
    v_radius := 1000 + (v_seed % 1001);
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

REVOKE ALL ON FUNCTION telemetry.get_tracking_response(UUID, UUID, UUID) FROM PUBLIC;
ALTER FUNCTION telemetry.get_tracking_response(UUID, UUID, UUID) OWNER TO owner_telemetry;
GRANT EXECUTE ON FUNCTION telemetry.get_tracking_response(UUID, UUID, UUID) TO svc_telemetry;
