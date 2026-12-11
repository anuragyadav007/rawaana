\set ON_ERROR_STOP on
-- ============================================================
-- RAWAANA WAVE 1 STEP 2 — B-CASE HARNESS
-- Run after the full Step 1 + Step 2 migrations. CI must also re-run the
-- Step 1 N-harness against the Step 2-migrated database (order below).
-- ============================================================

SET rawaana.kms_key = 'wave1-step2-test-kms-key';   -- CI/test only; production injects via KMS bootstrap

DROP TABLE IF EXISTS wave1_step2_sessions;
CREATE TABLE wave1_step2_sessions (label TEXT PRIMARY KEY, token UUID NOT NULL);
DROP TABLE IF EXISTS wave1_step2_state;
CREATE TABLE wave1_step2_state (label TEXT PRIMARY KEY, val TEXT NOT NULL);
GRANT SELECT ON wave1_step2_sessions TO svc_order, svc_custody;
GRANT SELECT, INSERT ON wave1_step2_sessions TO svc_identity;
GRANT SELECT, INSERT, UPDATE ON wave1_step2_state TO svc_order;
GRANT SELECT ON wave1_step2_state TO svc_custody;

-- ================= FIXTURES =================
INSERT INTO identity.users (id, app_client_id, country_code, phone_e164, phone_verified, email, email_verified, account_type, kyc_level, status) VALUES
 ('00000000-0000-0000-0000-000000000011','RAWAANA_CUSTOMER','IN','+919000000011',TRUE,'m1@test.rawaana.in',TRUE,'BUSINESS','VERIFIED','ACTIVE'),
 ('00000000-0000-0000-0000-000000000012','RAWAANA_CUSTOMER','IN','+919000000012',TRUE,'m2@test.rawaana.in',FALSE,'BUSINESS','VERIFIED','ACTIVE'),
 ('00000000-0000-0000-0000-000000000013','RAWAANA_RIDER','IN','+919000000013',TRUE,NULL,FALSE,'INDIVIDUAL','NONE','ACTIVE'),
 ('00000000-0000-0000-0000-000000000014','RAWAANA_HUB','IN','+919000000014',TRUE,NULL,FALSE,'INDIVIDUAL','NONE','ACTIVE')
ON CONFLICT DO NOTHING;

INSERT INTO identity.merchant_api_keys (key_id, merchant_user_id, key_secret_encrypted, key_secret_digest, status)
VALUES ('rk_test_b1key', '00000000-0000-0000-0000-000000000011',
        public.pgp_sym_encrypt('b1-test-secret-value', current_setting('rawaana.kms_key')),
        public.digest('b1-test-secret-value', 'sha256'), 'ACTIVE')
ON CONFLICT DO NOTHING;

INSERT INTO finance.ledger_accounts (id, name, type, currency_code) VALUES
 ('00000000-0000-0000-0000-00000000e101','Merchant Wallet M1','LIABILITY','INR'),
 ('00000000-0000-0000-0000-00000000e002','Fixture Cash','ASSET','INR')
ON CONFLICT DO NOTHING;

INSERT INTO finance.merchant_wallets (merchant_id, ledger_account_id, currency_code, balance_minor)
VALUES ('00000000-0000-0000-0000-000000000011','00000000-0000-0000-0000-00000000e101','INR',100000)
ON CONFLICT DO NOTHING;

-- Top-up journal so the liability equation holds from the start
INSERT INTO finance.ledger_journals (transaction_id, request_fingerprint, reference_type, description)
VALUES ('00000000-0000-0000-0000-00000000f001','fixture-topup','TOPUP','Test top-up');
INSERT INTO finance.ledger_entries (transaction_id, account_id, amount_minor) VALUES
 ('00000000-0000-0000-0000-00000000f001','00000000-0000-0000-0000-00000000e002', 100000),
 ('00000000-0000-0000-0000-00000000f001','00000000-0000-0000-0000-00000000e101',-100000);

