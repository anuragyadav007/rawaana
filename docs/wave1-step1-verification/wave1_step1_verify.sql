\set ON_ERROR_STOP on
-- ============================================================
-- RAWAANA WAVE 1 STEP 1 — VERIFICATION HARNESS (v3.6, assembled)
-- Prereq: wave1_step1_canonical.sql (v3.3),
--         wave1_step1_amendment_v3_4.sql,
--         wave1_step1_amendment_v3_6.sql   already applied.
-- Run as superuser. Aborts on the first failure.
-- ============================================================

-- ================= FIXTURES =================
INSERT INTO identity.users (id, app_client_id, country_code, phone_e164, phone_verified, account_type, status) VALUES
 ('00000000-0000-0000-0000-000000000001','RAWAANA_CUSTOMER','IN','+919000000001',TRUE,'INDIVIDUAL','ACTIVE'),
 ('00000000-0000-0000-0000-000000000002','RAWAANA_RIDER','IN','+919000000002',TRUE,'INDIVIDUAL','ACTIVE'),
 ('00000000-0000-0000-0000-000000000003','RAWAANA_HUB','IN','+919000000003',TRUE,'INDIVIDUAL','ACTIVE'),
 ('00000000-0000-0000-0000-000000000004','RAWAANA_ADMIN','IN','+919000000004',TRUE,'INDIVIDUAL','ACTIVE'),
 ('00000000-0000-0000-0000-000000000005','RAWAANA_RIDER','IN','+919000000005',TRUE,'INDIVIDUAL','ACTIVE'),
 ('00000000-0000-0000-0000-000000000006','RAWAANA_CUSTOMER','IN','+919000000006',TRUE,'INDIVIDUAL','ACTIVE'),
 ('00000000-0000-0000-0000-000000000007','RAWAANA_CUSTOMER','IN','+919000000009',TRUE,'INDIVIDUAL','ACTIVE')
ON CONFLICT DO NOTHING;

INSERT INTO custody.hubs (id, code, name, country_code, location) VALUES
 ('00000000-0000-0000-0000-0000000000a1','JAL','Jalandhar Hub','IN',
  ST_SetSRID(ST_MakePoint(75.5762,31.3260),4326)::geography)
ON CONFLICT DO NOTHING;

INSERT INTO custody.orders
  (id, waybill_number, app_client_id, sender_user_id, receiver_phone_e164, receiver_phone_at_booking,
   sensitivity_tier, service_mode, origin_country, destination_country, status, delivery_lat, delivery_lng) VALUES
 ('00000000-0000-0000-0000-0000000000b1','RW-TEST-0001','RAWAANA_CUSTOMER','00000000-0000-0000-0000-000000000001',
  '+919000000009','+919000000009','STANDARD','EXPRESS','IN','IN','BOOKED',28.6512,77.1904),
 ('00000000-0000-0000-0000-0000000000b3','RW-TEST-0003','RAWAANA_CUSTOMER','00000000-0000-0000-0000-000000000001',
  '+919000000009','+919000000009','STANDARD','EXPRESS','IN','IN','BOOKED',28.6512,77.1904),
 ('00000000-0000-0000-0000-0000000000b4','RW-TEST-0004','RAWAANA_CUSTOMER','00000000-0000-0000-0000-000000000001',
  '+919000000001','+919000000001','STANDARD','EXPRESS','IN','IN','BOOKED',28.6512,77.1904),
 ('00000000-0000-0000-0000-0000000000b5','RW-TEST-0005','RAWAANA_CUSTOMER','00000000-0000-0000-0000-000000000001',
  '+919000000009','+919000000009','STANDARD','EXPRESS','IN','IN','BOOKED',28.6512,77.1904),
 ('00000000-0000-0000-0000-0000000000b6','RW-TEST-0006','RAWAANA_CUSTOMER','00000000-0000-0000-0000-000000000001',
  '+919000000009','+919000000009','STANDARD','EXPRESS','IN','IN','BOOKED',28.6512,77.1904),
 ('00000000-0000-0000-0000-0000000000b7','RW-TEST-0007','RAWAANA_CUSTOMER','00000000-0000-0000-0000-000000000001',
  '+919000000009','+919000000009','STANDARD','EXPRESS','IN','IN','BOOKED',28.6512,77.1904),
 ('00000000-0000-0000-0000-0000000000b8','RW-TEST-0008','RAWAANA_CUSTOMER','00000000-0000-0000-0000-000000000001',
  '+919000000009','+919000000009','SENSITIVE','EXPRESS','IN','IN','BOOKED',28.6512,77.1904),
 ('00000000-0000-0000-0000-0000000000b9','RW-TEST-0009','RAWAANA_CUSTOMER','00000000-0000-0000-0000-000000000001',
  '+919000000009','+919000000009','STANDARD','EXPRESS','IN','IN','BOOKED',28.6512,77.1904)
