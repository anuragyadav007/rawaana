\set ON_ERROR_STOP on
BEGIN;
SET LOCAL ROLE owner_platform;
INSERT INTO platform.config_definitions VALUES
 ('otp.login_length','INTEGER',6,6,'TRUST','TRUST'),
 ('otp.login_ttl_seconds','INTEGER',1,900,'TRUST','TRUST'),
 ('otp.login_max_attempts','INTEGER',1,20,'TRUST','TRUST'),
 ('otp.issue_cooldown_seconds','INTEGER',1,3600,'TRUST','TRUST'),
 ('otp.issue_rate_limit','INTEGER',1,100,'TRUST','TRUST'),
 ('otp.issue_window_seconds','INTEGER',1,86400,'TRUST','TRUST'),
 ('otp.test_mode','INTEGER',0,1,'TRUST','TRUST'),
 ('session.interactive_ttl_minutes','INTEGER',1,1440,'TRUST','TRUST');

SET LOCAL ROLE owner_identity;
CREATE TABLE identity.login_otps (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 app_client_id varchar(50) NOT NULL REFERENCES identity.app_clients,
 phone_e164 varchar(20) NOT NULL CHECK (phone_e164 ~ '^\+[1-9][0-9]{6,14}$'),
 otp_hash text NOT NULL,
 attempt_count integer NOT NULL DEFAULT 0 CHECK (attempt_count >= 0),
 is_used boolean NOT NULL DEFAULT false,
 issued_at timestamptz NOT NULL,
 expires_at timestamptz NOT NULL CHECK (expires_at > issued_at)
);
CREATE UNIQUE INDEX login_otp_current ON identity.login_otps(app_client_id,phone_e164) WHERE NOT is_used;
CREATE INDEX login_otp_latest ON identity.login_otps(app_client_id,phone_e164,issued_at DESC);
CREATE TABLE identity.comms_outbox (
 id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
 otp_id uuid NOT NULL UNIQUE REFERENCES identity.login_otps,
 channel text NOT NULL,
 phone_e164 varchar(20) NOT NULL,
 payload jsonb NOT NULL,
 created_at timestamptz NOT NULL DEFAULT now(),
 sent_at timestamptz
);
-- Request contract has no country field. Match the longest provisioned phone prefix.
CREATE TABLE identity.signup_phone_prefixes (
 prefix text PRIMARY KEY CHECK (prefix ~ '^\+[1-9][0-9]*$'),
 country_code char(2) NOT NULL REFERENCES identity.country_configs
);
INSERT INTO identity.signup_phone_prefixes VALUES ('+91','IN');
CREATE TABLE identity.login_request_windows (
 phone_e164 varchar(20) PRIMARY KEY,
 started_at timestamptz NOT NULL,
 attempts integer NOT NULL
);

CREATE FUNCTION identity.login_policy() RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog,pg_temp AS $$
 SELECT jsonb_build_object(
 'clients',(SELECT jsonb_agg(client_id ORDER BY client_id) FROM identity.app_clients),
 'length',platform.int_value('otp.login_length'),
 'otp_ttl',platform.int_value('otp.login_ttl_seconds'),
 'max_attempts',platform.int_value('otp.login_max_attempts'),
 'cooldown',platform.int_value('otp.issue_cooldown_seconds'),
 'rate_limit',platform.int_value('otp.issue_rate_limit'),
 'window_seconds',platform.int_value('otp.issue_window_seconds'),
 'test_mode',platform.int_value('otp.test_mode') = 1,
 'interactive_ttl',platform.int_value('session.interactive_ttl_minutes'),
 'merchant_ttl',platform.int_value('session.merchant_api_ttl_minutes'),
 'hmac_skew',platform.int_value('api.hmac_max_skew_seconds'))
$$;

-- Called as a separate autocommit operation by the HTTP rate limiter. One row
-- per phone across app partitions and service replicas, including cooldown hits.
CREATE FUNCTION identity.consume_login_request(p_phone text) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog,pg_temp AS $$
DECLARE
 limit_count int := platform.int_value('otp.issue_rate_limit');
 window_size interval := make_interval(secs => platform.int_value('otp.issue_window_seconds')::int);
BEGIN
 IF p_phone IS NULL OR p_phone !~ '^\+[1-9][0-9]{6,14}$' THEN RAISE EXCEPTION 'invalid_e164'; END IF;
 INSERT INTO identity.login_request_windows AS w VALUES(p_phone,statement_timestamp(),1)
 ON CONFLICT(phone_e164) DO UPDATE SET
 attempts = CASE WHEN w.started_at + window_size <= statement_timestamp() THEN 1 ELSE w.attempts+1 END,
 started_at = CASE WHEN w.started_at + window_size <= statement_timestamp() THEN statement_timestamp() ELSE w.started_at END
 WHERE w.started_at + window_size <= statement_timestamp() OR w.attempts < limit_count;
 RETURN FOUND;
END $$;

CREATE FUNCTION identity.issue_login_otp(p_app_client_id varchar,p_phone_e164 varchar)
RETURNS TABLE(otp_id uuid,expires_at timestamptz,otp_plaintext text,expires_in_seconds int)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog,pg_temp AS $$
DECLARE
 digits int := platform.int_value('otp.login_length');
 ttl int := platform.int_value('otp.login_ttl_seconds');
 cooldown int := platform.int_value('otp.issue_cooldown_seconds');
 challenge uuid := gen_random_uuid(); code text := ''; octet int; issued timestamptz;
