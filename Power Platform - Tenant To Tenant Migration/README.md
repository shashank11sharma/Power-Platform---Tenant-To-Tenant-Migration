# Power Platform Tenant-to-Tenant Discovery

A Windows PowerShell toolkit for read-only discovery of Power Platform assets and selected migration dependencies. It gathers evidence and reports access or coverage gaps; it does not migrate assets, recreate sharing, or approve a cutover.

## Documentation

- [Technical implementation guide](./TECHNICAL_IMPLEMENTATION_GUIDE.md) — architecture, collector coverage, limitations, and production-readiness gaps.
- [Runbook](./RUNBOOK_HOW_TO_RUN.md) — detailed permissions, execution, report review, troubleshooting, and sign-off steps.
- [App-sharing audit notes](./APP_SHARING_ENHANCEMENT.md) — group expansion and destination-mapping limitations.

## Technical design

The main entry point, `Invoke-PowerPlatformDiscovery-Hybrid.ps1`, combines delegated and application authentication:

| Data source | Authentication | Collected evidence |
|---|---|---|
| Power Platform Inventory | Delegated administrator session from `Az.Accounts` | Tenant resource inventory and pagination diagnostics |
| Power Platform app permissions | Delegated administrator session | App assignments and sharing details |
| Power Platform connectivity | Certificate-based application authentication | Connection metadata |
| Dataverse | Certificate-based application authentication per organization URL | Solutions, solution components, workflows, and Copilot-related records |
| Microsoft Graph | Certificate-based application authentication | Source identity resolution and transitive group membership |
| Microsoft Fabric | Certificate-based application authentication | Accessible gateway catalog; not proof of connection bindings |

The collectors write local reports and record failures as blockers or review items rather than treating inaccessible data as absent. Flow ownership is partial, gateway bindings are not established, and Copilot component-to-agent relationships may remain unresolved. The assessment is a discovery baseline, not a complete migration-readiness certification.

## Prerequisites

- Windows PowerShell 7.2 or newer.
- `Az.Accounts` installed for the executing user:

  ```powershell
  Install-Module Az.Accounts -Scope CurrentUser -Repository PSGallery
  Import-Module Az.Accounts
  ```

- An authorized source-tenant delegated administrator session for the Inventory and app-permissions APIs.
- An Entra application registration with an RSA certificate. Register its public certificate and install the matching private-key certificate in `Cert:\CurrentUser\My` or `Cert:\LocalMachine\My`.
- Appropriate Power Platform API RBAC, Dataverse application-user read access, and Microsoft Graph application permissions with administrator consent. Group expansion needs `GroupMember.Read.All`; `Directory.Read.All` may be needed for complete member attributes. Fabric gateway visibility requires separate access.
- Network access to the Entra token endpoint, Power Platform API, Microsoft Graph, each Dataverse organization, and Fabric where gateway inventory is required.

Use least privilege and protect the certificate private key. Never put tokens, private keys, or real tenant configuration in source-controlled files.

## Quick start

Run these commands from this project directory.

1. Export the environments visible to your signed-in Power Platform administrator. Install the administration module if needed, then run the export script from this project directory:

   ```powershell
   Install-Module Microsoft.PowerApps.Administration.PowerShell -Scope CurrentUser
   Import-Module Microsoft.PowerApps.Administration.PowerShell
   .\Export-PowerPlatformEnvironmentMap.ps1 -Login
   ```

   `-Login` prompts for Power Platform admin sign-in. If already signed in, omit it. By default, the script writes `environments.csv` and `environment-discovery-audit.csv` in the current directory. Use `-OutputCsv` and `-AuditCsv` to choose different paths. The map contains environment IDs and discovered Dataverse URLs; URLs that cannot be discovered are left blank. Review the audit CSV for environments that need follow-up.

   If you cannot use the export script, copy `environments.sample.csv` to `environments.csv` and enter the values manually:

   ```csv
   EnvironmentId,DataverseUrl,EnvironmentType
   <ENVIRONMENT-GUID>,https://<organization>.crm.dynamics.com,<TYPE>
   ```

   The environment map is optional, but Dataverse enrichment and workflow/Copilot detail will be incomplete without valid organization URLs. CSV files are ignored by Git except for `environments.sample.csv`.

2. Sign in to the source tenant with the authorized delegated administrator:

   ```powershell
   Connect-AzAccount -Tenant '<SOURCE-TENANT-GUID>'
   Get-AzContext
   ```

