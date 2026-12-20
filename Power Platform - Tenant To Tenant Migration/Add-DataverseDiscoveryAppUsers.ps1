#Requires -Version 7.2
<#
.SYNOPSIS
 Review or provision a Dataverse application user across environments.csv.
.DESCRIPTION
 READ-ONLY by default. -Apply invokes the Microsoft Power Platform addAppUser
 administrative endpoint, which initially grants SYSTEM ADMINISTRATOR in Dataverse.
 Review and reduce privileges immediately after provisioning.
 This script never deletes or changes existing security role assignments.
#>
[CmdletBinding(SupportsShouldProcess=$true, ConfirmImpact='High')]
param(
 [Parameter(Mandatory)][guid]$TenantId,
 [Parameter(Mandatory)][guid]$ClientId,
 [string]$EnvironmentCsv='environments.csv',
 [string]$ReportCsv='Dataverse_AppUser_Provisioning_Report.csv',
 [switch]$Apply
)
$ErrorActionPreference='Stop'
if(-not (Test-Path -LiteralPath $EnvironmentCsv)){throw "Missing environment CSV: $EnvironmentCsv"}
if(-not (Get-Command Get-AzAccessToken -ErrorAction SilentlyContinue)){
 throw 'Az.Accounts is required. Install-Module Az.Accounts -Scope CurrentUser'
}
$environments=@(Import-Csv -LiteralPath $EnvironmentCsv)
if(-not $environments.Count){throw 'CSV has no environment rows.'}
foreach($column in @('EnvironmentId','DataverseUrl')){
 if($column -notin $environments[0].PSObject.Properties.Name){throw "CSV missing column: $column"}
}
$rows=[System.Collections.Generic.List[object]]::new()
$eligible=[System.Collections.Generic.List[object]]::new()
$seen=[System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
foreach($env in $environments){
 $id=([string]$env.EnvironmentId).Trim();$url=([string]$env.DataverseUrl).Trim()
 $status='ELIGIBLE';$detail='Dataverse URL present; application user status not yet checked'
  $parsedId=[guid]::Empty
 if(-not $id -or -not [guid]::TryParse($id,[ref]$parsedId)){$status='SKIPPED';$detail='Invalid environment GUID'}
 elseif(-not $seen.Add($id)){$status='SKIPPED';$detail='Duplicate environment ID'}
 elseif(-not $url -or $url -notmatch '^https://'){$status='SKIPPED';$detail='No valid Dataverse URL'}
 $row=[pscustomobject]@{EnvironmentId=$id;DataverseUrl=$url;Status=$status;Detail=$detail;HttpStatus='';Utc=(Get-Date).ToUniversalTime().ToString('o')}
 $rows.Add($row)
 if($status -eq 'ELIGIBLE'){$eligible.Add($row)}
}
Write-Host "Found $($environments.Count) rows; $($eligible.Count) eligible Dataverse environments."
Write-Warning 'The addAppUser endpoint initially grants Dataverse System Administrator. This is privileged and must be reviewed and reduced after provisioning.'
if($Apply){
 Connect-AzAccount -Tenant $TenantId | Out-Null
 foreach($row in $eligible){
  if(-not $PSCmdlet.ShouldProcess("Environment $($row.EnvironmentId)","Add application user $ClientId with initial SYSTEM ADMINISTRATOR role")){
   $row.Status='NOT_APPLIED';$row.Detail='Declined or WhatIf';continue
  }
  try{
   $tokenResult=Get-AzAccessToken -TenantId $TenantId -ResourceUrl 'https://api.bap.microsoft.com/'
   $token=if($tokenResult.Token -is [securestring]){[System.Net.NetworkCredential]::new('',$tokenResult.Token).Password}else{[string]$tokenResult.Token}
   if([string]::IsNullOrWhiteSpace($token)){throw 'Empty BAP API token'}
   $endpoint="https://api.bap.microsoft.com/providers/Microsoft.BusinessAppPlatform/scopes/admin/environments/$($row.EnvironmentId)/addAppUser?api-version=2020-10-01"
   $payload=@{servicePrincipalAppId=[string]$ClientId}|ConvertTo-Json
   $result=Invoke-WebRequest -Method Post -Uri $endpoint -Headers @{Authorization="Bearer $token";Accept='application/json'} -ContentType 'application/json' -Body $payload -ErrorAction Stop
   $row.HttpStatus=[string][int]$result.StatusCode
   $row.Status='SUBMITTED';$row.Detail='API accepted; verify application user and reduce System Administrator role in admin center'
  }catch{
   $row.Status='FAILED';$row.Detail=$_.Exception.Message
   if($_.Exception.Response){$row.HttpStatus=[string][int]$_.Exception.Response.StatusCode}
  }
  $row.Utc=(Get-Date).ToUniversalTime().ToString('o')
 }
}else{
 foreach($row in $eligible){$row.Status='DRY_RUN';$row.Detail='Would submit addAppUser; no API mutation performed'}
}
$parent=Split-Path -Parent $ReportCsv
if($parent -and -not (Test-Path $parent)){New-Item -ItemType Directory -Force $parent|Out-Null}
$rows | Export-Csv -LiteralPath $ReportCsv -NoTypeInformation -Encoding utf8
$rows | Format-Table EnvironmentId,Status,HttpStatus,Detail -AutoSize
Write-Host "Report: $ReportCsv"
if($Apply){Write-Warning 'For each SUBMITTED environment, verify app user creation and replace System Administrator with approved least-privilege role.'}
