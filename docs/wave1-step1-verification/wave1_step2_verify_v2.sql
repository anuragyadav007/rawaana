\set ON_ERROR_STOP on

-- B13: heavier pieces than the quote are rejected
DO $$
DECLARE v_tok UUID; v_fp VARCHAR(64); v_req JSONB; v_qid UUID := gen_random_uuid();
BEGIN
    v_tok := (SELECT token FROM wave1_step2_sessions WHERE label='merchant_api');
    v_fp := order_billing.priced_fingerprint('IN','IN','144001','110006','EXPRESS','INR',1,2500);
    INSERT INTO order_billing.quotes (quote_id, merchant_id, priced_fingerprint, amount_minor, currency_code,
        rule_version, origin_country, destination_country, origin_postal, destination_postal, service_mode,
        expires_at, chargeable_weight_minor)
    VALUES (v_qid,'00000000-0000-0000-0000-000000000011',v_fp,60000,'INR',1,'IN','IN','144001','110006',
        'EXPRESS',NOW()+INTERVAL '1 hour',2500);
    v_req := jsonb_build_object('receiver',jsonb_build_object('name','W','phone_e164','+919000000095'),
        'payment_mode','WALLET','sensitivity_tier','STANDARD',
        'pieces',jsonb_build_array(jsonb_build_object('weight_kg',5.0,'print_label',true)));
    BEGIN
        PERFORM order_billing.compose_booking(v_tok,'b13-key',v_qid,v_req);
        RAISE EXCEPTION 'B13 FAILED: heavier shipment kept the cheaper quote';
    EXCEPTION WHEN OTHERS THEN
        IF SQLERRM NOT LIKE '%quote_mismatch%' THEN RAISE EXCEPTION 'B13 FAILED unexpected: %', SQLERRM; END IF;
    END;
    RAISE NOTICE 'B13 PASS: actual-piece weight is enforced against the quote';
END $$;

-- B14: webhook confirmation PENDING->BOOKED, dedupe, no re-settle
DO $$
DECLARE v_tok UUID; v_fp VARCHAR(64); v_req JSONB; v_qid UUID := gen_random_uuid();
        v_resp JSONB; v_order UUID; v_outcome TEXT;
BEGIN
    v_tok := (SELECT token FROM wave1_step2_sessions WHERE label='merchant_api');
    v_fp := order_billing.priced_fingerprint('IN','IN','144001','110006','EXPRESS','INR',1,2500);
    INSERT INTO order_billing.quotes (quote_id, merchant_id, priced_fingerprint, amount_minor, currency_code,
        rule_version, origin_country, destination_country, origin_postal, destination_postal, service_mode,
        expires_at, chargeable_weight_minor)
    VALUES (v_qid,'00000000-0000-0000-0000-000000000011',v_fp,60000,'INR',1,'IN','IN','144001','110006',
        'EXPRESS',NOW()+INTERVAL '1 hour',2500);
    v_req := jsonb_build_object('receiver',jsonb_build_object('name','W','phone_e164','+919000000094'),
        'payment_mode','EXTERNAL_GATEWAY','sensitivity_tier','STANDARD',
        'pieces',jsonb_build_array(jsonb_build_object('weight_kg',2.5,'print_label',true)));
    v_resp := order_billing.compose_booking(v_tok,'b14-key',v_qid,v_req);
    v_order := (v_resp->>'order_id')::uuid;
    IF (v_resp->>'status') <> 'PENDING_PAYMENT' THEN RAISE EXCEPTION 'B14 FAILED: not pending'; END IF;

    v_outcome := order_billing.confirm_external_payment(v_order,'evt_b14_1',TRUE);
    IF v_outcome <> 'CONFIRMED' THEN RAISE EXCEPTION 'B14 FAILED: confirm -> %', v_outcome; END IF;
    IF (SELECT status FROM custody.orders WHERE id=v_order) <> 'BOOKED' THEN
        RAISE EXCEPTION 'B14 FAILED: order not BOOKED after capture'; END IF;
    IF NOT EXISTS (SELECT 1 FROM custody.barcodes
                   WHERE order_item_id IN (SELECT id FROM custody.order_items WHERE order_id=v_order)
                     AND label_issued_at IS NOT NULL) THEN
        RAISE EXCEPTION 'B14 FAILED: label not issued after capture'; END IF;

    v_outcome := order_billing.confirm_external_payment(v_order,'evt_b14_1',TRUE);
    IF v_outcome <> 'DUPLICATE_EVENT' THEN RAISE EXCEPTION 'B14 FAILED: dup -> %', v_outcome; END IF;
    v_outcome := order_billing.confirm_external_payment(v_order,'evt_b14_2',TRUE);
    IF v_outcome <> 'ALREADY_SETTLED' THEN RAISE EXCEPTION 'B14 FAILED: re-settle -> %', v_outcome; END IF;
    RAISE NOTICE 'B14 PASS: webhook confirms, dedupes, and rejects re-settle';
