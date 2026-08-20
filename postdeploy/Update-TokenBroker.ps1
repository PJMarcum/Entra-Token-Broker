<#
.SYNOPSIS
  Upgrade (or roll back) a deployed Entra Token Broker to a specific package version,
  or to the latest on its channel.

.DESCRIPTION
  The broker ships as a WEBSITE_RUN_FROM_PACKAGE (WRFP) app that self-pins to an immutable, versioned
  package on first boot, so ordinary restarts never change the running version. Upgrading is therefore
  a deliberate action: this script repoints WRFP and restarts the App Service. It changes ONLY the
  WRFP setting, so your other configuration (Broker:*, compliance, issuer, Application Insights) is
  left untouched.

  Two modes:
    -Version <x.y.z>   Pin to that exact immutable package (recommended for controlled upgrades and
                       rollbacks). Deterministic: the app boots that version and stays there.
    (no -Version)      Repoint to the channel alias so the app pulls the NEWEST published package,
                       then self-pins to whatever version that is. The app may restart twice (once to
                       take the alias, once after it re-pins).

  The channel/base URL is derived from the site's current WRFP value, so this works regardless of
  which channel folder the broker was deployed from.

.PARAMETER SubscriptionId    Azure subscription containing the broker.
.PARAMETER ResourceGroupName Resource group containing the broker App Service.
.PARAMETER SiteName          App Service (site) name. If omitted and the RG has exactly one web app,
                             that app is used.
.PARAMETER Version           Target package version, e.g. "0.1.3". Omit to move to the channel's latest.

.EXAMPLE
  .\Update-TokenBroker.ps1 -SubscriptionId <sub> -ResourceGroupName <rg> -SiteName <site> -Version 0.1.3

.EXAMPLE
  # Move to the newest published build on the broker's channel
  .\Update-TokenBroker.ps1 -SubscriptionId <sub> -ResourceGroupName <rg> -SiteName <site>

.NOTES
  - Requires the Az PowerShell modules (available in Azure Cloud Shell).
  - Requires Contributor (or Website Contributor) on the App Service.
  - Verify the target version's package exists on the channel before pinning to it (a released tag has
    published it); pinning to a non-existent version will fail the app's package pull on restart.
#>

