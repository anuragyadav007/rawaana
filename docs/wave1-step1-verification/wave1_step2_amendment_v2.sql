\set ON_ERROR_STOP on
-- ============================================================
-- STEP 2 AMENDMENT v2 — fixes:
--   (1) KMS boundary (no session-GUC key) + constant-time HMAC compare
--   (2) booking priced validation derived from ACTUAL pieces
--   (3) expiry TTL + provider-capture guard; adds webhook/refund paths
-- Applies after wave1_step2_migration.sql. Run as superuser.
-- ============================================================

-- ---------- (1a) KMS boundary ----------
-- identity.kms_decrypt is the single KMS integration point. In production its
-- body delegates to AWS KMS / GCP KMS / Vault transit and this relation does
-- not exist. For CI, the key-encryption-key lives in a relation readable ONLY
-- by owner_identity (no grants to any runtime role), replacing the session GUC.
SET ROLE owner_identity;
CREATE TABLE IF NOT EXISTS identity.kms_secrets (
    secret_id TEXT PRIMARY KEY,
    key_material TEXT NOT NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
RESET ROLE;
REVOKE ALL ON identity.kms_secrets FROM PUBLIC;

CREATE OR REPLACE FUNCTION identity.kms_decrypt(p_ciphertext BYTEA) RETURNS TEXT
LANGUAGE plpgsql SECURITY DEFINER SET search_path = identity, pg_temp AS $$
DECLARE v_key TEXT;
BEGIN
    SELECT key_material INTO v_key
    FROM identity.kms_secrets WHERE secret_id = 'merchant_api_kek';
    IF v_key IS NULL THEN RAISE EXCEPTION 'kms_key_not_configured'; END IF;
    RETURN public.pgp_sym_decrypt(p_ciphertext, v_key);
END;
$$;

-- ---------- (1b) Constant-time comparison (no content-dependent early exit) ----------
SET ROLE owner_identity;
CREATE OR REPLACE FUNCTION identity.constant_time_equals(a BYTEA, b BYTEA) RETURNS BOOLEAN
LANGUAGE plpgsql IMMUTABLE SET search_path = identity, pg_temp AS $$
DECLARE v_diff INT := 0; v_len INT; i INT;
BEGIN
    IF a IS NULL OR b IS NULL THEN RETURN FALSE; END IF;
    -- HMAC-SHA256 output length is public knowledge (32 bytes), so this check leaks nothing secret.
    IF length(a) <> length(b) THEN RETURN FALSE; END IF;
    v_len := length(a);
    FOR i IN 0..v_len-1 LOOP
        v_diff := v_diff | (get_byte(a, i) # get_byte(b, i));
    END LOOP;
    RETURN v_diff = 0;
END;
$$;
RESET ROLE;

-- ---------- (1c) authenticate_merchant_api: byte-level constant-time verify ----------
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

    IF abs(extract(epoch from (NOW() - p_timestamp::timestamptz))) > 300 THEN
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
         'merchant-api', NOW() + INTERVAL '15 minutes', 'MERCHANT_API');

    session_token := v_token;
    merchant_user_id := v_key.merchant_user_id;
    RETURN NEXT;
END;
$$;
RESET ROLE;

-- ---------- (2) Booking priced validation from ACTUAL pieces ----------
ALTER TABLE order_billing.quotes
    ADD COLUMN IF NOT EXISTS chargeable_weight_minor BIGINT NOT NULL DEFAULT 0;

SET ROLE owner_order;
CREATE OR REPLACE FUNCTION order_billing.priced_fingerprint(
    p_origin_country CHAR(2), p_destination_country CHAR(2),
    p_origin_postal VARCHAR(20), p_destination_postal VARCHAR(20),
    p_service_mode VARCHAR(20), p_currency_code CHAR(3),
    p_rule_version INT, p_chargeable_weight_minor BIGINT
) RETURNS VARCHAR(64)
LANGUAGE plpgsql IMMUTABLE SET search_path = order_billing, pg_temp AS $$
BEGIN
    RETURN encode(sha256((jsonb_build_object(
        'origin_country', p_origin_country,
        'destination_country', p_destination_country,
        'origin_postal', COALESCE(p_origin_postal,''),
        'destination_postal', COALESCE(p_destination_postal,''),
        'service_mode', p_service_mode,
        'currency_code', p_currency_code,
        'rule_version', p_rule_version,
        'chargeable_weight_minor', p_chargeable_weight_minor
    ))::text::bytea), 'hex');
END;
$$;
RESET ROLE;

-- compose_booking: priced fingerprint now derived from quote fields + actual
-- piece chargeable weight. The client supplies no trusted priced blob.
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
                      * COALESCE((v_w_elem.piece->'dims_cm'->>'h')::numeric,0) / 5000.0) * 1000;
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
    v_waybill := 'RW-' || lpad(nextval('order_billing.waybill_seq')::text, 6, '0');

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
                v_label := 'https://labels.rawaana.in/v1/' || (v_alloc->>'barcode_serial');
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
        VALUES (v_intent_id, v_order_id, 'RAZORPAY', 'REQUIRES_ACTION',
                v_quote.amount_minor, v_quote.currency_code, NOW() + INTERVAL '15 minutes');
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

