#!/usr/bin/env bash
set -euo pipefail

sql_dir="$(cd "$(dirname "$0")" && pwd)"
image="${POSTGIS_IMAGE:-postgis/postgis:16-3.4}"
container="rawaana_wave1_verify_$$"
database="rawaana_wave1"

command -v docker >/dev/null || { echo "Docker is required." >&2; exit 1; }

docker run -d --name "$container" -e POSTGRES_PASSWORD=wave1 -v "$sql_dir:/sql:ro" "$image" >/dev/null
trap 'docker rm -f "$container" >/dev/null 2>&1 || true' EXIT

for attempt in {1..60}; do
  docker exec "$container" pg_isready -U postgres >/dev/null 2>&1 && break
  sleep 1
done
docker exec "$container" pg_isready -U postgres >/dev/null
docker exec "$container" createdb -U postgres "$database"

docker exec -e PGUSER=postgres -e PGDATABASE="$database" "$container" bash /sql/verify_wave1.sh
