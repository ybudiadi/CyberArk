using namespace System.Net

param($Request, $TriggerMetadata)

Import-Module SecretRotation

function Send-Response([HttpStatusCode]$Status, $Body) {
    Push-OutputBinding -Name Response -Value ([HttpResponseContext]@{
        StatusCode = $Status
        Body       = $Body
    })
}

$appId = if ($Request.Body.appId) { "$($Request.Body.appId)".Trim() } else { "$($Request.Query.appId)".Trim() }

if (-not $appId) {
    Send-Response BadRequest @{ error = "Provide 'appId' in the JSON body or query string." }
    return
}

# Only allow rotation of explicitly configured applications.
if ($appId -notin (Get-TargetAppIds)) {
    Send-Response Forbidden @{ error = 'appId is not in the allowed TARGET_APP_IDS list.' }
    return
}

try {
    $result = Invoke-AppSecretRotation -AppId $appId -Force
    Send-Response OK $result
}
catch {
    Write-Error "Secret rotation failed for ${appId}: $($_.Exception.Message)" -ErrorAction Continue
    Send-Response InternalServerError @{ error = 'Secret rotation failed. See function logs for details.' }
}
