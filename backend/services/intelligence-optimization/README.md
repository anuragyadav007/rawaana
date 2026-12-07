# Intelligence and Optimization

Python service for ETA prediction, route and load recommendations, and approved AI integrations. Start with a single advisory job when its input data and acceptance criteria are available.

Use FastAPI for internal HTTP endpoints when synchronous inference is needed. Run long-running optimization and inference jobs in a separate Python worker process. Consume versioned Kafka events or explicitly submitted jobs. Record the input reference, model or algorithm version, and result expiry on recommendations.

Operations owns dispatch, capacity and parcel custody. Intelligence recommends actions through service interfaces. Operations validates recommendations against current rules and can proceed with its normal workflow when predictions are unavailable or stale. Training and evaluation run separately from request handling.

The service owns its job and result records. It reads approved datasets and domain events through published interfaces. External AI providers receive only the data needed for that use case. Select model libraries and providers with the first use case.
