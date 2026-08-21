# Entra Token Broker

An Azure App Service, deployed in your own tenant, that issues short-lived federated identity tokens to Entra-joined endpoints. It lets an unattended workload on a managed device (a PowerShell script, an agent, a scheduled task) obtain a short-lived Entra access token for an Entra-protected resource without a shared, reusable secret on the device, using the device's existing Entra Join certificate as the authentication material. Azure Monitor Log Analytics ingestion is the first use case; the mechanism is general (see [Where this applies](#where-this-applies)).

> **Disclaimer**
>
> This is a personal, independent project by John Marcum. It is not affiliated with, endorsed by, or supported by any employer. It is provided AS IS and WITH ALL FAULTS, with no warranty and no support of any kind. You assume all risk arising from its deployment and use. USE AT YOUR OWN RISK.

## The problem

There is no built-in, secure way for a PowerShell client running on a managed device to authenticate to an Azure Monitor Log Analytics workspace. Every option trades off badly: it either embeds a long-lived, reusable credential in the script on every endpoint (which, once read off a single device, works from anywhere until it is rotated), or it removes the credential by giving up on authenticating the endpoint at all.

Four options exist in practice:

1. **Workspace shared key (the legacy HTTP Data Collector API).** The workspace ID and a shared key are embedded in the script. Anyone who reads the script can write to the workspace from any machine. The API is also deprecated.
2. **Entra app registration with a client secret (the Logs Ingestion API).** The client ID, tenant ID, and client secret are embedded in the script. Copy the secret and you can write to the Data Collection Rule from anywhere.
3. **Certificate-based service principal authentication.** This swaps the secret string for a certificate, but the same certificate is distributed to every endpoint. A shared, exportable certificate is no better than a shared secret; it is just a file instead of a string.
4. **An in-tenant relay (Azure Function) in front of the ingestion API.** A Function holds the write credential as its own managed identity and forwards the data, so no Entra app secret reaches the endpoint. But the relay forces a choice about how the endpoint authenticates to it, and neither answer is complete:
   - **Anonymously, identifying the device by its Entra device ID.** A device ID is not a secret. It is readable on the device (`dsregcmd`, the registry, the certificate subject) and appears in logs and exports. The relay only checks that the ID exists, not that the caller possesses that device.
   - **With a function key.** This actually gates access, but the key is a shared, reusable secret back on every endpoint, the thing the relay was meant to remove.

   Either way the relay routes every endpoint's data through an extra hop. The underlying issue is that a shared relay cannot tell a real device from an imposter without either a shared secret or per-device proof of possession.

What is missing in all of them is per-device proof of possession: the endpoint proving cryptographically that it holds its own non-exportable key, with nothing reusable or spoofable left behind.

### Example

An inventory script runs on every Intune-managed Windows and Mac endpoint and posts hardware and software data to a Log Analytics workspace through the Logs Ingestion API. It authenticates with option 2 above, an app registration client secret embedded in the script body. Every managed endpoint carries that secret in plaintext, so a single compromised endpoint yields a credential that can write to the workspace from anywhere. Inventory is just the case that surfaced this; the same gap applies to any PowerShell-based telemetry agent.

### The approach

The Entra Join certificate is the one credential already present on every Entra-joined endpoint that is per-device, TPM-bound, and non-exportable. The broker builds on it: the device authenticates to the broker with that certificate over a TLS client-certificate connection, the broker verifies it against the device's Entra registration, and issues a short-lived signed assertion that the device exchanges at Entra (through a federated identity credential) for a resource-scoped access token. No shared secret is placed on any device, and the per-device private key never leaves the TPM.

## Where this applies

The broker is resource-agnostic. It vouches for the device; the resource and scope are chosen by the workload at the token request and governed by the target identity's permissions, so the broker never needs to know what the token is for. The same mechanism covers any unattended workload on an Entra-joined device that today embeds a secret to reach an Entra-protected resource:

- **Azure Monitor Logs Ingestion**, the first use case.
- **Microsoft Graph** from endpoint scripts (read or update device, user, or configuration data).
- **Azure resource APIs**: Storage, Key Vault, Cosmos DB, Service Bus, Event Hubs, anything that accepts an Entra token.
- **Custom Entra-protected APIs** and **automation/management agents** (scheduled tasks, RMM, config management, backup/monitoring).

Because the broker verifies the device (and, when gated, its compliance state) before issuing a token, it doubles as a device-posture gate: only a managed, compliant device gets a token, a building block for machine-to-service Zero Trust, not just a way to remove a secret.

Two boundaries: this is for unattended workload (machine) authentication, not user sign-in; and the token's permissions are still governed by the target identity's grants, so least privilege remains the deployer's responsibility.

## High-level architecture

