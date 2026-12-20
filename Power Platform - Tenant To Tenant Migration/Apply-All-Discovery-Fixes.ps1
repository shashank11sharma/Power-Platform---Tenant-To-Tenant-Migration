#Requires -Version 7.2
<#
.SYNOPSIS
Apply available safe Power Platform discovery code corrections in one run.
Does not grant API permissions, modify Dataverse users, or bypass 403/404 errors.
Run from folder containing this script, its three companion patch scripts, and the discovery script.
#>
[CmdletBinding(SupportsShouldProcess=$true)]
param([Parameter(Mandatory)][string]$ScriptPath)
$ErrorActionPreference='Stop'
$target=(Resolve-Path -LiteralPath $ScriptPath).Path
$folder=$PSScriptRoot
$original=[IO.File]::ReadAllText($target)
$backup="$target.pre-all-fixes-$(Get-Date -Format yyyyMMdd-HHmmss).bak"
if($PSCmdlet.ShouldProcess($target,'Apply supported discovery corrections')){
 [IO.File]::Copy($target,$backup)
 try {
  $text=[IO.File]::ReadAllText($target)
  if($text.Contains('# INVENTORY_PAGING_FIX_V2')){
   Write-Host 'Inventory pagination V2 already installed.'
  } else {
   if(-not $text.Contains('# INVENTORY_PAGING_FIX_V1')){
    & (Join-Path $folder 'Fix-InventoryPagination.ps1') -ScriptPath $target -Confirm:$false
   }
   & (Join-Path $folder 'Fix-InventoryPagination-V2.ps1') -ScriptPath $target -Confirm:$false
  }
  $text=[IO.File]::ReadAllText($target)
  if(-not $text.Contains('# DISCOVERY_REMEDIATION_V1')){
   & (Join-Path $folder 'Fix-DiscoveryRemaining.ps1') -ScriptPath $target -Confirm:$false
  } else {Write-Host 'Packaging and diagnostic remediation already installed.'}
  $tokens=$null;$errors=$null
  [void][System.Management.Automation.Language.Parser]::ParseFile($target,[ref]$tokens,[ref]$errors)
  if($errors.Count){throw "Parser error: $($errors[0].Message)"}
  Write-Host "Code patches applied. Original backup: $backup"
  Write-Warning 'HTTP 403/404 and unsupported collectors still require tenant-side authorization or API-specific implementation. No permissions changed.'
 } catch {
  [IO.File]::Copy($backup,$target,$true)
  throw "Patch failed and original restored: $($_.Exception.Message)"
 }
}
