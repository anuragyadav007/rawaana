\set ON_ERROR_STOP on
-- Runs after the unchanged N/B suites and the two-connection race.
DO $$ BEGIN
 IF platform.int_value('otp.max_attempts') <> 5
 OR platform.int_value('billing.volumetric_divisor','IN') <> 5000
 OR platform.text_value('branding.waybill_prefix','IN') <> 'RW-'
 THEN RAISE EXCEPTION 'C1 FAILED: signed-off baseline changed'; END IF;
 RAISE NOTICE 'C1 PASS: seeded configuration preserves signed-off defaults';
END $$;

INSERT INTO identity.users(id,app_client_id,country_code,phone_e164,phone_verified)
VALUES ('00000000-0000-0000-0000-000000000021','RAWAANA_ADMIN','IN','+919000000021',TRUE),
       ('00000000-0000-0000-0000-000000000022','RAWAANA_ADMIN','IN','+919000000022',TRUE),
       ('00000000-0000-0000-0000-000000000023','RAWAANA_ADMIN','IN','+919000000023',TRUE),
       ('00000000-0000-0000-0000-000000000024','RAWAANA_ADMIN','IN','+919000000024',TRUE);
INSERT INTO identity.positions(id,title,department,scope_geo)
VALUES ('00000000-0000-0000-0000-000000000031','Trust maker','TRUST','{"type":"GLOBAL"}'),
       ('00000000-0000-0000-0000-000000000032','Trust checker','TRUST','{"type":"GLOBAL"}'),
       ('00000000-0000-0000-0000-000000000033','Ops staff','OPS','{"type":"GLOBAL"}'),
       ('00000000-0000-0000-0000-000000000034','Finance staff','FINANCE','{"type":"GLOBAL"}');
INSERT INTO identity.user_positions(user_id,position_id)
VALUES ('00000000-0000-0000-0000-000000000021','00000000-0000-0000-0000-000000000031'),
       ('00000000-0000-0000-0000-000000000022','00000000-0000-0000-0000-000000000032'),
       ('00000000-0000-0000-0000-000000000023','00000000-0000-0000-0000-000000000033'),
       ('00000000-0000-0000-0000-000000000024','00000000-0000-0000-0000-000000000034');
CREATE TEMP TABLE config_test_tokens(label TEXT PRIMARY KEY, token UUID NOT NULL);
GRANT SELECT, INSERT ON config_test_tokens TO svc_identity;
SET ROLE svc_identity;
INSERT INTO config_test_tokens VALUES
 ('maker',identity.issue_session('00000000-0000-0000-0000-000000000021','RAWAANA_ADMIN','config-test',60)),
 ('checker',identity.issue_session('00000000-0000-0000-0000-000000000022','RAWAANA_ADMIN','config-test',60)),
 ('ops',identity.issue_session('00000000-0000-0000-0000-000000000023','RAWAANA_ADMIN','config-test',60)),
 ('finance',identity.issue_session('00000000-0000-0000-0000-000000000024','RAWAANA_ADMIN','config-test',60));
DO $$
DECLARE v_maker UUID; v_checker UUID; v_ops UUID; v_version INTEGER;
BEGIN
 SELECT token INTO v_maker FROM config_test_tokens WHERE label='maker';
 SELECT token INTO v_checker FROM config_test_tokens WHERE label='checker';
 SELECT token INTO v_ops FROM config_test_tokens WHERE label='ops';
 BEGIN
  PERFORM platform.propose_config('otp.max_attempts','GLOBAL','2',now(),
     'Authorized proposal with full reason',v_ops);
  RAISE EXCEPTION 'C2 FAILED: wrong department proposed security rule';
 EXCEPTION WHEN OTHERS THEN
  IF SQLERRM NOT LIKE '%config_proposer_forbidden%' THEN RAISE; END IF;
 END;
 v_version := platform.propose_config('otp.max_attempts','GLOBAL','2',now(),
    'Reduce OTP attempts for this test',v_maker);
 IF platform.int_value('otp.max_attempts') <> 5 THEN RAISE EXCEPTION 'C2 FAILED: proposal went live early'; END IF;
 BEGIN
  PERFORM platform.review_config('otp.max_attempts','GLOBAL',v_version,TRUE,
    'Self approval must remain forbidden',v_maker);
  RAISE EXCEPTION 'C2 FAILED: maker approved own proposal';
 EXCEPTION WHEN OTHERS THEN
  IF SQLERRM NOT LIKE '%maker_checker_conflict%' THEN RAISE; END IF;
 END;
 PERFORM platform.review_config('otp.max_attempts','GLOBAL',v_version,TRUE,
    'Independent trust approval recorded',v_checker);
 IF platform.int_value('otp.max_attempts') <> 2 THEN RAISE EXCEPTION 'C2 FAILED: approved value inactive'; END IF;
 RAISE NOTICE 'C2 PASS: department scope, maker-checker, version activation';