ON CONFLICT DO NOTHING;

INSERT INTO custody.order_items (id, order_id, piece_number, total_pieces, status) VALUES
 ('00000000-0000-0000-0000-0000000000c1','00000000-0000-0000-0000-0000000000b1',1,1,'BOOKED'),
 ('00000000-0000-0000-0000-0000000000c5','00000000-0000-0000-0000-0000000000b5',1,1,'BOOKED'),
 ('00000000-0000-0000-0000-0000000000c6','00000000-0000-0000-0000-0000000000b6',1,1,'BOOKED'),
 ('00000000-0000-0000-0000-0000000000c7','00000000-0000-0000-0000-0000000000b7',1,1,'BOOKED'),
 ('00000000-0000-0000-0000-0000000000c9','00000000-0000-0000-0000-0000000000b9',1,1,'BOOKED')
ON CONFLICT DO NOTHING;

-- Rider assigned to the bind piece (N5 / N14 / N16)
INSERT INTO custody.dispatch_assignments (order_item_id, assigned_user_id, status) VALUES
 ('00000000-0000-0000-0000-0000000000c5','00000000-0000-0000-0000-000000000002','ACTIVE')
ON CONFLICT DO NOTHING;

-- Ledger accounts (N6 / N9)
INSERT INTO finance.ledger_accounts (id, name, type, currency_code) VALUES
 ('00000000-0000-0000-0000-0000000000d1','Cash','ASSET','INR'),
 ('00000000-0000-0000-0000-0000000000d2','Revenue','REVENUE','INR')
ON CONFLICT DO NOTHING;

-- Lost range + a barcode inside it (N11)
INSERT INTO custody.barcode_ranges (id, start_serial, end_serial, status) VALUES
 ('00000000-0000-0000-0000-0000000000e1',300000001,300000999,'ACTIVE')
ON CONFLICT DO NOTHING;
INSERT INTO custody.barcodes (serial_number, check_digit, order_item_id, status, source_type, range_id) VALUES
 ('3000000012',2,NULL,'AVAILABLE','PREPRINTED','00000000-0000-0000-0000-0000000000e1')
ON CONFLICT DO NOTHING;

-- OTPs (N3 / N10)
INSERT INTO identity.tracking_otps (order_id, intended_phone, issuance_version, otp_hash, is_used, expires_at) VALUES
 ('00000000-0000-0000-0000-0000000000b3','+919000000009',1,crypt('1234', gen_salt('bf')),FALSE,NOW()+INTERVAL '15 minutes'),
 ('00000000-0000-0000-0000-0000000000b4','+919000000001',1,crypt('9999', gen_salt('bf')),FALSE,NOW()+INTERVAL '15 minutes')
ON CONFLICT DO NOTHING;

