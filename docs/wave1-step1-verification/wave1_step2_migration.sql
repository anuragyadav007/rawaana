\set ON_ERROR_STOP on
-- ============================================================
-- RAWAANA WAVE 1 STEP 2 — MIGRATION (B-series)
-- Applies after: wave1_step1_canonical.sql,
--                wave1_step1_amendment_v3_4.sql,
--                wave1_step1_amendment_v3_6.sql
-- Run as superuser. Step 1 N-case behavior is preserved
-- (wrappers keep external contracts; verify_session gains an
-- INTERACTIVE-only filter and uses public.digest).
-- ============================================================

CREATE EXTENSION IF NOT EXISTS "uuid-ossp";

-- ============================================================
-- 1. ROLES / SCHEMA
-- ============================================================
CREATE ROLE owner_order NOLOGIN;
CREATE ROLE svc_order   LOGIN PASSWORD 'CHANGE_ME_order';
CREATE ROLE svc_gateway LOGIN PASSWORD 'CHANGE_ME_gateway';

CREATE SCHEMA order_billing;
ALTER SCHEMA order_billing OWNER TO owner_order;

ALTER DEFAULT PRIVILEGES FOR ROLE owner_order IN SCHEMA order_billing
    REVOKE EXECUTE ON FUNCTIONS FROM PUBLIC;

GRANT USAGE ON SCHEMA order_billing TO svc_order, owner_order;
GRANT USAGE ON SCHEMA identity, custody, finance TO owner_order;

-- ============================================================
-- 2. BACKWARD-COMPATIBLE TABLE ALTERS
-- ============================================================
-- Session auth_method scope (defaults keep Step 1 sessions INTERACTIVE)
ALTER TABLE identity.active_sessions
    ADD COLUMN IF NOT EXISTS auth_method VARCHAR(20) NOT NULL DEFAULT 'INTERACTIVE'
    CHECK (auth_method IN ('INTERACTIVE','MERCHANT_API'));

-- Allocation lifecycle (ACTIVE / EXPIRED)
ALTER TABLE custody.allocation_results
    ADD COLUMN IF NOT EXISTS status VARCHAR(20) NOT NULL DEFAULT 'ACTIVE'
    CHECK (status IN ('ACTIVE','EXPIRED'));

-- Barcode label lifecycle + VOIDED terminal state
ALTER TABLE custody.barcodes ADD COLUMN IF NOT EXISTS label_issued_at TIMESTAMPTZ;
ALTER TABLE custody.barcodes DROP CONSTRAINT IF EXISTS barcodes_status_check;
ALTER TABLE custody.barcodes ADD CONSTRAINT barcodes_status_check
    CHECK (status IN ('AVAILABLE','RESERVED','BOUND','LOST','VOIDED'));

-- Cross-schema FK privileges needed before new tables are created
GRANT REFERENCES ON identity.users TO owner_finance, owner_order;
GRANT REFERENCES ON custody.orders TO owner_order;

-- ============================================================
-- 3. ORDER_BILLING TABLES
-- ============================================================
SET ROLE owner_order;