-- Quotes: priced fingerprint computed once and reused by booking requests
DO $$
DECLARE v_fp VARCHAR(64); v_priced JSONB;
BEGIN
    v_priced := jsonb_build_object(
        'origin_country','IN','destination_country','IN','origin_postal','144001','destination_postal','110006',
        'service_mode','EXPRESS','weight_summary_kg',2.5,'currency_code','INR','rule_version',1);
    v_fp := encode(sha256(v_priced::text::bytea), 'hex');
    INSERT INTO order_billing.quotes
        (quote_id, merchant_id, priced_fingerprint, amount_minor, currency_code, rule_version,
         origin_country, destination_country, origin_postal, destination_postal, service_mode, expires_at) VALUES
     ('00000000-0000-0000-0000-000000000a01','00000000-0000-0000-0000-000000000011',v_fp,60000,'INR',1,'IN','IN','144001','110006','EXPRESS',NOW()+INTERVAL '1 hour'),
     ('00000000-0000-0000-0000-000000000a02','00000000-0000-0000-0000-000000000011',v_fp,90000,'INR',1,'IN','IN','144001','110006','EXPRESS',NOW()+INTERVAL '1 hour'),
     ('00000000-0000-0000-0000-000000000a03','00000000-0000-0000-0000-000000000011',v_fp,40000,'INR',1,'IN','IN','144001','110006','EXPRESS',NOW()+INTERVAL '1 hour'),
     ('00000000-0000-0000-0000-000000000a04','00000000-0000-0000-0000-000000000011',v_fp,100,'INR',1,'IN','IN','144001','110006','EXPRESS',NOW()+INTERVAL '1 hour'),
     ('00000000-0000-0000-0000-000000000a05','00000000-0000-0000-0000-000000000011',v_fp,60000,'INR',1,'IN','IN','144001','110006','EXPRESS',NOW()-INTERVAL '1 hour'),
     ('00000000-0000-0000-0000-000000000a06','00000000-0000-0000-0000-000000000011','deadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeef',60000,'INR',1,'IN','IN','144001','110006','EXPRESS',NOW()+INTERVAL '1 hour'),
     ('00000000-0000-0000-0000-000000000a07','00000000-0000-0000-0000-000000000012',v_fp,60000,'INR',1,'IN','IN','144001','110006','EXPRESS',NOW()+INTERVAL '1 hour');
    INSERT INTO wave1_step2_state (label, val) VALUES ('priced_json', v_priced::text);
END $$;

-- Interactive + service sessions used by later cases
SET ROLE svc_identity;
INSERT INTO wave1_step2_sessions (label, token) VALUES
 ('merchant_interactive', identity.issue_session('00000000-0000-0000-0000-000000000011','RAWAANA_CUSTOMER','harness',60)),
 ('rider_b',              identity.issue_session('00000000-0000-0000-0000-000000000013','RAWAANA_RIDER','harness',60)),
 ('hub_b',                identity.issue_session('00000000-0000-0000-0000-000000000014','RAWAANA_HUB','harness',60));
RESET ROLE;

-- Unverified-business MERCHANT_API session (fixture-simulated issuance) for B11
DO $$
DECLARE v_tok UUID := gen_random_uuid();
BEGIN
    INSERT INTO identity.active_sessions (id_digest, user_id, app_client_id, device_id, expires_at, auth_method)
    VALUES (public.digest(v_tok::text,'sha256'),'00000000-0000-0000-0000-000000000012','RAWAANA_CUSTOMER',
            'merchant-api', NOW()+INTERVAL '15 minutes','MERCHANT_API');
    INSERT INTO wave1_step2_sessions (label, token) VALUES ('merchant_unverified', v_tok);
END $$;

-- ================= B1: merchant API authentication inside Identity =================
DO $$
DECLARE
    v_key_id TEXT := 'rk_test_b1key';
    v_secret TEXT := 'b1-test-secret-value';
    v_path TEXT := '/v1/merchant/shipments?pieces=1&service_mode=EXPRESS';   -- query params are signed
    v_ts TEXT; v_nonce TEXT; v_body_hash TEXT; v_canonical TEXT; v_sig TEXT;
    v_result RECORD;
