# Entra Token Broker — Operations Runbook

Production operations for the broker: what to configure, how to rotate the signing key, what to monitor and alert on, and how to respond to incidents.

---

## 1. Deploy & first-run checklist

1. Deploy `deploy/azuredeploy.json` (Deploy-to-Azure button or `deploy/deploy-broker.ps1`). This provisions the App Service (system-assigned identity), Key Vault + RSA-4096 signing key, and the **inventory user-assigned identity + its federated identity credential**.
2. **Grant the App Service system-assigned identity** Microsoft Graph `Device.Read.All` (application permission, admin consent). Without it the directory anchor cannot run and — in `Graph:FailMode=closed` (default) — every token request is denied.
3. **No device CA to pin.** Device authentication binds each leaf to the device's Entra-registered key via Graph (§ below and DESIGN-PHASE2 §4) — there is no `MS-Organization-Access` CA to capture or pin, and no `Broker__DeviceCa__*` configuration. Step 2's Graph grant is the load-bearing dependency instead.
4. **Grant the inventory identity its resource role**, e.g. `Monitoring Metrics Publisher` on the target DCR, scoped to exactly that one resource.
5. Restart the App Service. Verify `GET /health` (returns the active `kid`), `/.well-known/openid-configuration`, and `/.well-known/jwks.json`.
6. Point the endpoint script at the broker URL and the inventory identity's client id (deploy output `inventoryIdentityClientId`). Run `test/Invoke-BrokerTokenFlow.ps1` on an Entra-joined device.

**Fail-closed invariants to expect:** no issuer or a disk-backed signing key in Production → app refuses to start. Graph `Device.Read.All` not granted, or Graph unreachable in `closed` mode → denials with reason `directory_unavailable`. These are correct; investigate config/Graph, don't relax the guards.

