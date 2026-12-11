\set ON_ERROR_STOP on

-- Generated Step 2.5 rewiring; source literals are asserted below.

SET ROLE owner_identity;

CREATE OR REPLACE FUNCTION identity.verify_otp_and_grant(p_order_id UUID, p_otp_plain TEXT, p_session_token UUID)
RETURNS TEXT
LANGUAGE plpgsql SECURITY DEFINER SET search_path = identity, custody, pg_temp AS $$
DECLARE
    v_principal RECORD;
    v_order RECORD;
    v_otp RECORD;
    v_max_version INT;
BEGIN
    SELECT * INTO v_principal FROM identity.verify_session(p_session_token);
    IF NOT FOUND THEN RETURN 'UNAUTHENTICATED'; END IF;

    SELECT id, receiver_phone_at_booking, status, destination_country INTO v_order
    FROM custody.orders WHERE id = p_order_id;
    IF NOT FOUND THEN RETURN 'NOT_FOUND'; END IF;
    IF v_order.status IN ('DELIVERED','RTO_INITIATED','RTO_DELIVERED') THEN RETURN 'TERMINAL'; END IF;

    -- Caller must currently control the phone the OTP was issued to.
    -- Recycled numbers fail here unless the new holder owns the booking-time phone.
    IF NOT EXISTS (
        SELECT 1 FROM identity.users
        WHERE id = v_principal.user_id
          AND phone_e164 = v_order.receiver_phone_at_booking
          AND phone_verified = TRUE
    ) THEN RETURN 'UNAUTHORIZED'; END IF;

    SELECT COALESCE(MAX(issuance_version), 1) INTO v_max_version
    FROM identity.tracking_otps WHERE order_id = p_order_id;

    SELECT * INTO v_otp
    FROM identity.tracking_otps
    WHERE order_id = p_order_id
      AND issuance_version = v_max_version
      AND is_used = FALSE
      AND expires_at > NOW()
    FOR UPDATE;
    IF NOT FOUND THEN RETURN 'NOT_FOUND'; END IF;

    IF v_otp.attempt_count >= platform.int_value('otp.max_attempts', v_order.destination_country) THEN RETURN 'LOCKED'; END IF;

    IF v_otp.otp_hash <> public.crypt(p_otp_plain, v_otp.otp_hash) THEN
        UPDATE identity.tracking_otps SET attempt_count = attempt_count + 1 WHERE id = v_otp.id;
        RETURN 'INVALID';
    END IF;

    UPDATE identity.tracking_otps SET is_used = TRUE WHERE id = v_otp.id;
    INSERT INTO identity.verification_grants (order_id, granted_to_user_id, issuance_version, expires_at)
    VALUES (p_order_id, v_principal.user_id, v_max_version, NOW() + INTERVAL '15 minutes');
    RETURN 'GRANTED';
END;
$$;

RESET ROLE;

SET ROLE owner_identity;

CREATE OR REPLACE FUNCTION identity.authenticate_merchant_api(
    p_key_id TEXT, p_method TEXT, p_canonical_path TEXT, p_timestamp TEXT,
    p_nonce TEXT, p_body_sha256 TEXT, p_signature TEXT
) RETURNS TABLE (session_token UUID, merchant_user_id UUID)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = identity, pg_temp AS $$
DECLARE
    v_key RECORD; v_user RECORD;
    v_secret TEXT; v_canonical TEXT;
    v_expected BYTEA; v_provided BYTEA;
    v_token UUID := gen_random_uuid();
