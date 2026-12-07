# Rawaana microservices architecture

The six clients use one API gateway. The backend can live in one source repository with separate service builds, deploys, rollbacks and data credentials. Domain ownership and narrow interfaces follow the principles in Uber's public domain-oriented architecture. [Uber Engineering](https://www.uber.com/us/en/blog/microservice-architecture/)

| Service | Authority | Scaling concern |
| --- | --- | --- |
| Identity and Access | People, business and partner organizations, verification, role grants and invitations | Login and onboarding |
| Operations | Network, capacity, bookings, parcel custody, release and returns | Booking and warehouse scans |
| Telemetry and Tracking | GPS observations and tracking projections derived from confirmed assignments | GPS ingestion and customer reads |
| Payments and Ledger | Tariff versions, quotes, verified receipts, funded balances and refunds | Checkout and provider callbacks |
| Communications | Notification routing, deduplication and delivery attempts | Notification workers |
| Intelligence and Optimization | Model inference, optimization jobs and AI integrations | Independent inference and worker capacity |

## Consistency and service contracts

- Give each service a private logical database and service-specific credentials. A managed MySQL instance can host separate relational databases at pilot volume. Telemetry and Tracking owns its MongoDB database. Cross-service access uses APIs and events. Move a database independently when workload or recovery needs warrant isolation.
- Use synchronous APIs for serviceability, quotes, reservation and scan decisions. Apply timeouts and keep request dependency chains short. Operations keeps related custody changes, manifest reconciliation and trip assignment changes in one local transaction.
- Operations owns checkout coordination. Hold capacity temporarily and create a pending booking against the accepted quote version. Payments verifies provider signature, amount, currency and booking reference, then records the outcome and publishes it. Operations confirms the slot or releases it on expiry. Reconcile or refund a late success. Idempotency protects both the ledger and the capacity hold.
- Commit domain changes and outbound events together using a transactional outbox. Consumers deduplicate events, apply entity versions, and handle delayed or out-of-order delivery. Bound retries, alert on dead letters and support monitored replay. Booking and scanning continue during a notification outage. Tracking can fall back to confirmed milestones.
- Use authoritative Operations state for release decisions and require verified payment evidence when applicable. A public tracking projection may lag. Unconfirmed payment keeps handover pending.

See the [backend stack decision](decision-record.md#backend-technology-stack) for the runtime, data stores and transport responsibilities.

## Rules and permissions

Operations owns versioned corridor, hub, provider, schedule, cutoff, weight, volume, collection and serviceability settings. Payments owns versioned tariff and settlement rules. Clients receive available options through APIs. Bookings retain accepted quote and policy versions. Validate and audit publication and restore rule sets through a new version. Store time in UTC, display local time and model money with currency and minor units.

Authorize by role and resource scope, including organization, counter, hub or assigned trip. Provision hub and franchise access with secure invitations. Public applications are available to customers and partners. Keep finance, support and operational privileges distinct, require strong privileged authentication and record a reason for sensitive changes. Use private proof storage and opaque, revocable tracking links that expose limited data.

## Scaling and launch readiness

- Start with managed compute, Apache Kafka, MySQL, MongoDB where needed, and private object storage. Set independent resource limits for scan traffic, GPS ingress and tracking reads. Keep workers stateless where practical and queues bounded.
- Ingest GPS once per tracker or trip and share the position across eligible parcels. Partition processing by tracker or trip where ordering matters. Bound retention and keep latest-position queries separate from history.
- Measure peak scans per hub, tracking concurrency, GPS update rate and checkout bursts. Monitor API latency, failed scans, queue age, GPS freshness, scan-to-tracking delay, manifest exceptions and unsettled payment age. Set service objectives from pilot measurements.
- Define independent rollback, backward-compatible database changes and contract compatibility for older mobile clients. Agree on operational owners, recovery targets and restore drills before paid traffic. Add services when distinct ownership, scaling or failure isolation justifies a stable boundary.
## Pilot service ownership

The customer, rider, hub, franchise and admin apps and main website share the API gateway. The same business shipment crosses multiple service boundaries.

- **Identity and Access** owns account verification, role grants, onboarding and applications for riders and franchise partners. A franchise operates a local customer counter. Rawaana operates the city hub.
- **Operations** owns serviceability, bookings, schedules, capacity, custody and assignments. It decides whether a parcel qualifies for pickup or delivery by bike and whether the hub can release it.
- **Telemetry and Tracking** owns device observations and customer tracking views. An LR lookup uses masked booking contacts, verifies access before returning location, and displays the recorded time. A vehicle nearing a hub does not authorize parcel collection.
- **Payments and Ledger** owns rates, payment verification, refunds, business balances and partner payouts. Operations uses verified payment outcomes for booking and release decisions.
- **Communications** delivers and records SMS, WhatsApp, email and push notifications. The domain that requests an OTP owns its verification and expiry.
- **Intelligence and Optimization** runs Python inference, route and load optimization, and approved AI integrations. It publishes recommendations without changing authoritative Operations state.

Start with the gateway and its existing public hub-directory routes. Add protected routes only as their authenticating service and domain authorization are implemented. Use country-aware data in the owning domains, including address and telephone formats, currency and tax, while keeping stored timestamps in UTC. Python-based Intelligence and Optimization integrates through internal APIs and Kafka. Operations applies recommendations only after validating its current constraints.
