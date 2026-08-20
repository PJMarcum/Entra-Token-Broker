<#
.SYNOPSIS
    Stand up the Entra Token Broker in your Azure subscription and deploy the code.

.DESCRIPTION
    Phase 2 install. Provisions the broker App Service (system-assigned identity), Key Vault + RSA-4096
    signing key, and the workload's federation target as a USER-ASSIGNED MANAGED IDENTITY with a
    federated identity credential trusting the broker (via azuredeploy.json). Then builds, publishes,
    and zip-deploys the broker code. Prints the broker URL, the inventory identity's client id (used by
    the endpoint), and the two required post-deploy steps.

    Requires the Azure CLI (az) signed in (az login) and the .NET 8 SDK.

    NOTE: the broker deliberately REFUSES TO START in Production until the issuer and a Key Vault
    signing key are configured (the template sets both). This is fail-closed by design. Device auth
    additionally depends on the App Service identity's Graph Device.Read.All grant (post-deploy step 2).

.PARAMETER ResourceGroup
    Resource group to deploy into (created if it does not exist).

.PARAMETER SiteName
    Globally unique broker name. Becomes https://<SiteName>.azurewebsites.net.

.PARAMETER Location
    Azure region. Default eastus.

.PARAMETER Sku
    App Service Plan size. Default B1.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string]$ResourceGroup,
    [Parameter(Mandatory)] [string]$SiteName,
    [string]$Location = 'eastus',
    [string]$Sku = 'B1'
)

$ErrorActionPreference = 'Stop'
function Write-Step { param([string]$Message) Write-Host "[*] $Message" -ForegroundColor Cyan }

$here = $PSScriptRoot
$template = Join-Path $here 'azuredeploy.json'
$proj = Resolve-Path (Join-Path $here '..\src\EntraTokenBroker\EntraTokenBroker.csproj')

Write-Step "Ensuring resource group $ResourceGroup ($Location) ..."
az group create -n $ResourceGroup -l $Location --only-show-errors | Out-Null

Write-Step "Deploying broker infrastructure (App Service, Key Vault + signing key, inventory identity + FIC) ..."
$outputs = az deployment group create -g $ResourceGroup `
    --template-file $template `
    --parameters siteName=$SiteName appServicePlanSku=$Sku location=$Location `
    --query properties.outputs --only-show-errors | ConvertFrom-Json
$brokerUrl        = $outputs.brokerUrl.value
$identityClientId = $outputs.inventoryIdentityClientId.value
$identityObjectId = $outputs.inventoryIdentityPrincipalId.value
$subjectClaim     = $outputs.subjectClaim.value
Write-Host "    Broker URL:                 $brokerUrl"
Write-Host "    Inventory identity clientId: $identityClientId"

Write-Step "Building and publishing the broker ..."
$publishDir = Join-Path $env:TEMP 'tokenbroker-publish'
$zipPath = Join-Path $env:TEMP 'tokenbroker.zip'
Remove-Item $publishDir -Recurse -Force -ErrorAction SilentlyContinue
Remove-Item $zipPath -Force -ErrorAction SilentlyContinue
dotnet publish $proj -c Release -o $publishDir --nologo | Out-Null
Compress-Archive -Path (Join-Path $publishDir '*') -DestinationPath $zipPath -Force

Write-Step "Zip-deploying the code to $SiteName ..."
az webapp deploy -g $ResourceGroup -n $SiteName --src-path $zipPath --type zip --only-show-errors | Out-Null

Write-Host ""
Write-Host "Infrastructure and code deployed. Broker URL: $brokerUrl" -ForegroundColor Green
Write-Host ""
Write-Host "REQUIRED post-deploy steps (see postdeploy/README.md and DESIGN-PHASE2-DEVICE-AUTH.md section 4):" -ForegroundColor Yellow
Write-Host ""
Write-Host "1. Grant the inventory identity its resource role (example: Log Analytics ingestion via a DCR):"
Write-Host "     az role assignment create ``"
Write-Host "       --assignee-object-id $identityObjectId --assignee-principal-type ServicePrincipal ``"
Write-Host "       --role 'Monitoring Metrics Publisher' --scope <your DCR resourceId>"
Write-Host ""
Write-Host "2. Grant the App Service system-assigned identity Microsoft Graph Device.Read.All (admin consent)."
Write-Host "   This is LOAD-BEARING: device authentication looks each device up in this tenant and matches its"
Write-Host "   Entra-registered key. There is NO device-CA to capture or pin. Then restart the App Service."
Write-Host "   (postdeploy/Onboard-TokenBroker.ps1 -GrantGraphPermission automates this.)"
Write-Host ""
Write-Host "The federated identity credential is already configured on the inventory identity (issuer=$brokerUrl,"
Write-Host "subject=$subjectClaim, audience=api://AzureADTokenExchange). No app registration or client secret is used."
Write-Host ""
Write-Host "Verify:" -ForegroundColor Green
Write-Host "  $brokerUrl/health"
Write-Host "  $brokerUrl/.well-known/openid-configuration"
Write-Host ""
Write-Host "Then run test\Invoke-BrokerTokenFlow.ps1 on an Entra-joined device with -ClientId $identityClientId"