BEGIN
    v_ts := to_char(NOW() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS+00');
    v_nonce := gen_random_uuid()::text;
    v_body_hash := encode(sha256('{}'::bytea), 'hex');
    v_canonical := 'POST' || E'\n' || v_path || E'\n' || v_ts || E'\n' || v_nonce || E'\n' || v_body_hash;
    v_sig := encode(public.hmac(v_canonical::bytea, v_secret::bytea, 'sha256'), 'hex');

    SELECT * INTO v_result
    FROM identity.authenticate_merchant_api(v_key_id, 'POST', v_path, v_ts, v_nonce, v_body_hash, v_sig);
    IF NOT FOUND OR v_result.session_token IS NULL THEN RAISE EXCEPTION 'B1 FAILED: no session issued'; END IF;
    INSERT INTO wave1_step2_sessions (label, token) VALUES ('merchant_api', v_result.session_token);

    BEGIN  -- corrupted signature
        PERFORM identity.authenticate_merchant_api(v_key_id, 'POST', v_path, v_ts,
            gen_random_uuid()::text, v_body_hash, 'deadbeef' || substr(v_sig, 9));
        RAISE EXCEPTION 'B1 FAILED: invalid signature accepted';
    EXCEPTION WHEN OTHERS THEN
        IF SQLERRM NOT LIKE '%invalid_signature%' THEN RAISE EXCEPTION 'B1 FAILED unexpected: %', SQLERRM; END IF;
    END;

    BEGIN  -- replayed nonce
        PERFORM identity.authenticate_merchant_api(v_key_id, 'POST', v_path, v_ts, v_nonce, v_body_hash, v_sig);
        RAISE EXCEPTION 'B1 FAILED: replayed nonce accepted';
    EXCEPTION WHEN OTHERS THEN
        IF SQLERRM NOT LIKE '%replay_detected%' THEN RAISE EXCEPTION 'B1 FAILED unexpected: %', SQLERRM; END IF;
    END;

    BEGIN  -- stale timestamp
        PERFORM identity.authenticate_merchant_api(v_key_id, 'POST', v_path,
            to_char((NOW() - INTERVAL '10 minutes') AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS+00'),
            gen_random_uuid()::text, v_body_hash, v_sig);
        RAISE EXCEPTION 'B1 FAILED: stale timestamp accepted';
    EXCEPTION WHEN OTHERS THEN
        IF SQLERRM NOT LIKE '%stale_timestamp%' THEN RAISE EXCEPTION 'B1 FAILED unexpected: %', SQLERRM; END IF;
    END;

    RAISE NOTICE 'B1 PASS: HMAC verified inside Identity; bad signature, nonce replay, stale timestamp rejected';
END $$;

-- ================= B2: session scope separation =================
DO $$
DECLARE v_tok UUID; v_row RECORD;
BEGIN
    v_tok := (SELECT token FROM wave1_step2_sessions WHERE label = 'merchant_api');
    SELECT * INTO v_row FROM identity.verify_session(v_tok);
    IF FOUND THEN RAISE EXCEPTION 'B2 FAILED: Step 1 verifier accepted a MERCHANT_API token'; END IF;

    SELECT * INTO v_row FROM identity.verify_session_scoped(v_tok);
    IF NOT FOUND OR v_row.auth_method <> 'MERCHANT_API' THEN
        RAISE EXCEPTION 'B2 FAILED: scoped verifier did not return the MERCHANT_API session';
    END IF;

    v_tok := (SELECT token FROM wave1_step2_sessions WHERE label = 'merchant_interactive');
    SELECT * INTO v_row FROM identity.verify_session(v_tok);
    IF NOT FOUND THEN RAISE EXCEPTION 'B2 FAILED: INTERACTIVE session rejected by Step 1 verifier'; END IF;

    RAISE NOTICE 'B2 PASS: MERCHANT_API rejected by Step 1 verifier, visible to scoped verifier; INTERACTIVE unaffected';
END $$;

-- ================= B3: wallet booking is atomic =================
SET ROLE svc_order;
DO $$
DECLARE
    v_tok UUID; v_priced JSONB; v_req JSONB; v_resp JSONB;
BEGIN
    v_tok := (SELECT token FROM wave1_step2_sessions WHERE label = 'merchant_api');
    v_priced := (SELECT val FROM wave1_step2_state WHERE label = 'priced_json')::jsonb;
    v_req := jsonb_build_object(
        'priced', v_priced,
        'receiver', jsonb_build_object('name','Test Receiver','phone_e164','+919000000099','address_text','Test Addr Delhi'),
        'payment_mode','WALLET','sensitivity_tier','STANDARD',
        'pieces', jsonb_build_array(jsonb_build_object('weight_kg',2.5,'print_label',true)));

    v_resp := order_billing.compose_booking(v_tok, 'b3-idem-key-1', '00000000-0000-0000-0000-000000000a01', v_req);
    IF (v_resp->>'status') <> 'BOOKED' THEN RAISE EXCEPTION 'B3 FAILED: %', v_resp; END IF;
    IF (v_resp->'pieces'->0->>'label_url') IS NULL THEN RAISE EXCEPTION 'B3 FAILED: label not issued for paid booking'; END IF;

    INSERT INTO wave1_step2_state (label, val) VALUES
        ('b3_request', v_req::text),
        ('b3_order_id', v_resp->>'order_id'),
        ('b3_piece_1',  v_resp->'pieces'->0->>'piece_id'),
        ('b3_serial',   v_resp->'pieces'->0->>'barcode_serial');
    RAISE NOTICE 'B3 PASS: wallet booking atomic — order BOOKED, barcode allocated, label issued';
END $$;
RESET ROLE;

-- ================= B5: booking idempotency — replay vs conflict =================
SET ROLE svc_order;
DO $$
DECLARE
    v_tok UUID; v_req JSONB; v_resp JSONB; v_order TEXT;
BEGIN
    v_tok := (SELECT token FROM wave1_step2_sessions WHERE label = 'merchant_api');
    v_req := (SELECT val FROM wave1_step2_state WHERE label = 'b3_request')::jsonb;
    v_order := (SELECT val FROM wave1_step2_state WHERE label = 'b3_order_id');

    v_resp := order_billing.compose_booking(v_tok, 'b3-idem-key-1', '00000000-0000-0000-0000-000000000a01', v_req);
    IF NOT (v_resp->>'replay')::boolean OR (v_resp->>'order_id') <> v_order THEN
        RAISE EXCEPTION 'B5 FAILED: replay did not return the stored response: %', v_resp;
    END IF;

    v_req := jsonb_set(v_req, '{receiver,phone_e164}', '"+919000000098"');
    BEGIN
        PERFORM order_billing.compose_booking(v_tok, 'b3-idem-key-1', '00000000-0000-0000-0000-000000000a01', v_req);
        RAISE EXCEPTION 'B5 FAILED: changed request under same key accepted';
    EXCEPTION WHEN OTHERS THEN
        IF SQLERRM NOT LIKE '%idempotency_conflict%' THEN RAISE EXCEPTION 'B5 FAILED unexpected: %', SQLERRM; END IF;
    END;
    RAISE NOTICE 'B5 PASS: exact replay returns stored response; changed body conflicts';
END $$;
RESET ROLE;

-- ================= B4: insufficient funds leaves zero partial state =================
SET ROLE svc_order;
DO $$
DECLARE v_tok UUID; v_req JSONB;
BEGIN
    v_tok := (SELECT token FROM wave1_step2_sessions WHERE label = 'merchant_api');
    v_req := (SELECT val FROM wave1_step2_state WHERE label = 'b3_request')::jsonb;
    BEGIN
        PERFORM order_billing.compose_booking(v_tok, 'b4-key', '00000000-0000-0000-0000-000000000a02', v_req);
        RAISE EXCEPTION 'B4 FAILED: booking succeeded without funds';
    EXCEPTION WHEN OTHERS THEN
        IF SQLERRM NOT LIKE '%insufficient_funds%' THEN RAISE EXCEPTION 'B4 FAILED unexpected: %', SQLERRM; END IF;
    END;
END $$;
RESET ROLE;
DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM order_billing.booking_claims
               WHERE merchant_id = '00000000-0000-0000-0000-000000000011' AND idempotency_key = 'b4-key') THEN
        RAISE EXCEPTION 'B4 FAILED: claim persisted after rollback';
    END IF;
    RAISE NOTICE 'B4 PASS: insufficient funds rejected with zero partial state';
END $$;

-- ================= B6: serialized wallet exhaustion (no double spend) =================
SET ROLE svc_order;
DO $$
DECLARE v_tok UUID; v_req JSONB;
BEGIN
    v_tok := (SELECT token FROM wave1_step2_sessions WHERE label = 'merchant_api');
    v_req := (SELECT val FROM wave1_step2_state WHERE label = 'b3_request')::jsonb;

    PERFORM order_billing.compose_booking(v_tok, 'b6-key-1', '00000000-0000-0000-0000-000000000a03', v_req);
    BEGIN
        PERFORM order_billing.compose_booking(v_tok, 'b6-key-2', '00000000-0000-0000-0000-000000000a04', v_req);
        RAISE EXCEPTION 'B6 FAILED: second debit spent the same funds';
    EXCEPTION WHEN OTHERS THEN
        IF SQLERRM NOT LIKE '%insufficient_funds%' THEN RAISE EXCEPTION 'B6 FAILED unexpected: %', SQLERRM; END IF;
    END;
END $$;
RESET ROLE;
DO $$
DECLARE v_bal BIGINT;
BEGIN
    SELECT balance_minor INTO v_bal FROM finance.merchant_wallets
    WHERE merchant_id = '00000000-0000-0000-0000-000000000011';
    IF v_bal <> 0 THEN RAISE EXCEPTION 'B6 FAILED: balance after drain = %', v_bal; END IF;
    RAISE NOTICE 'B6 PASS: exhausted wallet rejects further bookings';
END $$;

-- ================= B12: LIABILITY equation =================
DO $$
DECLARE v_ok BOOLEAN;
BEGIN
    SELECT (w.balance_minor = -(SELECT COALESCE(SUM(e.amount_minor),0)
                                FROM finance.ledger_entries e WHERE e.account_id = w.ledger_account_id))
    INTO v_ok
    FROM finance.merchant_wallets w WHERE w.merchant_id = '00000000-0000-0000-0000-000000000011';
    IF NOT v_ok THEN RAISE EXCEPTION 'B12 FAILED: balance_minor <> -SUM(ledger entries)'; END IF;
    RAISE NOTICE 'B12 PASS: wallet LIABILITY equation holds (balance_minor = -SUM(amount_minor))';
END $$;

-- ================= B8: external gateway path — no money moves =================
SET ROLE svc_order;
DO $$
DECLARE
    v_tok UUID; v_priced JSONB; v_req JSONB; v_resp JSONB; v_order UUID;
BEGIN
    v_tok := (SELECT token FROM wave1_step2_sessions WHERE label = 'merchant_api');
    v_priced := (SELECT val FROM wave1_step2_state WHERE label = 'priced_json')::jsonb;
    v_req := jsonb_build_object(
        'priced', v_priced,
        'receiver', jsonb_build_object('name','Ext Receiver','phone_e164','+919000000097','address_text','Ext Addr'),
        'payment_mode','EXTERNAL_GATEWAY','sensitivity_tier','STANDARD',
        'pieces', jsonb_build_array(jsonb_build_object('weight_kg',2.5,'print_label',true)));

    v_resp := order_billing.compose_booking(v_tok, 'b8-idem-key', '00000000-0000-0000-0000-000000000a01', v_req);
    IF (v_resp->>'status') <> 'PENDING_PAYMENT' THEN RAISE EXCEPTION 'B8 FAILED: %', v_resp; END IF;
    IF (v_resp->'pieces'->0->>'label_url') IS NOT NULL THEN
        RAISE EXCEPTION 'B8 FAILED: label issued before payment';
    END IF;
    v_order := (v_resp->>'order_id')::uuid;
    INSERT INTO wave1_step2_state (label, val) VALUES
        ('b8_order_id', v_order::text),
        ('b8_piece_1',  v_resp->'pieces'->0->>'piece_id'),
        ('b8_alloc_req', public.uuid_generate_v5(order_billing.booking_ns(),
            '00000000-0000-0000-0000-000000000011:b8-idem-key:1')::text);

END $$;
RESET ROLE;
DO $$
DECLARE v_order UUID;
BEGIN
    v_order := (SELECT val FROM wave1_step2_state WHERE label = 'b8_order_id')::uuid;
    IF (SELECT count(*) FROM order_billing.payment_intents WHERE order_id = v_order) <> 1
       OR NOT EXISTS (SELECT 1 FROM order_billing.payment_intents
                      WHERE order_id = v_order AND status = 'REQUIRES_ACTION') THEN
        RAISE EXCEPTION 'B8 FAILED: expected exactly one REQUIRES_ACTION intent';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM order_billing.outbox WHERE payload->>'order_id' = v_order::text) THEN
        RAISE EXCEPTION 'B8 FAILED: outbox row missing';
    END IF;
    IF EXISTS (SELECT 1 FROM finance.ledger_journals
               WHERE reference_type = 'ORDER' AND reference_id = v_order) THEN
        RAISE EXCEPTION 'B8 FAILED: journal posted on external path';
    END IF;
    RAISE NOTICE 'B8 PASS: external path has one pending intent, outbox, no journal, and no label';