CREATE TABLE order_billing.quotes (
    quote_id UUID PRIMARY KEY,
    merchant_id UUID NOT NULL REFERENCES identity.users(id),
    priced_fingerprint VARCHAR(64) NOT NULL,     -- priced fields ONLY
    amount_minor BIGINT NOT NULL CHECK (amount_minor > 0),
    currency_code CHAR(3) NOT NULL,
    rule_version INT NOT NULL,
    origin_country CHAR(2) NOT NULL,
    destination_country CHAR(2) NOT NULL,
    origin_postal VARCHAR(20),
    destination_postal VARCHAR(20),
    service_mode VARCHAR(20) NOT NULL,
    expires_at TIMESTAMPTZ NOT NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE order_billing.booking_claims (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    merchant_id UUID NOT NULL REFERENCES identity.users(id),
    idempotency_key TEXT NOT NULL,
    request_fingerprint VARCHAR(64) NOT NULL,    -- FULL booking request
    status VARCHAR(20) NOT NULL DEFAULT 'PROCESSING'
        CHECK (status IN ('PROCESSING','COMPLETED')),
    order_id UUID,
    response JSONB,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    UNIQUE (merchant_id, idempotency_key)        -- key scoped per merchant
);

CREATE TABLE order_billing.payment_intents (
    id UUID PRIMARY KEY,
    order_id UUID NOT NULL REFERENCES custody.orders(id),
    provider VARCHAR(20) NOT NULL,
    status VARCHAR(20) NOT NULL CHECK (status IN
        ('REQUIRES_ACTION','REQUIRES_CAPTURE','CAPTURED','FAILED','EXPIRED')),
    amount_minor BIGINT NOT NULL,
    currency_code CHAR(3) NOT NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE order_billing.outbox (
    id BIGSERIAL PRIMARY KEY,
    topic TEXT NOT NULL,
    payload JSONB NOT NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    processed_at TIMESTAMPTZ
);

CREATE SEQUENCE order_billing.waybill_seq START WITH 1001;

-- Fixed namespace for deterministic per-piece allocation IDs
CREATE FUNCTION order_billing.booking_ns() RETURNS UUID
LANGUAGE sql IMMUTABLE SET search_path = pg_temp AS $$
    SELECT '7f3a9c2e-58d1-4b6a-9e4f-2c8b1d5a6f03'::uuid;
$$;

RESET ROLE;

-- ============================================================
-- 4. IDENTITY: session scope + merchant API authentication
-- ============================================================
SET ROLE owner_identity;

CREATE TABLE identity.merchant_api_keys (
    key_id TEXT PRIMARY KEY,
    merchant_user_id UUID NOT NULL REFERENCES identity.users(id),
    key_secret_encrypted BYTEA NOT NULL,   -- KMS/pgcrypto envelope; decrypted only inside Identity
    key_secret_digest BYTEA NOT NULL,      -- SHA-256(secret); audit/fast identity only
    status VARCHAR(20) NOT NULL DEFAULT 'ACTIVE' CHECK (status IN ('ACTIVE','REVOKED')),
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    expires_at TIMESTAMPTZ,
    revoked_at TIMESTAMPTZ
);

CREATE TABLE identity.merchant_nonces (
    key_id TEXT NOT NULL,
    nonce TEXT NOT NULL,
    seen_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    PRIMARY KEY (key_id, nonce)   -- purge job sweeps rows older than the replay window
);

-- Step 1 verifier becomes INTERACTIVE-only (signature unchanged; qualified digest).
CREATE OR REPLACE FUNCTION identity.verify_session(p_token UUID)
RETURNS TABLE (user_id UUID, app_client_id VARCHAR(50), expires_at TIMESTAMPTZ)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = identity, pg_temp AS $$
BEGIN
    RETURN QUERY
    SELECT s.user_id, s.app_client_id, s.expires_at
    FROM identity.active_sessions s
    WHERE s.id_digest = public.digest(p_token::text, 'sha256')
      AND s.revoked_at IS NULL
      AND s.expires_at > NOW()
      AND s.auth_method = 'INTERACTIVE';
END;
$$;

-- Scoped verifier for callers that must branch on auth_method (composer only).
CREATE FUNCTION identity.verify_session_scoped(p_token UUID)
RETURNS TABLE (user_id UUID, app_client_id VARCHAR(50), auth_method VARCHAR(20), expires_at TIMESTAMPTZ)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = identity, pg_temp AS $$
BEGIN
    RETURN QUERY
    SELECT s.user_id, s.app_client_id, s.auth_method, s.expires_at
    FROM identity.active_sessions s
    WHERE s.id_digest = public.digest(p_token::text, 'sha256')
      AND s.revoked_at IS NULL
      AND s.expires_at > NOW();
END;
$$;

-- KMS boundary. In production the key comes from the platform KMS via the
-- Identity service's session bootstrap; the CI harness uses a test value.
CREATE FUNCTION identity.kms_decrypt(p_ciphertext BYTEA) RETURNS TEXT
LANGUAGE plpgsql SECURITY DEFINER SET search_path = identity, pg_temp AS $$
DECLARE v_key TEXT;
BEGIN
    v_key := current_setting('rawaana.kms_key', true);
    IF v_key IS NULL OR v_key = '' THEN RAISE EXCEPTION 'kms_key_not_configured'; END IF;
    RETURN public.pgp_sym_decrypt(p_ciphertext, v_key);
END;
$$;

-- Single gateway-facing operation: verify HMAC, claim nonce, issue scoped session.
-- The signing secret never leaves the Identity schema. The gateway role gets
-- EXECUTE on this function ONLY (no table grants, no separate exchange function).
CREATE FUNCTION identity.authenticate_merchant_api(
    p_key_id TEXT,
    p_method TEXT,
    p_canonical_path TEXT,     -- path + sorted query string, URL-encoded
    p_timestamp TEXT,          -- exact string the gateway signed
    p_nonce TEXT,
    p_body_sha256 TEXT,
    p_signature TEXT           -- hex HMAC-SHA256
) RETURNS TABLE (session_token UUID, merchant_user_id UUID)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = identity, pg_temp AS $$
DECLARE
    v_key RECORD; v_user RECORD;
    v_secret TEXT; v_canonical TEXT; v_expected TEXT;
    v_token UUID := gen_random_uuid();
BEGIN
    IF p_key_id IS NULL OR p_method IS NULL OR p_canonical_path IS NULL
       OR p_timestamp IS NULL OR p_nonce IS NULL OR p_body_sha256 IS NULL
       OR p_signature IS NULL THEN
        RAISE EXCEPTION 'auth_params_required';
    END IF;

    -- 1. Freshness window (bounds replay)
    IF abs(extract(epoch from (NOW() - p_timestamp::timestamptz))) > 300 THEN
        RAISE EXCEPTION 'stale_timestamp';
    END IF;

    -- 2. Key lookup
    SELECT k.merchant_user_id, k.key_secret_encrypted INTO v_key
    FROM identity.merchant_api_keys k
    WHERE k.key_id = p_key_id AND k.status = 'ACTIVE'
      AND (k.expires_at IS NULL OR k.expires_at > NOW())
      AND k.revoked_at IS NULL;
    IF NOT FOUND THEN RAISE EXCEPTION 'invalid_api_key'; END IF;

    -- 3. Atomic nonce claim
    BEGIN
        INSERT INTO identity.merchant_nonces (key_id, nonce, seen_at)
        VALUES (p_key_id, p_nonce, NOW());
    EXCEPTION WHEN unique_violation THEN
        RAISE EXCEPTION 'replay_detected';
    END;

    -- 4. Decrypt-and-verify inside Identity
    v_secret := identity.kms_decrypt(v_key.key_secret_encrypted);
    v_canonical := p_method || E'\n' || p_canonical_path || E'\n' || p_timestamp
                || E'\n' || p_nonce || E'\n' || p_body_sha256;
    v_expected := encode(public.hmac(v_canonical::bytea, v_secret::bytea, 'sha256'), 'hex');
    IF v_expected IS DISTINCT FROM p_signature THEN
        RAISE EXCEPTION 'invalid_signature';
    END IF;

    -- 5. Issue session in the key owner's OWN app partition, scoped MERCHANT_API
    SELECT u.app_client_id, u.status INTO v_user
    FROM identity.users u WHERE u.id = v_key.merchant_user_id;
    IF NOT FOUND OR v_user.status <> 'ACTIVE' THEN RAISE EXCEPTION 'account_not_active'; END IF;

    INSERT INTO identity.active_sessions
        (id_digest, user_id, app_client_id, device_id, expires_at, auth_method)
    VALUES
        (public.digest(v_token::text, 'sha256'), v_key.merchant_user_id, v_user.app_client_id,
         'merchant-api', NOW() + INTERVAL '15 minutes', 'MERCHANT_API');

    session_token := v_token;
    merchant_user_id := v_key.merchant_user_id;
    RETURN NEXT;
END;
$$;

RESET ROLE;

-- ============================================================
-- 5. CUSTODY: internal allocator + wrapper + bind BOOKED gate
-- ============================================================
SET ROLE owner_custody;

-- Internal allocation core: no session/audience; idempotent + expiry-aware.
CREATE FUNCTION custody.allocate_barcode_internal(
    p_order_item_id UUID,
    p_alloc_request_id UUID,
    p_actor_user_id UUID
) RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = custody, pg_temp AS $$
DECLARE
    v_existing RECORD;
    v_base BIGINT; v_9 TEXT; v_digit INT; v_serial TEXT;
    v_result JSONB;
BEGIN
    IF p_order_item_id IS NULL OR p_alloc_request_id IS NULL OR p_actor_user_id IS NULL THEN
        RAISE EXCEPTION 'alloc_params_required';
    END IF;

    -- Namespace check: EXPIRED allocations never return a stale serial
    SELECT * INTO v_existing FROM custody.allocation_results WHERE alloc_request_id = p_alloc_request_id;
    IF FOUND THEN
        IF v_existing.status = 'EXPIRED' THEN RAISE EXCEPTION 'allocation_expired'; END IF;
        IF v_existing.order_item_id = p_order_item_id AND v_existing.actor_user_id = p_actor_user_id THEN
            RETURN v_existing.result || jsonb_build_object('replay', TRUE);
        END IF;
        RAISE EXCEPTION 'alloc_request_conflict';
    END IF;

    PERFORM 1 FROM custody.order_items WHERE id = p_order_item_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'piece_not_found'; END IF;
    SELECT * INTO v_existing FROM custody.allocation_results WHERE alloc_request_id = p_alloc_request_id;
    IF FOUND THEN
        IF v_existing.status = 'EXPIRED' THEN RAISE EXCEPTION 'allocation_expired'; END IF;
        IF v_existing.order_item_id = p_order_item_id AND v_existing.actor_user_id = p_actor_user_id THEN
            RETURN v_existing.result || jsonb_build_object('replay', TRUE);
        END IF;
        RAISE EXCEPTION 'alloc_request_conflict';
    END IF;
    IF EXISTS (SELECT 1 FROM custody.barcodes
               WHERE order_item_id = p_order_item_id AND status IN ('RESERVED','BOUND')) THEN
        RAISE EXCEPTION 'piece_already_has_active_barcode';
    END IF;

    v_base := nextval('custody.barcode_ondemand_seq');
    v_9 := lpad(v_base::text, 9, '0');
    v_digit := custody.luhn_check_digit(v_9);
    v_serial := v_9 || v_digit::text;

    v_result := jsonb_build_object(
        'barcode_serial', v_serial, 'order_item_id', p_order_item_id,
        'allocated_by_user_id', p_actor_user_id, 'allocated_at', NOW(), 'status', 'RESERVED');

    BEGIN
        INSERT INTO custody.barcodes (serial_number, check_digit, order_item_id, status, source_type)
        VALUES (v_serial, v_digit, p_order_item_id, 'RESERVED', 'ON_DEMAND');

        INSERT INTO custody.allocation_results
            (alloc_request_id, order_item_id, actor_user_id, barcode_serial, result, status)
        VALUES
            (p_alloc_request_id, p_order_item_id, p_actor_user_id, v_serial, v_result, 'ACTIVE');
    EXCEPTION WHEN unique_violation THEN
        SELECT * INTO v_existing FROM custody.allocation_results WHERE alloc_request_id = p_alloc_request_id;
        IF FOUND AND v_existing.status = 'EXPIRED' THEN RAISE EXCEPTION 'allocation_expired'; END IF;
        IF FOUND AND v_existing.order_item_id = p_order_item_id AND v_existing.actor_user_id = p_actor_user_id THEN
            RETURN v_existing.result || jsonb_build_object('replay', TRUE);
        END IF;
        IF FOUND THEN RAISE EXCEPTION 'alloc_request_conflict'; END IF;
        RAISE EXCEPTION 'piece_already_has_active_barcode';
    END;

    RETURN v_result || jsonb_build_object('replay', FALSE);
END;
$$;

-- Public wrapper: identical Step 1 contract (session + audience), now delegating.
CREATE OR REPLACE FUNCTION custody.allocate_barcode(
    p_order_item_id UUID, p_alloc_request_id UUID, p_session_token UUID
) RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = custody, identity, pg_temp AS $$
DECLARE v_principal RECORD;
BEGIN
    SELECT * INTO v_principal FROM identity.verify_session(p_session_token);
    IF NOT FOUND THEN RAISE EXCEPTION 'invalid_session'; END IF;
    IF v_principal.app_client_id NOT IN ('RAWAANA_CUSTOMER','RAWAANA_HUB','RAWAANA_FRANCHISE','RAWAANA_ADMIN') THEN
        RAISE EXCEPTION 'wrong_audience';
    END IF;
    RETURN custody.allocate_barcode_internal(p_order_item_id, p_alloc_request_id, v_principal.user_id);
END;
$$;

-- bind_barcode gains the explicit order-state gate (Step 1 logic preserved).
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
    IF v_principal.app_client_id NOT IN ('RAWAANA_RIDER','RAWAANA_HUB','RAWAANA_FRANCHISE') THEN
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

-- ============================================================
-- 6. FINANCE: internal journal core, wallets, capture
-- ============================================================
SET ROLE owner_finance;

CREATE FUNCTION finance.post_journal_internal(
    p_transaction_id UUID, p_debit_account_id UUID, p_credit_account_id UUID,
    p_amount_minor BIGINT, p_reference_type VARCHAR(50), p_reference_id UUID, p_description TEXT
) RETURNS TEXT   -- 'POSTED' | 'REPLAY'
LANGUAGE plpgsql SECURITY DEFINER SET search_path = finance, pg_temp AS $$
DECLARE
    v_fp VARCHAR(64); v_existing VARCHAR(64); v_inserted INT;
    v_dcur CHAR(3); v_ccur CHAR(3);
BEGIN
    IF p_transaction_id IS NULL THEN RAISE EXCEPTION 'transaction_id_required'; END IF;
    IF p_amount_minor IS NULL OR p_amount_minor <= 0 THEN RAISE EXCEPTION 'amount_must_be_positive'; END IF;
    IF p_debit_account_id IS NULL OR p_credit_account_id IS NULL THEN RAISE EXCEPTION 'account_ids_required'; END IF;
    IF p_debit_account_id = p_credit_account_id THEN RAISE EXCEPTION 'debit_credit_must_differ'; END IF;

    v_fp := encode(sha256((jsonb_build_object(
        'tid', p_transaction_id, 'debit', p_debit_account_id, 'credit', p_credit_account_id,
        'amount', p_amount_minor, 'ref_type', COALESCE(p_reference_type,''),
        'ref_id', COALESCE(p_reference_id::text,''), 'desc', COALESCE(p_description,'')
    ))::text::bytea), 'hex');

    INSERT INTO finance.ledger_journals (transaction_id, request_fingerprint, reference_type, reference_id, description)
    VALUES (p_transaction_id, v_fp, p_reference_type, p_reference_id, p_description)
    ON CONFLICT (transaction_id) DO NOTHING;
    GET DIAGNOSTICS v_inserted = ROW_COUNT;

    IF v_inserted = 0 THEN
        SELECT request_fingerprint INTO v_existing FROM finance.ledger_journals WHERE transaction_id = p_transaction_id;
        IF v_existing IS DISTINCT FROM v_fp THEN RAISE EXCEPTION 'idempotency_conflict'; END IF;
        RETURN 'REPLAY';
    END IF;

    SELECT currency_code INTO v_dcur FROM finance.ledger_accounts WHERE id = p_debit_account_id FOR SHARE;
    IF NOT FOUND THEN RAISE EXCEPTION 'debit_account_not_found'; END IF;
    SELECT currency_code INTO v_ccur FROM finance.ledger_accounts WHERE id = p_credit_account_id FOR SHARE;
    IF NOT FOUND THEN RAISE EXCEPTION 'credit_account_not_found'; END IF;
    IF v_dcur IS DISTINCT FROM v_ccur THEN RAISE EXCEPTION 'currency_mismatch'; END IF;

    INSERT INTO finance.ledger_entries (transaction_id, account_id, amount_minor)
    VALUES (p_transaction_id, p_debit_account_id,  p_amount_minor),
           (p_transaction_id, p_credit_account_id, -p_amount_minor);
    RETURN 'POSTED';
END;
$$;

-- Step 1 public posting: session-guarded wrapper, external contract unchanged.
CREATE OR REPLACE FUNCTION finance.post_ledger_transaction(
    p_transaction_id UUID, p_debit_account_id UUID, p_credit_account_id UUID, p_amount_minor BIGINT,
    p_reference_type VARCHAR, p_reference_id UUID, p_description TEXT, p_session_token UUID
) RETURNS VOID
LANGUAGE plpgsql SECURITY DEFINER SET search_path = finance, identity, pg_temp AS $$
DECLARE v_principal RECORD;
BEGIN
    SELECT * INTO v_principal FROM identity.verify_session(p_session_token);
    IF NOT FOUND THEN RAISE EXCEPTION 'invalid_session'; END IF;
    IF v_principal.app_client_id <> 'RAWAANA_ADMIN' THEN
        RAISE EXCEPTION 'unauthorized_posting_principal';
    END IF;
    PERFORM finance.post_journal_internal(p_transaction_id, p_debit_account_id, p_credit_account_id,
        p_amount_minor, p_reference_type, p_reference_id, p_description);
END;
$$;

CREATE TABLE finance.merchant_wallets (
    merchant_id UUID PRIMARY KEY REFERENCES identity.users(id),
    ledger_account_id UUID NOT NULL REFERENCES finance.ledger_accounts(id),
    currency_code CHAR(3) NOT NULL,
    balance_minor BIGINT NOT NULL DEFAULT 0 CHECK (balance_minor >= 0),
    version BIGINT NOT NULL DEFAULT 0,
    updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
-- LIABILITY, credit-normal. Invariant:
--   balance_minor = -SUM(ledger_entries.amount_minor WHERE account_id = ledger_account_id)

CREATE FUNCTION finance.capture_wallet_payment_internal(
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
        '00000000-0000-0000-0000-00000000e001',            -- seeded Booking Revenue account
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

INSERT INTO finance.ledger_accounts (id, name, type, currency_code) VALUES
 ('00000000-0000-0000-0000-00000000e001','Booking Revenue','REVENUE','INR'),
 ('00000000-0000-0000-0000-00000000e002','Cash Settlement','ASSET','INR')
ON CONFLICT DO NOTHING;

RESET ROLE;

-- ============================================================
-- 7. ORDER_BILLING: the single transaction owner
-- ============================================================
SET ROLE owner_order;

CREATE FUNCTION order_billing.compose_booking(
    p_merchant_session UUID,
    p_idempotency_key TEXT,
    p_quote_id UUID,
    p_request JSONB
) RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = order_billing, pg_temp AS $$
DECLARE
    v_principal RECORD; v_user RECORD; v_quote RECORD; v_claim RECORD; v_elem RECORD;
    v_merchant_id UUID;
    v_full_fp VARCHAR(64); v_priced_fp VARCHAR(64);
    v_inserted INT;
    v_order_id UUID := gen_random_uuid();
    v_waybill TEXT; v_order_status TEXT;
    v_txn_id UUID; v_intent_id UUID;
    v_piece_id UUID; v_alloc JSONB; v_label TEXT;
    v_pieces JSONB := '[]'::jsonb;
    v_response JSONB;
BEGIN
    -- 1. Merchant identity derived from the verified credential only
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

    -- 2. Input guards
    IF p_request->'receiver'->>'phone_e164' IS NULL THEN RAISE EXCEPTION 'receiver_phone_required'; END IF;
    IF p_request->'pieces' IS NULL OR jsonb_array_length(p_request->'pieces') = 0 THEN
        RAISE EXCEPTION 'pieces_required';
    END IF;
    IF p_request->>'payment_mode' NOT IN ('WALLET','EXTERNAL_GATEWAY') THEN
        RAISE EXCEPTION 'unsupported_payment_mode';
    END IF;

    -- 3. Full-request idempotency fingerprint + merchant-scoped claim.
    --    ON CONFLICT blocks until a competing transaction resolves, so an
    --    identical concurrent retry waits and then replays the stored result.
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

    -- 4. Quote validation under row lock: ownership, expiry, priced-fields match
    SELECT * INTO v_quote FROM order_billing.quotes WHERE quote_id = p_quote_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'quote_not_found'; END IF;
    IF v_quote.merchant_id <> v_merchant_id THEN RAISE EXCEPTION 'quote_not_owned'; END IF;
    IF v_quote.expires_at <= NOW() THEN RAISE EXCEPTION 'quote_expired'; END IF;
    v_priced_fp := encode(sha256((p_request->'priced')::text::bytea), 'hex');
    IF v_quote.priced_fingerprint IS DISTINCT FROM v_priced_fp THEN RAISE EXCEPTION 'quote_mismatch'; END IF;

    -- 5. Order + pieces + per-piece allocation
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
                -- Labels become visible only after payment
                UPDATE custody.barcodes SET label_issued_at = NOW()
                WHERE serial_number = v_alloc->>'barcode_serial';
                v_label := 'https://labels.rawaana.in/v1/' || (v_alloc->>'barcode_serial');
            END IF;
        END IF;

        v_pieces := v_pieces || jsonb_build_array(jsonb_build_object(
            'piece_id', v_piece_id,
            'piece_number', v_elem.idx::int,
            'barcode_serial', v_alloc->>'barcode_serial',
            'label_url', v_label));
    END LOOP;

    -- 6. Payment path split
    IF v_order_status = 'BOOKED' THEN
        v_txn_id := gen_random_uuid();
        PERFORM finance.capture_wallet_payment_internal(
            v_merchant_id, v_quote.amount_minor, v_txn_id,
            'BOOKING', v_order_id, 'Wallet capture for booking ' || v_waybill);
    ELSE
        v_intent_id := gen_random_uuid();
        INSERT INTO order_billing.payment_intents (id, order_id, provider, status, amount_minor, currency_code)
        VALUES (v_intent_id, v_order_id, 'RAZORPAY', 'REQUIRES_ACTION', v_quote.amount_minor, v_quote.currency_code);
        INSERT INTO order_billing.outbox (topic, payload)
        VALUES ('merchant.payment_intent.create', jsonb_build_object(
            'order_id', v_order_id, 'intent_id', v_intent_id,
            'amount_minor', v_quote.amount_minor, 'currency', v_quote.currency_code,
            'merchant_id', v_merchant_id));
    END IF;

    -- 7. Stored response completes the idempotency claim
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

CREATE FUNCTION order_billing.expire_pending_booking(p_order_id UUID) RETURNS VOID
LANGUAGE plpgsql SECURITY DEFINER SET search_path = order_billing, pg_temp AS $$
DECLARE
    v_order RECORD;
    v_piece RECORD;
BEGIN
    SELECT id, status INTO v_order FROM custody.orders WHERE id = p_order_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'order_not_found'; END IF;
    IF v_order.status <> 'PENDING_PAYMENT' THEN RAISE EXCEPTION 'order_not_pending'; END IF;

    FOR v_piece IN SELECT id FROM custody.order_items WHERE order_id = p_order_id LOOP
        -- No label ever left -> serial reusable; label issued -> terminal VOIDED
        UPDATE custody.barcodes SET
            status = CASE WHEN label_issued_at IS NULL THEN 'AVAILABLE' ELSE 'VOIDED' END,
            order_item_id = CASE WHEN label_issued_at IS NULL THEN NULL ELSE order_item_id END
        WHERE order_item_id = v_piece.id AND status = 'RESERVED';

        -- Atomic invalidation: stale allocation replays can never return this serial
        UPDATE custody.allocation_results SET status = 'EXPIRED'
        WHERE order_item_id = v_piece.id AND status = 'ACTIVE';
    END LOOP;

    UPDATE order_billing.payment_intents SET status = 'EXPIRED', updated_at = NOW()
    WHERE order_id = p_order_id AND status IN ('REQUIRES_ACTION','REQUIRES_CAPTURE');

    UPDATE custody.orders SET status = 'EXPIRED' WHERE id = p_order_id;
END;
$$;

RESET ROLE;

-- ============================================================
-- 8. GRANTS
-- ============================================================
GRANT SELECT ON identity.users TO owner_order;
GRANT INSERT, UPDATE, SELECT ON custody.orders, custody.order_items TO owner_order;
GRANT SELECT ON custody.barcodes, custody.allocation_results TO owner_order;
GRANT UPDATE (label_issued_at, status, order_item_id) ON custody.barcodes TO owner_order;
GRANT UPDATE (status) ON custody.allocation_results TO owner_order;
GRANT EXECUTE ON FUNCTION identity.verify_session_scoped(UUID) TO owner_order;
GRANT EXECUTE ON FUNCTION custody.allocate_barcode_internal(UUID, UUID, UUID) TO owner_order;
GRANT EXECUTE ON FUNCTION finance.capture_wallet_payment_internal(UUID, BIGINT, UUID, VARCHAR, UUID, TEXT) TO owner_order;
GRANT EXECUTE ON FUNCTION finance.post_journal_internal(UUID, UUID, UUID, BIGINT, VARCHAR, UUID, TEXT) TO owner_order;

GRANT EXECUTE ON FUNCTION order_billing.compose_booking(UUID, TEXT, UUID, JSONB) TO svc_order;
GRANT EXECUTE ON FUNCTION order_billing.expire_pending_booking(UUID) TO svc_order;
GRANT EXECUTE ON FUNCTION order_billing.booking_ns() TO svc_order, svc_custody;

-- Gateway: exactly one function. No table grants. No secret material.
GRANT USAGE ON SCHEMA identity TO svc_gateway;
GRANT EXECUTE ON FUNCTION identity.authenticate_merchant_api(TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT) TO svc_gateway;

SELECT 'wave1_step2 migration complete' AS status;
