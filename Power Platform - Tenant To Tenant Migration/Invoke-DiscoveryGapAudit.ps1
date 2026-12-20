#Requires -Version 7.2
<#
.SYNOPSIS
Read-only follow-up audit of Power Platform hybrid discovery results.
Does not fabricate missing connectivity, sharing, Copilot relationships or gateway bindings.
#>
[CmdletBinding()]
param(
 [Parameter(Mandatory)][string]$ReportPath,
 [Parameter(Mandatory)][string]$EnvironmentMapCsv,
 [string]$OutputPath=(Join-Path (Get-Location).Path 'GapAudit'),
 [int]$MinimumPassPercent=80,
 [int]$MaximumBlockedPercent=0
)
$ErrorActionPreference='Stop'
New-Item -ItemType Directory -Force -Path $OutputPath | Out-Null
function Read-Report($name){$p=Join-Path $ReportPath "$name.csv";if(Test-Path $p){return @(Import-Csv -LiteralPath $p)};return @()}
$summaryPath=Join-Path $ReportPath 'Discovery_Summary.json'
if(-not(Test-Path $summaryPath)){throw 'Discovery_Summary.json missing'}
$summary=Get-Content -Raw $summaryPath | ConvertFrom-Json
$issues=@(Read-Report 'Action_Required_Blockers')
$envs=@(Import-Csv -LiteralPath $EnvironmentMapCsv)
$inventory=@(Read-Report 'Migration_Master_Inventory')
$apps=@(Read-Report 'App_Permissions')
$flows=@(Read-Report 'Flow_Permissions_Partial')
$agents=@(Read-Report 'Copilot_Dependencies_Partial')
$groups=@(Read-Report 'App_Group_Members_Expanded')
$connections=@(Read-Report 'Connections')
$gateways=@(Read-Report 'Gateway_Catalog')
$mapping=@(Read-Report 'UserMapping_Template')
$findings=[System.Collections.Generic.List[object]]::new()
function Add-Finding($area,$status,$detail,$action){$findings.Add([pscustomobject]@{Area=$area;Status=$status;Finding=$detail;ActionRequired=$action})}
foreach($e in $envs){
 $id=[string]$e.EnvironmentId;$url=[string]$e.DataverseUrl
 $dvErrors=@($issues|Where-Object { $_.Area -eq 'Dataverse' -and $_.ResourceId -eq $id })
 if(-not $url){Add-Finding 'Dataverse' 'REVIEW' "$id has no Dataverse URL" 'Verify whether environment has a Dataverse database; do not infer absence from missing URL'}
 elseif($dvErrors.Count){Add-Finding 'Dataverse' 'BLOCKED' "$id : $($dvErrors[0].Finding) ; URL=$url" 'Confirm organization URL, database state and application user in Power Platform Admin Center'}
}
if(-not $connections.Count){Add-Finding 'Connections' 'BLOCKED' 'No connection records returned' 'Validate connectivity endpoint and delegated/app-only authorization; do not assume no connections'}
if(-not $apps.Count){Add-Finding 'App sharing' 'BLOCKED' 'No app permissions returned' 'Validate delegated admin permissions endpoint and principal parsing'}
elseif(@($apps|Where-Object {-not $_.PrincipalId}).Count){Add-Finding 'App sharing' 'REVIEW' 'Some app permission principals are blank' 'Inspect permission name, createdBy, principal type and response schema before mapping'}
if($flows.Count){Add-Finding 'Flow sharing' 'BLOCKED' 'Dataverse owners do not establish co-owners or run-only users' 'Use approved flow admin permissions endpoint with delegated admin access and reconcile flow IDs'}
else{Add-Finding 'Flow sharing' 'BLOCKED' 'No flow ownership data' 'Restore workflow collection and separately enumerate flow sharing'}
if($agents.Count -and @($agents|Where-Object {$_.AgentId -eq 'Unresolved'}).Count){Add-Finding 'Copilot relationships' 'BLOCKED' 'Some component-to-agent relationships unresolved' 'Read supported Dataverse botcomponent agent lookup/relationships; verify actual schema before joining'}
if(-not $gateways.Count){Add-Finding 'Gateway' 'BLOCKED' 'No gateway records returned' 'Validate supported gateway API, delegated permissions and resource ownership; correlate connection gateway IDs'}
if(-not $mapping.Count -or @($mapping|Where-Object {$_.MappingStatus -eq 'Unresolved' -or -not $_.DestinationObjectId}).Count){Add-Finding 'Identity mapping' 'BLOCKED' 'Source or destination identity mapping incomplete' 'Resolve users, groups, teams and application users separately; never guess destination IDs'}
$blocked=@($findings|Where-Object Status -eq 'BLOCKED').Count
$review=@($findings|Where-Object Status -eq 'REVIEW').Count
$pass=@($findings|Where-Object Status -eq 'PASS').Count
$total=$blocked+$review+$pass
$passPct=if($total){[math]::Round(100*$pass/$total,2)}else{0}
$blockedPct=if($total){[math]::Round(100*$blocked/$total,2)}else{0}
$decision=if($total -gt 0 -and $passPct -ge $MinimumPassPercent -and $blockedPct -le $MaximumBlockedPercent){'REVIEW REQUIRED - manual reconciliation still mandatory'}else{'NOT APPROVED - discovery gaps remain'}
$findings | Export-Csv -LiteralPath (Join-Path $OutputPath 'Gap_Audit.csv') -NoTypeInformation -Encoding utf8
[pscustomobject]@{InventoryRecords=$summary.InventoryRecords;OriginalBlockers=$summary.Blockers;GapChecks=$total;GapBlocked=$blocked;GapReview=$review;GapPass=$pass;GapPassPercent=$passPct;GapBlockedPercent=$blockedPct;Decision=$decision;Note='Checks are coverage gates, not a percentage of migrated assets.'} | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $OutputPath 'Gap_Audit_Summary.json') -Encoding utf8
Write-Host "Audit saved to $OutputPath : $decision"
