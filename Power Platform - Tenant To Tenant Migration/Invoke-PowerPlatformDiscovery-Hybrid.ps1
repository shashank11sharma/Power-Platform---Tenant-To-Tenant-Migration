#Requires -Version 7.2
<#
.SYNOPSIS
Hybrid, read-only Power Platform migration discovery: delegated Inventory API + app-only enrichment.
.DESCRIPTION
Inventory API uses an existing delegated Az.Accounts login. Dataverse, Graph,
and Connectivity use a certificate-based service principal. No CoE or UI exports. Additional BAP/Flow
endpoints are opt-in templates only until confirmed for the tenant/cloud.
Requires a certificate with private key and an existing delegated Az.Accounts session.
This is a discovery baseline, not a guarantee of complete permission, gateway or agent coverage.
.EXAMPLE
.\Invoke-PowerPlatformDiscovery-AppOnly.ps1 -TenantId GUID -ClientId GUID -CertificateThumbprint THUMBPRINT -EnvironmentMapCsv .\environments.csv -OutputPath .\audit
Environment map CSV: EnvironmentId,DataverseUrl,EnvironmentType
#>
[CmdletBinding()]
param(
 [Parameter(Mandatory)][guid]$TenantId,
 [Parameter(Mandatory)][guid]$ClientId,
 [Parameter(Mandatory)][string]$CertificateThumbprint,
 [string]$EnvironmentMapCsv,
 [string]$OutputPath = (Join-Path (Get-Location).Path ('Audit-' + (Get-Date -Format yyyyMMdd-HHmmss))),
 [string]$PowerPlatformApiBase='https://api.powerplatform.com',
 [string]$GraphBase='https://graph.microsoft.com',
 [int]$MaxRetries=5,
 [int]$MinimumPassPercent=80,
 [int]$MaximumReviewPercent=20,
 [int]$MaximumBlockedPercent=0
)
Set-StrictMode -Off # Optional API fields differ by resource and version; missing fields are treated as unknown.
$ErrorActionPreference='Stop'
if($MinimumPassPercent -lt 0 -or $MinimumPassPercent -gt 100 -or $MaximumReviewPercent -lt 0 -or $MaximumReviewPercent -gt 100 -or $MaximumBlockedPercent -lt 0 -or $MaximumBlockedPercent -gt 100){throw 'Thresholds must be 0..100'}
if($EnvironmentMapCsv -and -not (Test-Path $EnvironmentMapCsv)){throw 'Environment map CSV not found.'}
$cert=Get-ChildItem Cert:\CurrentUser\My,Cert:\LocalMachine\My -ErrorAction SilentlyContinue | Where-Object Thumbprint -eq $CertificateThumbprint | Select-Object -First 1
if(-not $cert -or -not $cert.HasPrivateKey){throw 'Client certificate with private key not found.'}
New-Item -ItemType Directory -Force $OutputPath | Out-Null
$script:tokenCache=@{}
$script:issues=[System.Collections.Generic.List[object]]::new()
$script:master=[System.Collections.Generic.List[object]]::new()
$script:identities=[System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
function Issue($area,$severity,$resource,$detail,$action){$script:issues.Add([pscustomobject]@{Area=$area;Severity=$severity;ResourceId=$resource;Finding=$detail;ActionRequired=$action})}
function Token([string]$audience){
 $entry=$script:tokenCache[$audience];if($entry -and $entry.Expires -gt (Get-Date).AddMinutes(5)){return $entry.Value}
 $now=[DateTimeOffset]::UtcNow.ToUnixTimeSeconds();$header=@{alg='RS256';typ='JWT';x5t=[Convert]::ToBase64String($cert.GetCertHash()).TrimEnd('=').Replace('+','-').Replace('/','_')}
 $claims=@{aud="https://login.microsoftonline.com/$TenantId/oauth2/v2.0/token";iss="$ClientId";sub="$ClientId";jti=[guid]::NewGuid().ToString();nbf=$now;exp=($now+600)}
 function B64([byte[]]$bytes){[Convert]::ToBase64String($bytes).TrimEnd('=').Replace('+','-').Replace('/','_')}
 $h=B64 ([Text.Encoding]::UTF8.GetBytes(($header|ConvertTo-Json -Compress)))
 $c=B64 ([Text.Encoding]::UTF8.GetBytes(($claims|ConvertTo-Json -Compress)))
 $data=[Text.Encoding]::ASCII.GetBytes("$h.$c")
 $rsa=[System.Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPrivateKey($cert);if(-not $rsa){throw 'RSA private key required'}
 $sig=B64 ($rsa.SignData($data,[Security.Cryptography.HashAlgorithmName]::SHA256,[Security.Cryptography.RSASignaturePadding]::Pkcs1))
 $body=@{client_id="$ClientId";scope="$audience/.default";grant_type='client_credentials';client_assertion_type='urn:ietf:params:oauth:client-assertion-type:jwt-bearer';client_assertion="$h.$c.$sig"}
 $r=Invoke-RestMethod -Method Post -Uri "https://login.microsoftonline.com/$TenantId/oauth2/v2.0/token" -Body $body -ContentType 'application/x-www-form-urlencoded'
 $script:tokenCache[$audience]=@{Value=$r.access_token;Expires=(Get-Date).AddSeconds([int]$r.expires_in)}
 return $r.access_token
}
function Request([string]$method,[string]$url,[string]$audience,$body=$null){
 for($attempt=0;$attempt -le $MaxRetries;$attempt++){
  $headers=@{Authorization="Bearer $(Token $audience)";Accept='application/json'}
  try {
   $params=@{Method=$method;Uri=$url;Headers=$headers;ErrorAction='Stop'}
   if($null -ne $body){$params.Body=($body|ConvertTo-Json -Depth 30 -Compress);$params.ContentType='application/json'}
   return Invoke-RestMethod @params
  }catch{
   $code=0;$retryAfter=0
   if($_.Exception.Response){$code=[int]$_.Exception.Response.StatusCode; $ra=$_.Exception.Response.Headers.RetryAfter;if($ra -and $ra.Delta){$retryAfter=[int][math]::Ceiling($ra.Delta.TotalSeconds)}}
   if($code -eq 401 -and $attempt -eq 0){$script:tokenCache.Remove($audience);continue}
   if(($code -eq 429 -or $code -ge 500) -and $attempt -lt $MaxRetries){Start-Sleep -Seconds ([math]::Min(90,[math]::Max($retryAfter,([math]::Pow(2,$attempt)+ (Get-Random -Minimum 0 -Maximum 3)))));continue}
   throw
  }
 }
}
function Pages([string]$url,[string]$audience){
 $all=[System.Collections.Generic.List[object]]::new();$seen=[System.Collections.Generic.HashSet[string]]::new()
 while($url){if(-not $seen.Add($url)){throw 'Pagination cycle detected'}
  $r=Request 'GET' $url $audience
  foreach($x in @($r.value)) {if($null -ne $x){$all.Add($x)}}
  $next=$r.PSObject.Properties['@odata.nextLink'];$url=if($next){[string]$next.Value}else{$null}
 }
 return $all.ToArray()
}
function Export($name,$rows){
 $rows=@($rows);$path=Join-Path $OutputPath "$name.csv"
 if($rows.Count){$rows|Export-Csv -NoTypeInformation -Encoding utf8 $path}else{'No records; see blockers and coverage.'|Set-Content (Join-Path $OutputPath "$name.empty.txt")}
}
function Add-Identity($id){if($id -and "$id" -match '^[0-9a-fA-F-]{36}$'){[void]$script:identities.Add("$id")}}
# Delegated Inventory API token from an existing Az.Accounts user context.
# Connect-AzAccount must have been completed with Power Platform API delegated permissions.
function DelegatedToken {
 if(-not (Get-Command Get-AzAccessToken -ErrorAction SilentlyContinue)){throw 'Install Az.Accounts and Connect-AzAccount with delegated Power Platform API access.'}
 $t=Get-AzAccessToken -ResourceUrl $PowerPlatformApiBase
 if($t.Token -is [securestring]){return [System.Net.NetworkCredential]::new('', $t.Token).Password}
 return [string]$t.Token
}
# INVENTORY_PAGING_FIX_V2
function InventoryPages {
    $all=[System.Collections.Generic.List[object]]::new()
    $seenTokens=[System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $seenRows=[System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $diagnostics=[System.Collections.Generic.List[object]]::new()
    $url="$($PowerPlatformApiBase.TrimEnd('/'))/resourcequery/resources/query?api-version=2024-10-01"
    $offset=0
    $skipToken=$null
    $pageSize=1000
    $maxPages=500
    $completed=$false
    $previousOffset=0
    try {
        for($pageNumber=1;$pageNumber -le $maxPages;$pageNumber++) {
            $options=@{Top=$pageSize}
            if(-not [string]::IsNullOrWhiteSpace($skipToken)) {
                # ARG skip tokens and numeric offsets must not be mixed.
                $options.SkipToken=$skipToken
            } else {
                $options.Skip=$offset
            }
            $body=@{TableName='PowerPlatformResources';Clauses=@();Options=$options} | ConvertTo-Json -Depth 12 -Compress
            $response=$null
            for($attempt=0;$attempt -le $MaxRetries;$attempt++) {
                try {
                    $token=DelegatedToken
                    $response=Invoke-RestMethod -Method Post -Uri $url -Headers @{Authorization="Bearer $token";Accept='application/json'} -ContentType 'application/json' -Body $body -ErrorAction Stop
                    break
                } catch {
                    $code=0;$retryAfter=0
                    if($_.Exception.Response) {
                        $code=[int]$_.Exception.Response.StatusCode
                        $ra=$_.Exception.Response.Headers.RetryAfter
                        if($ra -and $ra.Delta){$retryAfter=[int][math]::Ceiling($ra.Delta.TotalSeconds)}
                    }
                    if(($code -eq 429 -or $code -ge 500) -and $attempt -lt $MaxRetries) {
                        Start-Sleep -Seconds ([int][math]::Min(90,[math]::Max($retryAfter,[math]::Pow(2,$attempt)+1)))
                        continue
                    }
                    throw "Inventory API HTTP $code on page $pageNumber (offset $offset): $($_.Exception.Message)"
                }
            }
            if($null -eq $response -or $null -eq $response.PSObject.Properties['data']) {
                throw "Inventory page $pageNumber missing documented data property."
            }
            $rows=@($response.data | Where-Object { $null -ne $_ })
            $added=0
            foreach($row in $rows) {
                $key=[string]$row.id
                if(-not $key){$key="$($row.type)|$($row.name)|$($row.environmentId)"}
                if($seenRows.Add($key)){$all.Add($row);$added++}
            }
            $next=[string]$response.skipToken
            $reportedTotal=0
            [void][int]::TryParse([string]$response.totalRecords,[ref]$reportedTotal)
            $truncated=([string]$response.resultTruncated -match '^(1|true)$')
            $diagnostics.Add([pscustomobject]@{Page=$pageNumber;Offset=$offset;Returned=$rows.Count;NewUnique=$added;TotalUnique=$all.Count;Truncated=$truncated;HasSkipToken=(-not [string]::IsNullOrWhiteSpace($next));ReportedTotal=$response.totalRecords})
            Write-Host "Inventory page $pageNumber : $($rows.Count) returned, $($all.Count) unique total; truncated=$truncated"
            if($reportedTotal -gt 0 -and $all.Count -ge $reportedTotal){$completed=$true;break}
            if(-not [string]::IsNullOrWhiteSpace($next)) {
                if(-not $seenTokens.Add($next)){throw "Inventory repeated skipToken on page $pageNumber; stopped safely."}
                $skipToken=$next
                continue
            }
            if(-not $truncated){$completed=$true;break}
            if($rows.Count -eq 0){throw "Inventory response truncated but page $pageNumber has no records or skipToken."}
            # Offset pagination is fallback ONLY when API provides no skipToken.
            $skipToken=$null
            $offset = $all.Count
            if($offset -le $previousOffset){throw 'Inventory offset made no forward progress.'}
            $previousOffset=$offset
        }
        if(-not $completed){throw "Inventory reached maximum $maxPages pages without a terminal page."}
        return $all.ToArray()
    } finally {
        # No bearer tokens, response payloads, or skipToken values are written.
        $diagnostics | Export-Csv -LiteralPath (Join-Path $OutputPath 'Inventory_Pagination_Diagnostics.csv') -NoTypeInformation -Encoding utf8
    }
}
$inventory=@()
try{$inventory=@(InventoryPages)}catch{Issue 'Inventory API' 'BLOCKED' 'tenant' $_.Exception.Message 'Verify delegated Power Platform API scope, RBAC and sign-in session'}
$inventory | ConvertTo-Json -Depth 35 | Set-Content -Encoding utf8 (Join-Path $OutputPath 'Inventory_Raw.json')
$envs=if($EnvironmentMapCsv){@(Import-Csv $EnvironmentMapCsv)}else{@()}
$known=@{};foreach($e in $envs){$known[$e.EnvironmentId.ToLowerInvariant()]=$true}
foreach($item in $inventory){
 $type=[string]$item.type;$eid=[string]$item.properties.environmentId
 if($type -match 'environments$'){$eid=[string]$item.name}
 if($eid -and -not $known.ContainsKey($eid.ToLowerInvariant())){
  $envs+= [pscustomobject]@{EnvironmentId=$eid;EnvironmentType=$(if($type -match 'environments$'){$item.properties.environmentType}else{'Unknown'});DataverseUrl=''}
  $known[$eid.ToLowerInvariant()]=$true
 }
}

$solutionRows=[System.Collections.Generic.List[object]]::new();$componentRows=[System.Collections.Generic.List[object]]::new();$connectionRows=[System.Collections.Generic.List[object]]::new();$permissionRows=[System.Collections.Generic.List[object]]::new()
if(-not $inventory.Count){Issue 'Inventory coverage' 'BLOCKED' 'tenant' 'Inventory API returned no assets or was inaccessible' 'Verify delegated session, permissions and tenant scope'}
foreach($env in $envs){
 $eid=$env.EnvironmentId;$etype=$env.EnvironmentType;$dv=([string]$env.DataverseUrl).TrimEnd('/')
 if($etype -match '^(Default|Developer|Trial|Teams)$'){Issue 'Environment eligibility' 'REVIEW' $eid "Environment type $etype; native move eligibility requires confirmation" 'Plan alternative packaging and target environment provisioning'}
 if($dv){
  try{
   $uri="$dv/api/data/v9.2/solutions?`$select=solutionid,uniquename,friendlyname,ismanaged,version"
   $sols=Pages $uri $dv
   foreach($x in $sols){$solutionRows.Add([pscustomobject]@{EnvironmentId=$eid;SolutionId=$x.solutionid;UniqueName=$x.uniquename;FriendlyName=$x.friendlyname;IsManaged=$x.ismanaged;Version=$x.version})}
   $uri="$dv/api/data/v9.2/solutioncomponents?`$select=objectid,componenttype,_solutionid_value&`$filter=componenttype eq 29 or componenttype eq 300"
   foreach($x in (Pages $uri $dv)){$componentRows.Add([pscustomobject]@{EnvironmentId=$eid;ObjectId=$x.objectid;ComponentType=$x.componenttype;SolutionId=$x._solutionid_value})}
  }catch{Issue 'Dataverse' 'BLOCKED' $eid $_.Exception.Message 'Verify Dataverse application user, security role, and organization URL'}
 }else{Issue 'Dataverse' 'REVIEW' $eid 'No Dataverse URL; solution membership unavailable' 'Mark packaging unknown, not orphan'}
 try{
  $url="$PowerPlatformApiBase/connectivity/environments/$eid/connections?api-version=2024-10-01"
  $r=Request 'GET' $url $PowerPlatformApiBase
  foreach($x in @($r.value)){$connectionRows.Add([pscustomobject]@{EnvironmentId=$eid;ConnectionId=$x.name;Connector=$x.properties.displayName;IsCustomApi=$x.properties.isCustomApi;Tier=$x.properties.tier;RequiresReauth='Yes - verify destination';GatewayStatus='Unknown - connection API does not establish gateway usage'})}
 }catch{Issue 'Connectivity' 'REVIEW' $eid $_.Exception.Message 'Verify Power Platform API RBAC and endpoint support'}
}
# DISCOVERY_REMEDIATION_V1
$script:packagingUnverified=0
# Correlate inventory assets with solution components; do not claim unverified packaging as orphan.
$solutionIndex=@{};foreach($s in $solutionRows){$solutionIndex["$($s.EnvironmentId)|$($s.SolutionId)"]=$s}
foreach($c in $componentRows){
 $sol=$solutionIndex["$($c.EnvironmentId)|$($c.SolutionId)"]
 $script:master.Add([pscustomobject]@{EnvironmentId=$c.EnvironmentId;AssetId=$c.ObjectId;AssetType=$(if($c.ComponentType -eq 29){'Workflow component'}elseif($c.ComponentType -eq 300){'Canvas app component'}else{'Other'});SolutionName=$(if($sol){$sol.UniqueName}else{''});IsManaged=$(if($sol){$sol.IsManaged}else{''});PackagingStatus='Component observed - full inventory comparison unavailable';OwnerId='';ConnectionDependency='Unknown';GatewayDependency='Unknown';IdentityMappingStatus='Not assessed';Readiness='REVIEW'})
}
$membership=@{};foreach($c in $componentRows){$membership["$($c.EnvironmentId.ToLowerInvariant())|$($c.ObjectId.ToLowerInvariant())"]=$true}
foreach($asset in $inventory){
 $typ=[string]$asset.type
 if($typ -match 'environments$'){continue}
 $eid=[string]$asset.properties.environmentId;if(-not $eid){$eid=[string]$asset.environmentId}
 $id=[string]$asset.name
 if(-not $id){$id=[string]$asset.id}
 $owner=[string]$asset.properties.ownerId
 $creator=[string]$asset.properties.createdBy
 Add-Identity $owner;Add-Identity $creator
 $pack=if($eid -and $id -and $membership.ContainsKey("$($eid.ToLowerInvariant())|$($id.ToLowerInvariant())")){'Solution component observed'}else{'UNVERIFIED - not matched; check IDs and solution type'}
 $script:master.Add([pscustomobject]@{EnvironmentId=$eid;AssetId=$id;AssetType=$typ;SolutionName='';IsManaged='';PackagingStatus=$pack;OwnerId=$owner;ConnectionDependency='Unknown';GatewayDependency='Unknown';IdentityMappingStatus='Pending Graph';Readiness='REVIEW'})
 if($pack -like 'UNVERIFIED*' -and $typ -match 'powerapps/(canvasapps|modeldrivenapps)|powerautomate/flows'){$script:packagingUnverified++}
}
if($script:packagingUnverified -gt 0){Issue 'Packaging coverage' 'REVIEW' 'tenant' ($script:packagingUnverified.ToString() + ' app/flow assets not correlated to solution components; not classified as orphan') 'Reconcile Dataverse access and component type mappings'}
# Four additional collectors: permissions, flow definitions, gateways, Copilot components.
# Each collector fails visibly and never treats inaccessible data as empty.
$appPermissions=[System.Collections.Generic.List[object]]::new()
$flowPermissions=[System.Collections.Generic.List[object]]::new()
$flowFindings=[System.Collections.Generic.List[object]]::new()
$gateways=[System.Collections.Generic.List[object]]::new()
$agentComponents=[System.Collections.Generic.List[object]]::new()
$agentDependencies=[System.Collections.Generic.List[object]]::new()
function Inspect-Text([string]$environment,[string]$asset,[string]$kind,[string]$text){
 if(-not $text){return}
 $rules=@{
  'HTTP_TRIGGER'='"type"\s*:\s*"Request"'
  'SHAREPOINT_URL'='https://[a-z0-9.-]+\.sharepoint\.(com|us)(/[^"\s\\]*)?'
  'ENVIRONMENT_URL'='https://[a-z0-9.-]+\.(crm[0-9]*\.dynamics\.com|environment\.api\.powerplatform\.com)'
  'TENANT_GUID'='(?i)(tenantId|tenant_id|directoryId)[^a-f0-9]{0,30}[a-f0-9]{8}-[a-f0-9-]{27,36}'
  'GATEWAY_REFERENCE'='(?i)(gatewayId|gatewayName|onPremisesGateway|gatewayClusterId)'
  'CONNECTION_REFERENCE'='(?i)(connectionReferences|shared_sharepointonline|shared_sql|shared_approvals)'
 }
 foreach($rule in $rules.GetEnumerator()){
  $matches=[regex]::Matches($text,$rule.Value)
  if($matches.Count){
   $flowFindings.Add([pscustomobject]@{EnvironmentId=$environment;AssetId=$asset;AssetKind=$kind;Finding=$rule.Key;Occurrences=$matches.Count;Evidence='Matched in accessible definition; raw value suppressed';Action='Inspect and remap in destination'})
  }
 }
}
# App permissions via documented Power Platform API.
foreach($asset in $inventory){
 $typ=[string]$asset.type
 if($typ -notmatch 'powerapps/(canvasapps|modeldrivenapps)'){continue}
 $eid=[string]$asset.properties.environmentId;if(-not $eid){$eid=[string]$asset.environmentId};$id=[string]$asset.name
 if(-not $eid -or -not $id){continue}
 try{
  $uri="$PowerPlatformApiBase/powerapps/environments/$eid/apps/$id/permissions?api-version=2024-10-01"
    # App permission reads use the existing delegated administrator session.
  # Inventory and app sharing are read-only; no changes to app permissions.
  $delegatedAccessToken=DelegatedToken
  $result=Invoke-RestMethod -Method GET -Uri $uri -Headers @{Authorization="Bearer $delegatedAccessToken";Accept='application/json'} -ErrorAction Stop
  foreach($perm in @($result.value)){
   $pr=$perm.properties.principal;Add-Identity $pr.id
   $appPermissions.Add([pscustomobject]@{EnvironmentId=$eid;AppId=$id;PrincipalId=$pr.id;PrincipalType=$pr.type;PrincipalEmail=$pr.email;Role=$perm.properties.roleName;Scope=$perm.properties.scope;Source='Power Platform App Permissions API (delegated)'})
  }
 }catch {
    $statusCode = 0

    if ($_.Exception.Response) {
        $statusCode = [int]$_.Exception.Response.StatusCode
    }

    $errorBody = [string]$_.ErrorDetails.Message

    if (
        $statusCode -eq 409 -and
        $errorBody -match 'NoPermissionsForEmbeddedApplications'
    ) {
        Issue 'App permissions' 'REVIEW' "$eid/$id" `
            'Embedded SharePoint form app: permissions API does not expose sharing' `
            'Assess SharePoint list/form access and associated site permissions separately'
    }
    else {
        Issue 'App permissions' 'BLOCKED' "$eid/$id" `
            "HTTP $statusCode : $($_.Exception.Message)" `
            'Investigate application-specific API authorization and supported app type'
    }
}
}
# Dataverse solution-aware flow definitions and ownership, with no secret values exported.
foreach($env in $envs){
 $eid=[string]$env.EnvironmentId;$dv=([string]$env.DataverseUrl).TrimEnd('/')
 if(-not $dv){Issue 'Flow and Copilot detail' 'REVIEW' $eid 'No Dataverse organization URL' 'Provide DataverseUrl in environment map';continue}
 try{
  $uri="$dv/api/data/v9.2/workflows?`$select=workflowid,name,category,_ownerid_value,clientdata,description,createdon,modifiedon"
  foreach($flow in (Pages $uri $dv)){
   Add-Identity $flow._ownerid_value
   $flowPermissions.Add([pscustomobject]@{EnvironmentId=$eid;FlowId=$flow.workflowid;PrincipalId=$flow._ownerid_value;Role='Owner (Dataverse record)';Scope='Solution-aware workflow only';OtherSharing='Not established - validate shared principals/run-only users'})
   Inspect-Text $eid $flow.workflowid 'Workflow' ([string]$flow.clientdata)
  }
 }catch{Issue 'Flow definitions' 'BLOCKED' $eid $_.Exception.Message 'Check workflow table privileges, field access and API schema'}
 try{
  $uri="$dv/api/data/v9.2/bots?`$select=botid,name,description,authenticationmode,configuration"
  $bots=@(Pages $uri $dv)
  foreach($bot in $bots){$agentDependencies.Add([pscustomobject]@{EnvironmentId=$eid;AgentId=$bot.botid;ComponentId='';ComponentType='Agent';Name=$bot.name;DependencyKind='Agent configuration';RequiresValidation='Authentication, channels, publication and runtime'})}
 }catch{Issue 'Copilot bots' 'REVIEW' $eid $_.Exception.Message 'Check bot table access and available attributes'}
 try{
  $uri="$dv/api/data/v9.2/botcomponents?`$select=botcomponentid,name,componenttype,category,dependencies,content,description"
  foreach($c in (Pages $uri $dv)){
   $kind=switch([int]$c.componenttype){0{'Topic'}1{'Skill'}2{'Variable'}3{'Entity'}5{'Trigger'}9{'Topic V2'}14{'Attachment'}16{'Knowledge source'}17{'External trigger'}18{'Copilot settings'}default{'Other component'}}
   $agentComponents.Add([pscustomobject]@{EnvironmentId=$eid;ComponentId=$c.botcomponentid;Name=$c.name;ComponentType=$c.componenttype;Kind=$kind;Category=$c.category;DependenciesPresent=[bool]$c.dependencies;ContentPresent=[bool]$c.content})
   $agentDependencies.Add([pscustomobject]@{EnvironmentId=$eid;AgentId='Unresolved';ComponentId=$c.botcomponentid;ComponentType=$kind;Name=$c.name;DependencyKind='Dataverse component';RequiresValidation='Link to agent; verify knowledge/tools/flows/channels in Copilot Studio'})
   Inspect-Text $eid $c.botcomponentid 'Copilot component' ([string]$c.content + ' ' + [string]$c.dependencies)
  }
 }catch{Issue 'Copilot components' 'BLOCKED' $eid $_.Exception.Message 'Verify botcomponents read permissions and supported fields'}
}
# Gateway catalog from Fabric API; this is not proof of every Power Automate gateway binding.
try{
 $fabric='https://api.fabric.microsoft.com';$url="$fabric/v1/gateways"
 $seen=[System.Collections.Generic.HashSet[string]]::new()
 while($url){if(-not $seen.Add($url)){throw 'Gateway pagination loop'}
  $res=Request 'GET' $url $fabric
  foreach($g in @($res.value)){$gateways.Add([pscustomobject]@{GatewayId=$g.id;Name=$g.displayName;Type=$g.type;Version=$g.version;BindingStatus='Not proven; correlate gatewayId from connection metadata'})}
  $url=if($res.continuationToken){"$fabric/v1/gateways?continuationToken=$([uri]::EscapeDataString([string]$res.continuationToken))"}else{$null}
 }
}catch{Issue 'Gateway catalog' 'REVIEW' 'tenant' $_.Exception.Message 'Grant Fabric gateway access or use separate approved gateway collector'}
Export 'App_Permissions' $appPermissions.ToArray()
Export 'Flow_Permissions_Partial' $flowPermissions.ToArray()
Export 'Flow_Definition_Findings' $flowFindings.ToArray()
Export 'Gateway_Catalog' $gateways.ToArray()
Export 'Copilot_Components' $agentComponents.ToArray()
Export 'Copilot_Dependencies_Partial' $agentDependencies.ToArray()
if($flowPermissions.Count){Issue 'Flow permissions completeness' 'REVIEW' 'tenant' 'Dataverse owner only; co-owner and run-only sharing not fully reconciled' 'Add validated admin Flow permissions endpoint for non-solution flows and sharing'}
if($agentComponents.Count){Issue 'Copilot completeness' 'REVIEW' 'tenant' 'Dataverse components inventoried; agent/component links and channel secrets not guaranteed' 'Validate agent bindings, knowledge and tools'}
# Graph batch resolves IDs gathered from source data. No guessed identity mappings.
$mapping=[System.Collections.Generic.List[object]]::new()
$ids=@($script:identities)
for($i=0;$i -lt $ids.Count;$i+=20){
 $chunk=@($ids | Select-Object -Skip $i -First 20)
 $requests=@(for($j=0;$j -lt $chunk.Count;$j++){@{id="$j";method='GET';url="/users/$($chunk[$j])?`$select=id,userPrincipalName,mail,displayName,accountEnabled"}})
 try{$res=Request 'POST' "$GraphBase/v1.0/`$batch" $GraphBase @{requests=$requests}
  foreach($r in $res.responses){$id=$chunk[[int]$r.id];$b=$r.body;$mapping.Add([pscustomobject]@{SourceObjectId=$id;SourceUPN=$b.userPrincipalName;SourceEmail=$b.mail;DisplayName=$b.displayName;SourceAccountEnabled=$b.accountEnabled;DestinationObjectId='';DestinationUPN='';MappingStatus=$(if($r.status -eq 200){'Needs target mapping'}else{'Unresolved'});GraphStatus=$r.status})}
 }catch{Issue 'Graph' 'REVIEW' 'batch' $_.Exception.Message 'Check User.Read.All application permission and admin consent'}
}
# Sharing audit: direct assignments, transitive group members, and destination reconciliation.
# Graph transitiveMembers returns effective directory membership, not app authorization guarantees.
$sharing=[System.Collections.Generic.List[object]]::new()
$expanded=[System.Collections.Generic.List[object]]::new()
$readiness=[System.Collections.Generic.List[object]]::new()
$mappingIndex=@{}
foreach($m in $mapping){$mappingIndex[[string]$m.SourceObjectId]=$m}
$groupCache=@{}
foreach($p in $appPermissions){
 $principalId=[string]$p.PrincipalId
 $principalKind=[string]$p.PrincipalType
 $sharing.Add([pscustomobject]@{EnvironmentId=$p.EnvironmentId;AppId=$p.AppId;PrincipalId=$principalId;PrincipalType=$principalKind;PrincipalEmail=$p.PrincipalEmail;Role=$p.Role;Scope=$p.Scope;AssignmentType='Direct';Source=$p.Source})
 $isGroup=($principalKind -match '(?i)group')
 $resolution='Unresolved';$sourceUPN='';$destinationUPN='';$destinationId=''
 if($mappingIndex.ContainsKey($principalId)){
  $m=$mappingIndex[$principalId];$sourceUPN=[string]$m.SourceUPN;$destinationUPN=[string]$m.DestinationUPN;$destinationId=[string]$m.DestinationObjectId
  if($m.GraphStatus -eq 200){$resolution='Source resolved; destination mapping required'}
 }
 if($isGroup){
  if(-not $groupCache.ContainsKey($principalId)){
   try{
    $members=[System.Collections.Generic.List[object]]::new()
    $next="$GraphBase/v1.0/groups/$principalId/transitiveMembers?`$select=id,displayName,userPrincipalName,mail&`$top=999"
    $seen=[System.Collections.Generic.HashSet[string]]::new()
    while($next){
     if(-not $seen.Add($next)){throw 'Repeated Graph nextLink'}
     $page=Request 'GET' $next $GraphBase
     foreach($member in @($page.value)){$members.Add($member)}
     $next=[string]$page.'@odata.nextLink'
    }
    $groupCache[$principalId]=@{Members=@($members.ToArray());Status='Complete'}
   }catch{
    $groupCache[$principalId]=@{Members=@();Status='Blocked'}
    Issue 'App group expansion' 'BLOCKED' $principalId $_.Exception.Message 'Grant Graph GroupMember.Read.All and Directory.Read.All as required, with admin consent; validate group visibility'
   }
  }
  foreach($member in $groupCache[$principalId].Members){
   $otype=[string]$member.'@odata.type'
   $expanded.Add([pscustomobject]@{EnvironmentId=$p.EnvironmentId;AppId=$p.AppId;GroupId=$principalId;AppRole=$p.Role;MemberId=$member.id;MemberType=$otype;DisplayName=$member.displayName;UserPrincipalName=$member.userPrincipalName;Email=$member.mail;Membership='Transitive';ExpansionStatus=$groupCache[$principalId].Status})
  }
  $resolution=if($groupCache[$principalId].Status -eq 'Complete'){'Group expanded; destination group mapping required'}else{'BLOCKED: group membership unavailable'}
 }
 $status=if($resolution -like 'BLOCKED*'){'BLOCKED'}elseif($destinationId -or $destinationUPN){'REVIEW'}else{'REVIEW'}
 $readiness.Add([pscustomobject]@{EnvironmentId=$p.EnvironmentId;AppId=$p.AppId;PrincipalId=$principalId;PrincipalType=$principalKind;Role=$p.Role;SourceUPN=$sourceUPN;DestinationObjectId=$destinationId;DestinationUPN=$destinationUPN;Status=$status;Finding=$resolution;ActionRequired='Map destination principal; verify target app role and group membership; recreate sharing after migration'})
}
Export 'App_Sharing_Details' $sharing.ToArray()
Export 'App_Group_Members_Expanded' $expanded.ToArray()
Export 'App_Sharing_Migration_Readiness' $readiness.ToArray()
if($appPermissions.Count -eq 0){Issue 'App sharing coverage' 'BLOCKED' 'tenant' 'No app permissions returned' 'Verify asset inventory and permission API access'}
Export 'Migration_Master_Inventory' $script:master.ToArray()
Export 'Solution_Packaging' $solutionRows.ToArray()
Export 'Solution_Components' $componentRows.ToArray()
Export 'Connections' $connectionRows.ToArray()
Export 'Permissions' $permissionRows.ToArray()
Export 'UserMapping_Template' $mapping.ToArray()
Export 'Action_Required_Blockers' $script:issues.ToArray()
$checks=@($script:issues);$blocked=@($checks|Where-Object Severity -eq 'BLOCKED').Count;$review=@($checks|Where-Object Severity -eq 'REVIEW').Count
$pass=0;$total=$checks.Count;$passPct=0;$reviewPct=if($total){100*$review/$total}else{0};$blockedPct=if($total){100*$blocked/$total}else{0}
$thresholdsMet=($passPct -ge $MinimumPassPercent -and $reviewPct -le $MaximumReviewPercent -and $blockedPct -le $MaximumBlockedPercent)
$summary=[ordered]@{AppPermissionRecords=$appPermissions.Count;FlowOwnerRecords=$flowPermissions.Count;FlowIndicators=$flowFindings.Count;GatewayRecords=$gateways.Count;CopilotComponentRecords=$agentComponents.Count;InventoryRecords=$inventory.Count;Mode='Hybrid delegated inventory and app-only enrichment; no UI or CoE';InventoryCompleteness=$(if($inventory.Count){'Inventory queried; coverage must be reconciled'}else{'BLOCKED'});Environments=$envs.Count;Solutions=$solutionRows.Count;Components=$componentRows.Count;Connections=$connectionRows.Count;Permissions=$permissionRows.Count;Blockers=$blocked;Reviews=$review;Pass=$pass;ThresholdsMet=$thresholdsMet;Decision='NOT APPROVED - inventory completeness and manual validation outstanding';Utc=(Get-Date).ToUniversalTime().ToString('o')}
$summary|ConvertTo-Json -Depth 6|Set-Content -Encoding utf8 (Join-Path $OutputPath 'Discovery_Summary.json')
Write-Host "Hybrid discovery finished. Outputs: $OutputPath. Review blockers before approving migration."