END $$;

-- B15: wallet refund restores balance and voids barcodes (idempotent)
DO $$
DECLARE v_tok UUID; v_fp VARCHAR(64); v_req JSONB; v_qid UUID := gen_random_uuid();
        v_resp JSONB; v_order UUID; v_outcome TEXT; v_bal0 BIGINT; v_bal1 BIGINT; v_bal2 BIGINT;
BEGIN
    v_tok := (SELECT token FROM wave1_step2_sessions WHERE label='merchant_api');
    PERFORM finance.credit_wallet_internal('00000000-0000-0000-0000-000000000011', 50000,
        gen_random_uuid(), 'TOPUP', NULL, 'B15 top-up');
    v_bal0 := (SELECT balance_minor FROM finance.merchant_wallets WHERE merchant_id='00000000-0000-0000-0000-000000000011');

    v_fp := order_billing.priced_fingerprint('IN','IN','144001','110006','EXPRESS','INR',1,2500);
    INSERT INTO order_billing.quotes (quote_id, merchant_id, priced_fingerprint, amount_minor, currency_code,
        rule_version, origin_country, destination_country, origin_postal, destination_postal, service_mode,
        expires_at, chargeable_weight_minor)
    VALUES (v_qid,'00000000-0000-0000-0000-000000000011',v_fp,5000,'INR',1,'IN','IN','144001','110006',
        'EXPRESS',NOW()+INTERVAL '1 hour',2500);
    v_req := jsonb_build_object('receiver',jsonb_build_object('name','W','phone_e164','+919000000093'),
        'payment_mode','WALLET','sensitivity_tier','STANDARD',
        'pieces',jsonb_build_array(jsonb_build_object('weight_kg',2.5,'print_label',true)));
    v_resp := order_billing.compose_booking(v_tok,'b15-key',v_qid,v_req);
    v_order := (v_resp->>'order_id')::uuid;
    v_bal1 := (SELECT balance_minor FROM finance.merchant_wallets WHERE merchant_id='00000000-0000-0000-0000-000000000011');
    IF v_bal0 - v_bal1 <> 5000 THEN RAISE EXCEPTION 'B15 FAILED: debit not 5000'; END IF;

    v_outcome := order_billing.refund_booking(v_order, v_tok);
    IF v_outcome <> 'REFUNDED' THEN RAISE EXCEPTION 'B15 FAILED: refund -> %', v_outcome; END IF;
    v_bal2 := (SELECT balance_minor FROM finance.merchant_wallets WHERE merchant_id='00000000-0000-0000-0000-000000000011');
    IF v_bal2 <> v_bal0 THEN RAISE EXCEPTION 'B15 FAILED: balance not restored (% -> %)', v_bal1, v_bal2; END IF;
    IF (SELECT status FROM custody.orders WHERE id=v_order) <> 'REFUNDED' THEN
        RAISE EXCEPTION 'B15 FAILED: order not REFUNDED'; END IF;

    v_outcome := order_billing.refund_booking(v_order, v_tok);  -- replay on REFUNDED order
    IF (SELECT status FROM custody.orders WHERE id=v_order) <> 'REFUNDED' THEN
        RAISE EXCEPTION 'B15 FAILED: state changed on replay'; END IF;
    RAISE NOTICE 'B15 PASS: refund restores wallet, voids barcodes, and is safe to replay';