END $$;
RESET ROLE;

SET ROLE svc_identity;
DO $$
DECLARE v_finance UUID := (SELECT token FROM config_test_tokens WHERE label='finance');
BEGIN
 BEGIN
  PERFORM platform.propose_config('finance.booking_revenue_account','GLOBAL',
    '"00000000-0000-0000-0000-00000000e002"',now(),
    'Asset account must not become revenue',v_finance);
  RAISE EXCEPTION 'C3 FAILED: asset account accepted as revenue';
 EXCEPTION WHEN OTHERS THEN
  IF SQLERRM NOT LIKE '%invalid_finance_account_role%' THEN RAISE; END IF;
 END;
 RAISE NOTICE 'C3 PASS: ledger account roles validated before proposal';
END $$;
RESET ROLE;

INSERT INTO custody.orders(id,waybill_number,app_client_id,sender_user_id,
 receiver_phone_e164,receiver_phone_at_booking,sensitivity_tier,service_mode,
 origin_country,destination_country,status)
VALUES ('00000000-0000-0000-0000-0000000000ba','RW-CONFIG-OTP',
 'RAWAANA_CUSTOMER','00000000-0000-0000-0000-000000000001',
 '+919000000001','+919000000001','STANDARD','EXPRESS','IN','IN','BOOKED');
INSERT INTO identity.tracking_otps(order_id,intended_phone,issuance_version,otp_hash,is_used,expires_at)
VALUES ('00000000-0000-0000-0000-0000000000ba','+919000000001',1,
 public.crypt('1234',public.gen_salt('bf')),FALSE,now()+interval '15 minutes');
SET ROLE svc_identity;
DO $$
DECLARE v_token UUID := (SELECT token FROM wave1_test_sessions WHERE label='customer');
BEGIN
 IF identity.verify_otp_and_grant('00000000-0000-0000-0000-0000000000ba','bad',v_token) <> 'INVALID'
 OR identity.verify_otp_and_grant('00000000-0000-0000-0000-0000000000ba','bad',v_token) <> 'INVALID'
 OR identity.verify_otp_and_grant('00000000-0000-0000-0000-0000000000ba','bad',v_token) <> 'LOCKED'
 THEN RAISE EXCEPTION 'C4 FAILED: OTP function did not use approved limit'; END IF;
 RAISE NOTICE 'C4 PASS: live OTP function uses newly approved limit';
END $$;
RESET ROLE;

DO $$ BEGIN
 IF NOT EXISTS (SELECT 1 FROM platform.config_events WHERE config_key='otp.max_attempts' AND action='APPROVED')
 THEN RAISE EXCEPTION 'C5 FAILED: audit event missing'; END IF;
 RAISE NOTICE 'C5 PASS: immutable review event recorded';
END $$;

SET ROLE svc_identity;
DO $$ BEGIN
 BEGIN
  UPDATE platform.config_versions SET value='99' WHERE config_key='otp.max_attempts';
  RAISE EXCEPTION 'C6 FAILED: runtime edited approved configuration';
 EXCEPTION WHEN insufficient_privilege THEN
  RAISE NOTICE 'C6 PASS: runtime has no direct configuration writes';
 END;
END $$;
RESET ROLE;

SELECT 'wave1_step2_5 configuration verification complete' AS status;
