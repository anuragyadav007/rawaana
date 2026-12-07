# Rawaana

*Safar aapki nazar mein.*

Six independently deployable core microservices behind one API gateway, with six separate frontend codebases. Start with the Jalandhar to Delhi corridor, contracted transport and Rawaana-controlled custody and tracking.

| Folder | Purpose |
| --- | --- |
| [frontend](frontend/) | Customer, partner, hub, franchise, main web and admin web |
| [backend/services](backend/services/) | Identity and Access, Operations, Telemetry and Tracking, Payments and Ledger, Communications, Intelligence and Optimization |
| [backend/gateway](backend/gateway/README.md) | Public API edge |
| [backend/contracts](backend/contracts/README.md) | Service-owned API and event catalog |
| [platform](platform/README.md) | Deployment, observability and recovery responsibilities |

- [Architecture and scaling](docs/architecture.md)
- [Parcel flow and pilot acceptance](docs/operating-flow.md)
- [Decision record](docs/decision-record.md)