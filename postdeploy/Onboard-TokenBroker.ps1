<#
.SYNOPSIS
  Post-deploy onboarding for the Entra Token Broker.

.DESCRIPTION
  Run this AFTER the "Deploy to Azure" (or deploy-broker.ps1) for the entra-token-broker repo has
  completed successfully. It automates the tenant-specific identity and permission steps that ARM
  cannot perform reliably:

    - Detect the latest successful deployment in the resource group (or use -DeploymentName)
    - Read deployment outputs (brokerUrl, appServicePrincipalId, inventoryIdentityClientId/PrincipalId)
    - Grant the broker App Service's managed identity Microsoft Graph Device.Read.All (-GrantGraphPermission).
      This is LOAD-BEARING: device authentication looks each device up in the tenant and matches its
      Entra-registered key. Requires a directory admin (Privileged Role Administrator / Global Admin).
    - Assign the inventory managed identity its resource role, e.g. Monitoring Metrics Publisher on the
      target Data Collection Rule (-AssignRbac -DcrResourceId <id>).

  It then prints the values to paste into the inventory script (Broker auth mode).

.NOTES
  - Requires the Az PowerShell modules (available in Azure Cloud Shell).
  - The Graph grant requires a directory admin; RBAC requires Owner / User Access Administrator on the scope.
#>