BEGIN
    IF p_key_id IS NULL OR p_method IS NULL OR p_canonical_path IS NULL
       OR p_timestamp IS NULL OR p_nonce IS NULL OR p_body_sha256 IS NULL
       OR p_signature IS NULL THEN
        RAISE EXCEPTION 'auth_params_required';
    END IF;

    IF abs(extract(epoch from (NOW() - p_timestamp::timestamptz))) > platform.int_value('api.hmac_max_skew_seconds') THEN
        RAISE EXCEPTION 'stale_timestamp';
    END IF;

    SELECT k.merchant_user_id, k.key_secret_encrypted INTO v_key
    FROM identity.merchant_api_keys k
    WHERE k.key_id = p_key_id AND k.status = 'ACTIVE'
      AND (k.expires_at IS NULL OR k.expires_at > NOW()) AND k.revoked_at IS NULL;
    IF NOT FOUND THEN RAISE EXCEPTION 'invalid_api_key'; END IF;

    BEGIN
        INSERT INTO identity.merchant_nonces (key_id, nonce, seen_at) VALUES (p_key_id, p_nonce, NOW());
    EXCEPTION WHEN unique_violation THEN
        RAISE EXCEPTION 'replay_detected';
    END;

    -- Decrypt + verify inside Identity. Compare raw digest bytes in constant time.
    v_secret := identity.kms_decrypt(v_key.key_secret_encrypted);
    v_canonical := p_method || E'\n' || p_canonical_path || E'\n' || p_timestamp
                || E'\n' || p_nonce || E'\n' || p_body_sha256;
    v_expected := public.hmac(v_canonical::bytea, v_secret::bytea, 'sha256');

    IF lower(p_signature) !~ '^[0-9a-f]{64}$' THEN
        RAISE EXCEPTION 'invalid_signature';
    END IF;
    v_provided := decode(lower(p_signature), 'hex');
    IF NOT identity.constant_time_equals(v_expected, v_provided) THEN
        RAISE EXCEPTION 'invalid_signature';
    END IF;

    SELECT u.app_client_id, u.status INTO v_user FROM identity.users u WHERE u.id = v_key.merchant_user_id;
    IF NOT FOUND OR v_user.status <> 'ACTIVE' THEN RAISE EXCEPTION 'account_not_active'; END IF;

    INSERT INTO identity.active_sessions
        (id_digest, user_id, app_client_id, device_id, expires_at, auth_method)
    VALUES
        (public.digest(v_token::text,'sha256'), v_key.merchant_user_id, v_user.app_client_id,
         'merchant-api', NOW() + platform.int_value('session.merchant_api_ttl_minutes') * INTERVAL '1 minute', 'MERCHANT_API');

    session_token := v_token;
    merchant_user_id := v_key.merchant_user_id;
    RETURN NEXT;
END;
$$;

RESET ROLE;

SET ROLE owner_order;

CREATE OR REPLACE FUNCTION order_billing.compose_booking(
    p_merchant_session UUID, p_idempotency_key TEXT, p_quote_id UUID, p_request JSONB
) RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = order_billing, pg_temp AS $$
DECLARE
    v_principal RECORD; v_user RECORD; v_quote RECORD; v_claim RECORD;
    v_elem RECORD; v_w_elem RECORD;
    v_merchant_id UUID;
    v_full_fp VARCHAR(64); v_priced_fp VARCHAR(64);
    v_inserted INT;
    v_order_id UUID := gen_random_uuid();
    v_waybill TEXT; v_order_status TEXT;
    v_txn_id UUID; v_intent_id UUID;
    v_piece_id UUID; v_alloc JSONB; v_label TEXT;
    v_total_chargeable_g BIGINT := 0;
    v_actual_g NUMERIC; v_vol_g NUMERIC;
    v_pieces JSONB := '[]'::jsonb;
    v_response JSONB;