3. Run discovery. Replace every placeholder with the approved tenant, app, and certificate details:

   ```powershell
   .\Invoke-PowerPlatformDiscovery-Hybrid.ps1 `
     -TenantId '<SOURCE-TENANT-GUID>' `
     -ClientId '<APP-REGISTRATION-CLIENT-GUID>' `
     -CertificateThumbprint '<CERTIFICATE-THUMBPRINT>' `
     -EnvironmentMapCsv '.\environments.csv' `
     -OutputPath 'C:\PPDiscovery\Run01' `
     -MaxRetries 5 `
     -MinimumPassPercent 80 `
     -MaximumReviewPercent 20 `
     -MaximumBlockedPercent 0
   ```

   `-EnvironmentMapCsv` is optional. The certificate must be available in the current user's or local machine's certificate store and have an accessible RSA private key. The delegated session may require interactive renewal.

4. Review `Action_Required_Blockers.csv` and `Discovery_Summary.json` first. Then reconcile inventory counts and representative app, group, flow, Dataverse, and Copilot findings with authorized tenant administrators.

## PowerShell scripts in this folder

All scripts require Windows PowerShell 7.2 or newer. Run them from this project directory unless you provide explicit paths.

| Script | Purpose and use |
|---|---|
| [Export-PowerPlatformEnvironmentMap.ps1](./Export-PowerPlatformEnvironmentMap.ps1) | Exports environments visible to the signed-in Power Platform administrator. See Quick start; `-Login` prompts for sign-in. Writes `environments.csv` and `environment-discovery-audit.csv` by default. |
| [Invoke-PowerPlatformDiscovery-Hybrid.ps1](./Invoke-PowerPlatformDiscovery-Hybrid.ps1) | Main read-only discovery. See Quick start for the full command. Requires tenant ID, app client ID, and certificate thumbprint; the environment CSV is optional. |
| [Invoke-DiscoveryGapAudit.ps1](./Invoke-DiscoveryGapAudit.ps1) | Runs a read-only follow-up coverage audit against discovery reports and the environment map. Example: <br>`.\Invoke-DiscoveryGapAudit.ps1 -ReportPath 'C:\PPDiscovery\Run01' -EnvironmentMapCsv '.\environments.csv' -OutputPath 'C:\PPDiscovery\GapAudit'` |
| [Add-DataverseDiscoveryAppUsers.ps1](./Add-DataverseDiscoveryAppUsers.ps1) | Reviews or provisions an application user across environments in a CSV. Without `-Apply`, it only reports a dry run. Example dry run: <br>`.\Add-DataverseDiscoveryAppUsers.ps1 -TenantId '<SOURCE-TENANT-GUID>' -ClientId '<APP-REGISTRATION-CLIENT-GUID>' -EnvironmentCsv '.\environments.csv'` <br>**Do not use `-Apply` without explicit approval:** the endpoint initially grants the Dataverse System Administrator role. Reduce privileges immediately after provisioning. |
| [Set-PPDiscoveryReaderRole.ps1](./Set-PPDiscoveryReaderRole.ps1) | Checks whether a service principal has the Power Platform Reader role at tenant scope. Read-only by default: <br>`.\Set-PPDiscoveryReaderRole.ps1 -TenantId '<SOURCE-TENANT-GUID>' -EnterpriseAppObjectId '<SERVICE-PRINCIPAL-OBJECT-GUID>'` <br>`-Assign` requests a role assignment and requires confirmation; use only with the appropriate administrator approval. |
| [Apply-All-Discovery-Fixes.ps1](./Apply-All-Discovery-Fixes.ps1) | Applies supported code patches to a target script and creates a timestamped backup. It requires `Fix-InventoryPagination.ps1`, `Fix-InventoryPagination-V2.ps1`, and `Fix-DiscoveryRemaining.ps1` in this folder. Those companion scripts are not currently present, so this patch runner is **not runnable as packaged**. Do not run it unless the missing files have been obtained from a trusted source and reviewed. |

## Output and handling

The output directory contains `Inventory_Raw.json`, `Discovery_Summary.json`, `Action_Required_Blockers.csv`, and collector reports such as `Migration_Master_Inventory.csv`, `Connections.csv`, `Solution_Packaging.csv`, `App_Sharing_Details.csv`, `App_Group_Members_Expanded.csv`, and `UserMapping_Template.csv`. Empty collectors may produce `.empty.txt` files.

Reports can contain environment identifiers, URLs, identity information, and other confidential metadata. Store them in a restricted, encrypted location with an approved retention period. Do not commit generated CSVs or raw inventory.

## Important safety and coverage notes

- Discovery is read-only. App sharing is not changed, destination identities are not inferred, and group membership does not prove effective app access.
- A missing report or inaccessible API is not evidence that an asset or permission does not exist. Resolve blockers and validate coverage before drawing conclusions.
- Thresholds are diagnostics, not cutover approval. The script keeps the decision fail-closed pending completeness checks and manual validation.
- `Add-DataverseDiscoveryAppUsers.ps1` is dry-run by default; `-Apply` invokes an endpoint that initially grants System Administrator. Use only with explicit approval and reduce privileges immediately after provisioning.
- `Set-PPDiscoveryReaderRole.ps1` is read-only by default; `-Assign` creates a tenant-scope role assignment and requires confirmation.
- Do not use this baseline alone to approve production migration. Follow the [runbook](./RUNBOOK_HOW_TO_RUN.md) sign-off steps and close the [technical guide's engineering gaps](./TECHNICAL_IMPLEMENTATION_GUIDE.md#known-engineering-gaps-to-close-before-production-sign-off).