-- ---------- (3a) Provider event dedupe + TTL column ----------
ALTER TABLE order_billing.payment_intents ADD COLUMN IF NOT EXISTS expires_at TIMESTAMPTZ;

SET ROLE owner_order;
CREATE TABLE IF NOT EXISTS order_billing.provider_payment_events (
    provider_event_id TEXT PRIMARY KEY,
    order_id UUID NOT NULL REFERENCES custody.orders(id),
    captured BOOLEAN NOT NULL,
    received_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
RESET ROLE;

-- ---------- (3b) Webhook confirmation (idempotent PENDING -> BOOKED) ----------
SET ROLE owner_order;
CREATE OR REPLACE FUNCTION order_billing.confirm_external_payment(
    p_order_id UUID, p_provider_event_id TEXT, p_captured BOOLEAN
) RETURNS TEXT
LANGUAGE plpgsql SECURITY DEFINER SET search_path = order_billing, pg_temp AS $$
DECLARE v_order RECORD; v_inserted INT;
BEGIN
    INSERT INTO order_billing.provider_payment_events (provider_event_id, order_id, captured)
    VALUES (p_provider_event_id, p_order_id, p_captured)
    ON CONFLICT (provider_event_id) DO NOTHING;
    GET DIAGNOSTICS v_inserted = ROW_COUNT;
    IF v_inserted = 0 THEN RETURN 'DUPLICATE_EVENT'; END IF;

    IF NOT p_captured THEN
        UPDATE order_billing.payment_intents SET status='FAILED', updated_at=NOW()
        WHERE order_id = p_order_id AND status IN ('REQUIRES_ACTION','REQUIRES_CAPTURE');
        RETURN 'PAYMENT_FAILED';
    END IF;

    SELECT id, status INTO v_order FROM custody.orders WHERE id = p_order_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'order_not_found'; END IF;
    IF v_order.status <> 'PENDING_PAYMENT' THEN RETURN 'ALREADY_SETTLED'; END IF;

    UPDATE order_billing.payment_intents SET status='CAPTURED', updated_at=NOW() WHERE order_id = p_order_id;
    UPDATE custody.orders SET status='BOOKED' WHERE id = p_order_id;
    UPDATE custody.barcodes SET label_issued_at = NOW()
    WHERE order_item_id IN (SELECT id FROM custody.order_items WHERE order_id = p_order_id)
      AND status = 'RESERVED';
    RETURN 'CONFIRMED';
END;
$$;
RESET ROLE;

-- ---------- (3c) Expiry with TTL + provider-capture guards ----------
SET ROLE owner_order;
CREATE OR REPLACE FUNCTION order_billing.expire_pending_booking(p_order_id UUID) RETURNS VOID
LANGUAGE plpgsql SECURITY DEFINER SET search_path = order_billing, pg_temp AS $$
DECLARE v_order RECORD; v_intent RECORD; v_piece RECORD;
BEGIN
    SELECT id, status INTO v_order FROM custody.orders WHERE id = p_order_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'order_not_found'; END IF;
    SELECT id, status, expires_at INTO v_intent
    FROM order_billing.payment_intents WHERE order_id = p_order_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'intent_not_found'; END IF;

    -- Never expire a captured payment
    IF v_intent.status = 'CAPTURED' THEN RAISE EXCEPTION 'intent_captured_cannot_expire'; END IF;
    IF v_order.status <> 'PENDING_PAYMENT' THEN RAISE EXCEPTION 'order_not_pending'; END IF;
    -- Never expire before the payment window has elapsed
    IF v_intent.expires_at IS NULL OR v_intent.expires_at > NOW() THEN
        RAISE EXCEPTION 'ttl_not_elapsed';
    END IF;

    FOR v_piece IN SELECT id FROM custody.order_items WHERE order_id = p_order_id LOOP
        UPDATE custody.barcodes SET
            status = CASE WHEN label_issued_at IS NULL THEN 'AVAILABLE' ELSE 'VOIDED' END,
            order_item_id = CASE WHEN label_issued_at IS NULL THEN NULL ELSE order_item_id END
        WHERE order_item_id = v_piece.id AND status = 'RESERVED';
        UPDATE custody.allocation_results SET status = 'EXPIRED'
        WHERE order_item_id = v_piece.id AND status = 'ACTIVE';
    END LOOP;

    UPDATE order_billing.payment_intents SET status='EXPIRED', updated_at=NOW()
    WHERE order_id = p_order_id AND status IN ('REQUIRES_ACTION','REQUIRES_CAPTURE');
    UPDATE custody.orders SET status='EXPIRED' WHERE id = p_order_id;
END;
$$;
RESET ROLE;

-- ---------- (3d) Wallet credit (top-up) + refund paths ----------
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
        '00000000-0000-0000-0000-00000000e002',     -- DR cash/settlement asset
        v_wallet.ledger_account_id,                  -- CR wallet liability
        p_amount_minor, p_reference_type, p_reference_id, p_description);
    IF v_outcome = 'REPLAY' THEN RETURN 'REPLAY'; END IF;

    UPDATE finance.merchant_wallets
    SET balance_minor = balance_minor + p_amount_minor, version = version + 1, updated_at = NOW()
    WHERE merchant_id = p_merchant_id;
    RETURN 'CREDITED';
