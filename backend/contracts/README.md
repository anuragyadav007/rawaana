# Interface contracts

Producers own their HTTP and event contracts. Document versions here when implementation starts. Prefer additive changes and explicit deprecation windows for mobile clients. Event metadata includes event ID, producer, entity ID and version, occurrence time, schema version and correlation ID. Minimize personal data in payloads.
## Customer LR tracking

The public tracking page expects the following same-origin JSON endpoints. These are integration contracts for the website and need an implementation in the gateway and its backing services.

| POST endpoint | Request | Successful response |
| --- | --- | --- |
| /api/tracking/lookup | `{lr}` | `{lookupId, contacts: [{id, role, maskedMobile}]}` with sender or receiver roles and only masked mobile numbers |
| /api/tracking/challenge | `{lookupId, contactId}` | `{challengeId}` after delivery has been requested to the contact resolved from the booking |
| /api/tracking/verify | `{challengeId, otp}` | `{verified: true}` and a short-lived, Secure, HttpOnly, SameSite session cookie |
| /api/tracking/location | `{challengeId}` | `{latitude, longitude, recordedAt}` with an ISO 8601 timestamp, or null fields if the verified parcel has no publishable position |

Use opaque, expiring lookup/contact/challenge identifiers. Generate the masks server-side (for example, six asterisks and the last four digits). Bind each challenge to its selected booking contact and the resulting session to that challenge and parcel. Verify authorization again on every location request. Return only coordinates allowed by the verified parcel assignment and GPS disclosure policy. Set Cache-Control: no-store, enforce same-origin requests and rate limits on lookup, OTP delivery and verification, and exclude LR numbers, codes and coordinates from routine request logs. Return JSON for errors. The page handles 404 for unavailable lookups, 410 for expired challenges, 429 for limits and 401/403 for unauthorized location reads.

## Operations hub directory v1

- `GET /api/v1/hubs` supports optional `q` (city, region or name), `country` (two-letter country code), `limit` (1 to 100, default 20) and `after` (the previous response's `nextCursor`). Keep filters unchanged across pages. Results are sorted by hub ID.
- `GET /api/v1/hubs/{id}` returns `{hub}` or `404`. The list returns `{hubs, nextCursor}`, with a null cursor after the final page.
- Public hub records include `id`, `name`, `city`, `region`, `country` and `status` (`planned` or `open`). They do not confirm route or doorstep eligibility.
- Errors use `{error}`. Invalid filters return `400`. Failed gateway dependency checks return `503` on readiness, with `502` for unavailable API calls or `504` for upstream timeouts.

The public gateway applies a Redis-backed quota to hub requests. A quota rejection returns `429` with `Retry-After`. A saturated gateway or unavailable quota store returns `503` with `Retry-After`. Gateway responses expose an internally generated `X-Request-Id`.

## Admin access and published network data

- `POST /api/v1/admin/login` accepts email and password. It returns an opaque expiring bearer token and the account role. `GET /api/v1/admin/session` checks the session. `POST /api/v1/admin/logout` revokes it.
- `POST /api/v1/admin/accounts` is restricted to super admins. It provisions an admin or staff account. Master accounts are bootstrapped by Identity configuration.
- `PUT /api/v1/admin/cities`, `/hubs`, `/coverage` and `/routes` are restricted to super admins and admins. Each published update records the actor and resource in Operations.
- Public reads include `GET /api/v1/cities`, `/hubs`, `/hubs/{id}`, `/coverage?pin=...` and `/routes?origin=...&destination=...`. Route lookup also accepts city and region filters.
- Authenticated staff can read `GET /api/v1/admin/overview` for total published records, seven days of network changes and recent activity. `GET /api/v1/admin/network` lists published delivery PINs and routes, with up to 500 records per type. Only super admins can list internal accounts with `GET /api/v1/admin/accounts`.

## Gateway access policy

Rawaana application clients use the versioned gateway routes. Public network reads and sign-in have no session requirement and remain rate limited. Admin routes require a current Identity bearer session before forwarding. Network writes permit admin or super admin. Account administration permits super admin. Identity and Operations perform independent domain checks.

`/api/v1/tracking/{lookup,challenge,verify,location}` and `/api/v1/franchise/applications` are rate-limited reservations and return `503` until an owning service is connected. They do not return sample data or accept submissions.

Hub writes require a matching country, region and city ID, an exact address and a postal code. Latitude and longitude may both be supplied for a precise map link. Delivery coverage is keyed by country and postal code. Add `country` to the public coverage query for non-Indian postcodes. The default country is India.

### Network setup and city routes

Publish countries (code, name and currency) through `PUT /api/v1/admin/countries`, then states through `PUT /api/v1/admin/states`, then cities. The Operations service validates each parent selection before publishing its child. Country-level currency determines the unit of a postcode surcharge.

New dispatch routes specify `originCityId`, destination `cityId`, destination `country` and `region`, plus `service` and optional boolean `enabled`. The public `GET /api/v1/routes?originCityId=...&destinationCityId=...` returns only enabled services for that direction. Indian PIN lookups can also resolve these routes when postcodes identify a unique city. Public coverage returns `outerArea`, `surchargeMinor` and `surchargeCurrency`. Pricing and payment services can use these fields when those integrations are added.

`GET /api/v1/network/revision` returns the latest published network revision. Public pages check it while visible and refresh their relevant data through the gateway when it changes.