END $$;

-- ================= B9: expiry invalidates allocation atomically =================
SET ROLE svc_order;
DO $$
DECLARE v_order UUID;
BEGIN
    v_order := (SELECT val FROM wave1_step2_state WHERE label = 'b8_order_id')::uuid;
    PERFORM order_billing.expire_pending_booking(v_order);
END $$;
RESET ROLE;

DO $$
DECLARE
    v_order UUID; v_piece UUID; v_alloc_req UUID;
    v_bc RECORD; v_alloc RECORD;
BEGIN
    v_order := (SELECT val FROM wave1_step2_state WHERE label = 'b8_order_id')::uuid;
    v_piece := (SELECT val FROM wave1_step2_state WHERE label = 'b8_piece_1')::uuid;
    v_alloc_req := (SELECT val FROM wave1_step2_state WHERE label = 'b8_alloc_req')::uuid;

    IF (SELECT status FROM custody.orders WHERE id = v_order) <> 'EXPIRED' THEN
        RAISE EXCEPTION 'B9 FAILED: order not EXPIRED';
    END IF;
    SELECT * INTO v_bc FROM custody.barcodes WHERE order_item_id IS NOT DISTINCT FROM v_piece OR serial_number IN
        (SELECT barcode_serial FROM custody.allocation_results WHERE alloc_request_id = v_alloc_req);
    SELECT * INTO v_alloc FROM custody.allocation_results WHERE alloc_request_id = v_alloc_req;
    IF v_alloc.status <> 'EXPIRED' THEN RAISE EXCEPTION 'B9 FAILED: allocation not EXPIRED'; END IF;
    IF v_bc.status <> 'AVAILABLE' OR v_bc.order_item_id IS NOT NULL THEN
        RAISE EXCEPTION 'B9 FAILED: unlabeled barcode not released cleanly';
    END IF;
    RAISE NOTICE 'B9 PASS: expiry released unlabeled serial and invalidated its allocation';