END;
$$;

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
        '00000000-0000-0000-0000-00000000e001',     -- DR revenue (reverse)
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

SET ROLE owner_order;
CREATE OR REPLACE FUNCTION order_billing.refund_booking(
    p_order_id UUID, p_merchant_session UUID
) RETURNS TEXT
LANGUAGE plpgsql SECURITY DEFINER SET search_path = order_billing, pg_temp AS $$
DECLARE
    v_principal RECORD; v_order RECORD;
    v_refund_txn UUID; v_outcome TEXT;
BEGIN
    SELECT * INTO v_principal FROM identity.verify_session_scoped(p_merchant_session);
    IF NOT FOUND THEN RAISE EXCEPTION 'invalid_session'; END IF;
    IF v_principal.auth_method <> 'MERCHANT_API' THEN RAISE EXCEPTION 'wrong_auth_method'; END IF;

    SELECT id, status, merchant_business_id, accepted_amount_minor INTO v_order
    FROM custody.orders WHERE id = p_order_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'order_not_found'; END IF;
    IF v_order.merchant_business_id <> v_principal.user_id THEN RAISE EXCEPTION 'order_not_owned'; END IF;
    IF v_order.status = 'REFUNDED' THEN RETURN 'REPLAY'; END IF;
    IF v_order.status <> 'BOOKED' THEN RAISE EXCEPTION 'order_not_refundable'; END IF;

    -- Deterministic refund transaction id => idempotent
    v_refund_txn := public.uuid_generate_v5(order_billing.booking_ns(), 'refund:' || p_order_id::text);
    v_outcome := finance.refund_wallet_payment_internal(
        v_principal.user_id, v_order.accepted_amount_minor, v_refund_txn,
        'REFUND', p_order_id, 'Refund for cancelled booking');

    UPDATE custody.barcodes SET status='VOIDED'
    WHERE order_item_id IN (SELECT id FROM custody.order_items WHERE order_id = p_order_id)
      AND status IN ('RESERVED','BOUND');
    UPDATE custody.orders SET status='REFUNDED' WHERE id = p_order_id;
    RETURN v_outcome;
END;
$$;
RESET ROLE;

-- ---------- GRANTS ----------
GRANT EXECUTE ON FUNCTION order_billing.priced_fingerprint(CHAR(2),CHAR(2),VARCHAR(20),VARCHAR(20),VARCHAR(20),CHAR(3),INT,BIGINT) TO svc_order, owner_order;
GRANT EXECUTE ON FUNCTION order_billing.confirm_external_payment(UUID,TEXT,BOOLEAN) TO svc_order;
GRANT EXECUTE ON FUNCTION order_billing.refund_booking(UUID,UUID) TO svc_order;
GRANT EXECUTE ON FUNCTION finance.refund_wallet_payment_internal(UUID,BIGINT,UUID,VARCHAR,UUID,TEXT) TO owner_order;
-- Top-ups are finance-controlled. The order runtime has no path to mint wallet funds.
REVOKE EXECUTE ON FUNCTION finance.credit_wallet_internal(UUID,BIGINT,UUID,VARCHAR,UUID,TEXT) FROM PUBLIC, svc_order;

SELECT 'wave1_step2 amendment v2 complete' AS status;
