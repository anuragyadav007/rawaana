\set ON_ERROR_STOP on

BEGIN;
SET LOCAL ROLE owner_platform;
INSERT INTO platform.config_definitions
 (config_key,value_type,min_integer,max_integer,proposer_department,approver_department)
VALUES ('quote.ttl_minutes','INTEGER',1,1440,'GROWTH','FINANCE');
COMMIT;

-- ---------- Rate cards (reference data; admin CRUD + governed approval later) ----------
SET ROLE owner_order;
CREATE TABLE IF NOT EXISTS order_billing.rate_cards (
    rate_card_id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    merchant_id UUID REFERENCES identity.users(id),   -- NULL = default rate for all merchants
    origin_country CHAR(2) NOT NULL,
    destination_country CHAR(2) NOT NULL,
    service_mode VARCHAR(20) NOT NULL,
    min_weight_minor BIGINT NOT NULL DEFAULT 0,       -- chargeable grams, inclusive
    max_weight_minor BIGINT,                           -- exclusive; NULL = unbounded
    amount_minor BIGINT NOT NULL CHECK (amount_minor > 0),
    currency_code CHAR(3) NOT NULL,
    rule_version INT NOT NULL DEFAULT 1,
    effective_from TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    effective_to TIMESTAMPTZ,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- ---------- Quote creation ----------
CREATE OR REPLACE FUNCTION order_billing.create_quote(p_merchant_session UUID, p_spec JSONB)
RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = order_billing, pg_temp AS $$
DECLARE
    v_principal RECORD; v_user RECORD; v_rate RECORD;
    v_merchant_id UUID; v_fp VARCHAR(64);
    v_quote_id UUID := gen_random_uuid();
    v_weight BIGINT; v_ttl INT;
BEGIN
    SELECT * INTO v_principal FROM identity.verify_session_scoped(p_merchant_session);
    IF NOT FOUND THEN RAISE EXCEPTION 'invalid_session'; END IF;
    IF v_principal.auth_method <> 'MERCHANT_API' THEN RAISE EXCEPTION 'wrong_auth_method'; END IF;

    SELECT id, account_type, status, kyc_level, phone_verified, email_verified INTO v_user
    FROM identity.users WHERE id = v_principal.user_id;
    IF NOT FOUND THEN RAISE EXCEPTION 'invalid_session'; END IF;
    IF v_user.account_type <> 'BUSINESS' OR v_user.status <> 'ACTIVE'
       OR v_user.kyc_level <> 'VERIFIED' OR NOT v_user.phone_verified OR NOT v_user.email_verified THEN
        RAISE EXCEPTION 'not_a_verified_merchant';
    END IF;
    v_merchant_id := v_user.id;

    IF p_spec->>'origin_country' IS NULL OR p_spec->>'destination_country' IS NULL
       OR p_spec->>'service_mode' IS NULL OR p_spec->>'currency_code' IS NULL
       OR p_spec->>'chargeable_weight_minor' IS NULL THEN
        RAISE EXCEPTION 'quote_spec_incomplete';
    END IF;
    v_weight := (p_spec->>'chargeable_weight_minor')::bigint;

    -- Merchant-specific rate first, then default; cheapest match wins
    SELECT * INTO v_rate
    FROM order_billing.rate_cards
    WHERE (merchant_id = v_merchant_id OR merchant_id IS NULL)
      AND origin_country = p_spec->>'origin_country'
      AND destination_country = p_spec->>'destination_country'
      AND service_mode = p_spec->>'service_mode'
      AND currency_code = p_spec->>'currency_code'
      AND v_weight >= min_weight_minor
      AND (max_weight_minor IS NULL OR v_weight < max_weight_minor)
      AND effective_from <= NOW()
      AND (effective_to IS NULL OR effective_to > NOW())
    ORDER BY (merchant_id IS NULL) ASC, amount_minor ASC
    LIMIT 1;
    IF NOT FOUND THEN RAISE EXCEPTION 'no_rate_found'; END IF;

    -- Fingerprint uses the rate card's rule_version so compose_booking's
    -- recomputation (from the stored quote) matches exactly.
    v_fp := order_billing.priced_fingerprint(
        p_spec->>'origin_country', p_spec->>'destination_country',
        p_spec->>'origin_postal', p_spec->>'destination_postal',
        p_spec->>'service_mode', p_spec->>'currency_code',
        v_rate.rule_version, v_weight);

    v_ttl := platform.int_value('quote.ttl_minutes');   -- fail closed if missing/unapproved

    INSERT INTO order_billing.quotes
        (quote_id, merchant_id, priced_fingerprint, amount_minor, currency_code, rule_version,
         origin_country, destination_country, origin_postal, destination_postal, service_mode,
         expires_at, chargeable_weight_minor)
    VALUES
        (v_quote_id, v_merchant_id, v_fp, v_rate.amount_minor, v_rate.currency_code, v_rate.rule_version,
         p_spec->>'origin_country', p_spec->>'destination_country', p_spec->>'origin_postal',
         p_spec->>'destination_postal', p_spec->>'service_mode',
         NOW() + make_interval(mins => v_ttl), v_weight);

    RETURN jsonb_build_object(
        'quote_id', v_quote_id, 'amount_minor', v_rate.amount_minor,
        'currency_code', v_rate.currency_code, 'rule_version', v_rate.rule_version,
        'priced_fingerprint', v_fp, 'expires_at', NOW() + make_interval(mins => v_ttl));
END;
$$;

-- ---------- Order status by waybill (merchant-owned) ----------
CREATE OR REPLACE FUNCTION order_billing.get_merchant_order(p_merchant_session UUID, p_waybill VARCHAR)
RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = order_billing, pg_temp AS $$
DECLARE
    v_principal RECORD; v_order RECORD; v_pieces JSONB;
BEGIN
    SELECT * INTO v_principal FROM identity.verify_session_scoped(p_merchant_session);
    IF NOT FOUND THEN RAISE EXCEPTION 'invalid_session'; END IF;
    IF v_principal.auth_method <> 'MERCHANT_API' THEN RAISE EXCEPTION 'wrong_auth_method'; END IF;

    SELECT * INTO v_order FROM custody.orders WHERE waybill_number = p_waybill;
    IF NOT FOUND THEN RAISE EXCEPTION 'order_not_found'; END IF;
    IF v_order.merchant_business_id IS DISTINCT FROM v_principal.user_id THEN RAISE EXCEPTION 'order_not_owned'; END IF;

    SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'piece_id', oi.id, 'piece_number', oi.piece_number, 'status', oi.status)), '[]'::jsonb)
    INTO v_pieces FROM custody.order_items oi WHERE oi.order_id = v_order.id;

    RETURN jsonb_build_object(
        'order_id', v_order.id, 'waybill', v_order.waybill_number, 'status', v_order.status,
        'accepted_amount_minor', v_order.accepted_amount_minor,
        'accepted_currency', v_order.accepted_currency,
        'accepted_rule_version', v_order.accepted_rule_version,
        'created_at', v_order.created_at, 'pieces', v_pieces);
END;
$$;
RESET ROLE;

-- ---------- Grants ----------
REVOKE ALL ON FUNCTION order_billing.create_quote(UUID, JSONB) FROM PUBLIC;
REVOKE ALL ON FUNCTION order_billing.get_merchant_order(UUID, VARCHAR) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION order_billing.create_quote(UUID, JSONB) TO svc_order;
GRANT EXECUTE ON FUNCTION order_billing.get_merchant_order(UUID, VARCHAR) TO svc_order;
GRANT EXECUTE ON FUNCTION platform.int_value(TEXT,TEXT) TO owner_order;
