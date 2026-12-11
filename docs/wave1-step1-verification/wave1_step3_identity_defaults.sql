\set ON_ERROR_STOP on
-- Apply once with two distinct, active, globally scoped TRUST staff sessions.
\getenv maker IDENTITY_CONFIG_MAKER
\getenv checker IDENTITY_CONFIG_CHECKER
BEGIN;
SET LOCAL ROLE svc_identity;
WITH defaults(key,value) AS (VALUES
 ('otp.login_length',6),('otp.login_ttl_seconds',300),('otp.login_max_attempts',5),
 ('otp.issue_cooldown_seconds',30),('otp.issue_rate_limit',10),('otp.issue_window_seconds',300),
 ('otp.test_mode',0),('session.interactive_ttl_minutes',60)
), proposals AS MATERIALIZED (
 SELECT key, platform.propose_config(key,'GLOBAL',to_jsonb(value),now(),
   'Provision Wave 1 interactive login policy',:'maker'::uuid) AS version FROM defaults
)
SELECT platform.review_config(key,'GLOBAL',version,true,'Approve initial interactive login policy',:'checker'::uuid) FROM proposals;
COMMIT;
