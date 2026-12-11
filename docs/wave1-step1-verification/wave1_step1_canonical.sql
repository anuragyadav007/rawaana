-- ============================================================
-- RAWAANA WAVE 1 STEP 1 — CANONICAL MIGRATION v3.3
-- Target: empty PostgreSQL 16+, pgcrypto, postgis.
-- Run as superuser. Single ordered file. No out-of-band patches.
-- ============================================================

-- ---------- 0. EXTENSIONS ----------
CREATE EXTENSION IF NOT EXISTS pgcrypto;
CREATE EXTENSION IF NOT EXISTS postgis;
REVOKE CREATE ON SCHEMA public FROM PUBLIC;

-- ---------- 1. ROLES ----------
-- Owner roles: own schemas/tables/functions. Never log in.
CREATE ROLE owner_identity  NOLOGIN;
CREATE ROLE owner_custody   NOLOGIN;
CREATE ROLE owner_finance   NOLOGIN;
CREATE ROLE owner_telemetry NOLOGIN;

-- Runtime roles: connection identities only. No owner membership, no BYPASSRLS.
CREATE ROLE svc_identity  LOGIN PASSWORD 'CHANGE_ME_identity';
CREATE ROLE svc_custody   LOGIN PASSWORD 'CHANGE_ME_custody';
CREATE ROLE svc_finance   LOGIN PASSWORD 'CHANGE_ME_finance';
CREATE ROLE svc_telemetry LOGIN PASSWORD 'CHANGE_ME_telemetry';

-- ---------- 2. SCHEMAS + DEFAULT PRIVILEGES ----------
CREATE SCHEMA identity;
CREATE SCHEMA custody;
CREATE SCHEMA finance;
CREATE SCHEMA telemetry;

ALTER SCHEMA identity  OWNER TO owner_identity;
ALTER SCHEMA custody   OWNER TO owner_custody;
ALTER SCHEMA finance   OWNER TO owner_finance;
ALTER SCHEMA telemetry OWNER TO owner_telemetry;

-- PUBLIC loses function execution by default, per owner, BEFORE any function exists.
ALTER DEFAULT PRIVILEGES FOR ROLE owner_identity  IN SCHEMA identity  REVOKE EXECUTE ON FUNCTIONS FROM PUBLIC;
ALTER DEFAULT PRIVILEGES FOR ROLE owner_custody   IN SCHEMA custody   REVOKE EXECUTE ON FUNCTIONS FROM PUBLIC;
ALTER DEFAULT PRIVILEGES FOR ROLE owner_finance   IN SCHEMA finance   REVOKE EXECUTE ON FUNCTIONS FROM PUBLIC;
ALTER DEFAULT PRIVILEGES FOR ROLE owner_telemetry IN SCHEMA telemetry REVOKE EXECUTE ON FUNCTIONS FROM PUBLIC;

GRANT USAGE ON SCHEMA identity  TO svc_identity, svc_custody, svc_finance, svc_telemetry,
    owner_custody, owner_finance, owner_telemetry;
GRANT USAGE ON SCHEMA custody   TO svc_custody, owner_identity, owner_telemetry;
GRANT USAGE ON SCHEMA finance   TO svc_finance;
GRANT USAGE ON SCHEMA telemetry TO svc_telemetry;

-- ---------- 3. IDENTITY CORE TABLES ----------
SET ROLE owner_identity;

