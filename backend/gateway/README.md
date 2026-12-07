# API gateway

Rawaana clients use the Fastify gateway for application APIs. The route policy allowlist defines upstream ownership, public access, session and role checks, and quota classes. Protected requests fail closed when Identity is unavailable. Domain services also enforce permissions for the resource they own.

## Local development

Use Docker Desktop with Linux containers. From the repository root, copy `platform/.env.example` to `platform/.env` if it does not already exist. Set `REDIS_PASSWORD` to a randomly generated hexadecimal value. Keep the env file private and use the example file for shared defaults.

```powershell
docker compose --env-file platform/.env -f platform/compose.yaml up -d --build --wait
docker compose --env-file platform/.env -f platform/compose.yaml ps
```

Redis and Operations stay on the Compose network. Only the gateway is published to loopback. With the example ports, use `http://127.0.0.1:4300/readyz` and `http://127.0.0.1:4300/api/v1/hubs`. Update URLs, ports and quota settings in `platform/.env` and rerun the Compose command to apply them.

To run only the Fastify tests on the host, use Node.js 24 and run `npm ci` followed by `npm test` from `backend/gateway`.

| Setting | Default | Purpose |
| --- | --- | --- |
| REDIS_URL | redis://127.0.0.1:6379 | Shared Redis instance. Use authenticated TLS in production. |
| OPERATIONS_ORIGIN | http://127.0.0.1:4301 | Private Operations origin. |
| GATEWAY_HOST / GATEWAY_PORT | 127.0.0.1 / 4300 | Listener. Keep loopback behind the NGINX sidecar. |
| GATEWAY_TRUSTED_PROXIES | Empty | Explicit trusted IP/CIDR list. Kubernetes uses loopback for NGINX. |
| GATEWAY_BROWSER_ORIGINS | Empty | Exact allowed browser origins, comma separated. Same-origin traffic does not require CORS. |
| GATEWAY_RATE_LIMIT / GATEWAY_RATE_WINDOW_MS | 120 / 60000 | Public requests per client IP in a fixed window shared across replicas. |
| GATEWAY_RATE_NAMESPACE | rawaana:gateway:v1 | Use the same value within a deployment and distinct values across environments. |
| GATEWAY_MAX_IN_FLIGHT | 128 | Per-process concurrency ceiling for public upstream requests. |
| GATEWAY_UPSTREAM_TIMEOUT_MS / GATEWAY_READINESS_TIMEOUT_MS | 2000 / 1000 | Operations request and readiness timeouts in milliseconds. |
| GATEWAY_MAX_RESPONSE_BYTES | 1048576 | Maximum upstream JSON response size. |

The gateway returns `429` and `Retry-After` when the Redis quota is exceeded. It returns `503` if Redis cannot enforce a quota or the replica is full, `502` when an upstream fails, and `504` when the upstream timeout expires. Requests are never retried by the gateway or NGINX. A public request uses at most 250 ms for its quota lookup and two seconds for Operations. Upstream JSON responses are limited to 1 MiB. The initial IP-based limit may need tuning for users sharing a network.

See the [Kubernetes manifests](../../platform/kubernetes/gateway/README.md) for deployment prerequisites.

## Offline development without Docker

From the repository root, run:

```powershell
npm.cmd --prefix backend/gateway ci
node platform/start-offline.mjs
```

The launcher starts Identity, Operations, the gateway and both website previews on loopback. Ctrl+C stops both. Defaults come from `platform/.env.offline.example`. Copy that file to the ignored `platform/.env.offline` for local overrides. SQLite files are stored in the ignored `platform/.local-data/` directory by default.

The gateway uses an atomic SQLite quota counter only in explicit offline mode. The default limiter remains Redis, and production mode rejects the SQLite limiter. Both return the same public rate-limit headers and `429` response. Admin sign-in has a separate quota per client IP and normalized account email (eight attempts per configured window by default). Set `GATEWAY_SIGN_IN_LIMIT` to tune it. See the [admin setup](../../frontend/rawaana-admin-web/README.md) for bootstrap credentials.
