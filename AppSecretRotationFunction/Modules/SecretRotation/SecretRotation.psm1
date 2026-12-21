$script:GraphBase = 'https://graph.microsoft.com/v1.0'
$script:TokenCache = @{}

function Get-ManagedIdentityToken {
    param([Parameter(Mandatory)][string]$Resource)

    $cached = $script:TokenCache[$Resource]
    if ($cached -and $cached.ExpiresOn -gt [DateTimeOffset]::UtcNow.AddMinutes(5)) {
        return $cached.Token
    }

    if (-not $env:IDENTITY_ENDPOINT -or -not $env:IDENTITY_HEADER) {
        throw 'Managed identity endpoint not available. Enable a managed identity on the Function App.'
    }

    $uri = "$($env:IDENTITY_ENDPOINT)?resource=$([uri]::EscapeDataString($Resource))&api-version=2019-08-01"
    if ($env:MANAGED_IDENTITY_CLIENT_ID) {
        $uri += "&client_id=$([uri]::EscapeDataString($env:MANAGED_IDENTITY_CLIENT_ID))"
    }

    $resp = Invoke-RestMethod -Method Get -Uri $uri -Headers @{ 'X-IDENTITY-HEADER' = $env:IDENTITY_HEADER }
    $script:TokenCache[$Resource] = @{
        Token     = $resp.access_token
        ExpiresOn = [DateTimeOffset]::FromUnixTimeSeconds([long]$resp.expires_on)
    }
    return $resp.access_token
}

function Invoke-Graph {
    param(
        [string]$Method = 'GET',
        [Parameter(Mandatory)][string]$Path,
        [object]$Body
    )

    $params = @{
        Method      = $Method
        Uri         = "$script:GraphBase$Path"
        Headers     = @{ Authorization = "Bearer $(Get-ManagedIdentityToken -Resource 'https://graph.microsoft.com')" }
        ContentType = 'application/json'
    }
    if ($null -ne $Body) { $params.Body = $Body | ConvertTo-Json -Depth 5 }
    Invoke-RestMethod @params
}

function Set-KeyVaultSecret {
    param(
        [Parameter(Mandatory)][string]$VaultName,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$Value,
        [Parameter(Mandatory)][DateTimeOffset]$Expires,
        [hashtable]$Tags = @{}
    )

    $body = @{
        value       = $Value
        contentType = 'text/plain'
        attributes  = @{ enabled = $true; exp = $Expires.ToUnixTimeSeconds() }
        tags        = $Tags
    } | ConvertTo-Json -Depth 5

    $null = Invoke-RestMethod -Method Put `
        -Uri "https://$VaultName.vault.azure.net/secrets/$($Name)?api-version=7.4" `
        -Headers @{ Authorization = "Bearer $(Get-ManagedIdentityToken -Resource 'https://vault.azure.net')" } `
        -ContentType 'application/json' -Body $body
}

function Get-RotationConfig {
    $vault = $env:KEY_VAULT_NAME
    if ($vault -notmatch '^[a-zA-Z][a-zA-Z0-9-]{1,22}[a-zA-Z0-9]$') {
        throw 'KEY_VAULT_NAME app setting is missing or invalid.'
    }

    [pscustomobject]@{
        VaultName         = $vault
        ValidityDays      = if ($env:SECRET_VALIDITY_DAYS) { [int]$env:SECRET_VALIDITY_DAYS } else { 90 }
        RotateBeforeDays  = if ($env:ROTATE_BEFORE_DAYS) { [int]$env:ROTATE_BEFORE_DAYS } else { 30 }
        DisplayNamePrefix = if ($env:SECRET_DISPLAY_NAME_PREFIX) { $env:SECRET_DISPLAY_NAME_PREFIX } else { 'auto-rotated-' }
        KvSecretPrefix    = if ($env:KV_SECRET_NAME_PREFIX) { $env:KV_SECRET_NAME_PREFIX } else { 'appsecret-' }
    }
}

function Get-TargetAppIds {
    $ids = @("$env:TARGET_APP_IDS" -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    if ($ids.Count -eq 0) { throw 'TARGET_APP_IDS app setting is empty.' }

    $parsed = [guid]::Empty
    foreach ($id in $ids) {
        if (-not [guid]::TryParse($id, [ref]$parsed)) { throw "TARGET_APP_IDS contains an invalid GUID: '$id'." }
    }
    return $ids
}

function Invoke-AppSecretRotation {
    param(
        [Parameter(Mandatory)][string]$AppId,
        [switch]$Force
    )

    $config = Get-RotationConfig
    $now = [DateTimeOffset]::UtcNow

    $app = Invoke-Graph -Path "/applications(appId='$AppId')?`$select=id,appId,displayName,passwordCredentials"

    $managed = @($app.passwordCredentials |
        Where-Object { $_.displayName -like "$($config.DisplayNamePrefix)*" } |
        Sort-Object { [DateTimeOffset]$_.endDateTime } -Descending)

    if (-not $Force -and $managed.Count -gt 0 -and
        [DateTimeOffset]$managed[0].endDateTime -gt $now.AddDays($config.RotateBeforeDays)) {
        return [pscustomobject]@{
            AppId       = $AppId
            DisplayName = $app.displayName
            Status      = 'Skipped'
            Message     = "Current secret valid until $($managed[0].endDateTime)."
        }
    }

    $endDate = $now.AddDays($config.ValidityDays)
    $newCred = Invoke-Graph -Method POST -Path "/applications/$($app.id)/addPassword" -Body @{
        passwordCredential = @{
            displayName = "$($config.DisplayNamePrefix)$($now.ToString('yyyyMMddHHmmss'))"
            endDateTime = $endDate.ToString('o')
        }
    }

    $kvSecretName = "$($config.KvSecretPrefix)$AppId"
    try {
        Set-KeyVaultSecret -VaultName $config.VaultName -Name $kvSecretName -Value $newCred.secretText -Expires $endDate -Tags @{
            appId = $AppId
            keyId = "$($newCred.keyId)"
        }
    }
    catch {
        # Don't leave an orphaned credential that nobody can retrieve.
        Invoke-Graph -Method POST -Path "/applications/$($app.id)/removePassword" -Body @{ keyId = $newCred.keyId } | Out-Null
        throw
    }

    # Keep the most recent previous managed secret as an overlap window for consumers; remove older/expired ones.
    $toRemove = @($managed | Select-Object -Skip 1) +
                @($managed | Select-Object -First 1 | Where-Object { [DateTimeOffset]$_.endDateTime -lt $now })

    foreach ($cred in $toRemove) {
        Invoke-Graph -Method POST -Path "/applications/$($app.id)/removePassword" -Body @{ keyId = $cred.keyId } | Out-Null
    }

    [pscustomobject]@{
        AppId           = $AppId
        DisplayName     = $app.displayName
        Status          = 'Rotated'
        NewKeyId        = $newCred.keyId
        ExpiresOn       = $endDate.ToString('o')
        KeyVaultSecret  = $kvSecretName
        RemovedKeyIds   = @($toRemove | ForEach-Object { $_.keyId })
    }
}

Export-ModuleMember -Function Get-TargetAppIds, Invoke-AppSecretRotation