END $$;

SET ROLE svc_custody;
DO $$
DECLARE
    v_hub_tok UUID; v_alloc_req UUID; v_piece UUID;
BEGIN
    v_hub_tok := (SELECT token FROM wave1_step2_sessions WHERE label = 'hub_b');
    v_alloc_req := (SELECT val FROM wave1_step2_state WHERE label = 'b8_alloc_req')::uuid;
    v_piece := (SELECT val FROM wave1_step2_state WHERE label = 'b8_piece_1')::uuid;
    BEGIN
        PERFORM custody.allocate_barcode(v_piece, v_alloc_req, v_hub_tok);
        RAISE EXCEPTION 'B9 FAILED: stale allocation replay returned a serial';
    EXCEPTION WHEN OTHERS THEN
        IF SQLERRM NOT LIKE '%allocation_expired%' THEN RAISE EXCEPTION 'B9 FAILED unexpected: %', SQLERRM; END IF;
    END;
    RAISE NOTICE 'B9 PASS: stale allocation replay rejected with allocation_expired';
END $$;
RESET ROLE;

-- ================= B10: bind requires a BOOKED order =================
INSERT INTO custody.dispatch_assignments (order_item_id, assigned_user_id, status)
VALUES ((SELECT val FROM wave1_step2_state WHERE label = 'b3_piece_1')::uuid,
        '00000000-0000-0000-0000-000000000013', 'ACTIVE');