-- N13: authorized SCAN_BIND observation at Jalandhar (distinct from the Delhi delivery pin).
-- Supplies every NOT NULL custody column from v3.3. occurred_at is a fixed value so the
-- test can prove the tracking function selected exactly this event.
INSERT INTO custody.custody_events
  (order_item_id, event_type, actor_user_id, device_event_id, location_lat, location_lng, occurred_at) VALUES
 ('00000000-0000-0000-0000-0000000000c9','SCAN_BIND','00000000-0000-0000-0000-000000000002',
  '00000000-0000-0000-0000-0000000000f9', 31.3260, 75.5762, '2026-12-11 08:00:00+00')
ON CONFLICT (device_event_id) DO NOTHING;

-- Harness-only observability grants
GRANT SELECT ON identity.tracking_otps, identity.verification_grants TO svc_identity;

-- ================= SESSION SETUP (only svc_identity may issue) =================
DROP TABLE IF EXISTS wave1_test_sessions;
CREATE TABLE wave1_test_sessions (label TEXT PRIMARY KEY, token UUID NOT NULL);
GRANT INSERT, SELECT ON wave1_test_sessions TO svc_identity;
GRANT SELECT ON wave1_test_sessions TO svc_custody, svc_finance, svc_telemetry;

SET ROLE svc_identity;
INSERT INTO wave1_test_sessions (label, token) VALUES
 ('rider',    identity.issue_session('00000000-0000-0000-0000-000000000002','RAWAANA_RIDER','harness',60)),
 ('hub',      identity.issue_session('00000000-0000-0000-0000-000000000003','RAWAANA_HUB','harness',60)),
 ('admin',    identity.issue_session('00000000-0000-0000-0000-000000000004','RAWAANA_ADMIN','harness',60)),
 ('customer', identity.issue_session('00000000-0000-0000-0000-000000000001','RAWAANA_CUSTOMER','harness',60)),
 ('recv',     identity.issue_session('00000000-0000-0000-0000-000000000007','RAWAANA_CUSTOMER','harness',60)),
 ('stranger', identity.issue_session('00000000-0000-0000-0000-000000000006','RAWAANA_CUSTOMER','harness',60));
RESET ROLE;

-- ================= N1: cross-app session must fail =================
SET ROLE svc_identity;
DO $$
BEGIN
    BEGIN
        PERFORM identity.issue_session('00000000-0000-0000-0000-000000000001','RAWAANA_RIDER','harness',60);
        RAISE EXCEPTION 'N1 FAILED: cross-app session was issued';
    EXCEPTION WHEN OTHERS THEN
        IF SQLERRM LIKE '%app_client_mismatch%' THEN RAISE NOTICE 'N1 PASS: cross-app session rejected';
        ELSE RAISE EXCEPTION 'N1 FAILED unexpected: %', SQLERRM; END IF;
    END;
END $$;
RESET ROLE;

-- ================= N2: stranger cannot track =================
SET ROLE svc_telemetry;
DO $$
DECLARE v_tok UUID;
BEGIN
    v_tok := (SELECT token FROM wave1_test_sessions WHERE label='stranger');
    BEGIN
        PERFORM telemetry.get_tracking_response('00000000-0000-0000-0000-0000000000b1', NULL, v_tok);
        RAISE EXCEPTION 'N2 FAILED: stranger received tracking data';
    EXCEPTION WHEN OTHERS THEN
        IF SQLERRM LIKE '%unauthorized_tracking_access%' THEN RAISE NOTICE 'N2 PASS: stranger rejected';
        ELSE RAISE EXCEPTION 'N2 FAILED unexpected: %', SQLERRM; END IF;
    END;
END $$;
RESET ROLE;

-- ================= N3: recycled-phone / grant revocation =================
SET ROLE svc_identity;
DO $$
DECLARE
    v_recv UUID; v_stranger UUID; v_cust UUID; v_status TEXT;
    v_order UUID := '00000000-0000-0000-0000-0000000000b3';
