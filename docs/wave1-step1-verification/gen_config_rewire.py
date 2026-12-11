"""Emit the reviewed Step 2.5 CREATE OR REPLACE bodies from signed-off sources.

Generation fails if a source literal has changed. Commit the generated SQL; CI
executes that SQL, not this script.
"""
from pathlib import Path
import re

root = Path(__file__).parent
output = ["\\set ON_ERROR_STOP on", "-- Generated Step 2.5 rewiring; source literals are asserted below."]


def add(source, name, owner, replacements):
    content = (root / source).read_text(encoding="utf-8")
    pattern = rf"CREATE (?:OR REPLACE )?FUNCTION {re.escape(name)}\s*\([\s\S]*?\n\$\$;"
    matches = re.findall(pattern, content)
    if len(matches) != 1:
        raise RuntimeError(f"Expected one definition for {name} in {source}; found {len(matches)}")
    definition = matches[0].replace("CREATE FUNCTION", "CREATE OR REPLACE FUNCTION", 1)
    for old, new in replacements:
        count = definition.count(old)
        if count != 1:
            raise RuntimeError(f"Expected one {old!r} in {name}; found {count}")
        definition = definition.replace(old, new)
    output.extend([f"SET ROLE {owner};", definition, "RESET ROLE;"])


add("wave1_step1_canonical.sql", "identity.verify_otp_and_grant", "owner_identity", [
    ("SELECT id, receiver_phone_at_booking, status INTO v_order",
     "SELECT id, receiver_phone_at_booking, status, destination_country INTO v_order"),
    ("v_otp.attempt_count >= 5", "v_otp.attempt_count >= platform.int_value('otp.max_attempts', v_order.destination_country)"),
])
add("wave1_step2_amendment_v2.sql", "identity.authenticate_merchant_api", "owner_identity", [
    ("> 300 THEN", "> platform.int_value('api.hmac_max_skew_seconds') THEN"),
    ("NOW() + INTERVAL '15 minutes', 'MERCHANT_API'", "NOW() + platform.int_value('session.merchant_api_ttl_minutes') * INTERVAL '1 minute', 'MERCHANT_API'"),
])
add("wave1_step2_amendment_v2.sql", "order_billing.compose_booking", "owner_order", [
    ("/ 5000.0) * 1000", "/ platform.int_value('billing.volumetric_divisor', v_quote.origin_country)) * 1000"),
    ("v_waybill := 'RW-' ||", "v_waybill := platform.text_value('branding.waybill_prefix', v_quote.origin_country) ||"),
    ("v_label := 'https://labels.rawaana.in/v1/' ||", "v_label := platform.text_value('labels.base_url', v_quote.origin_country) ||"),
    ("v_order_id, 'RAZORPAY', 'REQUIRES_ACTION'", "v_order_id, platform.text_value('payment.provider', v_quote.origin_country), 'REQUIRES_ACTION'"),
    ("NOW() + INTERVAL '15 minutes');", "NOW() + platform.int_value('payment.intent_ttl_minutes', v_quote.origin_country) * INTERVAL '1 minute');"),
])
add("wave1_step1_amendment_v3_4.sql", "telemetry.get_tracking_response", "owner_telemetry", [
    ("AND event_type = ANY(ARRAY[\n                'SCAN_BIND','HUB_INTAKE','LOAD_VEHICLE','UNLOAD_VEHICLE',\n                'HANDOVER_TO_RIDER','DELIVERY_ATTEMPT'])",
     "AND event_type IN (SELECT jsonb_array_elements_text(platform.value('tracking.observation_event_types', v_order.destination_country)))"),
    ("v_radius := 1000 + (v_seed % 1001);",
     "v_radius := platform.int_value('tracking.fuzz_radius_min_meters', v_order.destination_country) +\n"
     "        (v_seed % (platform.int_value('tracking.fuzz_radius_max_meters', v_order.destination_country) -\n"
     "                   platform.int_value('tracking.fuzz_radius_min_meters', v_order.destination_country) + 1));"),
])
add("wave1_step2_migration.sql", "finance.capture_wallet_payment_internal", "owner_finance", [
    ("'00000000-0000-0000-0000-00000000e001',            -- seeded Booking Revenue account",
     "platform.text_value('finance.booking_revenue_account')::uuid, -- configured revenue account"),
])
add("wave1_step2_amendment_v2.sql", "finance.credit_wallet_internal", "owner_finance", [
    ("'00000000-0000-0000-0000-00000000e002',     -- DR cash/settlement asset",
     "platform.text_value('finance.cash_account')::uuid, -- configured cash account"),
])
add("wave1_step2_amendment_v2.sql", "finance.refund_wallet_payment_internal", "owner_finance", [
    ("'00000000-0000-0000-0000-00000000e001',     -- DR revenue (reverse)",
     "platform.text_value('finance.booking_revenue_account')::uuid, -- configured revenue account"),
])
add("wave1_step2_migration.sql", "custody.allocate_barcode", "owner_custody", [
    ("v_principal.app_client_id NOT IN ('RAWAANA_CUSTOMER','RAWAANA_HUB','RAWAANA_FRANCHISE','RAWAANA_ADMIN')",
     "NOT (platform.value('app.allocate_clients') ? v_principal.app_client_id)"),
])
add("wave1_step2_migration.sql", "custody.bind_barcode", "owner_custody", [
    ("v_principal.app_client_id NOT IN ('RAWAANA_RIDER','RAWAANA_HUB','RAWAANA_FRANCHISE')",
     "NOT (platform.value('app.bind_clients') ? v_principal.app_client_id)"),
])

(root / "wave1_step2_5_rewire.sql").write_text("\n\n".join(output) + "\n", encoding="utf-8")