SET ROLE svc_custody;
DO $$
DECLARE
    v_rider_tok UUID; v_piece UUID; v_serial VARCHAR; v_bind JSONB;
BEGIN
    v_rider_tok := (SELECT token FROM wave1_step2_sessions WHERE label = 'rider_b');
    v_piece  := (SELECT val FROM wave1_step2_state WHERE label = 'b3_piece_1')::uuid;
    v_serial := (SELECT val FROM wave1_step2_state WHERE label = 'b3_serial');

    v_bind := custody.bind_barcode(v_serial, v_piece, gen_random_uuid(), 'harness', 31.326, 75.576, v_rider_tok);
    IF (v_bind->>'status') <> 'BOUND' THEN RAISE EXCEPTION 'B10 FAILED: BOOKED piece would not bind: %', v_bind; END IF;
    RAISE NOTICE 'B10 PASS: BOOKED order binds';
END $$;
RESET ROLE;

-- A live PENDING_PAYMENT order must refuse binding
SET ROLE svc_order;
DO $$
DECLARE
    v_tok UUID; v_priced JSONB; v_req JSONB; v_resp JSONB;
BEGIN
    v_tok := (SELECT token FROM wave1_step2_sessions WHERE label = 'merchant_api');
    v_priced := (SELECT val FROM wave1_step2_state WHERE label = 'priced_json')::jsonb;
    v_req := jsonb_build_object(
        'priced', v_priced,
        'receiver', jsonb_build_object('name','B10 Receiver','phone_e164','+919000000096','address_text','B10 Addr'),
        'payment_mode','EXTERNAL_GATEWAY','sensitivity_tier','STANDARD',
        'pieces', jsonb_build_array(jsonb_build_object('weight_kg',2.5,'print_label',true)));
    v_resp := order_billing.compose_booking(v_tok, 'b10-key', '00000000-0000-0000-0000-000000000a01', v_req);
    INSERT INTO wave1_step2_state (label, val) VALUES
        ('b10_order_id', v_resp->>'order_id'),
        ('b10_piece_1',  v_resp->'pieces'->0->>'piece_id'),
        ('b10_serial',   v_resp->'pieces'->0->>'barcode_serial');