BEGIN
 IF NOT EXISTS (SELECT FROM identity.app_clients WHERE client_id=p_app_client_id) THEN RAISE EXCEPTION 'app_client_not_found'; END IF;
 IF p_phone_e164 IS NULL OR p_phone_e164 !~ '^\+[1-9][0-9]{6,14}$' THEN RAISE EXCEPTION 'invalid_e164'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended(p_app_client_id || ':' || p_phone_e164,0));
 issued := clock_timestamp();
 IF EXISTS (SELECT FROM identity.login_otps o WHERE o.app_client_id=p_app_client_id AND o.phone_e164=p_phone_e164
     AND o.issued_at > issued - make_interval(secs=>cooldown)) THEN RAISE EXCEPTION 'otp_cooldown'; END IF;
 WHILE length(code)<digits LOOP
   octet := get_byte(public.gen_random_bytes(1),0);
   IF octet < 250 THEN code := code || (octet % 10)::text; END IF;
 END LOOP;
 UPDATE identity.login_otps o SET is_used=true WHERE o.app_client_id=p_app_client_id AND o.phone_e164=p_phone_e164 AND NOT o.is_used;
 expires_at := issued + make_interval(secs=>ttl);
 INSERT INTO identity.login_otps(id,app_client_id,phone_e164,otp_hash,issued_at,expires_at)
 VALUES(challenge,p_app_client_id,p_phone_e164,public.crypt(code,public.gen_salt('bf')),issued,expires_at);
 INSERT INTO identity.comms_outbox(otp_id,channel,phone_e164,payload)
 VALUES(challenge,'OTP_LOGIN',p_phone_e164,jsonb_build_object('otp',code,'app_client_id',p_app_client_id,'expires_at',expires_at));
 otp_id := challenge;
 expires_in_seconds := ttl;
 otp_plaintext := CASE WHEN platform.int_value('otp.test_mode')=1 THEN code END;
 RETURN NEXT;
END $$;

CREATE FUNCTION identity.verify_login_otp(p_app_client_id varchar,p_phone_e164 varchar,p_otp_plain text,p_device_id varchar)
RETURNS TABLE(status text,session_token uuid,user_id uuid,session_expires_at timestamptz)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog,pg_temp AS $$
DECLARE
 signup boolean; challenge identity.login_otps%ROWTYPE; actor identity.users%ROWTYPE; country char(2);
 max_attempts int := platform.int_value('otp.login_max_attempts');
 ttl int := platform.int_value('session.interactive_ttl_minutes');
BEGIN
 SELECT is_public_signup INTO STRICT signup FROM identity.app_clients WHERE client_id=p_app_client_id;
 IF p_phone_e164 IS NULL OR p_phone_e164 !~ '^\+[1-9][0-9]{6,14}$' THEN RAISE EXCEPTION 'invalid_e164'; END IF;
 IF p_device_id IS NULL OR length(btrim(p_device_id)) NOT BETWEEN 1 AND 50 THEN RAISE EXCEPTION 'invalid_device'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended(p_app_client_id || ':' || p_phone_e164,0));
 SELECT * INTO challenge FROM identity.login_otps o WHERE o.app_client_id=p_app_client_id AND o.phone_e164=p_phone_e164 AND NOT o.is_used FOR UPDATE;
 IF NOT FOUND OR challenge.expires_at <= clock_timestamp() THEN status := 'OTP_EXPIRED';
 ELSIF challenge.attempt_count >= max_attempts THEN status := 'OTP_LOCKED';
 ELSIF public.crypt(p_otp_plain,challenge.otp_hash) IS DISTINCT FROM challenge.otp_hash THEN
   UPDATE identity.login_otps SET attempt_count=attempt_count+1 WHERE id=challenge.id;
   status := 'INVALID_OTP';
 ELSE
   UPDATE identity.login_otps SET is_used=true WHERE id=challenge.id;
   SELECT * INTO actor FROM identity.users u WHERE u.app_client_id=p_app_client_id AND u.phone_e164=p_phone_e164 FOR UPDATE;
   IF NOT FOUND THEN
     IF NOT signup THEN status := 'SIGNUP_NOT_ALLOWED'; RETURN NEXT; RETURN; END IF;
     SELECT country_code INTO country FROM identity.signup_phone_prefixes WHERE starts_with(p_phone_e164,prefix) ORDER BY length(prefix) DESC LIMIT 1;
     IF NOT FOUND THEN RAISE EXCEPTION 'signup_country_unconfigured'; END IF;
     INSERT INTO identity.users(app_client_id,country_code,phone_e164,phone_verified)
       VALUES(p_app_client_id,country,p_phone_e164,true) RETURNING * INTO actor;
   ELSIF actor.status <> 'ACTIVE' THEN status := 'ACCOUNT_NOT_ACTIVE'; RETURN NEXT; RETURN;
   ELSE UPDATE identity.users SET phone_verified=true WHERE id=actor.id AND NOT phone_verified;
   END IF;
   status := 'OK'; user_id := actor.id; session_token := gen_random_uuid();
   session_expires_at := clock_timestamp()+make_interval(mins=>ttl);
   INSERT INTO identity.active_sessions(id_digest,user_id,app_client_id,device_id,expires_at,auth_method)
     VALUES(public.digest(session_token::text,'sha256'),actor.id,p_app_client_id,p_device_id,session_expires_at,'INTERACTIVE');
 END IF;
 RETURN NEXT;
EXCEPTION WHEN no_data_found THEN RAISE EXCEPTION 'app_client_not_found';
END $$;
REVOKE ALL ON FUNCTION identity.login_policy(),identity.consume_login_request(text),identity.issue_login_otp(varchar,varchar),identity.verify_login_otp(varchar,varchar,text,varchar) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION identity.login_policy(),identity.consume_login_request(text),identity.issue_login_otp(varchar,varchar),identity.verify_login_otp(varchar,varchar,text,varchar),identity.verify_session_scoped(uuid),identity.authenticate_merchant_api(text,text,text,text,text,text,text) TO svc_identity;
COMMIT;
