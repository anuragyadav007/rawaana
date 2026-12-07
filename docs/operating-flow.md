# Parcel operating flow

Start with Jalandhar to one staffed Delhi receiving hub. Sender drop-off is standard. Offer scheduled business pickups and eligible doorstep delivery through contracted providers. Reserve space on a scheduled line-haul vehicle. Use configurable bands through 500 g, 2 kg and 5 kg, with 5–10 kg accepted only after confirming space and handling.

1. Accept a written address and PIN code. Geocode asynchronously and clarify low-confidence destinations. A confirmed map pin is optional. A receiver's current phone location does not update their address.
2. Quote and reserve against the departure. Prepaid is standard. Franchise counters may accept cash and settle from their funded Rawaana account. Rawaana hubs take online payment. Individual receiver-paid freight requires an adequate sender guarantee and verified online payment before release. Product-value COD is outside the pilot.
3. At physical acceptance, bind one preprinted numeric barcode bearing the matching readable number, logo, helpline and blank destination-hub field. Validate uniqueness, route, weight and condition. Offline scans stay provisional until the server validates them.
4. Load by destination and operating need using sealed bags, crates or separately manifested parcels. A single urgent parcel can ride without a dedicated container. At every transfer, record giver, receiver, counts, seal and condition. Respect weight and volume limits and departure cutoffs. Add Ludhiana or Ambala only when staffed to receive and transfer parcels. Close the old effective trip assignment before tracking a new vehicle.
5. Show vehicle progress only for a verified parcel assignment and authorized GPS, with time and suitable precision. Display timestamped last-known position during a signal gap, or milestones when no feed exists. A configurable approach buffer or geofence reports vehicle progress. Collection requires each parcel's Delhi receipt scan, reconciliation and eligibility during collection hours.
6. Release through authorized collection or contracted delivery with recorded proof. Quarantine missing, damaged and uncollected parcels. Use the accepted holding window, notification, return and charging rules. Record authority, custody and charges on the reverse journey.

## Pilot acceptance

| Exercise | Expected result |
| --- | --- |
| Offline retry, wrong-route scan or duplicate label | No duplicate custody update. Unresolved conflicts require review. |
| Bag arrives with a missing parcel, or truck enters a geofence | Missing or unscanned parcel stays unavailable for collection. |
| Old vehicle sends GPS after transfer | Tracking uses the current verified assignment. |
| GPS stops, or the carrier offers milestones only | The display shows stale evidence or confirmed milestones as appropriate. |
| Duplicate payment, late success or unconfirmed payment at release | One ledger posting, late outcome reconciled and release blocked when verification is required. |
| User accesses another organization or hub | Server enforces resource scope. |
| Delivery fails or collection expires | Custodian, holding period, return authority and applicable charge are traceable. |
| Staff activate a new approved corridor | Supported clients offer it through configuration without an app release. |