# Rawaana Admin

The local control tower is served at http://127.0.0.1:4173/admin/ by the offline stack. From the workspace root, run `node platform/start-offline.mjs`.

For the first local start, the launcher generates a super-admin email and password in the ignored `platform/.local-data/admin-bootstrap.env` file. Use those values at sign-in. To provide your own credentials before the account exists, set `ADMIN_MASTER_EMAIL` and `ADMIN_MASTER_PASSWORD` through your environment. Restarting with different bootstrap settings does not reset an existing account.

| Role | Access |
| --- | --- |
| Super admin | Create admin and staff accounts. Publish cities, hubs, delivery PINs and shipping routes. |
| Admin | Publish and update network records. |
| Staff | View the network catalog. |

Sign-in opens Overview. Use Network for the searchable directory and publishing dialogs, Analytics for seven days of publication activity, Staff access to manage accounts as a super admin, and My profile to see your role and session expiry. Booking and revenue metrics require connected backend services.

In Network, add a country and its currency, then add a state under that country and a city under that state. Select the published country, state and city on the postcode and main hub forms. A main hub needs its street address, postcode and both map coordinates.

Mark a delivery postcode as Outer-area delivery and enter a surcharge in the country's currency. The backend stores the amount in minor units and publishes it with the postcode and matching doorstep routes. It is a surcharge, separate from the base price and payment.

Dispatch routes are directional city pairs. Create only the routes you operate. Use Edit on a city route to publish or pause it. PIN-based route checks resolve an unambiguous city using published hub or coverage postcodes. Published changes are immediately available on the public API.

Sessions expire after eight hours and are revoked on sign-out. The browser keeps its token in memory, so reloading requires signing in again. The local implementation uses SQLite. A production rollout still needs the MySQL persistence adapter, a protected Identity deployment, MFA and an account recovery process.

Super admins can activate, deactivate or delete a network record from its row. Deactivating a parent hides its dependent public records until the parent is active again. Delete removes the record from the directory and public lookup while preserving the database record and audit history. A deleted record cannot be activated from the panel.
