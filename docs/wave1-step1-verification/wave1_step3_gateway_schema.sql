\set ON_ERROR_STOP on
-- The gateway reads approved rate limits through the existing Step 2.5 reader.
BEGIN;
GRANT USAGE ON SCHEMA platform TO svc_gateway;
GRANT EXECUTE ON FUNCTION platform.int_value(TEXT,TEXT) TO svc_gateway;
SET LOCAL ROLE owner_platform;
INSERT INTO platform.config_definitions VALUES
 ('gateway.rate_limit.auth_otp_per_minute','INTEGER',1,100000,'TRUST','TRUST'),
 ('gateway.rate_limit.merchant_per_minute','INTEGER',1,100000,'TRUST','TRUST'),
 ('gateway.rate_limit.default_per_minute','INTEGER',1,100000,'TRUST','TRUST');
SET LOCAL ROLE owner_identity;
CREATE FUNCTION identity.get_merchant_profile(p_session_token UUID)
RETURNS TABLE (merchant_user_id UUID, account_type VARCHAR(20), kyc_level VARCHAR(20),
 phone_verified BOOLEAN, email_verified BOOLEAN, status VARCHAR(20))
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = identity,pg_temp AS $$
DECLARE principal RECORD;
BEGIN
 SELECT * INTO principal FROM identity.verify_session_scoped(p_session_token);
 IF NOT FOUND THEN RAISE EXCEPTION 'invalid_session'; END IF;
 IF principal.auth_method <> 'MERCHANT_API' THEN RAISE EXCEPTION 'wrong_auth_method'; END IF;
 RETURN QUERY SELECT u.id,u.account_type,u.kyc_level,u.phone_verified,u.email_verified,u.status
 FROM identity.users u WHERE u.id=principal.user_id;
END;
$$;
REVOKE ALL ON FUNCTION identity.get_merchant_profile(UUID) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION identity.get_merchant_profile(UUID) TO svc_identity;
COMMIT;