BEGIN
    SELECT * INTO v_principal FROM identity.verify_session_scoped(p_merchant_session);
    IF NOT FOUND THEN RAISE EXCEPTION 'invalid_session'; END IF;
    IF v_principal.auth_method <> 'MERCHANT_API' THEN RAISE EXCEPTION 'wrong_auth_method'; END IF;

    SELECT id, account_type, status, kyc_level, phone_verified, email_verified, app_client_id
    INTO v_user FROM identity.users WHERE id = v_principal.user_id;
    IF NOT FOUND THEN RAISE EXCEPTION 'invalid_session'; END IF;
    IF v_user.account_type <> 'BUSINESS' OR v_user.status <> 'ACTIVE'
       OR v_user.kyc_level <> 'VERIFIED' OR NOT v_user.phone_verified OR NOT v_user.email_verified THEN
        RAISE EXCEPTION 'not_a_verified_merchant';
    END IF;
    v_merchant_id := v_user.id;

    IF p_request->'receiver'->>'phone_e164' IS NULL THEN RAISE EXCEPTION 'receiver_phone_required'; END IF;
    IF p_request->'pieces' IS NULL OR jsonb_array_length(p_request->'pieces') = 0 THEN
        RAISE EXCEPTION 'pieces_required';
    END IF;
    IF p_request->>'payment_mode' NOT IN ('WALLET','EXTERNAL_GATEWAY') THEN
        RAISE EXCEPTION 'unsupported_payment_mode';
    END IF;

    v_full_fp := encode(sha256(p_request::text::bytea), 'hex');
    INSERT INTO order_billing.booking_claims (merchant_id, idempotency_key, request_fingerprint, status)
    VALUES (v_merchant_id, p_idempotency_key, v_full_fp, 'PROCESSING')
    ON CONFLICT (merchant_id, idempotency_key) DO NOTHING;
    GET DIAGNOSTICS v_inserted = ROW_COUNT;

    IF v_inserted = 0 THEN
        SELECT * INTO v_claim FROM order_billing.booking_claims
        WHERE merchant_id = v_merchant_id AND idempotency_key = p_idempotency_key;
        IF v_claim.status = 'COMPLETED' THEN
            IF v_claim.request_fingerprint IS DISTINCT FROM v_full_fp THEN
                RAISE EXCEPTION 'idempotency_conflict';
            END IF;
            RETURN v_claim.response || jsonb_build_object('replay', TRUE);
        END IF;
        RAISE EXCEPTION 'idempotency_in_progress';
    END IF;

    SELECT * INTO v_quote FROM order_billing.quotes WHERE quote_id = p_quote_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'quote_not_found'; END IF;
    IF v_quote.merchant_id <> v_merchant_id THEN RAISE EXCEPTION 'quote_not_owned'; END IF;
    IF v_quote.expires_at <= NOW() THEN RAISE EXCEPTION 'quote_expired'; END IF;

    -- Chargeable weight from the ACTUAL pieces: max(actual, L*W*H/5000), summed.
    FOR v_w_elem IN
        SELECT t.value AS piece FROM jsonb_array_elements(p_request->'pieces') AS t(value)
    LOOP
        v_actual_g := COALESCE((v_w_elem.piece->>'weight_kg')::numeric, 0) * 1000;
        IF v_w_elem.piece->'dims_cm' IS NOT NULL THEN
            v_vol_g := (COALESCE((v_w_elem.piece->'dims_cm'->>'l')::numeric,0)
                      * COALESCE((v_w_elem.piece->'dims_cm'->>'w')::numeric,0)
                      * COALESCE((v_w_elem.piece->'dims_cm'->>'h')::numeric,0) / platform.int_value('billing.volumetric_divisor', v_quote.origin_country)) * 1000;
        ELSE
            v_vol_g := 0;
        END IF;
        v_total_chargeable_g := v_total_chargeable_g + GREATEST(v_actual_g, v_vol_g);
    END LOOP;
    v_total_chargeable_g := ROUND(v_total_chargeable_g)::bigint;

    -- Recompute from the quote's immutable fields + actual weight. A heavier
    -- shipment than the quote was priced for cannot match.
    v_priced_fp := order_billing.priced_fingerprint(
        v_quote.origin_country, v_quote.destination_country,
        v_quote.origin_postal, v_quote.destination_postal,
        v_quote.service_mode, v_quote.currency_code,
        v_quote.rule_version, v_total_chargeable_g);
    IF v_quote.priced_fingerprint IS DISTINCT FROM v_priced_fp THEN
        RAISE EXCEPTION 'quote_mismatch';
    END IF;

    v_order_status := CASE WHEN p_request->>'payment_mode' = 'WALLET' THEN 'BOOKED' ELSE 'PENDING_PAYMENT' END;
    v_waybill := platform.text_value('branding.waybill_prefix', v_quote.origin_country) || lpad(nextval('order_billing.waybill_seq')::text, 6, '0');

    INSERT INTO custody.orders
        (id, waybill_number, app_client_id, sender_user_id, merchant_business_id,
         receiver_phone_e164, receiver_phone_at_booking, sensitivity_tier, service_mode,
         origin_country, destination_country, origin_postal, destination_postal,
         status, accepted_rule_version, accepted_amount_minor, accepted_currency, quote_id)
    VALUES
        (v_order_id, v_waybill, v_principal.app_client_id, v_merchant_id, v_merchant_id,
         p_request->'receiver'->>'phone_e164', p_request->'receiver'->>'phone_e164',
         COALESCE(p_request->>'sensitivity_tier','STANDARD'), v_quote.service_mode,
         v_quote.origin_country, v_quote.destination_country, v_quote.origin_postal, v_quote.destination_postal,
         v_order_status, v_quote.rule_version, v_quote.amount_minor, v_quote.currency_code, p_quote_id);

    FOR v_elem IN
        SELECT t.value AS piece, t.ordinality AS idx
        FROM jsonb_array_elements(p_request->'pieces') WITH ORDINALITY AS t(value, ordinality)
    LOOP
        INSERT INTO custody.order_items (order_id, piece_number, total_pieces, status)
        VALUES (v_order_id, v_elem.idx::int, jsonb_array_length(p_request->'pieces'), 'BOOKED')
        RETURNING id INTO v_piece_id;

        v_alloc := NULL; v_label := NULL;
        IF COALESCE((v_elem.piece->>'print_label')::boolean, FALSE) THEN
            v_alloc := custody.allocate_barcode_internal(
                v_piece_id,
                public.uuid_generate_v5(order_billing.booking_ns(),
                    v_merchant_id::text || ':' || p_idempotency_key || ':' || v_elem.idx::text),
                v_merchant_id);
            IF v_order_status = 'BOOKED' THEN
                UPDATE custody.barcodes SET label_issued_at = NOW()
                WHERE serial_number = v_alloc->>'barcode_serial';
                v_label := platform.text_value('labels.base_url', v_quote.origin_country) || (v_alloc->>'barcode_serial');
            END IF;
        END IF;

        v_pieces := v_pieces || jsonb_build_array(jsonb_build_object(
            'piece_id', v_piece_id, 'piece_number', v_elem.idx::int,
            'barcode_serial', v_alloc->>'barcode_serial', 'label_url', v_label));
    END LOOP;

    IF v_order_status = 'BOOKED' THEN
        v_txn_id := gen_random_uuid();
        PERFORM finance.capture_wallet_payment_internal(
            v_merchant_id, v_quote.amount_minor, v_txn_id,
            'BOOKING', v_order_id, 'Wallet capture for booking ' || v_waybill);
    ELSE
        v_intent_id := gen_random_uuid();
        INSERT INTO order_billing.payment_intents (id, order_id, provider, status, amount_minor, currency_code, expires_at)
        VALUES (v_intent_id, v_order_id, platform.text_value('payment.provider', v_quote.origin_country), 'REQUIRES_ACTION',
                v_quote.amount_minor, v_quote.currency_code, NOW() + platform.int_value('payment.intent_ttl_minutes', v_quote.origin_country) * INTERVAL '1 minute');
        INSERT INTO order_billing.outbox (topic, payload)
        VALUES ('merchant.payment_intent.create', jsonb_build_object(
            'order_id', v_order_id, 'intent_id', v_intent_id,
            'amount_minor', v_quote.amount_minor, 'currency', v_quote.currency_code,
            'merchant_id', v_merchant_id));
    END IF;

    v_response := jsonb_build_object(
        'order_id', v_order_id, 'waybill', v_waybill, 'status', v_order_status,
        'accepted_amount_minor', v_quote.amount_minor, 'accepted_currency', v_quote.currency_code,
        'accepted_rule_version', v_quote.rule_version, 'payment_mode', p_request->>'payment_mode',
        'pieces', v_pieces);

    UPDATE order_billing.booking_claims
    SET status = 'COMPLETED', order_id = v_order_id, response = v_response, updated_at = NOW()
    WHERE merchant_id = v_merchant_id AND idempotency_key = p_idempotency_key;

    RETURN v_response;
