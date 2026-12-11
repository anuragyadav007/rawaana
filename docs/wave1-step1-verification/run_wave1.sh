#!/usr/bin/env bash
set -euo pipefail

sql_dir="$(cd "$(dirname "$0")" && pwd)"
image="${POSTGIS_IMAGE:-postgis/postgis:16-3.4}"
container="rawaana_wave1_verify_$$"
database="rawaana_wave1"
files=(
  wave1_step1_canonical.sql
  wave1_step1_amendment_v3_4.sql
  wave1_step1_amendment_v3_6.sql
  wave1_step1_verify.sql
)

command -v docker >/dev/null || { echo "Docker is required." >&2; exit 1; }
for file in "${files[@]}"; do
  test -f "$sql_dir/$file" || { echo "Missing $sql_dir/$file" >&2; exit 1; }
done

docker run -d --name "$container" -e POSTGRES_PASSWORD=wave1 -v "$sql_dir:/sql:ro" "$image" >/dev/null
trap 'docker rm -f "$container" >/dev/null 2>&1 || true' EXIT

for attempt in {1..60}; do
  docker exec "$container" pg_isready -U postgres >/dev/null 2>&1 && break
  sleep 1
done
docker exec "$container" pg_isready -U postgres >/dev/null
docker exec "$container" createdb -U postgres "$database"

for file in "${files[@]}"; do
  echo "Applying $file"
  docker exec "$container" psql -X -U postgres -d "$database" -v ON_ERROR_STOP=1 -f "/sql/$file"
done

echo "Wave 1 Step 1 verification completed."