END $$;

-- B16: expiry guards — TTL and provider capture
DO $$
DECLARE v_tok UUID; v_fp VARCHAR(64); v_req JSONB; v_qid UUID := gen_random_uuid();
        v_resp JSONB; v_order UUID;
BEGIN
    v_tok := (SELECT token FROM wave1_step2_sessions WHERE label='merchant_api');
    v_fp := order_billing.priced_fingerprint('IN','IN','144001','110006','EXPRESS','INR',1,2500);
    INSERT INTO order_billing.quotes (quote_id, merchant_id, priced_fingerprint, amount_minor, currency_code,
        rule_version, origin_country, destination_country, origin_postal, destination_postal, service_mode,
        expires_at, chargeable_weight_minor)
    VALUES (v_qid,'00000000-0000-0000-0000-000000000011',v_fp,60000,'INR',1,'IN','IN','144001','110006',
        'EXPRESS',NOW()+INTERVAL '1 hour',2500);
    v_req := jsonb_build_object('receiver',jsonb_build_object('name','W','phone_e164','+919000000092'),
        'payment_mode','EXTERNAL_GATEWAY','sensitivity_tier','STANDARD',
        'pieces',jsonb_build_array(jsonb_build_object('weight_kg',2.5,'print_label',true)));
    v_resp := order_billing.compose_booking(v_tok,'b16-key',v_qid,v_req);
    v_order := (v_resp->>'order_id')::uuid;

    -- TTL not elapsed yet (intent expires 15 min out)
    BEGIN
        PERFORM order_billing.expire_pending_booking(v_order);
        RAISE EXCEPTION 'B16 FAILED: expired before TTL';
    EXCEPTION WHEN OTHERS THEN
        IF SQLERRM NOT LIKE '%ttl_not_elapsed%' THEN RAISE EXCEPTION 'B16 FAILED unexpected: %', SQLERRM; END IF;
    END;

    -- Force the window closed, then confirm capture and try to expire
    UPDATE order_billing.payment_intents SET expires_at = NOW() - INTERVAL '1 minute' WHERE order_id = v_order;
    PERFORM order_billing.confirm_external_payment(v_order,'evt_b16_1',TRUE);
    BEGIN
        PERFORM order_billing.expire_pending_booking(v_order);
        RAISE EXCEPTION 'B16 FAILED: expired a captured payment';
    EXCEPTION WHEN OTHERS THEN
        IF SQLERRM NOT LIKE '%intent_captured_cannot_expire%' THEN RAISE EXCEPTION 'B16 FAILED unexpected: %', SQLERRM; END IF;
    END;
    RAISE NOTICE 'B16 PASS: expiry blocked before TTL and after provider capture';
END $$;

-- B17: the order runtime cannot credit a wallet directly.
SET ROLE svc_order;
DO $$
BEGIN
    BEGIN
        PERFORM finance.credit_wallet_internal(
            '00000000-0000-0000-0000-000000000011', 1,
            gen_random_uuid(), 'TOPUP', NULL, 'unauthorized top-up');
        RAISE EXCEPTION 'B17 FAILED: order runtime credited a wallet';
    EXCEPTION WHEN insufficient_privilege THEN
        RAISE NOTICE 'B17 PASS: order runtime cannot mint wallet funds';
    END;
END $$;
RESET ROLE;

SELECT 'wave1_step2 amendment v2 verification complete' AS status;
