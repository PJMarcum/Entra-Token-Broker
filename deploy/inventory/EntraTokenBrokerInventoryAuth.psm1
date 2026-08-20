<#
.SYNOPSIS
    Access-token acquisition for the inventory workload, supporting both the token-broker
    (secretless) path and the legacy client-secret path side by side.

.DESCRIPTION
    Get-InventoryAccessToken returns a bearer token for an Entra-protected resource (default:
    Azure Monitor Logs Ingestion). It branches on -AuthMode:

      Broker : authenticate this device to the broker with its Entra Join certificate (mutual TLS),
               receive a short-lived signed assertion, and exchange it at Entra for the federation
               target's token. No secret on the device.

      Legacy : OAuth 2.0 client-credentials with a client id + secret (the pre-broker behavior).

    Both modes return an identical bearer token, so downstream ingestion code is unchanged. Tokens are
    cached in-process until shortly before expiry to reduce latency and broker load.

    Implements DESIGN.md "Coexistence with the legacy client-secret flow". The federation target in
    Broker mode is the user-assigned managed identity created by deploy/azuredeploy.json; pass its
    client id as -ClientId (deploy output 'inventoryIdentityClientId').

.NOTES
    Requires elevation / SYSTEM in Broker mode: the Entra Join certificate's private key is TPM-bound
    and machine-scoped. Windows PowerShell 5.1 and PowerShell 7+ are both supported.
#>

Set-StrictMode -Version Latest
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

# In-process token cache: key -> [pscustomobject]@{ Token; ExpiresOnUtc }
$script:InventoryTokenCache = @{}

function Get-EntraJoinCertificate {
    <#.SYNOPSIS Locates the device's Entra Join certificate (issuer CN=MS-Organization-Access).#>
    [CmdletBinding()]
    param([string]$Thumbprint)

    if ($Thumbprint) {
        $cert = Get-Item -Path ("Cert:\LocalMachine\My\{0}" -f $Thumbprint) -ErrorAction SilentlyContinue
        if (-not $cert) { throw "No certificate with thumbprint $Thumbprint in LocalMachine\My." }
    }
    else {
        $cert = Get-ChildItem -Path Cert:\LocalMachine\My |
            Where-Object { $_.Issuer -match 'CN=MS-Organization-Access' } |
            Sort-Object NotAfter -Descending |
            Select-Object -First 1
        if (-not $cert) {
            throw "No Entra Join certificate found (issuer CN=MS-Organization-Access). Is this device Entra joined, and are you elevated or SYSTEM?"
        }
    }
    if (-not $cert.HasPrivateKey) {
        throw "The Entra Join certificate ($($cert.Thumbprint)) has no accessible private key. Run elevated or as SYSTEM."
    }
    return $cert
}

function Get-BrokerAssertion {
    <#.SYNOPSIS Calls the broker /token endpoint with the device cert and returns the signed assertion.#>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$BrokerUrl,
        [Parameter(Mandatory)] [System.Security.Cryptography.X509Certificates.X509Certificate2]$Certificate
    )
    $uri = "{0}/token" -f $BrokerUrl.TrimEnd('/')
    try {
        $resp = Invoke-RestMethod -Method Post -Uri $uri -Certificate $Certificate -TimeoutSec 30
    }
    catch {
        throw "Broker token request to $uri failed: $($_.Exception.Message)"
    }
    if (-not $resp.client_assertion) {
        throw "Broker did not return a client_assertion. Response: $($resp | ConvertTo-Json -Compress)"
    }
    return $resp.client_assertion
}

