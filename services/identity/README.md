# Wave 1 Identity

Identity exposes the Wave 1 PostgreSQL login, session and merchant authentication functions. Run it with Node 22 or the included Compose service.

## Database setup

1. Apply the Step 1 through Step 2.5 migrations followed by `docs/wave1-step1-verification/wave1_step3_identity_schema.sql`.
2. Supply the interactive sessions of two distinct global TRUST position holders in `IDENTITY_CONFIG_MAKER` and `IDENTITY_CONFIG_CHECKER`. Run `wave1_step3_identity_defaults.sql` once with psql against that database. The database records proposals and approvals for each login setting. Unset the session variables after provisioning.
3. Configure the runtime database URL for `svc_identity`. The service checks both the login role and effective role. Use a deployment-managed password and a private connection. The merchant route also needs the existing Identity signing-key/KMS setup.

The six-digit code length is part of the HTTP contract. The initial policy allows ten requests per phone in five minutes across app clients and replicas, with a thirty-second cooldown per app and phone. The additional rate limit returns HTTP 429. The first signup market uses the +91 prefix. Provision the appropriate country and phone-prefix mapping before enabling another signup market.

The Identity-owned outbox contains the delivery code. Restrict access to the database and backups. The future comms worker must discard obsolete or expired challenges before delivery.

## Run

Set `IDENTITY_DATABASE_URL`, `IDENTITY_GATEWAY_TOKEN` (at least 32 characters) and `IDENTITY_NETWORK` (the existing Docker network shared with Postgres). From this directory run `docker compose up --build -d --wait`. The default host endpoint is `http://127.0.0.1:3000`. For native Node use `DATABASE_URL` for the same database URL, then run `npm ci`, `npm run build` and `npm start`.

Use `Authorization: Bearer <session>` for session introspection and revocation. The merchant authentication endpoint requires `X-Service-Token` on its private service connection. Keep that route off public ingress. Supply its canonical path including query parameters and a UTC timestamp. The service logs request IDs and HTTP outcomes.

The production default is `NODE_ENV=production`. An approved `otp.test_mode` value of 1 makes production startup and readiness fail. In a test process this value enables the optional `otp_plaintext` field. Policy changes take effect on subsequent requests. The normal login response has `otp_id`, `expires_in_seconds` and `delivery`.

## Verify

Run `npm test` for the unit cases. With Docker and Compose available, `npm run test:integration` creates a disposable Testcontainers PostGIS database, applies the migrations, provisions test approvers, builds the service and exercises the D-series over HTTP. CI separately runs all earlier database, governance and concurrent booking checks on the migrated schema.