BEGIN
    v_recv     := (SELECT token FROM wave1_test_sessions WHERE label='recv');
    v_stranger := (SELECT token FROM wave1_test_sessions WHERE label='stranger');
    v_cust     := (SELECT token FROM wave1_test_sessions WHERE label='customer');

    v_status := identity.verify_otp_and_grant(v_order, '1234', v_stranger);
    IF v_status <> 'UNAUTHORIZED' THEN RAISE EXCEPTION 'N3 FAILED: stranger got %', v_status; END IF;

    v_status := identity.verify_otp_and_grant(v_order, '1234', v_recv);
    IF v_status <> 'GRANTED' THEN RAISE EXCEPTION 'N3 FAILED: receiver got %', v_status; END IF;

    PERFORM identity.change_receiver_phone(v_order, '+919000000099', v_cust);

    v_status := identity.verify_otp_and_grant(v_order, '1234', v_recv);
    IF v_status <> 'NOT_FOUND' THEN RAISE EXCEPTION 'N3 FAILED: post-change verify got %', v_status; END IF;

    RAISE NOTICE 'N3 PASS: stranger blocked, grant issued, phone change revoked entitlement';
END $$;
RESET ROLE;

-- ================= N5 + N14 + N16: allocator idempotency, bind replay, scan-id reuse =================
SET ROLE svc_custody;
DO $$
DECLARE
    v_hub_tok UUID; v_rider_tok UUID;
    v_piece UUID := '00000000-0000-0000-0000-0000000000c5';
    v_alloc_req UUID := gen_random_uuid();
    v_scan_req  UUID := gen_random_uuid();
    v_alloc        JSONB;
    v_alloc_replay JSONB;
    v_bind         JSONB;
    v_bind_replay  JSONB;
    v_serial VARCHAR;
BEGIN
    v_hub_tok   := (SELECT token FROM wave1_test_sessions WHERE label='hub');
    v_rider_tok := (SELECT token FROM wave1_test_sessions WHERE label='rider');

    v_alloc  := custody.allocate_barcode(v_piece, v_alloc_req, v_hub_tok);
    v_serial := v_alloc->>'barcode_serial';

    -- Regression check for Amendment A: the fixed generator must produce a valid Luhn serial
    IF NOT custody.validate_luhn(v_serial) THEN
        RAISE EXCEPTION 'LUHN FAILED: allocated serial % does not validate', v_serial;
    END IF;

    BEGIN
        PERFORM custody.allocate_barcode(v_piece, gen_random_uuid(), v_hub_tok);
        RAISE EXCEPTION 'N5 FAILED: second active barcode allowed';
    EXCEPTION WHEN OTHERS THEN
        IF SQLERRM LIKE '%piece_already_has_active_barcode%' THEN RAISE NOTICE 'N5 PASS: duplicate allocation blocked';
        ELSE RAISE EXCEPTION 'N5 FAILED unexpected: %', SQLERRM; END IF;
    END;

    v_alloc_replay := custody.allocate_barcode(v_piece, v_alloc_req, v_hub_tok);
    IF NOT ((v_alloc_replay->>'replay')::boolean AND (v_alloc_replay->>'barcode_serial') = v_serial) THEN
        RAISE EXCEPTION 'N5 FAILED: replay mismatch: %', v_alloc_replay;
    END IF;
    RAISE NOTICE 'N5 PASS: allocation replay returned stored serial';

    v_bind := custody.bind_barcode(v_serial, v_piece, v_scan_req, 'dev', 31.326, 75.576, v_rider_tok);
    IF (v_bind->>'status') <> 'BOUND' THEN RAISE EXCEPTION 'Bind FAILED: %', v_bind; END IF;

    v_bind_replay := custody.bind_barcode(v_serial, v_piece, v_scan_req, 'dev', 31.326, 75.576, v_rider_tok);
    IF NOT ((v_bind_replay->>'replay')::boolean
            AND (v_bind_replay->>'barcode_serial') = v_serial
            AND (v_bind_replay->>'order_item_id')  = v_piece::text) THEN
        RAISE EXCEPTION 'N16 FAILED: %', v_bind_replay;
    END IF;
    RAISE NOTICE 'N16 PASS: bind replay returned stored result';

    IF v_serial = '2000000014' THEN RAISE EXCEPTION 'N14 setup collision'; END IF;
    BEGIN
        PERFORM custody.bind_barcode('2000000014', v_piece, v_scan_req, 'dev', 31.326, 75.576, v_rider_tok);
        RAISE EXCEPTION 'N14 FAILED: reused scan id accepted';
    EXCEPTION WHEN OTHERS THEN
        IF SQLERRM LIKE '%scan_request_conflict%' THEN RAISE NOTICE 'N14 PASS: scan-id reuse rejected';
        ELSE RAISE EXCEPTION 'N14 FAILED unexpected: %', SQLERRM; END IF;
    END;