END;
$$;

RESET ROLE;

SET ROLE owner_telemetry;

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

RESET ROLE;

SET ROLE owner_finance;

CREATE OR REPLACE FUNCTION finance.capture_wallet_payment_internal(
    p_merchant_id UUID, p_amount_minor BIGINT, p_transaction_id UUID,
    p_reference_type VARCHAR(50), p_reference_id UUID, p_description TEXT
) RETURNS TEXT   -- 'CAPTURED' | 'REPLAY'
LANGUAGE plpgsql SECURITY DEFINER SET search_path = finance, pg_temp AS $$
DECLARE
    v_wallet RECORD;
    v_outcome TEXT;
BEGIN
    IF p_merchant_id IS NULL OR p_amount_minor IS NULL OR p_amount_minor <= 0 THEN
        RAISE EXCEPTION 'capture_params_required';
    END IF;

    -- 1. Wallet lock serializes every debit for this merchant
    SELECT balance_minor, ledger_account_id INTO v_wallet
    FROM finance.merchant_wallets WHERE merchant_id = p_merchant_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'merchant_wallet_not_found'; END IF;

    -- 2. Journal claim FIRST under the lock: a replay never touches the balance
    v_outcome := finance.post_journal_internal(
        p_transaction_id, v_wallet.ledger_account_id,
        platform.text_value('finance.booking_revenue_account')::uuid, -- configured revenue account
        p_amount_minor, p_reference_type, p_reference_id, p_description);
    IF v_outcome = 'REPLAY' THEN RETURN 'REPLAY'; END IF;

    -- 3. Funds check before any persisted debit
    IF v_wallet.balance_minor < p_amount_minor THEN
        RAISE EXCEPTION 'insufficient_funds';
    END IF;

    -- 4. Debit the projection (journal legs already posted)
    UPDATE finance.merchant_wallets
    SET balance_minor = balance_minor - p_amount_minor,
        version = version + 1,
        updated_at = NOW()
    WHERE merchant_id = p_merchant_id;

    RETURN 'CAPTURED';