END $$;
RESET ROLE;

INSERT INTO custody.dispatch_assignments (order_item_id, assigned_user_id, status)
VALUES ((SELECT val FROM wave1_step2_state WHERE label = 'b10_piece_1')::uuid,
        '00000000-0000-0000-0000-000000000013', 'ACTIVE');

SET ROLE svc_custody;
DO $$
DECLARE
    v_rider_tok UUID; v_piece UUID; v_serial VARCHAR;
BEGIN
    v_rider_tok := (SELECT token FROM wave1_step2_sessions WHERE label = 'rider_b');
    v_piece  := (SELECT val FROM wave1_step2_state WHERE label = 'b10_piece_1')::uuid;
    v_serial := (SELECT val FROM wave1_step2_state WHERE label = 'b10_serial');
    BEGIN
        PERFORM custody.bind_barcode(v_serial, v_piece, gen_random_uuid(), 'harness', 31.326, 75.576, v_rider_tok);
        RAISE EXCEPTION 'B10 FAILED: PENDING_PAYMENT piece was bindable';
    EXCEPTION WHEN OTHERS THEN
        IF SQLERRM NOT LIKE '%order_not_bindable%' THEN RAISE EXCEPTION 'B10 FAILED unexpected: %', SQLERRM; END IF;
    END;
    RAISE NOTICE 'B10 PASS: PENDING_PAYMENT order refuses bind';
