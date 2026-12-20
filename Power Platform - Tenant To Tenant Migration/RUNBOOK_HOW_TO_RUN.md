# Runbook: Power Platform Hybrid Discovery with App Sharing Audit

## Scope and important limitation
This is a **read-only assessment baseline**, not a production-certified migration validator. It uses delegated sign-in for Power Platform Inventory and certificate-based application authentication for other API audiences. The sharing enhancement reports direct assignments, transitive Entra group membership, and **unmapped** destination identities. It does not create or update target sharing, validate effective app launch access, or discover destination identities automatically. No CoE Starter Kit or Admin Center CSV export is required.

## 1. Prepare a secure Windows runner
- Use PowerShell 7.2 or newer on Windows. Have network access to Microsoft Entra token endpoint, `api.powerplatform.com`, `graph.microsoft.com`, source Dataverse organization URLs, and `api.fabric.microsoft.com` where gateway inventory is used.
- Install `Az.Accounts` in the executing user's scope. Use a dedicated restricted output directory because flow definitions and identity metadata can be sensitive.
- Unzip the package and retain `Invoke-PowerPlatformDiscovery-Hybrid.ps1`, `TECHNICAL_IMPLEMENTATION_GUIDE.md`, and `environments.sample.csv` together.

```powershell
$PSVersionTable.PSVersion
Install-Module Az.Accounts -Scope CurrentUser -Repository PSGallery
Import-Module Az.Accounts
```

## 2. Configure identity and permissions
- Register an Entra ID application in the **source tenant**; upload an RSA public certificate and install the matching private-key certificate in `Cert:\CurrentUser\My` or `Cert:\LocalMachine\My` on the runner.
- Grant Microsoft Graph **application** permission `User.Read.All` for user resolution and `GroupMember.Read.All` for transitive group membership; `Directory.Read.All` may be required to retrieve complete member attributes. Grant tenant administrator consent. Limit permissions to approved scope where supported.
- Assign the service principal appropriate Power Platform API RBAC for app and connectivity reads, and create a Dataverse application user with the necessary read privileges in each in-scope Dataverse environment. Gateway/Fabric access is a separate authorization concern.
- The Inventory API requires a **delegated** authorized administrator session. `Connect-AzAccount` is interactive during session setup; do not assume this baseline supports fully unattended renewal of delegated authentication.
- API access/roles vary by tenant and API version. A 403 is a **BLOCKED discovery gap**, not evidence that the resource is absent.

## 3. Prepare the environment map
Create `environments.csv` with the columns shown below. Use actual environment IDs and the corresponding Dataverse organization URL, not the Power Platform admin portal URL. If an environment has no Dataverse database, leave its URL blank.

```csv
EnvironmentId,DataverseUrl
00000000-0000-0000-0000-000000000001,https://contoso.crm.dynamics.com
00000000-0000-0000-0000-000000000002,
```

The IDs and URL above are illustrative placeholders and must be replaced.

## 4. Establish the delegated session and verify certificate

```powershell
Connect-AzAccount -Tenant 'SOURCE-TENANT-GUID'
Get-AzContext
Get-ChildItem Cert:\CurrentUser\My | Select-Object Subject,Thumbprint,HasPrivateKey
```

Use the actual tenant GUID, application/client GUID, and installed certificate thumbprint. The certificate must have an accessible RSA private key. Never paste a private key into the script.

## 5. Run discovery
From the extracted package directory:

```powershell
.\Invoke-PowerPlatformDiscovery-Hybrid.ps1 `
  -TenantId 'SOURCE-TENANT-GUID' `
  -ClientId 'APP-REGISTRATION-CLIENT-GUID' `
  -CertificateThumbprint 'YOUR-CERTIFICATE-THUMBPRINT' `
  -EnvironmentMapCsv '.\environments.csv' `
  -OutputPath 'C:\PPDiscovery\Run01' `
  -MaxRetries 5 `
  -MinimumPassPercent 80 `
  -MaximumReviewPercent 20 `
  -MaximumBlockedPercent 0
```

`-EnvironmentMapCsv` is optional but recommended for Dataverse enrichment. Do not set a permissive blocked threshold to conceal missing evidence. This utility performs reads and writes local reports only.

## 6. Inspect sharing reports
- `App_Sharing_Details.csv`: one row per returned app permission assignment; columns include EnvironmentId, AppId, PrincipalId, PrincipalType, PrincipalEmail, Role, Scope, AssignmentType, Source.
- `App_Group_Members_Expanded.csv`: one row per returned transitive group member per app assignment; columns include EnvironmentId, AppId, GroupId, AppRole, MemberId, MemberType, DisplayName, UserPrincipalName, Email, Membership, ExpansionStatus. This is a membership expansion, **not** proof of effective app access.
- `App_Sharing_Migration_Readiness.csv`: one row per direct assignment with source and destination identity fields, status, finding, and required action. Destination IDs/UPNs are intentionally blank until mapped separately.
- `Action_Required_Blockers.csv`: API failures and incomplete coverage. `Discovery_Summary.json`: high-level counts and decision.

```powershell
Import-Csv 'C:\PPDiscovery\Run01\App_Sharing_Details.csv' | Select-Object -First 10
Import-Csv 'C:\PPDiscovery\Run01\App_Group_Members_Expanded.csv' | Select-Object -First 10
Import-Csv 'C:\PPDiscovery\Run01\App_Sharing_Migration_Readiness.csv' | Group-Object Status
Import-Csv 'C:\PPDiscovery\Run01\Action_Required_Blockers.csv' | Where-Object Severity -eq 'BLOCKED'
Get-Content 'C:\PPDiscovery\Run01\Discovery_Summary.json' -Raw
```

When a CSV has no records, the script may create a same-name `.empty.txt` instead. Inspect the blocker report before interpreting empty output. Check for direct permission rows on a known shared app, then verify group expansion against a known nested group in Microsoft Entra. A zero-row report is **not** proof of no sharing.

## 7. Validate and sign off
1. Confirm the number of inventoried apps against an independently approved tenant baseline.
2. For at least one directly shared app and one group-shared app, compare app permissions and group membership with authorized source administrators.
3. Check every 403/429/5xx and any group expansion blocker; rerun after fixing RBAC or API access.
4. Obtain a separate **destination tenant** identity inventory and fill destination mappings; this script does not do target matching automatically.
5. Validate target licensing, environment roles, Dataverse security, conditional access, and post-migration sharing recreation.
6. Do not approve production cutover from the threshold percentage alone. The script's readiness decision remains NOT APPROVED until reconciliation and migration validation are completed.

## Troubleshooting
| Symptom | Check |
|---|---|
| `Client certificate with private key not found` | Thumbprint, certificate store, private-key access, RSA certificate |
| Inventory API 401/403 | Delegated Az session, delegated Power Platform permission, correct tenant |
| App permissions 403 | Power Platform API RBAC, resource visibility, endpoint support |
| Graph group expansion 403 | `GroupMember.Read.All` admin consent, `Directory.Read.All` where needed |
| Missing member UPN/email | Non-user member type or insufficient Graph permissions |
| Dataverse 403 | Application user in that environment and security role |
| Empty CSV | Check corresponding `.empty.txt` and `Action_Required_Blockers.csv` |
| Group expanded but readiness REVIEW | Destination identity/group mapping and app re-sharing are not performed |

## Security and operating guidance
Protect CSVs as confidential identity and configuration data. Apply NTFS ACLs, encrypted storage, limited retention, and avoid emailing raw output. Run first in a non-production environment. The package has not been validated against the user's tenant; PowerShell syntax and live API behavior must be validated in the intended execution environment before operational reliance.
