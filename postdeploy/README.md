# Post-Deployment Onboarding
**Entra Token Broker**

This folder contains the **post-deployment onboarding script**. It automates the identity and permission steps that follow the Azure deployment. Use it when you deploy without the portal **Deploy to Azure** button (for example, via the Azure CLI or a pipeline), or when you would rather automate those steps than do them by hand.

The Azure deployment creates all required **Azure resources** (App Service, Key Vault + signing key, the inventory user-assigned managed identity + its federated credential, Log Analytics, Application Insights).
This script completes the **identity and permission** steps that cannot be handled reliably by ARM alone.

---

## Architecture overview

**Deploy to Azure**
→ Creates Azure resources and wires the federated identity credential
**Post-deploy onboarding**
→ Grants the broker's managed identity Microsoft Graph `Device.Read.All`, and assigns the inventory identity its resource role

This two-step model is intentional: granting a Microsoft Graph **application** permission is a directory operation that requires a directory admin and cannot be performed by an ARM template running with the deployer's Azure RBAC.

---

## When do I need to run this?

Run the script **once** after the deployment shows **"Deployment complete"** in the Azure Portal.

You do **not** need to rerun it unless:
- You redeploy to a new broker (new managed identity)
- You add a new Data Collection Rule and want to reassign the resource role

---

## Recommended: Run from Azure Cloud Shell (easiest)

Using **Azure Cloud Shell** avoids installing any tools locally and is already authenticated.

### Step 1: Open Cloud Shell
1. In the Azure Portal, navigate to the **Resource Group** used for deployment
2. Select the **Cloud Shell** icon (top-right)
3. Choose **PowerShell**

### Step 2: Download the onboarding script

```powershell
$repo = "PJMarcum/Entra-Token-Broker"
$raw  = "https://raw.githubusercontent.com/$repo/main/postdeploy/Onboard-TokenBroker.ps1"
Invoke-WebRequest -Uri $raw -OutFile .\Onboard-TokenBroker.ps1
```

### Step 3: Run the script (latest deployment is used automatically)

```powershell
.\Onboard-TokenBroker.ps1 `
  -SubscriptionId "<YOUR_SUBSCRIPTION_ID>" `
  -ResourceGroupName "<RESOURCE_GROUP_NAME>" `
  -GrantGraphPermission `
  -AssignRbac -DcrResourceId "<YOUR_DCR_RESOURCE_ID>"
```

> By default, the script automatically targets the **latest successful deployment** in the resource group. To target a specific one, add `-DeploymentName "<DEPLOYMENT_NAME>"`.

---

## What the script does

1. Reads outputs from the Azure deployment (broker URL, App Service managed-identity object id, inventory identity client/principal ids)
2. With `-GrantGraphPermission`: grants the broker App Service's system-assigned managed identity Microsoft Graph **`Device.Read.All`** (application permission). **This is load-bearing** — device authentication looks each device up in the tenant and verifies its Entra-registered key.
3. With `-AssignRbac -DcrResourceId <id>`: assigns the **inventory managed identity** the resource role (default **Monitoring Metrics Publisher**) on your Data Collection Rule.
4. Prints the values to paste into the inventory script (Broker auth mode).

---

## Script output (important)

At the end of execution the script prints a block similar to:

```
============================================================
Token Broker - values to paste into the inventory script
============================================================
$AuthMode = "Broker"
$BrokerUrl = "https://<broker>.azurewebsites.net"
$TenantId  = "xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx"
$ClientId  = "xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx"   # inventory identity client id
$DceUri    = "<Enter DCE ingestion URI>"
$DcrImmutableId = "<Enter DCR immutable id>"
$StreamName     = "<Enter stream, e.g. Custom-Inventory_CL>"
============================================================
```

Use these in the inventory script's Broker mode (`deploy/inventory/EntraTokenBrokerInventoryAuth.psm1`). There is **no client secret** — the device authenticates with its Entra Join certificate.

---

## Required permissions

The user running the script must have:

- Permission to **grant Microsoft Graph application permissions** (the `Device.Read.All` grant)
  *(Privileged Role Administrator or Global Administrator)* — a subscription Owner is **not** sufficient
- Permission to **create role assignments** on the Data Collection Rule
  *(Owner or User Access Administrator at that scope)*