```
┌─────────────────────────┐         ┌──────────────────────────────────┐
│  Entra-joined endpoint  │         │          Your Azure tenant       │
│  (Windows / Mac)        │         │                                  │
│                         │  mTLS   │  ┌────────────────┐  ┌─────────┐ │
│  presents device cert ──┼─client──┼─►│ Entra Token    │─►│ Key     │ │
│  (Entra Join cert)      │  auth   │  │ Broker         │  │ Vault   │ │
│                         │         │  │ (App Service)  │  │ (sign)  │ │
│  Receives signed JWT ◄──┼─────────┼──┤ verifies cert  │  └─────────┘ │
│                         │         │  │ vs Entra-      │              │
│                         │         │  │ registered key │──► Graph ────┼─► Entra device object
└────────┬────────────────┘         │  └────────────────┘  (Device.Read.All)
         │                          └──────────────────────────────────┘
         │ JWT as client_assertion
         ▼
┌────────────────────────────┐
│  login.microsoftonline.com │  Federated Identity Credential on a
│  (Microsoft Entra ID)      │  USER-ASSIGNED MANAGED IDENTITY that
│  validates JWT, issues     │  trusts the broker's issuer
│  the identity's token      │
└────────┬───────────────────┘
         │ access token
         ▼
┌────────────────────────────┐
│  Azure Monitor             │
│  Log Ingestion API (DCR)   │   (or Graph / any Entra-protected resource)
└────────────────────────────┘
```

The device's Entra Join certificate (auto-provisioned at join, TPM-bound) is the authentication material. The broker holds one signing key (in Key Vault). The federation target, a user-assigned managed identity, holds no secret or certificate of its own, only a federated credential that trusts the broker.

## Prerequisites

- **An Azure subscription** and permission to deploy into the target resource group. Because the template creates a role assignment, you need **Owner or User Access Administrator** on that resource group.
- **App Service compute quota in the target region.** The broker runs on an App Service Plan, and Azure enforces compute quota per region and per VM family. A brand-new subscription (or a region you have never deployed compute into) often shows 0 quota for the Basic (B-series) family, which fails the deployment with `SubscriptionIsOverQuotaForSku` ("Current Limit (B1 VMs): 0 ... required: 1"). If you hit it: pick a different SKU on the Broker settings step (S-series Standard or P-series Premium are different VM families with separate quotas, so a B-series limit of 0 does not affect them; the broker runs identically on any tier, B1 is just the cheapest); deploy to a region where you have quota; or request a quota increase (Subscription > Usage + quotas > the App Service / VM-family quota for that region > Request increase).
- **A directory admin** (Privileged Role Administrator or Global Administrator) for the post-deploy step that grants the broker's managed identity Microsoft Graph `Device.Read.All`. A subscription Owner alone cannot grant that.
- **An Entra-joined device** (Entra Join / AADJ or Hybrid-joined / HAADJ) to validate end to end. Entra-registered (workplace-joined) and non-joined devices are not supported.

## Deploy

[![Deploy to Azure](https://aka.ms/deploytoazurebutton)](https://portal.azure.com/#create/Microsoft.Template/uri/https%3A%2F%2Fraw.githubusercontent.com%2FPJMarcum%2FEntra-Token-Broker%2Fmain%2Fdeploy%2Fazuredeploy.json/createUIDefinitionUri/https%3A%2F%2Fraw.githubusercontent.com%2FPJMarcum%2FEntra-Token-Broker%2Fmain%2Fdeploy%2FcreateUiDefinition.json)

The template (`deploy/azuredeploy.json`) provisions: the broker App Service (system-assigned identity, `clientCertMode: Required` with the OIDC and health paths excluded), Key Vault plus an RSA-4096 signing key (identity granted `get` and `sign` only), the federation-target user-assigned managed identity and its federated identity credential, Log Analytics plus Application Insights, `WEBSITE_RUN_FROM_PACKAGE` pointing at the latest GitHub Release, and a role assignment granting the App Service identity Website Contributor on itself (for the runtime self-pin). Deploying requires **Owner or User Access Administrator** on the resource group.

Note: the Deploy button pulls the runtime from this repo's latest GitHub Release, so it works once a release has been published.

For a scripted lab install (also builds and deploys the code): `az login`, then `./deploy/deploy-broker.ps1 -ResourceGroup <rg> -SiteName <globally-unique>`.

## Post-deployment

The template provisions the resources and wires the federated credential, but two tenant-specific steps require an admin and are not performed by ARM. Run the onboarding script once from Azure Cloud Shell and it does both:

```powershell
.\postdeploy\Onboard-TokenBroker.ps1 `
  -SubscriptionId "<sub>" -ResourceGroupName "<rg>" `
  -GrantGraphPermission `
  -AssignRbac -DcrResourceId "<DCR resourceId>"
```

It (1) grants the broker App Service's managed identity Microsoft Graph **`Device.Read.All`** (load-bearing: device authentication looks each device up in the tenant and verifies its Entra-registered key), and (2) assigns the federation-target managed identity its resource role (for example Monitoring Metrics Publisher on your Data Collection Rule), then prints the values to use. The Graph grant is an application permission, so it requires a directory admin (Privileged Role Administrator or Global Administrator); a subscription Owner is not sufficient. Full instructions and the manual portal / `az rest` fallback are in [`postdeploy/README.md`](postdeploy/README.md).

## Operating and securing the broker

- [OPERATIONS.md](OPERATIONS.md) — runbook: deploy checklist, signing-key rotation, monitoring and alerting, incident response.
- [CONDITIONAL-ACCESS.md](CONDITIONAL-ACCESS.md) — recommended Conditional Access policies to lock down the Azure control plane around the broker.

## What is in this repository

This is the public installer: the Azure deployment templates (`deploy/`) and the post-deploy scripts (`postdeploy/`). The application source is maintained in a separate private repository, and the compiled runtime is distributed through this repository's GitHub Releases.

## License

Source-available: the MIT license plus the [Commons Clause](https://commonsclause.com/). Free to use, deploy, and modify; you may not sell it, or offer it as a paid product or service, without the author's written permission. See [LICENSE](LICENSE).