END $$;
RESET ROLE;

-- ================= N6: conflicting journal retry =================
SET ROLE svc_finance;
DO $$
DECLARE
    v_admin_tok UUID; v_tid UUID := gen_random_uuid();
BEGIN
    v_admin_tok := (SELECT token FROM wave1_test_sessions WHERE label='admin');
    PERFORM finance.post_ledger_transaction(v_tid,
        '00000000-0000-0000-0000-0000000000d1','00000000-0000-0000-0000-0000000000d2',
        5000,'TEST',NULL,'first posting',v_admin_tok);
    PERFORM finance.post_ledger_transaction(v_tid,
        '00000000-0000-0000-0000-0000000000d1','00000000-0000-0000-0000-0000000000d2',
        5000,'TEST',NULL,'first posting',v_admin_tok);
    BEGIN
        PERFORM finance.post_ledger_transaction(v_tid,
            '00000000-0000-0000-0000-0000000000d1','00000000-0000-0000-0000-0000000000d2',
            9999,'TEST',NULL,'changed amount',v_admin_tok);
        RAISE EXCEPTION 'N6 FAILED: conflicting retry accepted';
    EXCEPTION WHEN OTHERS THEN
        IF SQLERRM LIKE '%idempotency_conflict%' THEN RAISE NOTICE 'N6 PASS: conflicting retry rejected';
        ELSE RAISE EXCEPTION 'N6 FAILED unexpected: %', SQLERRM; END IF;
    END;
END $$;
RESET ROLE;

-- ================= N7: authorized sender gets HIDDEN on SENSITIVE =================
SET ROLE svc_telemetry;
DO $$
DECLARE v_cust UUID; v_resp JSONB;
    v_order UUID := '00000000-0000-0000-0000-0000000000b8';
BEGIN
    v_cust := (SELECT token FROM wave1_test_sessions WHERE label='customer');
    v_resp := telemetry.get_tracking_response(v_order, NULL, v_cust);
    IF (v_resp->>'tier') <> 'HIDDEN' THEN
        RAISE EXCEPTION 'N7 FAILED: authorized sender expected HIDDEN, got %', v_resp->>'tier';
    END IF;
    IF v_resp->>'current_location' IS NOT NULL THEN
        RAISE EXCEPTION 'N7 FAILED: location leaked on SENSITIVE shipment: %', v_resp->>'current_location';
    END IF;
    RAISE NOTICE 'N7 PASS: authorized sender gets HIDDEN + null location for SENSITIVE shipment';
END $$;
RESET ROLE;

-- ================= N9: svc_finance cannot write ledger tables directly =================
SET ROLE svc_finance;
DO $$
BEGIN
    BEGIN
        INSERT INTO finance.ledger_entries (transaction_id, account_id, amount_minor)
        VALUES (gen_random_uuid(),'00000000-0000-0000-0000-0000000000d1',100);
        RAISE EXCEPTION 'N9 FAILED: direct ledger write succeeded';
    EXCEPTION WHEN insufficient_privilege THEN
        RAISE NOTICE 'N9 PASS: direct ledger write denied';
    WHEN OTHERS THEN
        RAISE EXCEPTION 'N9 FAILED unexpected: %', SQLERRM;
    END;
END $$;
RESET ROLE;