END $$;
RESET ROLE;

-- ================= B7: quote validation at the booking boundary =================
SET ROLE svc_order;
DO $$
DECLARE v_tok UUID; v_req JSONB;
BEGIN
    v_tok := (SELECT token FROM wave1_step2_sessions WHERE label = 'merchant_api');
    v_req := (SELECT val FROM wave1_step2_state WHERE label = 'b3_request')::jsonb;

    BEGIN
        PERFORM order_billing.compose_booking(v_tok, 'b7-expired', '00000000-0000-0000-0000-000000000a05', v_req);
        RAISE EXCEPTION 'B7 FAILED: expired quote accepted';
    EXCEPTION WHEN OTHERS THEN
        IF SQLERRM NOT LIKE '%quote_expired%' THEN RAISE EXCEPTION 'B7 FAILED unexpected: %', SQLERRM; END IF;
    END;

    BEGIN
        PERFORM order_billing.compose_booking(v_tok, 'b7-mismatch', '00000000-0000-0000-0000-000000000a06', v_req);
        RAISE EXCEPTION 'B7 FAILED: priced-field mismatch accepted';
    EXCEPTION WHEN OTHERS THEN
        IF SQLERRM NOT LIKE '%quote_mismatch%' THEN RAISE EXCEPTION 'B7 FAILED unexpected: %', SQLERRM; END IF;
    END;

    BEGIN
        PERFORM order_billing.compose_booking(v_tok, 'b7-other', '00000000-0000-0000-0000-000000000a07', v_req);
        RAISE EXCEPTION 'B7 FAILED: another merchant''s quote accepted';
    EXCEPTION WHEN OTHERS THEN
        IF SQLERRM NOT LIKE '%quote_not_owned%' THEN RAISE EXCEPTION 'B7 FAILED unexpected: %', SQLERRM; END IF;
    END;
    RAISE NOTICE 'B7 PASS: expired, mismatched, and foreign quotes all rejected';
END $$;
RESET ROLE;

-- ================= B11: auth-method and business verification gates =================
SET ROLE svc_order;
DO $$
DECLARE v_interactive UUID; v_unverified UUID; v_req JSONB;
BEGIN
    v_interactive := (SELECT token FROM wave1_step2_sessions WHERE label = 'merchant_interactive');
    v_unverified  := (SELECT token FROM wave1_step2_sessions WHERE label = 'merchant_unverified');
    v_req := (SELECT val FROM wave1_step2_state WHERE label = 'b3_request')::jsonb;

    BEGIN
        PERFORM order_billing.compose_booking(v_interactive, 'b11-key-1', '00000000-0000-0000-0000-000000000a01', v_req);
        RAISE EXCEPTION 'B11 FAILED: INTERACTIVE session drove merchant booking';
    EXCEPTION WHEN OTHERS THEN
        IF SQLERRM NOT LIKE '%wrong_auth_method%' THEN RAISE EXCEPTION 'B11 FAILED unexpected: %', SQLERRM; END IF;
    END;

    BEGIN
        PERFORM order_billing.compose_booking(v_unverified, 'b11-key-2', '00000000-0000-0000-0000-000000000a01', v_req);
        RAISE EXCEPTION 'B11 FAILED: unverified business booked';
    EXCEPTION WHEN OTHERS THEN
        IF SQLERRM NOT LIKE '%not_a_verified_merchant%' THEN RAISE EXCEPTION 'B11 FAILED unexpected: %', SQLERRM; END IF;
    END;
    RAISE NOTICE 'B11 PASS: INTERACTIVE rejected for booking; unverified business rejected';
END $$;
RESET ROLE;

SELECT 'wave1_step2 verification complete' AS status;