END;
$$;

RESET ROLE;

SET ROLE owner_finance;

CREATE OR REPLACE FUNCTION finance.credit_wallet_internal(
    p_merchant_id UUID, p_amount_minor BIGINT, p_transaction_id UUID,
    p_reference_type VARCHAR(50), p_reference_id UUID, p_description TEXT
) RETURNS TEXT
LANGUAGE plpgsql SECURITY DEFINER SET search_path = finance, pg_temp AS $$
DECLARE v_wallet RECORD; v_outcome TEXT;
BEGIN
    IF p_merchant_id IS NULL OR p_amount_minor IS NULL OR p_amount_minor <= 0 THEN
        RAISE EXCEPTION 'credit_params_required';
    END IF;
    SELECT balance_minor, ledger_account_id INTO v_wallet
    FROM finance.merchant_wallets WHERE merchant_id = p_merchant_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'merchant_wallet_not_found'; END IF;

    v_outcome := finance.post_journal_internal(
        p_transaction_id,
        platform.text_value('finance.cash_account')::uuid, -- configured cash account
        v_wallet.ledger_account_id,                  -- CR wallet liability
        p_amount_minor, p_reference_type, p_reference_id, p_description);
    IF v_outcome = 'REPLAY' THEN RETURN 'REPLAY'; END IF;

    UPDATE finance.merchant_wallets
    SET balance_minor = balance_minor + p_amount_minor, version = version + 1, updated_at = NOW()
    WHERE merchant_id = p_merchant_id;
    RETURN 'CREDITED';
END;
$$;

RESET ROLE;

SET ROLE owner_finance;