-- ================= N10: OTP attempt persistence + lockout =================
SET ROLE svc_identity;
DO $$
DECLARE
    v_cust UUID; v_status TEXT; v_attempts INT;
    v_order UUID := '00000000-0000-0000-0000-0000000000b4';
BEGIN
    v_cust := (SELECT token FROM wave1_test_sessions WHERE label='customer');
    FOR i IN 1..5 LOOP
        v_status := identity.verify_otp_and_grant(v_order, '0000', v_cust);
        IF v_status <> 'INVALID' THEN RAISE EXCEPTION 'N10 FAILED: attempt % returned %', i, v_status; END IF;
    END LOOP;
    SELECT attempt_count INTO v_attempts FROM identity.tracking_otps WHERE order_id = v_order;
    IF v_attempts < 5 THEN RAISE EXCEPTION 'N10 FAILED: attempt_count=% did not persist', v_attempts; END IF;
    v_status := identity.verify_otp_and_grant(v_order, '0000', v_cust);
    IF v_status <> 'LOCKED' THEN RAISE EXCEPTION 'N10 FAILED: 6th attempt returned %', v_status; END IF;
    RAISE NOTICE 'N10 PASS: attempts persisted and lockout enforced';
END $$;
RESET ROLE;

-- ================= N11: lost-range barcode cannot be bound =================
SET ROLE svc_custody;
DO $$
DECLARE v_hub_tok UUID; v_rider_tok UUID;
BEGIN
    v_hub_tok   := (SELECT token FROM wave1_test_sessions WHERE label='hub');
    v_rider_tok := (SELECT token FROM wave1_test_sessions WHERE label='rider');
    PERFORM custody.mark_range_lost('00000000-0000-0000-0000-0000000000e1',
        'Range lost during transit reconciliation audit', v_hub_tok);
    BEGIN
        PERFORM custody.bind_barcode('3000000012','00000000-0000-0000-0000-0000000000c6',
            gen_random_uuid(),'dev',31.326,75.576,v_rider_tok);
        RAISE EXCEPTION 'N11 FAILED: bound barcode from lost range';
    EXCEPTION WHEN OTHERS THEN
        IF SQLERRM LIKE '%barcode_range_lost%' THEN RAISE NOTICE 'N11 PASS: lost-range bind rejected';
        ELSE RAISE EXCEPTION 'N11 FAILED unexpected: %', SQLERRM; END IF;
    END;
END $$;
RESET ROLE;

-- ================= N12: no observation -> null location =================
SET ROLE svc_telemetry;
DO $$
DECLARE v_cust UUID; v_resp JSONB;
BEGIN
    v_cust := (SELECT token FROM wave1_test_sessions WHERE label='customer');
    v_resp := telemetry.get_tracking_response('00000000-0000-0000-0000-0000000000b1', NULL, v_cust);
    IF (v_resp->>'tier') <> 'FUZZED' THEN RAISE EXCEPTION 'N12 FAILED: tier=%', v_resp->>'tier'; END IF;
    IF v_resp->>'current_location' IS NOT NULL THEN
        RAISE EXCEPTION 'N12 FAILED: location fabricated: %', v_resp->>'current_location';
    END IF;
    RAISE NOTICE 'N12 PASS: null location when no observation';
END $$;
RESET ROLE;

-- ================= N13: fuzz bound via the real tracking function =================
SET ROLE svc_telemetry;
DO $$
DECLARE
    v_cust UUID; v_resp JSONB;
    v_order UUID := '00000000-0000-0000-0000-0000000000b9';
    v_obs_lat NUMERIC := 31.3260;  v_obs_lng NUMERIC := 75.5762;   -- seeded SCAN_BIND observation
    v_del_lat NUMERIC := 28.6512;  v_del_lng NUMERIC := 77.1904;   -- delivery pin
    v_seeded_occurred TIMESTAMPTZ := '2026-12-11 08:00:00+00'::timestamptz;
    v_ret_lat NUMERIC; v_ret_lng NUMERIC;
    v_radius DOUBLE PRECISION;
    v_obs_at_returned TIMESTAMPTZ;
    v_dist_to_obs DOUBLE PRECISION;
    v_dist_to_pin DOUBLE PRECISION;
