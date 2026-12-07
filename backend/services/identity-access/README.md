# identity-access

Owns accounts, organizations, verification, invitations, role grants and access audit.

Independent build, deploy, rollback and data ownership. Publish service-owned interfaces in the contracts catalog.

Hub manager accounts use a separate identity and session scope. Super admins manage accounts at `/api/v1/admin/hub-managers`. The identity service verifies the selected assignment against the active hub returned by `OPERATIONS_ORIGIN`.

Hub managers sign in with a username and temporary password at `/api/v1/hub/login`. The portal requires a password change before showing the hub profile. Password changes, temporary-password resets, deactivation, and termination revoke existing sessions. Reactivation requires an active assigned hub. The account profile exposes sign-in counts, active sessions, and recent access activity through the super-admin API.

Hub managers submit identity documents, face photos, and bank details at `/api/v1/hub/kyc`. Super admins review the latest submission at `/api/v1/admin/hub-managers/:id/kyc`. Documents and bank details are encrypted with AES-256-GCM using a 32-byte `HUB_KYC_ENCRYPTION_KEY` encoded as 64 hex characters. Keep this key in secret storage and back it up separately from the database. The local stack provisions a persistent development key. KYC approval records a manual identity review. DigiLocker, biometric face matching and bank verification require their respective provider integrations.
