\set ON_ERROR_STOP on
-- Step 3.5: manual assignment, pickup projection, hub intake and rider worklist.
BEGIN;
GRANT USAGE ON SCHEMA telemetry TO svc_custody;
GRANT EXECUTE ON FUNCTION telemetry.ingest_rider_gps(UUID,DECIMAL,DECIMAL,UUID) TO svc_custody;
GRANT SELECT ON identity.users TO owner_custody;
SET LOCAL ROLE owner_platform;
INSERT INTO platform.config_definitions
  (config_key,value_type,min_integer,max_integer,proposer_department,approver_department)
VALUES ('custody.assignment_reason_min_chars','INTEGER',1,200,'OPS','OPS');

SET LOCAL ROLE owner_custody;
CREATE FUNCTION custody.create_assignment(
    p_order_item_id UUID, p_rider_user_id UUID, p_actor_session UUID, p_reason TEXT
) RETURNS UUID
LANGUAGE plpgsql SECURITY DEFINER SET search_path = custody, identity, pg_temp AS $$
DECLARE v_actor RECORD; v_rider RECORD; v_piece RECORD;
        v_min_reason BIGINT; v_assignment_id UUID := gen_random_uuid();
BEGIN
    SELECT * INTO v_actor FROM identity.verify_session(p_actor_session);
    IF NOT FOUND THEN RAISE EXCEPTION 'invalid_session'; END IF;
    IF v_actor.app_client_id <> 'RAWAANA_HUB' THEN RAISE EXCEPTION 'wrong_audience'; END IF;
    v_min_reason := platform.int_value('custody.assignment_reason_min_chars');
    IF p_reason IS NULL OR length(btrim(p_reason)) < v_min_reason THEN RAISE EXCEPTION 'reason_required'; END IF;
    SELECT id,app_client_id,status INTO v_rider FROM identity.users WHERE id=p_rider_user_id;
    IF NOT FOUND THEN RAISE EXCEPTION 'rider_not_found'; END IF;
    IF v_rider.app_client_id <> 'RAWAANA_RIDER' OR v_rider.status <> 'ACTIVE' THEN RAISE EXCEPTION 'invalid_rider'; END IF;
    SELECT oi.id,o.status AS order_status INTO v_piece
    FROM custody.order_items oi JOIN custody.orders o ON o.id=oi.order_id
    WHERE oi.id=p_order_item_id FOR UPDATE OF oi;
    IF NOT FOUND THEN RAISE EXCEPTION 'piece_not_found'; END IF;
    IF v_piece.order_status <> 'BOOKED' THEN RAISE EXCEPTION 'order_not_booked'; END IF;
    BEGIN
        INSERT INTO custody.dispatch_assignments(id,order_item_id,assigned_user_id,status)
        VALUES(v_assignment_id,p_order_item_id,p_rider_user_id,'ACTIVE');
    EXCEPTION WHEN unique_violation THEN RAISE EXCEPTION 'assignment_already_active'; END;
    INSERT INTO custody.custody_events(order_item_id,event_type,actor_user_id,device_event_id,occurred_at,metadata)
    VALUES(p_order_item_id,'ASSIGNED',v_actor.user_id,gen_random_uuid(),NOW(),
      jsonb_build_object('assignment_id',v_assignment_id,'rider_user_id',p_rider_user_id,'reason',p_reason));
    RETURN v_assignment_id;
END;
$$;

-- The signed-off bind function is unchanged. This wrapper projects pickup status
-- in the same transaction as its barcode and event writes.
CREATE FUNCTION custody.pickup_bind(
    p_serial VARCHAR(20), p_order_item_id UUID, p_scan_request_id UUID,
    p_device_id VARCHAR(50), p_lat DECIMAL(9,6), p_lng DECIMAL(9,6), p_session_token UUID
) RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = custody, identity, pg_temp AS $$
DECLARE v_actor RECORD; v_result JSONB; v_order_id UUID;
BEGIN
    SELECT * INTO v_actor FROM identity.verify_session(p_session_token);
    IF NOT FOUND THEN RAISE EXCEPTION 'invalid_session'; END IF;
    IF v_actor.app_client_id <> 'RAWAANA_RIDER' THEN RAISE EXCEPTION 'wrong_audience'; END IF;
    v_result := custody.bind_barcode(p_serial,p_order_item_id,p_scan_request_id,p_device_id,p_lat,p_lng,p_session_token);
    IF COALESCE((v_result->>'replay')::boolean,FALSE) THEN RETURN v_result; END IF;
    UPDATE custody.order_items SET status='PICKED_UP' WHERE id=p_order_item_id AND status='BOOKED'
      RETURNING order_id INTO v_order_id;
    IF NOT FOUND THEN RAISE EXCEPTION 'piece_not_booked'; END IF;
    UPDATE custody.orders SET status='PICKED_UP' WHERE id=v_order_id AND status='BOOKED'
      AND NOT EXISTS (SELECT 1 FROM custody.order_items WHERE order_id=v_order_id AND status='BOOKED');
    RETURN v_result;