function Invoke-EntraTokenExchange {
    <#.SYNOPSIS Exchanges a client_assertion OR a client_secret at Entra for a resource access token.#>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$TenantId,
        [Parameter(Mandatory)] [string]$ClientId,
        [Parameter(Mandatory)] [string]$Scope,
        [string]$ClientAssertion,
        [string]$ClientSecret
    )
    $body = @{
        grant_type = 'client_credentials'
        client_id  = $ClientId
        scope      = $Scope
    }
    if ($ClientAssertion) {
        $body['client_assertion_type'] = 'urn:ietf:params:oauth:client-assertion-type:jwt-bearer'
        $body['client_assertion']      = $ClientAssertion
    }
    elseif ($ClientSecret) {
        $body['client_secret'] = $ClientSecret
    }
    else {
        throw "Invoke-EntraTokenExchange requires either -ClientAssertion (broker) or -ClientSecret (legacy)."
    }

    $uri = "https://login.microsoftonline.com/$TenantId/oauth2/v2.0/token"
    try {
        $resp = Invoke-RestMethod -Method Post -Uri $uri -Body $body -ContentType 'application/x-www-form-urlencoded' -TimeoutSec 30
    }
    catch {
        throw "Entra token exchange failed: $($_.Exception.Message)"
    }
    if (-not $resp.access_token) { throw "Entra did not return an access_token." }
    return $resp
}

function Get-InventoryAccessToken {
    <#
    .SYNOPSIS Return a bearer token for the inventory workload, via the broker or the legacy secret.
    .EXAMPLE
        # Broker (secretless) — ClientId is the inventory managed identity's client id
        Get-InventoryAccessToken -AuthMode Broker -BrokerUrl https://broker.contoso.com `
            -TenantId <tenant-guid> -ClientId <inventoryIdentityClientId>
    .EXAMPLE
        # Legacy (client secret)
        Get-InventoryAccessToken -AuthMode Legacy -TenantId <tenant> -ClientId <appId> -ClientSecret <secret>
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [ValidateSet('Broker', 'Legacy')] [string]$AuthMode,
        [Parameter(Mandatory)] [string]$TenantId,
        [Parameter(Mandatory)] [string]$ClientId,
        [string]$Scope = 'https://monitor.azure.com/.default',

        # Broker mode
        [string]$BrokerUrl,
        [string]$CertThumbprint,

        # Legacy mode
        [string]$ClientSecret,

        [switch]$Force
    )

    $cacheKey = "{0}|{1}|{2}" -f $AuthMode, $ClientId, $Scope
    if (-not $Force -and $script:InventoryTokenCache.ContainsKey($cacheKey)) {
        $entry = $script:InventoryTokenCache[$cacheKey]
        if ((Get-Date).ToUniversalTime() -lt $entry.ExpiresOnUtc.AddSeconds(-60)) {
            Write-Verbose "Returning cached $AuthMode token (expires $($entry.ExpiresOnUtc)Z)."
            return $entry.Token
        }
    }

    switch ($AuthMode) {
        'Broker' {
            if (-not $BrokerUrl) { throw "-BrokerUrl is required in Broker mode." }
            $cert      = Get-EntraJoinCertificate -Thumbprint $CertThumbprint
            $assertion = Get-BrokerAssertion -BrokerUrl $BrokerUrl -Certificate $cert
            $resp      = Invoke-EntraTokenExchange -TenantId $TenantId -ClientId $ClientId -Scope $Scope -ClientAssertion $assertion
        }
        'Legacy' {
            if (-not $ClientSecret) { throw "-ClientSecret is required in Legacy mode." }
            $resp = Invoke-EntraTokenExchange -TenantId $TenantId -ClientId $ClientId -Scope $Scope -ClientSecret $ClientSecret
        }
    }

    $expiresIn = if ($resp.PSObject.Properties.Name -contains 'expires_in') { [int]$resp.expires_in } else { 3600 }
    $script:InventoryTokenCache[$cacheKey] = [pscustomobject]@{
        Token        = $resp.access_token
        ExpiresOnUtc = (Get-Date).ToUniversalTime().AddSeconds($expiresIn)
    }
    return $resp.access_token
}

function Clear-InventoryTokenCache {
    <#.SYNOPSIS Drops all cached tokens (e.g. after a suspected compromise or for testing).#>
    [CmdletBinding()]
    param()
    $script:InventoryTokenCache = @{}
}

Export-ModuleMember -Function Get-InventoryAccessToken, Clear-InventoryTokenCache
