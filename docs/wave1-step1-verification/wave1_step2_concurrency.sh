#!/usr/bin/env bash
# Uses the committed B-suite fixtures in the disposable verification database.
set -euo pipefail
pg=(psql -X -qAt -v ON_ERROR_STOP=1)
scratch=$(mktemp -d)
trap 'rm -f -- "$scratch/ready" "$scratch/first" "$scratch/second" "$scratch/second.err"; rmdir "$scratch"' EXIT
export WAVE1_READY="$scratch/ready"

"${pg[@]}" <<'SQL'
SELECT finance.credit_wallet_internal('00000000-0000-0000-0000-000000000011', 200,
    gen_random_uuid(), 'TOPUP', NULL, 'Concurrency fixture');
-- The first race spends 100. Each quote in the second race costs the entire
-- remaining balance. Distinct quote rows allow the transactions to meet at the wallet.
INSERT INTO order_billing.quotes
    (quote_id, merchant_id, priced_fingerprint, amount_minor, currency_code, rule_version,
     origin_country, destination_country, origin_postal, destination_postal, service_mode,
     expires_at, chargeable_weight_minor)
SELECT race.id::uuid, q.merchant_id, q.priced_fingerprint,
       CASE WHEN race.spend_remaining THEN w.balance_minor - 100 ELSE 100 END,
       q.currency_code, q.rule_version, q.origin_country, q.destination_country,
       q.origin_postal, q.destination_postal, q.service_mode, now() + interval '1 hour',
       q.chargeable_weight_minor
FROM order_billing.quotes q
JOIN finance.merchant_wallets w ON w.merchant_id = q.merchant_id
CROSS JOIN (VALUES ('00000000-0000-0000-0000-000000000f90', false),
                   ('00000000-0000-0000-0000-000000000f91', true),
                   ('00000000-0000-0000-0000-000000000f92', true)) AS race(id, spend_remaining)
WHERE q.quote_id = '00000000-0000-0000-0000-000000000a04';
SQL

booking_query() {
  cat <<'SQL'
SET LOCAL ROLE svc_order;
SELECT (response->>'order_id')::uuid, coalesce((response->>'replay')::boolean, false)
FROM order_billing.compose_booking(
    (SELECT token FROM wave1_step2_sessions WHERE label = 'merchant_api'),
    :'key', :'quote'::uuid,
    (SELECT val::jsonb FROM wave1_step2_state WHERE label = 'b3_request')
) AS booking(response);
SQL
}

run_pair() {
  local first_key=$1 first_quote=$2 second_key=$3 second_quote=$4
  local leader deadline result other_status=0
  rm -f -- "$WAVE1_READY"
  {
    echo 'BEGIN;'
    booking_query
    cat <<'SQL'
RESET ROLE;
\! touch "$WAVE1_READY"
DO $wait$
DECLARE deadline timestamptz := clock_timestamp() + interval '20 seconds';
BEGIN
    LOOP
        PERFORM pg_stat_clear_snapshot();
        EXIT WHEN EXISTS (
            SELECT FROM pg_stat_activity WHERE datname = current_database()
              AND application_name = 'wave1_booking_contender'
              AND pg_backend_pid() = ANY(pg_blocking_pids(pid))
        );
        IF clock_timestamp() >= deadline THEN RAISE EXCEPTION 'No concurrent booking lock observed'; END IF;
        PERFORM pg_sleep(0.05);
    END LOOP;
END $wait$;
COMMIT;
SQL
  } | "${pg[@]}" -v key="$first_key" -v quote="$first_quote" > "$scratch/first" &
  leader=$!
  deadline=$((SECONDS + 20))
  while [[ ! -f "$WAVE1_READY" ]] && kill -0 "$leader" 2>/dev/null && (( SECONDS < deadline )); do sleep 0.05; done
  if [[ ! -f "$WAVE1_READY" ]]; then
    wait "$leader" || true
    echo "FAILED: first booking did not reach the lock check" >&2
    return 1
  fi

  { echo 'BEGIN;'; booking_query; echo 'COMMIT;'; } |
    PGAPPNAME=wave1_booking_contender "${pg[@]}" -v key="$second_key" -v quote="$second_quote" \
      > "$scratch/second" 2> "$scratch/second.err" || other_status=$?
  wait "$leader"
  result=$(< "$scratch/first")
  [[ "$result" =~ ^[0-9a-f-]{36}\|f$ ]] || { echo "FAILED: unexpected first booking result: $result" >&2; return 1; }

  if [[ "$first_key" == "$second_key" ]]; then
    if (( other_status != 0 )) || [[ $(< "$scratch/second") != "${result%|f}|t" ]]; then
      cat "$scratch/second.err" >&2
      echo "FAILED: concurrent retry did not replay the first order" >&2
      return 1
    fi
  elif (( other_status == 0 )) || ! grep -Eq 'ERROR: +insufficient_funds$' "$scratch/second.err"; then
    cat "$scratch/second.err" >&2
    echo "FAILED: competing wallet debit did not report insufficient_funds" >&2
    return 1
  fi
}

prefix=00000000-0000-0000-0000-000000000f
run_pair race-retry "${prefix}90" race-retry "${prefix}90"
run_pair race-wallet-1 "${prefix}91" race-wallet-2 "${prefix}92"

"${pg[@]}" <<'SQL'
DO $check$
DECLARE merchant uuid := '00000000-0000-0000-0000-000000000011';
        quotes uuid[] := ARRAY['00000000-0000-0000-0000-000000000f90',
                               '00000000-0000-0000-0000-000000000f91',
                               '00000000-0000-0000-0000-000000000f92']::uuid[];
BEGIN
    IF (SELECT count(*) FROM custody.orders WHERE quote_id = ANY(quotes)) <> 2
       OR (SELECT count(*) FROM order_billing.booking_claims
           WHERE merchant_id = merchant AND idempotency_key IN ('race-retry','race-wallet-1','race-wallet-2')) <> 2
       OR (SELECT count(*) FROM finance.ledger_journals j JOIN custody.orders o ON o.id = j.reference_id
           WHERE j.reference_type = 'BOOKING' AND o.quote_id = ANY(quotes)) <> 2 THEN
        RAISE EXCEPTION 'FAILED: expected one order, claim and journal per booking race';
    END IF;
    IF NOT EXISTS (SELECT FROM finance.merchant_wallets w
                   WHERE w.merchant_id = merchant AND w.balance_minor = 0 AND
                       (SELECT sum(amount_minor) FROM finance.ledger_entries
                        WHERE account_id = w.ledger_account_id) = 0) THEN
        RAISE EXCEPTION 'FAILED: race left an incorrect wallet or ledger balance';
    END IF;
    RAISE NOTICE 'Concurrency PASS: one order on retry and one funded wallet debit across competing transactions';
END $check$;
SQL