[CmdletBinding()]
param(
  [Parameter(Mandatory)] [string] $SubscriptionId,
  [Parameter(Mandatory)] [string] $ResourceGroupName,
  [Parameter()] [string] $SiteName,
  [Parameter()] [string] $Version
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Write-Info([string] $Message) { Write-Host $Message -ForegroundColor Cyan }
function Write-Ok([string] $Message)   { Write-Host $Message -ForegroundColor Green }
function Write-Warn([string] $Message) { Write-Host $Message -ForegroundColor Yellow }
function Write-Fail([string] $Message) { Write-Host $Message -ForegroundColor Red }

$ApiVersion   = '2023-12-01'
$PackageStem  = 'EntraTokenBroker'   # alias file is <stem>.zip; versioned file is <stem>-<ver>.zip

function Get-AppSettings {
  param([Parameter(Mandatory)] [string] $ResourceId)
  $resp = Invoke-AzRestMethod -Method POST -Path "$ResourceId/config/appsettings/list?api-version=$ApiVersion"
  if ($resp.StatusCode -ne 200) { throw "Failed to read app settings (HTTP $($resp.StatusCode)): $($resp.Content)" }
  $props = ($resp.Content | ConvertFrom-Json).properties
  $bag = [ordered]@{}
  foreach ($p in $props.PSObject.Properties) { $bag[$p.Name] = $p.Value }
  return $bag
}

function Set-AppSettings {
  param([Parameter(Mandatory)] [string] $ResourceId, [Parameter(Mandatory)] $Bag)
  $payload = @{ properties = $Bag } | ConvertTo-Json -Depth 10
  $resp = Invoke-AzRestMethod -Method PUT -Path "$ResourceId/config/appsettings?api-version=$ApiVersion" -Payload $payload
  if ($resp.StatusCode -notin 200,201) { throw "Failed to update app settings (HTTP $($resp.StatusCode)): $($resp.Content)" }
}

# ---------------------------
# Main
# ---------------------------
Write-Info "Signing in to Azure..."
Connect-AzAccount -ErrorAction Stop | Out-Null
Set-AzContext -SubscriptionId $SubscriptionId -ErrorAction Stop | Out-Null

if (-not $SiteName) {
  $apps = @(Get-AzWebApp -ResourceGroupName $ResourceGroupName -ErrorAction Stop)
  if ($apps.Count -eq 0) { throw "No App Service found in resource group '$ResourceGroupName'. Pass -SiteName." }
  if ($apps.Count -gt 1) { throw "Multiple App Services in '$ResourceGroupName'. Pass -SiteName to pick one." }
  $SiteName = $apps[0].Name
  Write-Info "Using the only App Service in the resource group: $SiteName"
}

$resourceId = "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroupName/providers/Microsoft.Web/sites/$SiteName"

$settings = Get-AppSettings -ResourceId $resourceId
if (-not $settings.Contains('WEBSITE_RUN_FROM_PACKAGE')) {
  throw "This site has no WEBSITE_RUN_FROM_PACKAGE setting; it is not a run-from-package broker deployment."
}
$current = [string]$settings['WEBSITE_RUN_FROM_PACKAGE']
Write-Info "Current WEBSITE_RUN_FROM_PACKAGE:"
Write-Host "  $current"

if (-not $current.StartsWith('http', [System.StringComparison]::OrdinalIgnoreCase) -or ($current -notlike "*$PackageStem*")) {
  throw "Current WRFP is not an Entra Token Broker package URL ('$current'); refusing to guess. Set it manually."
}

# Derive the channel base directory from whatever the site points at today.
$baseDir = $current.Substring(0, $current.LastIndexOf('/'))

if ($Version) {
  $target = "$baseDir/$PackageStem-$Version.zip"
  $modeDescription = "pin to version $Version"
} else {
  $target = "$baseDir/$PackageStem.zip"   # channel alias — app self-pins to newest on boot
  $modeDescription = "move to the channel's latest (self-pins after boot)"
}

if ($target -eq $current) {
  Write-Ok "WEBSITE_RUN_FROM_PACKAGE is already set to the requested target. Nothing to do."
  Write-Host "  $target"
  return
}

Write-Info "New WEBSITE_RUN_FROM_PACKAGE ($modeDescription):"
Write-Host "  $target"

$settings['WEBSITE_RUN_FROM_PACKAGE'] = $target
Set-AppSettings -ResourceId $resourceId -Bag $settings
Write-Ok "WEBSITE_RUN_FROM_PACKAGE updated."

Write-Info "Restarting $SiteName ..."
# Restart via ARM REST (Az.Accounts only) so this doesn't depend on the Az.Websites module, which
# isn't always loaded outside Cloud Shell. The app-settings PUT above already recycles the app; this
# is a belt-and-suspenders explicit restart.
try {
  $restart = Invoke-AzRestMethod -Method POST -Path "$resourceId/restart?api-version=$ApiVersion"
  if ($restart.StatusCode -in 200,204) { Write-Ok "Restart requested." }
  else { Write-Warn "Explicit restart returned HTTP $($restart.StatusCode); the app-settings change already recycled the app. Verify in the Log stream." }
}
catch {
  Write-Warn "Could not issue an explicit restart ($($_.Exception.Message)); the app-settings change already recycled the app. Verify in the Log stream, or restart manually."
}

Write-Host ""
Write-Host "============================================================" -ForegroundColor White
Write-Host "Upgrade requested for $SiteName" -ForegroundColor White
Write-Host "============================================================" -ForegroundColor White
Write-Host "  From: $current"
Write-Host "  To:   $target"
if (-not $Version) {
  Write-Warn "Latest mode: the app pulls the newest package, then self-pins — expect a second restart."
}
Write-Host ""
Write-Host "Verify in the App Service Log stream that it reaches 'Application started', then GET <broker>/health."
Write-Ok "Done."
