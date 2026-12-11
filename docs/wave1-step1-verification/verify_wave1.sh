#!/usr/bin/env bash
# Run against a fresh verification database using libpq connection settings.
set -euo pipefail
cd "$(dirname "$0")"
files=(
  wave1_step1_canonical.sql
  wave1_step1_amendment_v3_4.sql
  wave1_step1_amendment_v3_6.sql
  wave1_step2_migration.sql
  wave1_step2_amendment_v2.sql
  wave1_step2_5_config.sql
  wave1_step2_5_rewire.sql
  wave1_step3_identity_schema.sql
  wave1_step3_gateway_schema.sql
  wave1_step3_order_schema.sql
  wave1_step3_tracking_schema.sql
  wave1_step3_custody_schema.sql
  wave1_step1_verify.sql
  wave1_step2_verify.sql
  wave1_step2_verify_v2.sql
)

log=$(mktemp)
trap 'rm -f -- "$log"' EXIT
for file in "${files[@]}"; do
  echo "Applying $file"
  if ! psql -X -v ON_ERROR_STOP=1 -f "$file" 2>&1 | tee "$log"; then
    if [[ ${GITHUB_ACTIONS:-} == true ]]; then
      first_error=$(grep -m1 -E '(ERROR:|FATAL:|FAILED:)' "$log" || true)
      echo "::error file=docs/wave1-step1-verification/$file::${first_error:-psql failed in $file}"
    fi
    exit 1
  fi
done
bash wave1_step2_concurrency.sh
psql -X -v ON_ERROR_STOP=1 -f wave1_step2_5_verify.sql
