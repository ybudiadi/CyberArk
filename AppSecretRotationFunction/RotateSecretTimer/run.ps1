param($Timer)

Import-Module SecretRotation

$failures = @()
foreach ($appId in Get-TargetAppIds) {
    try {
        $result = Invoke-AppSecretRotation -AppId $appId
        Write-Information ("{0} ({1}): {2}" -f $result.AppId, $result.DisplayName, $result.Status)
    }
    catch {
        $failures += $appId
        Write-Error "Secret rotation failed for ${appId}: $($_.Exception.Message)" -ErrorAction Continue
    }
}

if ($failures.Count -gt 0) {
    throw "Secret rotation failed for $($failures.Count) application(s): $($failures -join ', ')"
}