### If the Graph grant fails
Grant it manually. Paste the `appServicePrincipalId` from the deployment outputs (it is the App Service's system-assigned managed identity object id).

**Recommended — Microsoft Graph PowerShell** (avoids the `az rest` JSON-body quoting problem on Windows PowerShell):

```powershell
$miId  = "<appServicePrincipalId>"
Connect-MgGraph -Scopes "AppRoleAssignment.ReadWrite.All,Application.Read.All"
$graph  = Get-MgServicePrincipal -Filter "appId eq '00000003-0000-0000-c000-000000000000'"
$roleId = ($graph.AppRoles | Where-Object { $_.Value -eq 'Device.Read.All' -and $_.AllowedMemberTypes -contains 'Application' }).Id
New-MgServicePrincipalAppRoleAssignment -ServicePrincipalId $miId `
  -PrincipalId $miId -ResourceId $graph.Id -AppRoleId $roleId
```

**Alternative — Azure CLI.** `az rest` on Windows PowerShell mangles an inlined `--body`, so write the payload to a file and pass it with `@`:

```powershell
$miId   = "<appServicePrincipalId>"
$graph  = az ad sp show --id 00000003-0000-0000-c000-000000000000 | ConvertFrom-Json
$roleId = ($graph.appRoles | ? { $_.value -eq 'Device.Read.All' -and $_.allowedMemberTypes -contains 'Application' }).id
@{ principalId = $miId; resourceId = $graph.id; appRoleId = $roleId } | ConvertTo-Json -Compress | Out-File .\grant.json -Encoding utf8
az rest --method POST --uri "https://graph.microsoft.com/v1.0/servicePrincipals/$miId/appRoleAssignments" `
  --headers "Content-Type=application/json" --body "@grant.json"
```

Verify under **Entra ID → Enterprise applications → All applications** (search the broker's name) → **Permissions**, or:

```powershell
az rest --method GET --uri "https://graph.microsoft.com/v1.0/servicePrincipals/$miId/appRoleAssignments" --query "value[].appRoleId" -o tsv
```

### If RBAC assignment fails
Assign it manually: Azure Portal → **Monitor → Data Collection Rules** → your DCR → **Access control (IAM)** → Add role assignment → **Monitoring Metrics Publisher** → assign to the **inventory managed identity** (the `<broker>-inventory-identity` enterprise application).

---

## Local execution (optional)

If you prefer to run locally instead of Cloud Shell:

```powershell
Install-Module Az -Scope CurrentUser -Force -AllowClobber
```

Then run the same commands shown above.

---

## Validation

After onboarding and once the broker is running (`GET https://<broker>/health` returns healthy), validate the full chain from an Entra-joined device with the harness:

```powershell
.\test\Test-BrokerValidation.ps1 -BrokerUrl https://<broker>.azurewebsites.net `
  -TenantId <tenant-guid> -ClientId <inventory identity client id>
```

The harness runs the positive chain plus the negative-path (rejection) cases and prints a per-gate PASS/FAIL.

---

## Upgrading the broker

The broker self-pins to an immutable, versioned package on first boot, so ordinary restarts never change the running version — upgrades are deliberate. Use `Update-TokenBroker.ps1` to move to a new version. It changes **only** the `WEBSITE_RUN_FROM_PACKAGE` setting and restarts, so your other configuration (compliance, issuer, Application Insights) is left untouched.

Pin to a specific version (recommended — deterministic, and the same command rolls back):

```powershell
.\Update-TokenBroker.ps1 `
  -SubscriptionId "<YOUR_SUBSCRIPTION_ID>" `
  -ResourceGroupName "<RESOURCE_GROUP_NAME>" `
  -SiteName "<APP_SERVICE_NAME>" `
  -Version 0.1.3
```

Or move to the newest published build on the broker's channel (the app pulls latest, then self-pins — expect a second restart):

```powershell
.\Update-TokenBroker.ps1 -SubscriptionId "<sub>" -ResourceGroupName "<rg>" -SiteName "<site>"
```

`-SiteName` may be omitted when the resource group contains exactly one App Service. After it restarts, confirm in the **Log stream** that it reaches "Application started," then check the version (below). Only pin to a version whose package has actually been published (a released version tag has done so); pinning to a non-existent version fails the package pull on restart — re-run with a valid `-Version` to recover.

### Checking the running version (`/version`)

The broker exposes an anonymous **`GET /version`** endpoint that reports the package version actually running, so you can confirm an upgrade took without reading logs:

```powershell
Invoke-RestMethod "https://<broker>.azurewebsites.net/version"
# version  buildDate
# -------  ---------
# 0.1.5    2026-07-10T...
```

- **What it returns:** `version` (the running package version) and `buildDate`, read from the app's `Application:Version` / `Application:BuildDate` config that the build stamps into each package. `GET /health` returns the same `version` alongside `status` and the active signing `kid`.
- **How it fits the upgrade flow:** check `/version` **before** upgrading (note the current version), run `Update-TokenBroker.ps1`, wait for the restart, then check `/version` **after** — when it shows the target version, the upgrade is confirmed. If it still shows the old version after the restart settles, the package pull failed (usually a bad `-Version` that isn't published) — see the recovery note above.
- **Why anonymous:** it exposes no secrets (just a version string), and it must be reachable without a client certificate so monitoring and upgrade scripts can poll it. It is listed in the App Service `clientCertExclusionPaths` (`/.well-known,/health,/version`) exactly like `/health`. On a broker deployed before this endpoint existed, add `/version` to the running site's exclusion paths after upgrading:

  ```powershell
  az webapp update -g <rg> -n <site> --set clientCertExclusionPaths="/.well-known,/health,/version"
  ```

- **Detecting drift / "is an upgrade available":** compare `/version` (what's running, pinned) against the newest version published on the channel. The self-pin holds the running version steady across restarts, so `/version` only changes when you deliberately upgrade — which makes it a reliable signal for "this broker is N versions behind."

---

## Troubleshooting

- If no deployment is found, specify `-DeploymentName`
- If the Graph grant returns 403, you are not signed in as a directory admin — switch accounts
- If the broker won't start, check the log stream: a missing issuer or Key Vault signing config is the fail-closed guard (the device-CA pin requirement was removed — no CA is needed)
- If device auth returns `directory_unavailable`, the `Device.Read.All` grant hasn't propagated or wasn't granted
