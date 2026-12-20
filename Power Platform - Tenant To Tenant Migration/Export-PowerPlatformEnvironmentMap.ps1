#Requires -Version 7.2
<#
.SYNOPSIS
 Exports all Power Platform environments visible to the signed-in administrator.
.DESCRIPTION
 Uses the Microsoft.PowerApps.Administration.PowerShell module (delegated admin
 authentication). No CoE Starter Kit or manual Admin Center exports.
 Does not invent Dataverse URLs: environments without a discoverable URL are
 exported with a blank DataverseUrl and a status in the companion audit file.
#>
[CmdletBinding()]
param(
    [string]$OutputCsv = (Join-Path (Get-Location).Path 'environments.csv'),
    [string]$AuditCsv = (Join-Path (Get-Location).Path 'environment-discovery-audit.csv'),
    [switch]$Login,
    [switch]$IncludeDetails
)
$ErrorActionPreference = 'Stop'
if (-not (Get-Command Get-AdminPowerAppEnvironment -ErrorAction SilentlyContinue)) {
    throw 'Missing Microsoft.PowerApps.Administration.PowerShell. Install-Module Microsoft.PowerApps.Administration.PowerShell -Scope CurrentUser'
}
if ($Login) {
    if (-not (Get-Command Add-PowerAppsAccount -ErrorAction SilentlyContinue)) { throw 'Add-PowerAppsAccount is unavailable.' }
    Add-PowerAppsAccount | Out-Null
}
function Get-FirstPropertyValue($obj, [string[]]$names) {
    foreach ($name in $names) {
        $cur = $obj
        foreach ($part in $name.Split('.')) {
            if ($null -eq $cur) { break }
            if ($cur -is [System.Collections.IDictionary]) { $cur = $cur[$part] }
            else { $prop = $cur.PSObject.Properties[$part]; $cur = if ($prop) { $prop.Value } else { $null } }
        }
        if ($null -ne $cur -and -not [string]::IsNullOrWhiteSpace([string]$cur)) { return [string]$cur }
    }
    return ''
}
$environments = @(Get-AdminPowerAppEnvironment)
if ($environments.Count -eq 0) { throw 'No environments returned. Verify tenant context and Power Platform administrator access.' }
$rows = [System.Collections.Generic.List[object]]::new()
$audit = [System.Collections.Generic.List[object]]::new()
$seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
foreach ($env in $environments) {
    $id = Get-FirstPropertyValue $env @('EnvironmentName','Name','environmentName','properties.environmentName')
    if ([string]::IsNullOrWhiteSpace($id)) { Write-Warning 'Skipping environment with no identifier'; continue }
    if (-not $seen.Add($id)) { continue }
    $display = Get-FirstPropertyValue $env @('DisplayName','properties.displayName')
    $type = Get-FirstPropertyValue $env @('EnvironmentType','properties.environmentType','properties.environmentSku')
    $dv = Get-FirstPropertyValue $env @('Internal.properties.linkedEnvironmentMetadata.instanceUrl','Internal.properties.linkedEnvironmentMetadata.instanceApiUrl','LinkedEnvironmentMetadata.InstanceUrl','properties.linkedEnvironmentMetadata.instanceUrl','properties.linkedEnvironmentMetadata.instanceApiUrl','DataverseUrl')
    $status = 'No Dataverse URL exposed; verify whether database is provisioned'
    if ($dv -and $dv -match '^https://[^/]+') {
        $dv = $Matches[0].TrimEnd('/')
        $status = 'URL discovered'
    } else { $dv = '' }
    $rows.Add([pscustomobject]@{EnvironmentId=$id;DataverseUrl=$dv})
    $audit.Add([pscustomobject]@{EnvironmentId=$id;DisplayName=$display;EnvironmentType=$type;DataverseUrl=$dv;DiscoveryStatus=$status})
}
if ($rows.Count -eq 0) { throw 'No valid environment identifiers found.' }
foreach ($path in @($OutputCsv,$AuditCsv)) {
    $parent = Split-Path -Parent $path
    if ($parent -and -not (Test-Path $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
}
$rows | Sort-Object EnvironmentId | Export-Csv -Path $OutputCsv -NoTypeInformation -Encoding utf8
$audit | Sort-Object EnvironmentId | Export-Csv -Path $AuditCsv -NoTypeInformation -Encoding utf8
Write-Host "Exported $($rows.Count) environments to $OutputCsv"
Write-Host "Dataverse URLs found: $( @($rows | Where-Object DataverseUrl).Count ). Audit: $AuditCsv"
