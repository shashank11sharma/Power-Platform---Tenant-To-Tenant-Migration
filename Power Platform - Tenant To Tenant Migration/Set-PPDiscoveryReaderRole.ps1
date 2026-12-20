#Requires -Version 7.2
<#
.SYNOPSIS
 Verify or assign Power Platform Reader RBAC to a service principal.
.EXAMPLE
 .\Set-PPDiscoveryReaderRole.ps1 -TenantId 'TENANT-GUID' -EnterpriseAppObjectId 'SERVICE-PRINCIPAL-OBJECT-GUID'
.EXAMPLE
 .\Set-PPDiscoveryReaderRole.ps1 -TenantId 'TENANT-GUID' -EnterpriseAppObjectId 'SERVICE-PRINCIPAL-OBJECT-GUID' -Assign
.NOTES
 Read-only by default. -Assign explicitly creates a tenant-scope RBAC assignment.
 Requires an authorized delegated Power Platform administrator and preview RBAC API availability.
#>
[CmdletBinding(SupportsShouldProcess=$true,ConfirmImpact='High')]
param(
 [Parameter(Mandatory)][guid]$TenantId,
 [Parameter(Mandatory)][guid]$EnterpriseAppObjectId,
 [switch]$Assign
)
$ErrorActionPreference='Stop'
$readerId='c886ad2e-27f7-4874-8381-5849b8d8a090'
$api='https://api.powerplatform.com'
$scope="/tenants/$TenantId"
if (-not (Get-Command Connect-AzAccount -ErrorAction SilentlyContinue)) {
 throw 'Az.Accounts is missing. Run Install-Module Az.Accounts -Scope CurrentUser, then retry.'
}
Write-Host 'Signing in with an authorized Power Platform administrator...'
Connect-AzAccount -Tenant $TenantId | Out-Null
function New-ApiHeaders {
 $result=Get-AzAccessToken -TenantId $TenantId -ResourceUrl "$api/"
 if ($result.Token -is [System.Security.SecureString]) {
  $plain=[System.Net.NetworkCredential]::new('',$result.Token).Password
 } else { $plain=[string]$result.Token }
 if ([string]::IsNullOrWhiteSpace($plain) -or $plain.Split('.').Count -ne 3) { throw 'No valid-looking JWT returned for Power Platform API.' }
 # Decode only for audience/tenant checks; this does not validate the signature.
 $segment=$plain.Split('.')[1].Replace('-','+').Replace('_','/')
 $segment=$segment.PadRight($segment.Length+((4-$segment.Length%4)%4),'=')
 $claims=[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($segment)) | ConvertFrom-Json
 if ([string]$claims.tid -ne [string]$TenantId) {throw "Token tenant mismatch: $($claims.tid)"}
 Write-Host "Token audience: $($claims.aud); expires: $([DateTimeOffset]::FromUnixTimeSeconds([long]$claims.exp).LocalDateTime)"
 return @{Authorization="Bearer $plain";Accept='application/json';'Content-Type'='application/json'}
}
function Call-PP([string]$method,[string]$path,$body=$null) {
 $h=New-ApiHeaders
 $params=@{Method=$method;Uri="$api$path";Headers=$h;ErrorAction='Stop'}
 if ($null -ne $body) { $params.Body=($body | ConvertTo-Json -Depth 8) }
 try {return Invoke-RestMethod @params}
 catch {
  $code='unknown';if ($_.Exception.Response) {$code=[int]$_.Exception.Response.StatusCode}
  throw "Power Platform API $method $path failed (HTTP $code). Check RBAC preview availability, admin rights, token audience and enterprise application ID. $($_.Exception.Message)"
 }
}
$defs=Call-PP GET '/authorization/roleDefinitions?api-version=2024-10-01'
$reader=@($defs.value | Where-Object { [string]$_.roleDefinitionId -eq $readerId })
if ($reader.Count -eq 0) {throw 'Power Platform Reader role not returned. Do not assign; check RBAC preview availability.'}
Write-Host 'Reader role definition confirmed.'
$assignments=Call-PP GET '/authorization/roleAssignments?api-version=2024-10-01'
$existing=@($assignments.value | Where-Object {
 [string]$_.principalObjectId -eq [string]$EnterpriseAppObjectId -and
 [string]$_.roleDefinitionId -eq $readerId -and [string]$_.scope -eq $scope
})
if ($existing.Count) {
 Write-Host 'Reader assignment already exists:'
 $existing | Select-Object roleAssignmentId,principalObjectId,roleDefinitionId,scope,principalType | Format-Table -AutoSize
 return
}
Write-Host "No Reader assignment for service principal $EnterpriseAppObjectId at $scope"
if (-not $Assign) {
 Write-Host 'READ-ONLY MODE: no changes made. Rerun with -Assign to create the assignment (confirmation required).'
 return
}
if ($PSCmdlet.ShouldProcess("$EnterpriseAppObjectId at $scope",'Create Power Platform Reader role assignment')) {
 $payload=@{roleDefinitionId=$readerId;principalObjectId=[string]$EnterpriseAppObjectId;principalType='ApplicationUser';scope=$scope}
 $created=Call-PP POST '/authorization/roleAssignments?api-version=2024-10-01' $payload
 Write-Host "Created assignment: $($created.roleAssignmentId)"
 $verify=Call-PP GET '/authorization/roleAssignments?api-version=2024-10-01'
 $match=@($verify.value | Where-Object {
  [string]$_.principalObjectId -eq [string]$EnterpriseAppObjectId -and
  [string]$_.roleDefinitionId -eq $readerId -and [string]$_.scope -eq $scope
 })
 if (-not $match.Count) {throw 'Assignment creation returned but read-back verification did not find it.'}
 Write-Host 'VERIFIED: Power Platform Reader assigned at tenant scope.'
}