END;
$$;

CREATE FUNCTION custody.scan_hub_intake(
    p_serial VARCHAR(20), p_hub_id UUID, p_actor_session UUID,
    p_device_id VARCHAR(50), p_device_event_id UUID, p_lat DECIMAL(9,6), p_lng DECIMAL(9,6)
) RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = custody, identity, pg_temp AS $$
DECLARE v_actor RECORD; v_barcode RECORD; v_existing RECORD;
        v_order_id UUID; v_result JSONB;
BEGIN
    SELECT * INTO v_actor FROM identity.verify_session(p_actor_session);
    IF NOT FOUND THEN RAISE EXCEPTION 'invalid_session'; END IF;
    IF v_actor.app_client_id <> 'RAWAANA_HUB' THEN RAISE EXCEPTION 'wrong_audience'; END IF;
    IF p_serial IS NULL OR length(p_serial) <> 10 OR p_serial !~ '^[0-9]{10}$' THEN RAISE EXCEPTION 'invalid_barcode_format'; END IF;
    IF NOT custody.validate_luhn(p_serial) THEN RAISE EXCEPTION 'invalid_barcode_luhn'; END IF;
    IF p_hub_id IS NULL OR NOT EXISTS (SELECT 1 FROM custody.hubs WHERE id=p_hub_id) THEN RAISE EXCEPTION 'hub_not_found'; END IF;
    IF p_device_event_id IS NULL OR p_device_id IS NULL OR btrim(p_device_id)='' THEN RAISE EXCEPTION 'invalid_device_event'; END IF;

    SELECT * INTO v_existing FROM custody.custody_events WHERE device_event_id=p_device_event_id;
    IF FOUND THEN
        IF v_existing.event_type='HUB_INTAKE' AND v_existing.actor_user_id=v_actor.user_id
           AND v_existing.metadata->>'barcode_serial'=p_serial
           AND v_existing.metadata->>'hub_id'=p_hub_id::text
           AND v_existing.metadata->>'device_id'=p_device_id
           AND v_existing.location_lat IS NOT DISTINCT FROM p_lat
           AND v_existing.location_lng IS NOT DISTINCT FROM p_lng THEN
            RETURN jsonb_build_object('replay',TRUE,'order_item_id',v_existing.order_item_id,'hub_id',p_hub_id,'status','HUB_INTAKE');
        END IF;
        RAISE EXCEPTION 'device_event_conflict';
    END IF;

    SELECT * INTO v_barcode FROM custody.barcodes WHERE serial_number=p_serial FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'barcode_not_found'; END IF;
    IF v_barcode.status <> 'BOUND' THEN RAISE EXCEPTION 'barcode_not_bound'; END IF;
    SELECT order_id INTO v_order_id FROM custody.order_items
      WHERE id=v_barcode.order_item_id AND status='PICKED_UP';
    IF NOT FOUND THEN RAISE EXCEPTION 'piece_not_picked_up'; END IF;
    v_result := jsonb_build_object('replay',FALSE,'order_item_id',v_barcode.order_item_id,'hub_id',p_hub_id,'status','HUB_INTAKE');
    BEGIN
        INSERT INTO custody.custody_events(order_item_id,event_type,actor_user_id,device_event_id,
          location_lat,location_lng,occurred_at,prev_holder,next_holder,metadata)
        VALUES(v_barcode.order_item_id,'HUB_INTAKE',v_actor.user_id,p_device_event_id,p_lat,p_lng,NOW(),
          'RIDER','HUB',jsonb_build_object('barcode_serial',p_serial,'hub_id',p_hub_id,'device_id',p_device_id));
    EXCEPTION WHEN unique_violation THEN
        SELECT * INTO v_existing FROM custody.custody_events WHERE device_event_id=p_device_event_id;
        IF FOUND AND v_existing.event_type='HUB_INTAKE' AND v_existing.actor_user_id=v_actor.user_id
           AND v_existing.metadata->>'barcode_serial'=p_serial
           AND v_existing.metadata->>'hub_id'=p_hub_id::text
           AND v_existing.metadata->>'device_id'=p_device_id
           AND v_existing.location_lat IS NOT DISTINCT FROM p_lat
           AND v_existing.location_lng IS NOT DISTINCT FROM p_lng THEN
            RETURN jsonb_build_object('replay',TRUE,'order_item_id',v_existing.order_item_id,'hub_id',p_hub_id,'status','HUB_INTAKE');
        END IF;
        RAISE EXCEPTION 'device_event_conflict';
    END;
    UPDATE custody.dispatch_assignments SET status='COMPLETED',completed_at=NOW()
      WHERE order_item_id=v_barcode.order_item_id AND status='ACTIVE';
    UPDATE custody.order_items SET status='AT_ORIGIN_HUB' WHERE id=v_barcode.order_item_id;
    UPDATE custody.orders SET current_hub_id=p_hub_id,status='AT_ORIGIN_HUB'
      WHERE id=v_order_id AND NOT EXISTS (
        SELECT 1 FROM custody.order_items WHERE order_id=v_order_id AND status<>'AT_ORIGIN_HUB');
    IF EXISTS (SELECT 1 FROM custody.order_items WHERE order_id=v_order_id AND status<>'AT_ORIGIN_HUB') THEN
      UPDATE custody.orders SET current_hub_id=p_hub_id WHERE id=v_order_id;
    END IF;
    RETURN v_result;
