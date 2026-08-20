# Conditional Access for the Entra Token Broker

Recommended Conditional Access (CA) policies for operating the broker securely. For detection see [OPERATIONS.md](OPERATIONS.md) §4.

---

## 1. What Conditional Access does — and does not — cover here

**Read this first, because it determines where each control belongs.**

Conditional Access protects the **control plane** — the human/admin identities that can modify the broker's Azure resources. It does **not**, and cannot, gate the broker's **data plane** — the device → assertion → resource-token flow. Those are two different trust boundaries, enforced by two different mechanisms:

| Boundary | What happens | Enforced by |
|---|---|---|
| **Data plane** — a device gets a token | Device authenticates to the broker over mTLS; broker verifies the device's Entra-registered key + posture via Graph; broker's federated assertion is exchanged for a resource token | **The broker** (device key-binding + the `Broker:Compliance:Require` gate). Authoritative. |
| **Control plane** — a human changes the broker | An admin edits the App Service (`WEBSITE_RUN_FROM_PACKAGE`, app settings), Key Vault access/RBAC, or the UAMI's federated credential | **Conditional Access + RBAC + PIM** (this document) |

### Why CA cannot gate the device → token flow

Trace the two authentications in the chain:

1. **Device → broker** is mutual TLS to *your* App Service. It is **not an Entra sign-in**, so no CA policy is ever evaluated.
2. **Broker → Entra** is the federated-credential exchange — a **workload identity** (the inventory user-assigned managed identity) performing a client-credentials / `jwt-bearer` token request. That request carries **no device context**: no Primary Refresh Token, no device ID, no compliance claim. Device compliance is a signal Entra derives from an interactive **user/device sign-in**, and there is none here.

On top of that: **managed identities are effectively exempt from Conditional Access**, and CA for workload identities supports only **location** and **(preview) sign-in risk** conditions — *never* device compliance. So from Entra's vantage point every device's assertion is indistinguishable — "the managed identity got a token" — and Entra cannot see which device triggered it, let alone whether that device is compliant.

**Consequence:** device-posture enforcement must stay in the broker. `Broker:Compliance:Require` (require `isCompliant && isManaged`, default on) is the only place in the chain that sees the device identity. Do **not** disable it in the belief that CA will cover it — CA silently would not. CA is *additive* here: the broker enforces device posture on the data plane; CA locks down human access on the control plane.

---

## 2. Recommended policies (control plane)

These target the **operators** who hold RBAC on the broker's resource group, Key Vault, and the inventory identity. Put those people in a dedicated group (e.g. `SG-TokenBroker-Operators`) and scope the policies to it. Report-only first; enforce after validation.

### Policy 1 — Privileged Azure management requires a compliant device + phishing-resistant MFA (highest value)

Blunts the P1 attack directly: repointing `WEBSITE_RUN_FROM_PACKAGE` to attacker code, or altering Key Vault access, is an Azure Resource Manager operation and flows through the **Microsoft Azure Management** cloud app.

- **Assignments → Users:** `SG-TokenBroker-Operators` (plus any Global/Privileged Role Admins who can touch the tenant). Exclude break-glass accounts (§4).
- **Target resources → Cloud apps:** **Microsoft Azure Management** (covers the portal, Azure CLI, Azure PowerShell, and ARM/Graph management calls).
- **Grant:** Require **all** of — **phishing-resistant MFA** (Authentication Strength: *Phishing-resistant MFA*) **and** **Require device to be marked as compliant** (or Hybrid Azure AD joined). Require all selected controls.
- **Session (optional):** short **Sign-in frequency** (e.g. 4h) and disable persistent browser for these admins.

> CA scopes to the *cloud app*, not to a single resource group — so this governs all Azure management for the targeted group. That is fine and desirable; combine it with least-privilege RBAC so only this group has write on the broker's RG in the first place (see §3).

### Policy 2 — Require phishing-resistant MFA on privileged-role activation (PIM)

The write access to the broker resources should be **just-in-time** via PIM, not standing. Configure the relevant PIM role assignments (e.g. the custom or built-in role that grants `Microsoft.Web/sites/config/write`, Key Vault administration, and Managed Identity contributor on the RG) to **require MFA / an Authentication Context on activation**, and bind a CA **Authentication Strength = phishing-resistant MFA** to that Authentication Context. Result: touching the broker requires (a) membership, (b) a JIT PIM elevation, and (c) a phishing-resistant, compliant-device session.

### Policy 3 — (Optional, premium) Workload-identity location restriction

If you have **Microsoft Entra Workload ID Premium**, you can apply CA to the broker's service principals (the inventory identity and any related app registrations) to **restrict token requests to named locations** (your Azure regions / egress IPs). This limits where a stolen federation could be exercised from. Note the hard limit restated: workload-identity CA supports **location and risk only — not device compliance**, so it does not help the device→token posture question; it is purely control-plane blast-radius reduction. Verify current GA/preview status before relying on it.

---

## 3. How this pairs with the rest of the controls

Conditional Access is the **prevent** layer. It is only effective alongside:

- **Least-privilege RBAC** — only `SG-TokenBroker-Operators` has write on the broker's resource group, its Key Vault, and the inventory identity. CA governs *how* they authenticate; RBAC governs *who* can act at all.
- **PIM** — no standing write access; elevation is logged and time-boxed.
- **Activity Log alerts** (OPERATIONS §4 / `deploy/monitoring/SECURITY-ALERTS.kql`) — the **detect** layer for the same operations CA is gating: App Service config / `WEBSITE_RUN_FROM_PACKAGE` writes, Key Vault access-policy/RBAC changes, and FIC/role-assignment changes. CA makes the change hard; the alerts make it loud.

Prevent + detect on the same three operations is the point.

---

## 4. Break-glass and safety

- **Exclude at least two break-glass (emergency access) accounts** from every policy above, per Microsoft guidance, so a misconfigured CA policy cannot lock you out of the tenant. Monitor their sign-ins with a dedicated alert.
- **Deploy in report-only mode first.** Confirm the expected operators are matched and the break-glass accounts are excluded before switching to *On*.
- These policies govern **human admins**, not the broker's runtime identity — enabling them cannot break the device→token flow (that path is not subject to CA, as established in §1).

---

## 5. Licensing

- Policies 1–2: **Microsoft Entra ID P1** (CA) and **P2** (PIM). Phishing-resistant MFA (FIDO2 / Windows Hello for Business / certificate-based) and device-compliance signals assume Intune-managed, Entra-registered devices.
- Policy 3: **Microsoft Entra Workload ID Premium** (CA for workload identities).

---

## 6. Validation

1. In **report-only**, have an operator perform a benign broker change (e.g. read the App Service configuration) from a **non-compliant** device — confirm the policy would have blocked it.
2. Repeat from a **compliant** device with phishing-resistant MFA — confirm success.
3. Confirm a **break-glass** account is excluded (shows "Not applied").
4. Trigger a real control-plane change and confirm the paired **Activity Log alert** fires (closes the prevent/detect loop).
5. Re-confirm the **data plane is unaffected**: run `test/Test-BrokerValidation.ps1` — device→token issuance still succeeds, proving CA did not (and cannot) interpose on that flow.

---

**Bottom line:** Conditional Access hardens *who can tamper with the broker*; it does not and cannot decide *which devices get tokens*. Keep `Broker:Compliance:Require` on as the authoritative device-posture gate, and use the policies here to lock down the operators and the Azure control plane around it.