CREATE OR REPLACE FUNCTION finance.refund_wallet_payment_internal(
    p_merchant_id UUID, p_amount_minor BIGINT, p_transaction_id UUID,
    p_reference_type VARCHAR(50), p_reference_id UUID, p_description TEXT
) RETURNS TEXT
LANGUAGE plpgsql SECURITY DEFINER SET search_path = finance, pg_temp AS $$
DECLARE v_wallet RECORD; v_outcome TEXT;
BEGIN
    IF p_merchant_id IS NULL OR p_amount_minor IS NULL OR p_amount_minor <= 0 THEN
        RAISE EXCEPTION 'refund_params_required';
    END IF;
    SELECT balance_minor, ledger_account_id INTO v_wallet
    FROM finance.merchant_wallets WHERE merchant_id = p_merchant_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'merchant_wallet_not_found'; END IF;

    v_outcome := finance.post_journal_internal(
        p_transaction_id,
        platform.text_value('finance.booking_revenue_account')::uuid, -- configured revenue account
        v_wallet.ledger_account_id,                  -- CR wallet liability (restore)
        p_amount_minor, p_reference_type, p_reference_id, p_description);
    IF v_outcome = 'REPLAY' THEN RETURN 'REPLAY'; END IF;

    UPDATE finance.merchant_wallets
    SET balance_minor = balance_minor + p_amount_minor, version = version + 1, updated_at = NOW()
    WHERE merchant_id = p_merchant_id;
    RETURN 'REFUNDED';
END;
$$;

RESET ROLE;

SET ROLE owner_custody;

CREATE OR REPLACE FUNCTION custody.allocate_barcode(
    p_order_item_id UUID, p_alloc_request_id UUID, p_session_token UUID
) RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = custody, identity, pg_temp AS $$
DECLARE v_principal RECORD;
BEGIN
    SELECT * INTO v_principal FROM identity.verify_session(p_session_token);
    IF NOT FOUND THEN RAISE EXCEPTION 'invalid_session'; END IF;
    IF NOT (platform.value('app.allocate_clients') ? v_principal.app_client_id) THEN
        RAISE EXCEPTION 'wrong_audience';
    END IF;
    RETURN custody.allocate_barcode_internal(p_order_item_id, p_alloc_request_id, v_principal.user_id);
END;
$$;

RESET ROLE;

SET ROLE owner_custody;

CREATE OR REPLACE FUNCTION custody.bind_barcode(
    p_serial VARCHAR(20), p_order_item_id UUID, p_scan_request_id UUID,
    p_device_id VARCHAR(50), p_lat DECIMAL(9,6), p_lng DECIMAL(9,6), p_session_token UUID
) RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = custody, identity, pg_temp AS $$
DECLARE
    v_principal RECORD; v_barcode RECORD; v_range RECORD; v_scan RECORD;
    v_result JSONB; v_order_status TEXT;
