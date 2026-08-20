<#
.SYNOPSIS
    Example of using EntraTokenBrokerInventoryAuth in an inventory script, with the Broker/Legacy switch.

.DESCRIPTION
    Shows the single configuration value ($AuthMode) that selects the authentication model, and how the
    rest of the script is identical regardless of mode. Replace the placeholder config and the
    Send-Inventory body with your real inventory collection + Logs Ingestion call.

    This mirrors DESIGN.md "Coexistence with the legacy client-secret flow": both code paths produce the
    same bearer token, so Send-LogIngestionAPI is unchanged.
#>

Import-Module "$PSScriptRoot\EntraTokenBrokerInventoryAuth.psm1" -Force

# ─────────────────────────────────────────────────────────────────────────────
# Configuration — set at deploy/install time.
# ─────────────────────────────────────────────────────────────────────────────
$AuthMode = 'Broker'    # 'Broker' or 'Legacy'

# Broker mode (secretless): ClientId is the inventory managed identity's client id
# (deploy output 'inventoryIdentityClientId').
$BrokerUrl = 'https://<your-broker>.azurewebsites.net'
$TenantId  = '<tenant-guid>'
$ClientId  = '<inventoryIdentityClientId>'

# Legacy mode (client secret) — used only when $AuthMode = 'Legacy'.
$LegacyClientId     = '<app-registration-client-id>'
$LegacyClientSecret = '<client-secret>'

# Common — Logs Ingestion target (Data Collection Endpoint + Rule).
$DceUri         = 'https://<dce>.ingest.monitor.azure.com'
$DcrImmutableId = '<dcr-immutable-id>'
$StreamName     = 'Custom-Inventory_CL'

# ─────────────────────────────────────────────────────────────────────────────
# Acquire a token — the only branch in the whole script.
# ─────────────────────────────────────────────────────────────────────────────
$token =
    if ($AuthMode -eq 'Broker') {
        Get-InventoryAccessToken -AuthMode Broker -BrokerUrl $BrokerUrl -TenantId $TenantId -ClientId $ClientId
    }
    else {
        Get-InventoryAccessToken -AuthMode Legacy -TenantId $TenantId -ClientId $LegacyClientId -ClientSecret $LegacyClientSecret
    }

# ─────────────────────────────────────────────────────────────────────────────
# From here down, the code is identical in both modes.
# ─────────────────────────────────────────────────────────────────────────────
function Send-LogIngestionAPI {
    param([Parameter(Mandatory)] [array]$Rows)
    $uri = "{0}/dataCollectionRules/{1}/streams/{2}?api-version=2023-01-01" -f $DceUri.TrimEnd('/'), $DcrImmutableId, $StreamName
    Invoke-RestMethod -Method Post -Uri $uri `
        -Headers @{ Authorization = "Bearer $token" } `
        -Body ($Rows | ConvertTo-Json) -ContentType 'application/json'
}

# Example payload — replace with real inventory collection.
$rows = @(
    [pscustomobject]@{
        TimeGenerated = (Get-Date).ToUniversalTime().ToString('o')
        Source        = 'EntraTokenBrokerInventory'
        DeviceName    = $env:COMPUTERNAME
        AuthMode      = $AuthMode
    }
)

Send-LogIngestionAPI -Rows $rows
Write-Host "Inventory row sent using $AuthMode auth."