[CmdletBinding()]
param(
  [Parameter(Mandatory)] [string] $SubscriptionId,
  [Parameter(Mandatory)] [string] $ResourceGroupName,
  [Parameter()] [string] $DeploymentName,
  [Parameter()] [switch] $GrantGraphPermission,
  [Parameter()] [switch] $AssignRbac,
  [Parameter()] [string] $DcrResourceId,
  [Parameter()] [string] $ResourceRole = "Monitoring Metrics Publisher"
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Write-Info([string] $Message) { Write-Host $Message -ForegroundColor Cyan }
function Write-Ok([string] $Message)   { Write-Host $Message -ForegroundColor Green }
function Write-Warn([string] $Message) { Write-Host $Message -ForegroundColor Yellow }
function Write-Fail([string] $Message) { Write-Host $Message -ForegroundColor Red }

function Get-LatestSuccessfulDeploymentName {
  param([Parameter(Mandatory)] [string] $RgName)
  $deployments = Get-AzResourceGroupDeployment -ResourceGroupName $RgName -ErrorAction Stop |
    Where-Object { $_.ProvisioningState -eq 'Succeeded' } | Sort-Object Timestamp -Descending
  if (-not $deployments) { throw "No successful deployments were found in resource group '$RgName'." }
  return $deployments[0].DeploymentName
}

function Get-DeploymentOutputs {
  param([Parameter(Mandatory)] [string] $RgName, [Parameter(Mandatory)] [string] $DepName)
  $dep = Get-AzResourceGroupDeployment -ResourceGroupName $RgName -Name $DepName -ErrorAction Stop
  if (-not $dep -or -not $dep.Outputs) { throw "Deployment '$DepName' in RG '$RgName' has no outputs." }
  $flat = @{}
  foreach ($k in $dep.Outputs.Keys) { $flat[$k.ToLower()] = $dep.Outputs[$k].Value }
  return [pscustomobject]@{
    BrokerUrl                    = $flat['brokerurl']
    AppServicePrincipalId        = $flat['appserviceprincipalid']
    InventoryIdentityClientId    = $flat['inventoryidentityclientid']
    InventoryIdentityPrincipalId = $flat['inventoryidentityprincipalid']
    SubjectClaim                 = $flat['subjectclaim']
  }
}

function Grant-GraphDeviceRead {
  param([Parameter(Mandatory)] [string] $MiPrincipalId)
  # Microsoft Graph well-known appId
  $graphAppId = '00000003-0000-0000-c000-000000000000'
  Write-Info "Resolving Microsoft Graph service principal and Device.Read.All app role..."
  $graphResp = Invoke-AzRestMethod -Method GET `
    -Uri "https://graph.microsoft.com/v1.0/servicePrincipals?`$filter=appId eq '$graphAppId'"
  $graphSp = ($graphResp.Content | ConvertFrom-Json).value[0]
  $roleId  = ($graphSp.appRoles | Where-Object { $_.value -eq 'Device.Read.All' -and $_.allowedMemberTypes -contains 'Application' }).id

  Write-Info "Granting Device.Read.All to the broker managed identity ($MiPrincipalId)..."
  $payload = @{ principalId = $MiPrincipalId; resourceId = $graphSp.id; appRoleId = $roleId } | ConvertTo-Json
  $assign = Invoke-AzRestMethod -Method POST `
    -Uri "https://graph.microsoft.com/v1.0/servicePrincipals/$MiPrincipalId/appRoleAssignments" -Payload $payload
  if ($assign.StatusCode -in 200,201) { Write-Ok "Device.Read.All granted." }
  elseif ($assign.StatusCode -eq 409 -or ($assign.Content -match 'already exists')) { Write-Ok "Device.Read.All was already granted." }
  else { Write-Fail ("Grant failed (HTTP {0}): {1}" -f $assign.StatusCode, $assign.Content); throw "Graph permission grant failed." }
}

function Set-ResourceRoleAssignment {
  param([Parameter(Mandatory)] [string] $Scope, [Parameter(Mandatory)] [string] $PrincipalObjectId, [Parameter(Mandatory)] [string] $RoleName)
  Write-Info "Assigning '$RoleName' to the inventory identity on $Scope ..."
  New-AzRoleAssignment -ObjectId $PrincipalObjectId -RoleDefinitionName $RoleName -Scope $Scope -ErrorAction Stop | Out-Null
  Write-Ok "RBAC assignment completed."
}

# ---------------------------
# Main
# ---------------------------
Write-Info "Signing in to Azure..."
Connect-AzAccount -ErrorAction Stop | Out-Null
Set-AzContext -SubscriptionId $SubscriptionId -ErrorAction Stop | Out-Null
$tenantId = (Get-AzContext).Tenant.Id

if (-not $DeploymentName) {
  $DeploymentName = Get-LatestSuccessfulDeploymentName -RgName $ResourceGroupName
  Write-Info "Using latest successful deployment: $DeploymentName"
} else {
  Write-Info "Using specified deployment: $DeploymentName"
}

$o = Get-DeploymentOutputs -RgName $ResourceGroupName -DepName $DeploymentName
if (-not $o.AppServicePrincipalId)     { throw "Missing output: appServicePrincipalId" }
if (-not $o.InventoryIdentityClientId) { Write-Warn "Missing output: inventoryIdentityClientId" }

Write-Ok "Deployment outputs loaded."
Write-Host ("  Broker URL:                 {0}" -f $o.BrokerUrl)
Write-Host ("  App Service identity:        {0}" -f $o.AppServicePrincipalId)
Write-Host ("  Inventory identity clientId: {0}" -f $o.InventoryIdentityClientId)

if ($GrantGraphPermission) {
  Grant-GraphDeviceRead -MiPrincipalId $o.AppServicePrincipalId
} else {
  Write-Warn "Graph Device.Read.All grant skipped (-GrantGraphPermission). Device auth will fail-closed until it is granted."
}

if ($AssignRbac) {
  if ([string]::IsNullOrWhiteSpace($DcrResourceId)) { throw "-DcrResourceId is required with -AssignRbac." }
  Set-ResourceRoleAssignment -Scope $DcrResourceId -PrincipalObjectId $o.InventoryIdentityPrincipalId -RoleName $ResourceRole
} else {
  Write-Warn "Resource RBAC skipped. Assign '$ResourceRole' to the inventory identity on your DCR when ready."
}

# Ready-to-paste block for the inventory script (Broker auth mode)
$block = @"
# Authentication mode: "Broker" or "Legacy"
`$AuthMode = "Broker"

# Broker mode (secretless) — ClientId is the inventory managed identity's client id
`$BrokerUrl = "$($o.BrokerUrl)"
`$TenantId  = "$tenantId"
`$ClientId  = "$($o.InventoryIdentityClientId)"

# Common — your Data Collection Endpoint + Rule
`$DceUri         = "<Enter DCE ingestion URI>"
`$DcrImmutableId = "<Enter DCR immutable id>"
`$StreamName     = "<Enter stream, e.g. Custom-Inventory_CL>"
"@

Write-Host ""
Write-Host "============================================================" -ForegroundColor White
Write-Host "Token Broker - values to paste into the inventory script" -ForegroundColor White
Write-Host "============================================================" -ForegroundColor White
Write-Host $block
Write-Host "============================================================" -ForegroundColor White
Write-Ok "Done."