**Upgrading the version.** The broker self-pins to an immutable versioned package on first boot, so restarts never change the running version — upgrades are deliberate. Run `postdeploy/Update-TokenBroker.ps1 -Version <x.y.z>` (or omit `-Version` to take the channel's latest). It changes only `WEBSITE_RUN_FROM_PACKAGE` and restarts; all other settings are preserved. The same command with an older `-Version` rolls back. See `postdeploy/README.md` → "Upgrading the broker".

---

## 2. Signing-key rotation (two-phase — do NOT skip the overlap)

Entra caches the broker's JWKS. If you rotate to a key whose `kid` isn't yet in the published JWKS, **every device fails validation until Entra's cache expires** (a fleet-wide outage). Always overlap.

1. **Create** the new key version/key in Key Vault.
2. **Publish both:** set `Broker__Signing__PreviousKeyName` to the *current* key and `Broker__Signing__KeyName` to the *new* key so `/.well-known/jwks.json` serves **both** `kid`s. Restart. Confirm two keys appear in JWKS.
3. **Wait** longer than Entra's JWKS cache TTL (hours; be generous — wait 24h to be safe).
4. **Cut over:** the broker already signs with `KeyName` (the new key) from step 2, so new assertions use the new `kid` immediately; the old key remains published for validation of any in-flight assertions.
5. **Retire:** after another full cache window, clear `PreviousKeyName` and restart so JWKS serves only the new key.

Never point `KeyName` at a key that has not been present in the published JWKS for at least one cache window.

---

## 3. Device key changes (no CA rotation to manage)

There is **no device CA to pin or rotate**. Each authentication matches the presented leaf against the device's Entra-registered key (SHA-1 thumbprint + SHA-256 of the public key) read live from Graph `alternativeSecurityIds`. Two consequences for operations:

- **Device re-enrolment / key roll is self-healing.** When a device re-registers and Entra records a new key on the device object, the broker picks it up on the next Graph read (bounded by the directory cache TTL). No broker config change is needed.
- **A genuine device fails after a key change only until the cache expires.** If a device legitimately rolled its key and is being denied with `device_key_mismatch`, confirm the new key is present in the device's `alternativeSecurityIds` in Graph, then wait out (or clear) the directory cache. Persistent `device_key_mismatch` for many devices at once points at a Graph read problem or an attack, not a CA rotation — investigate via §4.

The only load-bearing dependency to keep healthy is the App Service identity's Graph `Device.Read.All` grant. If it is removed or its admin consent is revoked, device auth fails closed with `directory_unavailable`.

---

## 4. Monitoring & alerting (these are security controls, not just ops)

Every issuance and rejection is emitted as a structured audit event via `IAuditLog` (`Observability/AuditLog.cs`) with a stable `AuditEvent` field and fixed field names. The deploy template provisions a **Log Analytics workspace + workspace-based Application Insights** and wires `APPLICATIONINSIGHTS_CONNECTION_STRING`, so these events land in the `traces` table automatically. **Ready-to-use alert queries implementing every row below are in [`deploy/monitoring/SECURITY-ALERTS.kql`](deploy/monitoring/SECURITY-ALERTS.kql)**, and the step-by-step for turning them into notifications — action groups, per-rule CLI/ARM, a severity/cadence table, and native Activity Log alerts — is in [`deploy/monitoring/ALERTING-SETUP.md`](deploy/monitoring/ALERTING-SETUP.md). Wire alerts on:

| Alert | Signal | Why |
|---|---|---|
| Device key mismatch | rejection reason `device_key_mismatch` | Presented cert doesn't match the device's Entra-registered key: a forgery bearing a real `deviceId`, or a legitimate key roll not yet propagated (act per §3). |
| Device not in tenant | reason `device_not_in_tenant` for a structurally valid cert | Cross-tenant attempt, or a stale/rogue device. |
| One `deviceId`, many source IPs | correlate issuance logs by `device_id` | Assertion/token theft or a shared/cloned device key. |
| Disabled/non-compliant attempts | reasons `device_disabled` / `device_not_compliant` | Retired device still trying; possible compromised endpoint. |
| Off-hours / maintenance-freeze issuance | issuance outside expected windows | Unexpected automation or intrusion. |
| Degraded-mode accepts | `graph_degraded_accept` | You're running on cached directory state; bound the window. |
| Directory unavailable | reason `directory_unavailable` | Graph read failing or `Device.Read.All` grant lost; device auth is failing closed. |
| Volume spike on `/token` | rate-limiter 429s or issuance rate | Compromised/malfunctioning device hammering the broker. |
| **App Service config / `WEBSITE_RUN_FROM_PACKAGE` write** | Azure Activity Log `Microsoft.Web/sites/config` write | **Highest-value non-supply-chain attack.** Whoever can write the site's settings can repoint the run-from-package URL to their own code and run it under the broker's identity (Key Vault `sign` + Graph `Device.Read.All`). Expect writes only during your own deploys. |
| Key Vault policy / RBAC change | Azure Activity Log on the vault | Someone altering who can `sign` = someone acquiring the SP identity. |
| FIC / role-assignment change on the inventory identity | Azure Activity Log on the UAMI | Someone re-pointing or over-granting the federation target. |

The control-plane rows (the last three) are the realistic non-supply-chain break-in paths — see THREAT-MODEL "Control plane". Enforce least-privilege RBAC + PIM on who can write the site, Key Vault, and the identity, and alert on all three. Queries for every row are in [`deploy/monitoring/SECURITY-ALERTS.kql`](deploy/monitoring/SECURITY-ALERTS.kql). These alerts are the **detect** layer; the **prevent** layer (Conditional Access requiring a compliant device + phishing-resistant MFA for admins who can touch these resources) is in [CONDITIONAL-ACCESS.md](CONDITIONAL-ACCESS.md).

Health: `GET /health` exercises the signing provider (returns the active `kid` and running `version`). `GET /version` returns the running package version for upgrade/monitoring checks. Both are anonymous (in `clientCertExclusionPaths`). Wire an availability test against `/health`; the broker is a data-plane dependency for every device token.

---

## 5. Fail-mode posture (`Graph:FailMode`)

- **`closed` (default, recommended):** Graph outage → deny. Availability is backstopped by the directory cache (most requests are cache hits) and by the legacy client-secret path during coexistence.
- **`degraded` (opt-in):** on a Graph outage, accept **only** a device that had a prior successful directory verification within `DegradedGraceSeconds`. Never accepts a never-seen device. Use only if you accept the bounded revocation-lag risk; every degraded accept is logged and alertable.

Cache TTL (`Compliance:CacheSeconds`, default 900s) is the knob trading revocation responsiveness against Graph load: a device disabled at T is still accepted until its cache entry expires (≤ TTL).

---

## 6. Incident response

**Suspected device-auth bypass (`device_key_mismatch` / `device_not_in_tenant` spikes):** confirm whether it's a legitimate device key roll (§3) or an attack. If attack: it is being *denied* (fail-closed) — the alert is early warning, not a breach. Preserve audit logs; consider tightening `Compliance:Require` and lowering cache TTL.

**Suspected assertion/token theft (one device, many IPs):** the assertion lifetime is ≤10 min and the resulting resource token is Entra-issued (~1h) — you cannot revoke an already-issued resource token. Actions: disable/retire the device in Entra/Intune (stops new tokens within cache TTL), rotate nothing crypto-wise (the key isn't compromised), and review what the inventory identity can do (blast radius = its RBAC).

**Suspected signing-key compromise (Key Vault):** this is SP-identity compromise. Rotate the signing key (§2) *and* treat the federation as suspect — consider rotating the FIC subject/issuer. Review Key Vault access policy/RBAC history. This is the high-severity case; the key is tenant-critical (see THREAT-MODEL P3).

**Broker down:** devices cannot get tokens. Coexistence legacy path (if still enabled) is the backstop. Restore the App Service; check the startup log for config fail-fast (missing issuer or disk-backed signing key) after any settings change.

---

## 7. Routine review (quarterly)

- Confirm the inventory identity still holds **only** its one resource role (no scope creep).
- Review who has Managed Identity Contributor/Owner on the RG and Key Vault access — PIM where possible.
- Confirm the legacy client secret has been removed from any coexisting app registration once migration completed (the "you are now secure" milestone).
- Re-run the xUnit attack matrix in CI; dry-run a signing-key rotation in a test tenant.
- Check for runtime/dependency CVEs (the dependency set is small — keep it patched and pinned).