CREATE TABLE identity.country_configs (
    country_code CHAR(2) PRIMARY KEY,
    currency_code CHAR(3) NOT NULL,
    distance_unit VARCHAR(5) NOT NULL DEFAULT 'KM',
    weight_unit VARCHAR(5) NOT NULL DEFAULT 'KG',
    tax_regime VARCHAR(20) NOT NULL DEFAULT 'GST',
    cod_advance_pct NUMERIC(5,2) NOT NULL DEFAULT 15.00,
    free_rto_max_weight_kg NUMERIC(10,2) NOT NULL DEFAULT 6.00,
    proximity_gate_meters INT NOT NULL DEFAULT 500,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE identity.app_clients (
    client_id VARCHAR(50) PRIMARY KEY,
    name VARCHAR(100) NOT NULL,
    allowed_roles TEXT[] NOT NULL,
    is_public_signup BOOLEAN NOT NULL DEFAULT FALSE,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE identity.users (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    app_client_id VARCHAR(50) NOT NULL REFERENCES identity.app_clients(client_id),
    country_code CHAR(2) NOT NULL REFERENCES identity.country_configs(country_code),
    phone_e164 VARCHAR(20),
    phone_verified BOOLEAN NOT NULL DEFAULT FALSE,
    email VARCHAR(255),
    email_verified BOOLEAN NOT NULL DEFAULT FALSE,
    password_hash VARCHAR(255),
    account_type VARCHAR(20) NOT NULL DEFAULT 'INDIVIDUAL'
        CHECK (account_type IN ('INDIVIDUAL','BUSINESS')),
    kyc_level VARCHAR(20) NOT NULL DEFAULT 'NONE'
        CHECK (kyc_level IN ('NONE','PENDING','VERIFIED','REJECTED')),
    google_issuer VARCHAR(100),
    google_subject VARCHAR(255),
    status VARCHAR(20) NOT NULL DEFAULT 'ACTIVE',
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    CONSTRAINT uq_user_phone  UNIQUE (app_client_id, phone_e164),
    CONSTRAINT uq_user_email  UNIQUE (app_client_id, email),
    CONSTRAINT uq_user_google UNIQUE (app_client_id, google_issuer, google_subject)
);

-- Bearer sessions: only SHA-256 digest stored. Plaintext token returned once at issuance.
CREATE TABLE identity.active_sessions (
    id_digest BYTEA PRIMARY KEY,
    user_id UUID NOT NULL REFERENCES identity.users(id),
    app_client_id VARCHAR(50) NOT NULL REFERENCES identity.app_clients(client_id),
    device_id VARCHAR(50),
    issued_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    expires_at TIMESTAMPTZ NOT NULL,
    revoked_at TIMESTAMPTZ
);
-- Immutable predicates only. Expiry is checked in the query, never in an index predicate.
CREATE INDEX idx_sessions_user ON identity.active_sessions (user_id, app_client_id)
    WHERE revoked_at IS NULL;

-- Internal positions: source of truth for staff role derivation (no caller-supplied roles).
CREATE TABLE identity.positions (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    title TEXT NOT NULL,
    department TEXT NOT NULL,
    scope_geo JSONB NOT NULL,  -- {"type":"GLOBAL"} | {"type":"REGION","value":"PUNJAB"} | {"type":"HUB","value":"<hub_id>"}
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE identity.user_positions (
    user_id UUID NOT NULL REFERENCES identity.users(id),
    position_id UUID NOT NULL REFERENCES identity.positions(id),
    assigned_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    revoked_at TIMESTAMPTZ,
    PRIMARY KEY (user_id, position_id, assigned_at)
);

-- Immutable operational audit (non-piece-scoped actions: lost stock, deactivations, phone changes)
CREATE TABLE identity.audit_logs (
    id BIGSERIAL PRIMARY KEY,
    actor_user_id UUID NOT NULL REFERENCES identity.users(id),
    action_type VARCHAR(50) NOT NULL,
    target_type VARCHAR(50) NOT NULL,
    target_id TEXT,
    reason_code VARCHAR(50) NOT NULL,
    remarks TEXT NOT NULL CHECK (length(trim(remarks)) >= 20),
    evidence_url TEXT,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

RESET ROLE;

-- Cross-schema FK privileges needed before custody tables reference identity tables
GRANT REFERENCES ON identity.users, identity.app_clients, identity.country_configs TO owner_custody;

-- ---------- 4. CUSTODY TABLES ----------
SET ROLE owner_custody;

CREATE TABLE custody.hubs (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    code VARCHAR(10) UNIQUE NOT NULL,
    name VARCHAR(100) NOT NULL,
    country_code CHAR(2) NOT NULL REFERENCES identity.country_configs(country_code),
    location GEOGRAPHY(POINT, 4326) NOT NULL,
    geofence_radius_meters INT NOT NULL DEFAULT 500,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE custody.orders (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    waybill_number VARCHAR(20) UNIQUE NOT NULL,
    app_client_id VARCHAR(50) NOT NULL,
    sender_user_id UUID REFERENCES identity.users(id),
    merchant_business_id UUID REFERENCES identity.users(id),
    receiver_phone_e164 VARCHAR(20) NOT NULL,
    receiver_phone_at_booking VARCHAR(20) NOT NULL,
    receiver_phone_changed_at TIMESTAMPTZ,
    current_hub_id UUID REFERENCES custody.hubs(id),
    sensitivity_tier VARCHAR(20) NOT NULL DEFAULT 'STANDARD'
        CHECK (sensitivity_tier IN ('STANDARD','HIGH_VALUE','SENSITIVE')),
    service_mode VARCHAR(20) NOT NULL,
    origin_country CHAR(2) NOT NULL,
    destination_country CHAR(2) NOT NULL,
    origin_postal VARCHAR(20),
    destination_postal VARCHAR(20),
    delivery_lat DECIMAL(9,6),
    delivery_lng DECIMAL(9,6),
    status VARCHAR(30) NOT NULL DEFAULT 'BOOKED',
    eta_utc TIMESTAMPTZ,
    accepted_rule_version INT NOT NULL DEFAULT 0,
    accepted_amount_minor BIGINT NOT NULL DEFAULT 0,
    accepted_currency CHAR(3) NOT NULL DEFAULT 'INR',
    quote_id UUID,
    fuzz_salt VARCHAR(32) NOT NULL DEFAULT encode(gen_random_bytes(16), 'hex'),
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE custody.order_items (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    order_id UUID NOT NULL REFERENCES custody.orders(id) ON DELETE CASCADE,
    piece_number INT NOT NULL CHECK (piece_number > 0),
    total_pieces INT NOT NULL CHECK (total_pieces > 0),
    status VARCHAR(30) NOT NULL DEFAULT 'BOOKED',
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    UNIQUE (order_id, piece_number)
);

CREATE TABLE custody.dispatch_assignments (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    order_item_id UUID NOT NULL REFERENCES custody.order_items(id),
    assigned_user_id UUID NOT NULL REFERENCES identity.users(id),
    assigned_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    completed_at TIMESTAMPTZ,
    status VARCHAR(20) NOT NULL DEFAULT 'ACTIVE'
        CHECK (status IN ('ACTIVE','COMPLETED','CANCELLED')),
    rider_last_lat DECIMAL(9,6),
    rider_last_lng DECIMAL(9,6),
    rider_last_ping_at TIMESTAMPTZ
);

-- EXACTLY ONE current delivery assignment per piece.
-- Removes all LIMIT-1 ambiguity: reassignment must cancel the old row first.
CREATE UNIQUE INDEX uq_one_active_assignment_per_piece
    ON custody.dispatch_assignments (order_item_id) WHERE status = 'ACTIVE';

CREATE TABLE custody.custody_events (
    id BIGSERIAL PRIMARY KEY,
    order_item_id UUID NOT NULL REFERENCES custody.order_items(id),
    event_type VARCHAR(30) NOT NULL,
    actor_user_id UUID NOT NULL REFERENCES identity.users(id),
    device_event_id UUID NOT NULL UNIQUE,
    location_lat DECIMAL(9,6),
    location_lng DECIMAL(9,6),
    occurred_at TIMESTAMPTZ NOT NULL,
    received_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    prev_holder VARCHAR(50),
    next_holder VARCHAR(50),
    metadata JSONB
);

CREATE TABLE custody.barcode_ranges (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    start_serial BIGINT NOT NULL,
    end_serial BIGINT NOT NULL,
    holder_user_id UUID REFERENCES identity.users(id),
    status VARCHAR(20) NOT NULL DEFAULT 'ACTIVE' CHECK (status IN ('ACTIVE','LOST')),
    lost_at TIMESTAMPTZ,
    lost_by_user_id UUID REFERENCES identity.users(id),
    lost_reason TEXT,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    CHECK (end_serial >= start_serial)
);

CREATE TABLE custody.barcodes (
    serial_number VARCHAR(20) PRIMARY KEY,
    check_digit INT NOT NULL,
    order_item_id UUID REFERENCES custody.order_items(id),
    status VARCHAR(20) NOT NULL DEFAULT 'AVAILABLE'
        CHECK (status IN ('AVAILABLE','RESERVED','BOUND','LOST')),
    source_type VARCHAR(20) NOT NULL CHECK (source_type IN ('PREPRINTED','ON_DEMAND')),
    range_id UUID REFERENCES custody.barcode_ranges(id),
    assigned_to_user_id UUID REFERENCES identity.users(id),
    bound_scan_request_id UUID,
    bound_at TIMESTAMPTZ,
    bound_by_user_id UUID REFERENCES identity.users(id),
    bound_device_id VARCHAR(50),
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- One active barcode per piece (RESERVED or BOUND). LOST rows keep history, allow relabel.
CREATE UNIQUE INDEX uq_barcode_piece_active
    ON custody.barcodes (order_item_id) WHERE status IN ('RESERVED','BOUND');

-- Accepted scan results: the replay identity for the ENTIRE scan namespace.
CREATE TABLE custody.scan_results (
    scan_request_id UUID PRIMARY KEY,
    operation VARCHAR(20) NOT NULL,
    barcode_serial VARCHAR(20) NOT NULL REFERENCES custody.barcodes(serial_number),
    order_item_id UUID NOT NULL REFERENCES custody.order_items(id),
    actor_user_id UUID NOT NULL REFERENCES identity.users(id),
    result JSONB NOT NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE SEQUENCE custody.barcode_ondemand_seq START WITH 100000001;

RESET ROLE;

-- Cross-schema FK privileges needed before identity tables reference custody.orders
GRANT REFERENCES ON custody.orders, custody.order_items, custody.barcodes TO owner_identity;

-- ---------- 5. RECIPIENT PROOF TABLES ----------
SET ROLE owner_identity;

CREATE TABLE identity.tracking_otps (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    order_id UUID NOT NULL REFERENCES custody.orders(id),
    intended_phone VARCHAR(20) NOT NULL,
    issuance_version INT NOT NULL DEFAULT 1,
    otp_hash VARCHAR(255) NOT NULL,
    attempt_count INT NOT NULL DEFAULT 0,
    is_used BOOLEAN NOT NULL DEFAULT FALSE,
    issued_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    expires_at TIMESTAMPTZ NOT NULL
);

CREATE TABLE identity.verification_grants (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    order_id UUID NOT NULL REFERENCES custody.orders(id),
    granted_to_user_id UUID NOT NULL REFERENCES identity.users(id),
    issuance_version INT NOT NULL,
    granted_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    expires_at TIMESTAMPTZ NOT NULL
);

RESET ROLE;

-- ---------- 6. FINANCE TABLES ----------
SET ROLE owner_finance;

CREATE TABLE finance.ledger_accounts (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    name VARCHAR(100) NOT NULL,
    type VARCHAR(20) NOT NULL CHECK (type IN ('ASSET','LIABILITY','EQUITY','REVENUE','EXPENSE')),
    currency_code CHAR(3) NOT NULL,
    currency_frozen BOOLEAN NOT NULL DEFAULT FALSE,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE finance.ledger_journals (
    transaction_id UUID PRIMARY KEY,
    request_fingerprint VARCHAR(64) NOT NULL,
    reference_type VARCHAR(50),
    reference_id UUID,
    description TEXT,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE finance.ledger_entries (
    id BIGSERIAL PRIMARY KEY,
    transaction_id UUID NOT NULL REFERENCES finance.ledger_journals(transaction_id),
    account_id UUID NOT NULL REFERENCES finance.ledger_accounts(id),
    amount_minor BIGINT NOT NULL CHECK (amount_minor <> 0),
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE FUNCTION finance.guard_currency_immutable() RETURNS TRIGGER
LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.currency_code IS DISTINCT FROM OLD.currency_code THEN
        RAISE EXCEPTION 'currency_code_immutable';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_ledger_account_currency_immutable
BEFORE UPDATE ON finance.ledger_accounts
FOR EACH ROW EXECUTE FUNCTION finance.guard_currency_immutable();

RESET ROLE;

-- ---------- 7. FUNCTIONS ----------

-- 7.1 IDENTITY FUNCTIONS
SET ROLE owner_identity;

CREATE FUNCTION identity.verify_session(p_token UUID)
RETURNS TABLE (user_id UUID, app_client_id VARCHAR(50), expires_at TIMESTAMPTZ)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = identity, pg_temp AS $$
BEGIN
    RETURN QUERY
    SELECT s.user_id, s.app_client_id, s.expires_at
    FROM identity.active_sessions s
    WHERE s.id_digest = public.digest(p_token::text, 'sha256')
      AND s.revoked_at IS NULL
      AND s.expires_at > NOW();
END;
$$;

CREATE FUNCTION identity.issue_session(
    p_user_id UUID, p_app_client_id VARCHAR(50), p_device_id VARCHAR(50), p_ttl_minutes INT
) RETURNS UUID
LANGUAGE plpgsql SECURITY DEFINER SET search_path = identity, pg_temp AS $$
DECLARE
    v_token UUID := gen_random_uuid();
BEGIN
    IF p_ttl_minutes IS NULL OR p_ttl_minutes <= 0 THEN
        RAISE EXCEPTION 'invalid_ttl';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM identity.users WHERE id = p_user_id AND status = 'ACTIVE') THEN
        RAISE EXCEPTION 'user_not_active';
    END IF;
    INSERT INTO identity.active_sessions (id_digest, user_id, app_client_id, device_id, expires_at)
    VALUES (public.digest(v_token::text, 'sha256'), p_user_id, p_app_client_id, p_device_id,
            NOW() + make_interval(mins => p_ttl_minutes));
    RETURN v_token;
END;
$$;

CREATE FUNCTION identity.revoke_session(p_token UUID) RETURNS VOID
LANGUAGE plpgsql SECURITY DEFINER SET search_path = identity, pg_temp AS $$
BEGIN
    UPDATE identity.active_sessions
    SET revoked_at = NOW()
    WHERE id_digest = public.digest(p_token::text, 'sha256') AND revoked_at IS NULL;
END;
$$;

-- OTP verification: returns status, raises nothing on INVALID, so attempt_count commits.
CREATE FUNCTION identity.verify_otp_and_grant(p_order_id UUID, p_otp_plain TEXT, p_session_token UUID)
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

    SELECT id, receiver_phone_at_booking, status INTO v_order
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

    IF v_otp.attempt_count >= 5 THEN RETURN 'LOCKED'; END IF;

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

CREATE FUNCTION identity.change_receiver_phone(p_order_id UUID, p_new_phone VARCHAR(20), p_session_token UUID)
RETURNS VOID
LANGUAGE plpgsql SECURITY DEFINER SET search_path = identity, custody, pg_temp AS $$
DECLARE
    v_principal RECORD;
BEGIN
    SELECT * INTO v_principal FROM identity.verify_session(p_session_token);
    IF NOT FOUND THEN RAISE EXCEPTION 'invalid_session'; END IF;

    IF NOT EXISTS (
        SELECT 1 FROM custody.orders WHERE id = p_order_id AND sender_user_id = v_principal.user_id
    ) THEN RAISE EXCEPTION 'unauthorized_phone_change'; END IF;

    IF p_new_phone IS NULL OR p_new_phone !~ '^\+[1-9][0-9]{6,14}$' THEN
        RAISE EXCEPTION 'invalid_e164';
    END IF;

    -- Phone change revokes every entitlement for this waybill.
    DELETE FROM identity.verification_grants WHERE order_id = p_order_id;
    UPDATE identity.tracking_otps SET expires_at = NOW()
    WHERE order_id = p_order_id AND is_used = FALSE;

    UPDATE custody.orders
    SET receiver_phone_e164 = p_new_phone, receiver_phone_changed_at = NOW()
    WHERE id = p_order_id;

    INSERT INTO identity.audit_logs (actor_user_id, action_type, target_type, target_id, reason_code, remarks)
    VALUES (v_principal.user_id, 'RECEIVER_PHONE_CHANGED', 'ORDER', p_order_id::text, 'RECEIVER_PHONE_CHANGE',
            'Receiver contact updated by sender; all grants and pending OTPs revoked for this waybill.');
END;
$$;

RESET ROLE;

-- 7.2 CUSTODY FUNCTIONS
SET ROLE owner_custody;

CREATE FUNCTION custody.luhn_check_digit(p_9 VARCHAR) RETURNS INT
LANGUAGE plpgsql IMMUTABLE SET search_path = pg_temp AS $$
DECLARE
    v_sum INT := 0; v_alt BOOLEAN := FALSE; v_digit INT;
BEGIN
    IF p_9 IS NULL OR length(p_9) <> 9 OR p_9 !~ '^[0-9]{9}$' THEN
        RAISE EXCEPTION 'invalid_barcode_base';
    END IF;
    FOR i IN REVERSE 9..1 LOOP
        v_digit := SUBSTRING(p_9 FROM i FOR 1)::INT;
        IF v_alt THEN v_digit := v_digit * 2; IF v_digit > 9 THEN v_digit := v_digit - 9; END IF; END IF;
        v_sum := v_sum + v_digit;
        v_alt := NOT v_alt;
    END LOOP;
    RETURN (10 - (v_sum % 10)) % 10;
END;
$$;

CREATE FUNCTION custody.validate_luhn(p_serial VARCHAR) RETURNS BOOLEAN
LANGUAGE plpgsql IMMUTABLE SET search_path = pg_temp AS $$
DECLARE
    v_sum INT := 0; v_alt BOOLEAN := FALSE; v_digit INT;
BEGIN
    IF p_serial IS NULL OR length(p_serial) <> 10 OR p_serial !~ '^[0-9]{10}$' THEN
        RETURN FALSE;
    END IF;
    FOR i IN REVERSE 10..1 LOOP
        v_digit := SUBSTRING(p_serial FROM i FOR 1)::INT;
        IF v_alt THEN v_digit := v_digit * 2; IF v_digit > 9 THEN v_digit := v_digit - 9; END IF; END IF;
        v_sum := v_sum + v_digit;
        v_alt := NOT v_alt;
    END LOOP;
    RETURN (v_sum % 10) = 0;
END;
$$;

-- Disjoint preprinted ranges: overlapping ranges are rejected at insert time.
CREATE FUNCTION custody.guard_range_overlap() RETURNS TRIGGER
LANGUAGE plpgsql SET search_path = custody, pg_temp AS $$
BEGIN
    IF EXISTS (
        SELECT 1 FROM custody.barcode_ranges
        WHERE id <> NEW.id
          AND start_serial <= NEW.end_serial
          AND end_serial >= NEW.start_serial
    ) THEN
        RAISE EXCEPTION 'barcode_range_overlap';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_barcode_range_overlap
BEFORE INSERT OR UPDATE ON custody.barcode_ranges
FOR EACH ROW EXECUTE FUNCTION custody.guard_range_overlap();

-- On-demand allocation from the global sequence (disjoint from all preprinted ranges by construction).
CREATE FUNCTION custody.allocate_barcode(p_order_item_id UUID)
RETURNS VARCHAR
LANGUAGE plpgsql SECURITY DEFINER SET search_path = custody, pg_temp AS $$
DECLARE
    v_base BIGINT;
    v_9 VARCHAR;
    v_serial VARCHAR;
    v_digit INT;
BEGIN
    v_base := nextval('custody.barcode_ondemand_seq');
    v_9 := lpad(v_base::text, 9, '0');
    v_digit := custody.luhn_check_digit(v_9);
    v_serial := v_9 || v_digit::text;

    INSERT INTO custody.barcodes (serial_number, check_digit, order_item_id, status, source_type)
    VALUES (v_serial, v_digit, p_order_item_id,
            CASE WHEN p_order_item_id IS NULL THEN 'AVAILABLE' ELSE 'RESERVED' END,
            'ON_DEMAND');
    RETURN v_serial;
END;
$$;

-- BIND: the accepted-result contract lives in scan_results.
CREATE FUNCTION custody.bind_barcode(
    p_serial VARCHAR(20),
    p_order_item_id UUID,
    p_scan_request_id UUID,
    p_device_id VARCHAR(50),
    p_lat DECIMAL(9,6),
    p_lng DECIMAL(9,6),
    p_session_token UUID
) RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = custody, identity, pg_temp AS $$
DECLARE
    v_principal RECORD;
    v_barcode RECORD;
    v_range RECORD;
    v_scan RECORD;
    v_result JSONB;
BEGIN
    -- 1. Authenticate + audience
    SELECT * INTO v_principal FROM identity.verify_session(p_session_token);
    IF NOT FOUND THEN RAISE EXCEPTION 'invalid_session'; END IF;
    IF v_principal.app_client_id NOT IN ('RAWAANA_RIDER','RAWAANA_HUB','RAWAANA_FRANCHISE') THEN
        RAISE EXCEPTION 'wrong_audience';
    END IF;

    -- 2. Format + Luhn
    IF p_serial IS NULL OR length(p_serial) <> 10 OR p_serial !~ '^[0-9]{10}$' THEN
        RAISE EXCEPTION 'invalid_barcode_format';
    END IF;
    IF NOT custody.validate_luhn(p_serial) THEN
        RAISE EXCEPTION 'invalid_barcode_luhn';
    END IF;

    -- 3. Scan namespace: a scan_request_id succeeds at most once, across ALL barcodes.
    SELECT * INTO v_scan FROM custody.scan_results WHERE scan_request_id = p_scan_request_id;
    IF FOUND THEN
        IF v_scan.barcode_serial = p_serial
           AND v_scan.order_item_id = p_order_item_id
           AND v_scan.actor_user_id = v_principal.user_id THEN
            RETURN v_scan.result || jsonb_build_object('replay', TRUE);
        END IF;
        RAISE EXCEPTION 'scan_request_conflict';
    END IF;

    -- 4. Lock barcode
    SELECT * INTO v_barcode FROM custody.barcodes WHERE serial_number = p_serial FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'barcode_not_found'; END IF;

    -- 5. Range loss blocks new binding; accepted history is preserved.
    IF v_barcode.range_id IS NOT NULL THEN
        SELECT * INTO v_range FROM custody.barcode_ranges WHERE id = v_barcode.range_id;
        IF FOUND AND v_range.lost_at IS NOT NULL THEN
            RAISE EXCEPTION 'barcode_range_lost';
        END IF;
    END IF;

    -- 6. State machine
    IF v_barcode.status = 'LOST' THEN RAISE EXCEPTION 'barcode_lost'; END IF;
    IF v_barcode.status = 'BOUND' THEN RAISE EXCEPTION 'barcode_already_bound_conflict'; END IF;

    IF v_barcode.status = 'RESERVED' THEN
        IF v_barcode.order_item_id IS DISTINCT FROM p_order_item_id THEN
            RAISE EXCEPTION 'barcode_reserved_for_other_piece';
        END IF;
        IF v_barcode.assigned_to_user_id IS NOT NULL
           AND v_barcode.assigned_to_user_id <> v_principal.user_id THEN
            RAISE EXCEPTION 'barcode_reserved_by_other';
        END IF;
    ELSIF v_barcode.status = 'AVAILABLE' THEN
        IF v_barcode.assigned_to_user_id IS NOT NULL
           AND v_barcode.assigned_to_user_id <> v_principal.user_id THEN
            RAISE EXCEPTION 'barcode_belongs_to_assigned_roll';
        END IF;
    END IF;

    -- 7. One active barcode per piece (index is the race backstop)
    IF EXISTS (
        SELECT 1 FROM custody.barcodes
        WHERE order_item_id = p_order_item_id
          AND status IN ('RESERVED','BOUND')
          AND serial_number <> p_serial
    ) THEN
        RAISE EXCEPTION 'piece_already_bound_conflict';
    END IF;

    -- 8. Active assignment of THIS actor to THIS piece
    IF NOT EXISTS (
        SELECT 1 FROM custody.dispatch_assignments
        WHERE order_item_id = p_order_item_id
          AND assigned_user_id = v_principal.user_id
          AND status = 'ACTIVE'
          AND assigned_at <= NOW()
          AND (completed_at IS NULL OR completed_at > NOW())
    ) THEN
        RAISE EXCEPTION 'actor_not_assigned';
    END IF;

    -- 9. Claim the scan namespace first (race-safe via PK), then apply the bind.
    v_result := jsonb_build_object(
        'barcode_serial', p_serial,
        'order_item_id', p_order_item_id,
        'bound_by_user_id', v_principal.user_id,
        'bound_at', NOW(),
        'status', 'BOUND');

    BEGIN
        INSERT INTO custody.scan_results
            (scan_request_id, operation, barcode_serial, order_item_id, actor_user_id, result)
        VALUES
            (p_scan_request_id, 'BIND', p_serial, p_order_item_id, v_principal.user_id, v_result);
    EXCEPTION WHEN unique_violation THEN
        SELECT * INTO v_scan FROM custody.scan_results WHERE scan_request_id = p_scan_request_id;
        IF v_scan.barcode_serial = p_serial
           AND v_scan.order_item_id = p_order_item_id
           AND v_scan.actor_user_id = v_principal.user_id THEN
            RETURN v_scan.result || jsonb_build_object('replay', TRUE);
        END IF;
        RAISE EXCEPTION 'scan_request_conflict';
    END;

    UPDATE custody.barcodes
    SET order_item_id = p_order_item_id,
        status = 'BOUND',
        bound_scan_request_id = p_scan_request_id,
        bound_at = NOW(),
        bound_by_user_id = v_principal.user_id,
        bound_device_id = p_device_id
    WHERE serial_number = p_serial;

    INSERT INTO custody.custody_events
        (order_item_id, event_type, actor_user_id, device_event_id,
         location_lat, location_lng, occurred_at, metadata)
    VALUES
        (p_order_item_id, 'SCAN_BIND', v_principal.user_id, p_scan_request_id,
         p_lat, p_lng, NOW(),
         jsonb_build_object('barcode_serial', p_serial, 'device_id', p_device_id));

    RETURN v_result || jsonb_build_object('replay', FALSE);
END;
$$;

CREATE FUNCTION custody.mark_barcode_lost(p_serial VARCHAR(20), p_reason TEXT, p_session_token UUID)
RETURNS VOID
LANGUAGE plpgsql SECURITY DEFINER SET search_path = custody, identity, pg_temp AS $$
DECLARE
    v_principal RECORD;
    v_barcode RECORD;
BEGIN
    SELECT * INTO v_principal FROM identity.verify_session(p_session_token);
    IF NOT FOUND THEN RAISE EXCEPTION 'invalid_session'; END IF;
    IF v_principal.app_client_id NOT IN ('RAWAANA_RIDER','RAWAANA_HUB','RAWAANA_FRANCHISE','RAWAANA_ADMIN') THEN
        RAISE EXCEPTION 'wrong_audience';
    END IF;
    IF p_reason IS NULL OR length(trim(p_reason)) < 20 THEN
        RAISE EXCEPTION 'reason_required_min_20_chars';
    END IF;

    SELECT * INTO v_barcode FROM custody.barcodes WHERE serial_number = p_serial FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'barcode_not_found'; END IF;
    IF v_barcode.status = 'BOUND' THEN RAISE EXCEPTION 'cannot_lose_bound_barcode'; END IF;
    IF v_barcode.status = 'LOST' THEN RETURN; END IF;

    UPDATE custody.barcodes SET status = 'LOST' WHERE serial_number = p_serial;

    INSERT INTO identity.audit_logs (actor_user_id, action_type, target_type, target_id, reason_code, remarks)
    VALUES (v_principal.user_id, 'BARCODE_LOST', 'BARCODE', p_serial, 'STOCK_LOSS', p_reason);
END;
$$;

CREATE FUNCTION custody.mark_range_lost(p_range_id UUID, p_reason TEXT, p_session_token UUID)
RETURNS VOID
LANGUAGE plpgsql SECURITY DEFINER SET search_path = custody, identity, pg_temp AS $$
DECLARE
    v_principal RECORD;
BEGIN
    SELECT * INTO v_principal FROM identity.verify_session(p_session_token);
    IF NOT FOUND THEN RAISE EXCEPTION 'invalid_session'; END IF;
    IF v_principal.app_client_id NOT IN ('RAWAANA_HUB','RAWAANA_ADMIN') THEN
        RAISE EXCEPTION 'wrong_audience';
    END IF;
    IF p_reason IS NULL OR length(trim(p_reason)) < 20 THEN
        RAISE EXCEPTION 'reason_required_min_20_chars';
    END IF;

    UPDATE custody.barcode_ranges
    SET status = 'LOST', lost_at = NOW(), lost_by_user_id = v_principal.user_id, lost_reason = p_reason
    WHERE id = p_range_id AND lost_at IS NULL;
    IF NOT FOUND THEN RAISE EXCEPTION 'range_not_found_or_already_lost'; END IF;

    INSERT INTO identity.audit_logs (actor_user_id, action_type, target_type, target_id, reason_code, remarks)
    VALUES (v_principal.user_id, 'RANGE_LOST', 'BARCODE_RANGE', p_range_id::text, 'STOCK_LOSS', p_reason);
END;
$$;

-- Reassignment: the ONLY path that swaps riders. Old assignment is cancelled first,
-- so the unique partial index always admits the new ACTIVE row.
CREATE FUNCTION custody.reassign_piece(
    p_order_item_id UUID, p_new_rider UUID, p_reason TEXT, p_session_token UUID
) RETURNS UUID
LANGUAGE plpgsql SECURITY DEFINER SET search_path = custody, identity, pg_temp AS $$
DECLARE
    v_principal RECORD;
    v_old RECORD;
    v_new_id UUID := gen_random_uuid();
BEGIN
    SELECT * INTO v_principal FROM identity.verify_session(p_session_token);
    IF NOT FOUND THEN RAISE EXCEPTION 'invalid_session'; END IF;
    IF v_principal.app_client_id NOT IN ('RAWAANA_HUB','RAWAANA_ADMIN') THEN
        RAISE EXCEPTION 'wrong_audience';
    END IF;
    IF p_reason IS NULL OR length(trim(p_reason)) < 20 THEN
        RAISE EXCEPTION 'reason_required_min_20_chars';
    END IF;

    SELECT * INTO v_old
    FROM custody.dispatch_assignments
    WHERE order_item_id = p_order_item_id AND status = 'ACTIVE'
    FOR UPDATE;

    IF FOUND THEN
        UPDATE custody.dispatch_assignments
        SET status = 'CANCELLED', completed_at = NOW()
        WHERE id = v_old.id;

        INSERT INTO custody.custody_events
            (order_item_id, event_type, actor_user_id, device_event_id, occurred_at, metadata)
        VALUES
            (p_order_item_id, 'REASSIGNED', v_principal.user_id, gen_random_uuid(), NOW(),
             jsonb_build_object('from_user', v_old.assigned_user_id, 'to_user', p_new_rider, 'reason', p_reason));
    END IF;

    INSERT INTO custody.dispatch_assignments (id, order_item_id, assigned_user_id, status)
    VALUES (v_new_id, p_order_item_id, p_new_rider, 'ACTIVE');

    RETURN v_new_id;
END;
$$;

RESET ROLE;

-- 7.3 FINANCE FUNCTIONS
SET ROLE owner_finance;

CREATE FUNCTION finance.post_ledger_transaction(
    p_transaction_id UUID,
    p_debit_account_id UUID,
    p_credit_account_id UUID,
    p_amount_minor BIGINT,
    p_reference_type VARCHAR(50),
    p_reference_id UUID,
    p_description TEXT,
    p_session_token UUID
) RETURNS VOID
LANGUAGE plpgsql SECURITY DEFINER SET search_path = finance, identity, pg_temp AS $$
DECLARE
    v_principal RECORD;
    v_fp VARCHAR(64);
    v_existing VARCHAR(64);
    v_inserted INT;
    v_debit_cur CHAR(3);
    v_credit_cur CHAR(3);
BEGIN
    SELECT * INTO v_principal FROM identity.verify_session(p_session_token);
    IF NOT FOUND THEN RAISE EXCEPTION 'invalid_session'; END IF;
    -- Posting authority: internal finance principals only (provisioned RAWAANA_ADMIN service accounts).
    IF v_principal.app_client_id <> 'RAWAANA_ADMIN' THEN
        RAISE EXCEPTION 'unauthorized_posting_principal';
    END IF;

    IF p_transaction_id IS NULL THEN RAISE EXCEPTION 'transaction_id_required'; END IF;
    IF p_amount_minor IS NULL OR p_amount_minor <= 0 THEN RAISE EXCEPTION 'amount_must_be_positive'; END IF;
    IF p_debit_account_id IS NULL OR p_credit_account_id IS NULL THEN RAISE EXCEPTION 'account_ids_required'; END IF;
    IF p_debit_account_id = p_credit_account_id THEN RAISE EXCEPTION 'debit_credit_must_differ'; END IF;

    -- Canonical fingerprint over EVERY field that defines this posting.
    v_fp := encode(sha256((jsonb_build_object(
        'tid', p_transaction_id,
        'debit', p_debit_account_id,
        'credit', p_credit_account_id,
        'amount', p_amount_minor,
        'ref_type', COALESCE(p_reference_type, ''),
        'ref_id', COALESCE(p_reference_id::text, ''),
        'desc', COALESCE(p_description, '')
    ))::text::bytea), 'hex');

    INSERT INTO finance.ledger_journals (transaction_id, request_fingerprint, reference_type, reference_id, description)
    VALUES (p_transaction_id, v_fp, p_reference_type, p_reference_id, p_description)
    ON CONFLICT (transaction_id) DO NOTHING;
    GET DIAGNOSTICS v_inserted = ROW_COUNT;

    IF v_inserted = 0 THEN
        SELECT request_fingerprint INTO v_existing
        FROM finance.ledger_journals WHERE transaction_id = p_transaction_id;
        IF v_existing IS DISTINCT FROM v_fp THEN
            RAISE EXCEPTION 'idempotency_conflict';
        END IF;
        RETURN;  -- exact replay: prior result stands
    END IF;

    SELECT currency_code INTO v_debit_cur
    FROM finance.ledger_accounts WHERE id = p_debit_account_id FOR SHARE;
    IF NOT FOUND THEN RAISE EXCEPTION 'debit_account_not_found'; END IF;

    SELECT currency_code INTO v_credit_cur
    FROM finance.ledger_accounts WHERE id = p_credit_account_id FOR SHARE;
    IF NOT FOUND THEN RAISE EXCEPTION 'credit_account_not_found'; END IF;

    IF v_debit_cur IS DISTINCT FROM v_credit_cur THEN
        RAISE EXCEPTION 'currency_mismatch';
    END IF;

    INSERT INTO finance.ledger_entries (transaction_id, account_id, amount_minor)
    VALUES (p_transaction_id, p_debit_account_id,  p_amount_minor),
           (p_transaction_id, p_credit_account_id, -p_amount_minor);

    UPDATE finance.ledger_accounts SET currency_frozen = TRUE
    WHERE id IN (p_debit_account_id, p_credit_account_id) AND NOT currency_frozen;
END;
$$;

CREATE FUNCTION finance.post_reversal(
    p_original_transaction_id UUID,
    p_reversal_transaction_id UUID,
    p_reason TEXT,
    p_session_token UUID
) RETURNS VOID
LANGUAGE plpgsql SECURITY DEFINER SET search_path = finance, identity, pg_temp AS $$
DECLARE
    v_debit_account UUID;
    v_credit_account UUID;
    v_amount BIGINT;
BEGIN
    SELECT e.account_id, e.amount_minor INTO v_debit_account, v_amount
    FROM finance.ledger_entries e
    WHERE e.transaction_id = p_original_transaction_id AND e.amount_minor > 0;
    IF NOT FOUND THEN RAISE EXCEPTION 'original_not_found_or_missing_debit_leg'; END IF;

    SELECT e.account_id INTO v_credit_account
    FROM finance.ledger_entries e
    WHERE e.transaction_id = p_original_transaction_id AND e.amount_minor < 0;
    IF NOT FOUND THEN RAISE EXCEPTION 'original_missing_credit_leg'; END IF;

    -- Reversal = mirrored posting through the same restricted operation.
    PERFORM finance.post_ledger_transaction(
        p_reversal_transaction_id,
        v_credit_account,          -- original credit account becomes debit
        v_debit_account,           -- original debit account becomes credit
        v_amount,
        'REVERSAL',
        p_original_transaction_id,
        p_reason,
        p_session_token);
END;
$$;

RESET ROLE;

-- 7.4 TELEMETRY FUNCTIONS
SET ROLE owner_telemetry;

CREATE FUNCTION telemetry.ingest_rider_gps(
    p_assignment_id UUID, p_lat DECIMAL(9,6), p_lng DECIMAL(9,6), p_session_token UUID
) RETURNS VOID
LANGUAGE plpgsql SECURITY DEFINER SET search_path = telemetry, custody, identity, pg_temp AS $$
DECLARE
    v_principal RECORD;
BEGIN
    SELECT * INTO v_principal FROM identity.verify_session(p_session_token);
    IF NOT FOUND THEN RAISE EXCEPTION 'invalid_session'; END IF;
    IF v_principal.app_client_id NOT IN ('RAWAANA_RIDER','RAWAANA_DRIVER') THEN
        RAISE EXCEPTION 'wrong_audience';
    END IF;

    -- A GPS observation is only accepted for the writer's OWN active assignment.
    UPDATE custody.dispatch_assignments da
    SET rider_last_lat = p_lat, rider_last_lng = p_lng, rider_last_ping_at = NOW()
    WHERE da.id = p_assignment_id
      AND da.status = 'ACTIVE'
      AND da.assigned_user_id = v_principal.user_id;
    IF NOT FOUND THEN RAISE EXCEPTION 'gps_writer_not_assigned_or_inactive'; END IF;
END;
$$;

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
    -- 1. Authenticate the ACTUAL principal. No caller-supplied role is ever read.
    SELECT * INTO v_principal FROM identity.verify_session(p_session_token);
    IF NOT FOUND THEN RAISE EXCEPTION 'invalid_session'; END IF;

    SELECT * INTO v_order FROM custody.orders WHERE id = p_order_id;
    IF NOT FOUND THEN RAISE EXCEPTION 'order_not_found'; END IF;

    -- 2. Authorize against the order before ANY data is computed.
    IF v_order.sender_user_id = v_principal.user_id THEN
        v_auth_via := 'SENDER';
    ELSIF v_order.merchant_business_id = v_principal.user_id THEN
        v_auth_via := 'MERCHANT';
    END IF;

    IF v_auth_via IS NULL THEN
        SELECT EXISTS (
            SELECT 1 FROM identity.verification_grants
            WHERE order_id = p_order_id
              AND granted_to_user_id = v_principal.user_id
              AND expires_at > NOW()
        ) INTO v_grant;
        IF v_grant THEN v_auth_via := 'RECEIVER_GRANT'; END IF;
    END IF;

    IF v_auth_via IS NULL THEN
        SELECT EXISTS (
            SELECT 1 FROM identity.user_positions up
            JOIN identity.positions p ON p.id = up.position_id
            WHERE up.user_id = v_principal.user_id
              AND up.revoked_at IS NULL
              AND p.scope_geo->>'type' = 'HUB'
              AND v_order.current_hub_id IS NOT NULL
              AND p.scope_geo->>'value' = v_order.current_hub_id::text
        ) INTO v_hub_match;
        IF v_hub_match THEN v_auth_via := 'HUB_MANAGER'; END IF;
    END IF;

    IF v_auth_via IS NULL THEN
        RAISE EXCEPTION 'unauthorized_tracking_access';
    END IF;

    -- 3. Privacy tiers. HIDDEN takes precedence for sensitive shipments.
    IF v_order.sensitivity_tier = 'SENSITIVE' AND v_auth_via <> 'HUB_MANAGER' THEN
        RETURN jsonb_build_object(
            'waybill', v_order.waybill_number, 'status', v_order.status,
            'tier', 'HIDDEN', 'current_location', NULL, 'eta_utc', NULL);
    END IF;

    IF v_order.sensitivity_tier = 'HIGH_VALUE' AND v_auth_via IN ('MERCHANT','SENDER') THEN
        RETURN jsonb_build_object(
            'waybill', v_order.waybill_number, 'status', v_order.status,
            'tier', 'HIDDEN', 'current_location', NULL, 'eta_utc', NULL);
    END IF;

    -- 4. Piece selection: multi-piece orders require an explicit piece.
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

    -- 5. Receiver exact last-mile. The unique partial index guarantees at most one
    --    ACTIVE assignment per piece — no LIMIT 1, no wrong-rider exposure.
    IF v_auth_via = 'RECEIVER_GRANT' AND v_piece.status = 'OUT_FOR_DELIVERY' THEN
        SELECT * INTO v_assignment
        FROM custody.dispatch_assignments
        WHERE order_item_id = v_piece.id AND status = 'ACTIVE';

        IF FOUND
           AND v_assignment.rider_last_ping_at IS NOT NULL
           AND v_assignment.rider_last_ping_at > NOW() - INTERVAL '5 minutes'
           AND v_order.delivery_lat IS NOT NULL
           AND v_order.delivery_lng IS NOT NULL THEN

            SELECT proximity_gate_meters INTO v_gate
            FROM identity.country_configs WHERE country_code = v_order.destination_country;

            v_dist := ST_Distance(
                ST_SetSRID(ST_MakePoint(v_assignment.rider_last_lng, v_assignment.rider_last_lat), 4326)::geography,
                ST_SetSRID(ST_MakePoint(v_order.delivery_lng, v_order.delivery_lat), 4326)::geography);

            IF v_dist <= COALESCE(v_gate, 500) THEN
                RETURN jsonb_build_object(
                    'waybill', v_order.waybill_number, 'status', v_order.status,
                    'tier', 'EXACT_LAST_MILE',
                    'current_location', jsonb_build_object(
                        'lat', v_assignment.rider_last_lat,
                        'lng', v_assignment.rider_last_lng,
                        'fuzzed_radius_meters', 0,
                        'observed_at', v_assignment.rider_last_ping_at),
                    'eta_utc', v_order.eta_utc);
            END IF;
        END IF;
    END IF;

    -- 6. Coarse position from an AUTHORIZED SHIPMENT OBSERVATION — never the delivery pin.
    --    Priority: active assignment ping -> last custody observation -> current hub.
    IF v_piece.status = 'OUT_FOR_DELIVERY' THEN
        SELECT * INTO v_assignment
        FROM custody.dispatch_assignments
        WHERE order_item_id = v_piece.id AND status = 'ACTIVE';
        IF FOUND AND v_assignment.rider_last_ping_at IS NOT NULL THEN
            v_obs_lat := v_assignment.rider_last_lat;
            v_obs_lng := v_assignment.rider_last_lng;
            v_obs_at  := v_assignment.rider_last_ping_at;
        END IF;
    END IF;

    IF v_obs_at IS NULL THEN
        SELECT location_lat, location_lng, occurred_at INTO v_event
        FROM custody.custody_events
        WHERE order_item_id = v_piece.id
          AND location_lat IS NOT NULL AND location_lng IS NOT NULL
        ORDER BY occurred_at DESC LIMIT 1;
        IF FOUND THEN
            v_obs_lat := v_event.location_lat;
            v_obs_lng := v_event.location_lng;
            v_obs_at  := v_event.occurred_at;
        END IF;
    END IF;

    IF v_obs_at IS NULL AND v_order.current_hub_id IS NOT NULL THEN
        SELECT ST_Y(h.location::geometry), ST_X(h.location::geometry)
        INTO v_obs_lat, v_obs_lng
        FROM custody.hubs h WHERE h.id = v_order.current_hub_id;
        SELECT max(occurred_at) INTO v_obs_at
        FROM custody.custody_events WHERE order_item_id = v_piece.id;
    END IF;

    -- No authorized observation: null location, no fabricated timestamp.
    IF v_obs_at IS NULL THEN
        RETURN jsonb_build_object(
            'waybill', v_order.waybill_number, 'status', v_order.status,
            'tier', 'FUZZED', 'current_location', NULL, 'eta_utc', v_order.eta_utc,
            'intercept_available', FALSE);
    END IF;

    -- Deterministic displacement in METERS: true position is exactly v_radius meters
    -- from the displayed point, at any latitude. Radius is returned as used.
    v_seed := abs(('x' || substr(md5(v_order.waybill_number || v_order.fuzz_salt), 1, 7))::bit(28)::int);
    v_radius := 1000 + (v_seed % 1001);
    v_azimuth := ((v_seed::numeric / 268435455.0) * 2.0 * pi())::double precision;
    v_fuzzed := ST_Project(
        ST_SetSRID(ST_MakePoint(v_obs_lng, v_obs_lat), 4326)::geography,
        v_radius, v_azimuth);

    RETURN jsonb_build_object(
        'waybill', v_order.waybill_number,
        'status', v_order.status,
        'tier', 'FUZZED',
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

-- ---------- 8. GRANTS ----------
-- Session lifecycle: identity service only. All other roles verify via function.
GRANT SELECT, INSERT, UPDATE ON identity.active_sessions TO svc_identity;

GRANT EXECUTE ON FUNCTION identity.verify_session(UUID)
    TO owner_custody, owner_finance, owner_telemetry,
       svc_identity, svc_custody, svc_finance, svc_telemetry;
GRANT EXECUTE ON FUNCTION identity.issue_session(UUID, VARCHAR(50), VARCHAR(50), INT) TO svc_identity;
GRANT EXECUTE ON FUNCTION identity.revoke_session(UUID) TO svc_identity;
GRANT EXECUTE ON FUNCTION identity.verify_otp_and_grant(UUID, TEXT, UUID) TO svc_identity;
GRANT EXECUTE ON FUNCTION identity.change_receiver_phone(UUID, VARCHAR(20), UUID) TO svc_identity;

-- Custody
GRANT EXECUTE ON FUNCTION custody.luhn_check_digit(VARCHAR) TO svc_custody;
GRANT EXECUTE ON FUNCTION custody.validate_luhn(VARCHAR) TO svc_custody;
GRANT EXECUTE ON FUNCTION custody.allocate_barcode(UUID) TO svc_custody;
GRANT EXECUTE ON FUNCTION custody.bind_barcode(VARCHAR, UUID, UUID, VARCHAR, DECIMAL, DECIMAL, UUID) TO svc_custody;
GRANT EXECUTE ON FUNCTION custody.mark_barcode_lost(VARCHAR, TEXT, UUID) TO svc_custody;
GRANT EXECUTE ON FUNCTION custody.mark_range_lost(UUID, TEXT, UUID) TO svc_custody;
GRANT EXECUTE ON FUNCTION custody.reassign_piece(UUID, UUID, TEXT, UUID) TO svc_custody;

-- Finance: runtime role gets EXECUTE on the restricted operations ONLY. No table grants.
GRANT EXECUTE ON FUNCTION finance.post_ledger_transaction(UUID, UUID, UUID, BIGINT, VARCHAR, UUID, TEXT, UUID) TO svc_finance;
GRANT EXECUTE ON FUNCTION finance.post_reversal(UUID, UUID, TEXT, UUID) TO svc_finance;

-- Telemetry
GRANT EXECUTE ON FUNCTION telemetry.ingest_rider_gps(UUID, DECIMAL, DECIMAL, UUID) TO svc_telemetry;
GRANT EXECUTE ON FUNCTION telemetry.get_tracking_response(UUID, UUID, UUID) TO svc_telemetry;

-- Cross-schema privileges required by SECURITY DEFINER function owners
GRANT SELECT ON identity.verification_grants, identity.users, identity.user_positions,
    identity.positions, identity.country_configs TO owner_telemetry;
GRANT SELECT ON custody.orders, custody.order_items, custody.dispatch_assignments,
    custody.custody_events, custody.hubs TO owner_telemetry;
GRANT UPDATE (rider_last_lat, rider_last_lng, rider_last_ping_at)
    ON custody.dispatch_assignments TO owner_telemetry;
GRANT SELECT ON custody.orders TO owner_identity;
GRANT UPDATE (receiver_phone_e164, receiver_phone_changed_at) ON custody.orders TO owner_identity;
GRANT SELECT ON identity.country_configs TO owner_custody;
GRANT INSERT ON identity.audit_logs TO owner_custody;
GRANT USAGE ON SEQUENCE identity.audit_logs_id_seq TO owner_custody;

-- ---------- 9. SEED DATA ----------
SET ROLE owner_identity;

INSERT INTO identity.country_configs
    (country_code, currency_code, distance_unit, weight_unit, tax_regime,
     cod_advance_pct, free_rto_max_weight_kg, proximity_gate_meters)
VALUES
    ('IN', 'INR', 'KM', 'KG', 'GST', 15.00, 6.00, 500);

INSERT INTO identity.app_clients (client_id, name, allowed_roles, is_public_signup) VALUES
    ('RAWAANA_CUSTOMER',  'Customer App',     ARRAY['CUSTOMER'],                                TRUE),
    ('RAWAANA_RIDER',     'Rider App',        ARRAY['RIDER'],                                   TRUE),
    ('RAWAANA_DRIVER',    'Driver App',       ARRAY['DRIVER'],                                  TRUE),
    ('RAWAANA_FLEET',     'Fleet App',        ARRAY['FLEET_OWNER'],                             TRUE),
    ('RAWAANA_HUB',       'Hub App',          ARRAY['HUB_SUPERVISOR','HUB_MANAGER','CITY_EXECUTIVE'], FALSE),
    ('RAWAANA_FRANCHISE', 'Franchise App',    ARRAY['FRANCHISE_PARTNER'],                       FALSE),
    ('RAWAANA_ADMIN',     'Admin Tower',      ARRAY['ADMIN'],                                   FALSE);

RESET ROLE;

-- ---------- 10. UPGRADE PATH FOR EXISTING POSTGRES INSTANCES ----------
-- The canonical target for the MySQL pilot cutover is a rebuild from this file.
-- If an existing PostgreSQL instance must be upgraded in place instead, apply
-- each new column as: nullable add -> backfill -> verify -> SET NOT NULL. Example:
--   ALTER TABLE <schema>.orders ADD COLUMN fuzz_salt VARCHAR(32);
--   UPDATE <schema>.orders SET fuzz_salt = encode(gen_random_bytes(16), 'hex') WHERE fuzz_salt IS NULL;
--   ALTER TABLE <schema>.orders ALTER COLUMN fuzz_salt SET NOT NULL;
-- Same pattern applies to receiver_phone_at_booking (backfill from receiver_phone_e164).
