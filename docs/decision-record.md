# Architecture decision record

The current request establishes microservices and documentation before implementation. The full Main Application chat and twelve Word files provide context. The baseline follows the user's corrections where older generated proposals conflict. [Main Application chat](chatgpt-conversation://6b105d61-a740-83e8-b973-f55ca099b3b7)

| Topic | Decision |
| --- | --- |
| Frontends | Six separate codebases. Manager and supervisor share the hub app. Business mode uses the customer account. Bulk CSV booking is deferred. |
| Backend | Six core microservices and one API gateway. Intelligence and Optimization is a dedicated Python service. Its first workload will be introduced independently. |
| Physical operations | Contract by leg and keep Rawaana custody and scan controls. Use separate parcel, container, vehicle and trip identities. |
| Address and tracking | Use written address and PIN code, optional confirmed map pin and evidence-backed journey updates. GPS gaps do not trigger automatic penalties. |
| Pricing and dispatch | Prepaid pilot with conditional individual receiver-paid shipping. Honor scheduled cutoffs without a fixed fill threshold. Base delivery and tracking commitments on measured performance. |
| Brand | Rawaana, supplied parcel logo and “Safar aapki nazar mein.” |

Folder names, temporary checkout reservations, the transactional outbox and private logical databases are design choices in this workspace. Cloud hosting, deployment region and external payment, SMS and maps providers remain open.

Before a paid pilot, confirm demand, Delhi counter, schedule and capacity, GPS permission, last-mile terms, tariffs, holding and return charges, handover proof and verification and shipping-document workflows. Keep the precise PIN or OTP process open until the handover design is agreed.

Before implementing each feature, specify its owner, data flow, failure behavior and acceptance criteria. Reuse existing capabilities and favor concise, readable implementation. Treat 500 lines as a review prompt. Correctness, security and essential failure handling determine scope.
## Backend technology stack

| Layer | Selection | Rawaana responsibility |
| --- | --- | --- |
| Runtime | Node.js 24 LTS and TypeScript | Runtime for the gateway and TypeScript services. |
| API gateway | Fastify | HTTPS REST edge behind TLS ingress. Route requests, validate input, correlate requests, check access tokens and enforce route limits. |
| TypeScript domain services | NestJS with the Fastify adapter | Identity, Operations, Telemetry, Payments and Communications. |
| ML and AI service | Python with FastAPI and separate workers | ETA prediction, optimization and AI integrations. |
| Relational storage | MySQL 8.4 LTS with InnoDB and Prisma | Authoritative accounts, roles, partner applications, bookings, custody, payments, ledger entries and notification delivery records. Use service-owned schemas and credentials. |
| Document storage | MongoDB with Mongoose | Telemetry observations, history and tracking projections owned by Telemetry and Tracking. Set retention by data class and index the device and time queries. |
| Fast shared state | Redis with node-redis | Distributed gateway rate limits, expiring verification state and latest authorized location cache. Permanent transactions and audit data stay in their authoritative service databases. |
| Business events | Apache Kafka | Durable events between services. Examples include parcel receipt, verified payment and geofence transitions. Write MySQL events via a transactional outbox and deduplicate consumers by event ID. |
| Device ingress | MQTT over TLS through EMQX | GPS and device heartbeat ingress. Use device-specific credentials and topic permissions. Deduplicate retransmissions and keep device timestamps. |
| Customer live map | Authorized HTTPS polling for the pilot | The tracking service publishes an authorized location after LR and OTP verification. Evaluate SSE when polling load warrants it. |
| Local and hosted runtime | Docker Compose locally, managed container runtime and managed data services for production | Run each service independently. Choose the cloud provider and region when deployment requirements are set. |
| API contracts and telemetry | OpenAPI, versioned event schemas, OpenTelemetry | Document public HTTP calls and internal events. Carry request and trace context across services. |

Kafka and MQTT have separate responsibilities. Trackers publish measurements to MQTT. Telemetry validates and deduplicates those measurements, stores the history in MongoDB and updates Redis with the latest authorized read model. Kafka carries business events to other services. Operations remains responsible for parcel custody and release.

Implement in increments. The Fastify gateway now uses Redis-backed rate limiting and preserves the public hub contract. Add MySQL for each domain as its transactional workflow is implemented. Introduce Kafka with the first cross-service event and add EMQX and MongoDB when tracker ingestion is implemented. The current gateway uses JavaScript ES modules. The Operations prototype still runs on native Node HTTP and snapshot data.