END;
$$;

CREATE FUNCTION custody.get_rider_assignments(p_rider_session UUID) RETURNS JSONB
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = custody, identity, pg_temp AS $$
DECLARE v_actor RECORD; v_list JSONB;
BEGIN
    SELECT * INTO v_actor FROM identity.verify_session(p_rider_session);
    IF NOT FOUND THEN RAISE EXCEPTION 'invalid_session'; END IF;
    IF v_actor.app_client_id <> 'RAWAANA_RIDER' THEN RAISE EXCEPTION 'wrong_audience'; END IF;
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
      'assignment_id',da.id,'order_item_id',da.order_item_id,'waybill',o.waybill_number,
      'piece_number',oi.piece_number,'total_pieces',oi.total_pieces,
      'delivery_lat',o.delivery_lat,'delivery_lng',o.delivery_lng,'assigned_at',da.assigned_at)
      ORDER BY da.assigned_at), '[]'::jsonb) INTO v_list
    FROM custody.dispatch_assignments da
    JOIN custody.order_items oi ON oi.id=da.order_item_id
    JOIN custody.orders o ON o.id=oi.order_id
    WHERE da.assigned_user_id=v_actor.user_id AND da.status='ACTIVE';
    RETURN v_list;
END;
$$;

REVOKE ALL ON FUNCTION custody.create_assignment(UUID,UUID,UUID,TEXT) FROM PUBLIC;
REVOKE ALL ON FUNCTION custody.pickup_bind(VARCHAR,UUID,UUID,VARCHAR,DECIMAL,DECIMAL,UUID) FROM PUBLIC;
REVOKE ALL ON FUNCTION custody.scan_hub_intake(VARCHAR,UUID,UUID,VARCHAR,UUID,DECIMAL,DECIMAL) FROM PUBLIC;
REVOKE ALL ON FUNCTION custody.get_rider_assignments(UUID) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION custody.create_assignment(UUID,UUID,UUID,TEXT) TO svc_custody;
GRANT EXECUTE ON FUNCTION custody.pickup_bind(VARCHAR,UUID,UUID,VARCHAR,DECIMAL,DECIMAL,UUID) TO svc_custody;
GRANT EXECUTE ON FUNCTION custody.scan_hub_intake(VARCHAR,UUID,UUID,VARCHAR,UUID,DECIMAL,DECIMAL) TO svc_custody;
GRANT EXECUTE ON FUNCTION custody.get_rider_assignments(UUID) TO svc_custody;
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

    -- Fresh GPS is accepted only from the active assignment. The ingestion function
    -- verifies that its writer owns that assignment; merchants still receive fuzz.
    IF v_obs_at IS NULL THEN
        SELECT * INTO v_assignment FROM custody.dispatch_assignments
        WHERE order_item_id=v_piece.id AND status='ACTIVE'
          AND assigned_at <= NOW() AND (completed_at IS NULL OR completed_at > NOW())
          AND rider_last_ping_at > NOW()-INTERVAL '5 minutes'
          AND rider_last_lat IS NOT NULL AND rider_last_lng IS NOT NULL;
        IF FOUND THEN
            v_obs_lat := v_assignment.rider_last_lat;
            v_obs_lng := v_assignment.rider_last_lng;
            v_obs_at := v_assignment.rider_last_ping_at;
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
COMMIT;
