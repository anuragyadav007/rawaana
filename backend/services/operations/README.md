# operations

Owns serviceability, hubs, departures, reservations, bookings, labels, parcels, manifests, trip assignment, custody, exceptions and returns.

Independent build, deploy, rollback and data ownership. Publish service-owned interfaces in the contracts catalog.
## Hub directory

The Operations directory starts empty. Create and publish cities, hubs, PIN coverage and routes from the admin panel. Set `OPERATIONS_SQLITE_PATH` for a persistent file. Without a path Operations uses an in-memory SQLite database. `OPERATIONS_HOST` and `OPERATIONS_PORT` configure the listener. A future MySQL repository can implement the same interface.