BEGIN
    SELECT * INTO v_principal FROM identity.verify_session(p_session_token);
    IF NOT FOUND THEN RAISE EXCEPTION 'invalid_session'; END IF;
    IF NOT (platform.value('app.bind_clients') ? v_principal.app_client_id) THEN
        RAISE EXCEPTION 'wrong_audience';
    END IF;

    IF p_serial IS NULL OR length(p_serial) <> 10 OR p_serial !~ '^[0-9]{10}$' THEN
        RAISE EXCEPTION 'invalid_barcode_format';
    END IF;
    IF NOT custody.validate_luhn(p_serial) THEN RAISE EXCEPTION 'invalid_barcode_luhn'; END IF;

    SELECT * INTO v_scan FROM custody.scan_results WHERE scan_request_id = p_scan_request_id;
    IF FOUND THEN
        IF v_scan.barcode_serial = p_serial AND v_scan.order_item_id = p_order_item_id
           AND v_scan.actor_user_id = v_principal.user_id THEN
            RETURN v_scan.result || jsonb_build_object('replay', TRUE);
        END IF;
        RAISE EXCEPTION 'scan_request_conflict';
    END IF;

    SELECT * INTO v_barcode FROM custody.barcodes WHERE serial_number = p_serial FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'barcode_not_found'; END IF;

    IF v_barcode.range_id IS NOT NULL THEN
        SELECT * INTO v_range FROM custody.barcode_ranges WHERE id = v_barcode.range_id;
        IF FOUND AND v_range.lost_at IS NOT NULL THEN RAISE EXCEPTION 'barcode_range_lost'; END IF;
    END IF;

    IF v_barcode.status = 'LOST'  THEN RAISE EXCEPTION 'barcode_lost'; END IF;
    IF v_barcode.status = 'VOIDED' THEN RAISE EXCEPTION 'barcode_voided'; END IF;
    IF v_barcode.status = 'BOUND'  THEN RAISE EXCEPTION 'barcode_already_bound_conflict'; END IF;

    -- NEW: only paid/active orders enter custody
    SELECT o.status INTO v_order_status
    FROM custody.order_items oi JOIN custody.orders o ON o.id = oi.order_id
    WHERE oi.id = p_order_item_id;
    IF NOT FOUND THEN RAISE EXCEPTION 'piece_not_found'; END IF;
    IF v_order_status <> 'BOOKED' THEN RAISE EXCEPTION 'order_not_bindable'; END IF;

    IF v_barcode.status = 'RESERVED' THEN
        IF v_barcode.order_item_id IS DISTINCT FROM p_order_item_id THEN
            RAISE EXCEPTION 'barcode_reserved_for_other_piece';
        END IF;
        IF v_barcode.assigned_to_user_id IS NOT NULL AND v_barcode.assigned_to_user_id <> v_principal.user_id THEN
            RAISE EXCEPTION 'barcode_reserved_by_other';
        END IF;
    ELSIF v_barcode.status = 'AVAILABLE' THEN
        IF v_barcode.assigned_to_user_id IS NOT NULL AND v_barcode.assigned_to_user_id <> v_principal.user_id THEN
            RAISE EXCEPTION 'barcode_belongs_to_assigned_roll';
        END IF;
    END IF;

    IF EXISTS (SELECT 1 FROM custody.barcodes
               WHERE order_item_id = p_order_item_id AND status IN ('RESERVED','BOUND')
                 AND serial_number <> p_serial) THEN
        RAISE EXCEPTION 'piece_already_bound_conflict';
    END IF;

    IF NOT EXISTS (SELECT 1 FROM custody.dispatch_assignments
                   WHERE order_item_id = p_order_item_id AND assigned_user_id = v_principal.user_id
                     AND status = 'ACTIVE' AND assigned_at <= NOW()
                     AND (completed_at IS NULL OR completed_at > NOW())) THEN
        RAISE EXCEPTION 'actor_not_assigned';
    END IF;

    v_result := jsonb_build_object(
        'barcode_serial', p_serial, 'order_item_id', p_order_item_id,
        'bound_by_user_id', v_principal.user_id, 'bound_at', NOW(), 'status', 'BOUND');

    BEGIN
        INSERT INTO custody.scan_results
            (scan_request_id, operation, barcode_serial, order_item_id, actor_user_id, result)
        VALUES (p_scan_request_id, 'BIND', p_serial, p_order_item_id, v_principal.user_id, v_result);
    EXCEPTION WHEN unique_violation THEN
        SELECT * INTO v_scan FROM custody.scan_results WHERE scan_request_id = p_scan_request_id;
        IF v_scan.barcode_serial = p_serial AND v_scan.order_item_id = p_order_item_id
           AND v_scan.actor_user_id = v_principal.user_id THEN
            RETURN v_scan.result || jsonb_build_object('replay', TRUE);
        END IF;
        RAISE EXCEPTION 'scan_request_conflict';
    END;

    UPDATE custody.barcodes
    SET order_item_id = p_order_item_id, status = 'BOUND',
        bound_scan_request_id = p_scan_request_id, bound_at = NOW(),
        bound_by_user_id = v_principal.user_id, bound_device_id = p_device_id
    WHERE serial_number = p_serial;

    INSERT INTO custody.custody_events
        (order_item_id, event_type, actor_user_id, device_event_id,
         location_lat, location_lng, occurred_at, metadata)
    VALUES
        (p_order_item_id, 'SCAN_BIND', v_principal.user_id, p_scan_request_id,
         p_lat, p_lng, NOW(), jsonb_build_object('barcode_serial', p_serial, 'device_id', p_device_id));

    RETURN v_result || jsonb_build_object('replay', FALSE);
END;
$$;

RESET ROLE;