BEGIN
    v_cust := (SELECT token FROM wave1_test_sessions WHERE label='customer');
    v_resp := telemetry.get_tracking_response(v_order, NULL, v_cust);

    IF (v_resp->>'tier') <> 'FUZZED' THEN
        RAISE EXCEPTION 'N13 FAILED: expected FUZZED, got %', v_resp->>'tier';
    END IF;
    IF v_resp->>'current_location' IS NULL THEN
        RAISE EXCEPTION 'N13 FAILED: expected a fuzzed point from the seeded SCAN_BIND observation';
    END IF;

    v_ret_lat := (v_resp->'current_location'->>'lat')::numeric;
    v_ret_lng := (v_resp->'current_location'->>'lng')::numeric;
    v_radius  := (v_resp->'current_location'->>'fuzzed_radius_meters')::float;
    v_obs_at_returned := (v_resp->'current_location'->>'observed_at')::timestamptz;

    IF v_radius < 1000 OR v_radius > 2000 THEN
        RAISE EXCEPTION 'N13 FAILED: radius % outside [1000,2000]', v_radius;
    END IF;

    -- Prove the SEEDED event was selected: its timestamp must come back as observed_at.
    IF abs(extract(epoch from (v_obs_at_returned - v_seeded_occurred))) > 1 THEN
        RAISE EXCEPTION 'N13 FAILED: observed_at % does not match seeded event occurred_at %',
            v_obs_at_returned, v_seeded_occurred;
    END IF;

    -- The returned point must be ~radius meters from the seeded observation coordinates.
    v_dist_to_obs := ST_Distance(
        ST_SetSRID(ST_MakePoint(v_obs_lng, v_obs_lat), 4326)::geography,
        ST_SetSRID(ST_MakePoint(v_ret_lng, v_ret_lat), 4326)::geography);
    IF abs(v_dist_to_obs - v_radius) > 3.0 THEN
        RAISE EXCEPTION 'N13 FAILED: point % m from observation, expected ~% m', v_dist_to_obs, v_radius;
    END IF;

    -- And it must NOT be the delivery pin (Jalandhar observation vs Delhi pin ~375 km).
    v_dist_to_pin := ST_Distance(
        ST_SetSRID(ST_MakePoint(v_del_lng, v_del_lat), 4326)::geography,
        ST_SetSRID(ST_MakePoint(v_ret_lng, v_ret_lat), 4326)::geography);
    IF v_dist_to_pin < 100000 THEN
        RAISE EXCEPTION 'N13 FAILED: fuzzed point too close to delivery pin (% m)', v_dist_to_pin;
    END IF;

    RAISE NOTICE 'N13 PASS: tracking selected the seeded SCAN_BIND (observed_at matches), point % m from it (radius %)',
        round(v_dist_to_obs::numeric, 1), v_radius;
END $$;
RESET ROLE;

-- ================= N15: one ACTIVE assignment per piece =================
DO $$
BEGIN
    INSERT INTO custody.dispatch_assignments (order_item_id, assigned_user_id, status)
    VALUES ('00000000-0000-0000-0000-0000000000c7','00000000-0000-0000-0000-000000000002','ACTIVE');
    BEGIN
        INSERT INTO custody.dispatch_assignments (order_item_id, assigned_user_id, status)
        VALUES ('00000000-0000-0000-0000-0000000000c7','00000000-0000-0000-0000-000000000005','ACTIVE');
        RAISE EXCEPTION 'N15 FAILED: second ACTIVE assignment allowed';
    EXCEPTION WHEN unique_violation THEN
        RAISE NOTICE 'N15 PASS: unique partial index enforced';
    WHEN OTHERS THEN
        RAISE EXCEPTION 'N15 FAILED unexpected: %', SQLERRM;
    END;
END $$;

SELECT 'wave1_step1 verification complete' AS status;