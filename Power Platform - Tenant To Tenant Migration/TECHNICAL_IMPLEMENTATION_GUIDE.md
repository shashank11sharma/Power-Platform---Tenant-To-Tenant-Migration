# Power Platform Tenant-to-Tenant Migration Discovery: Technical Implementation Guide

## Release and purpose
This package contains a **read-only hybrid discovery baseline** for Power Platform tenant-to-tenant migration assessment. It is **not production-certified or complete across all API surfaces**. It intentionally reports gaps instead of treating missing data as zero. No CoE Starter Kit or manual Admin Center export is used.

## Architecture and authentication
- **Inventory API**: delegated Power Platform API token, obtained from an existing `Az.Accounts` user session. Microsoft's Inventory API does **not** accept app-only credentials.
- **Power Platform Connectivity and app permissions**: certificate-based client credentials for `https://api.powerplatform.com`; the service principal requires appropriate Power Platform RBAC. Some operations may still require delegated authorization; failures are reported.
- **Dataverse**: separate client-credentials token for each organization URL; provision an application user with sufficient read permissions in each Dataverse environment.
- **Microsoft Graph**: separate token for `https://graph.microsoft.com`, with approved `User.Read.All` application permission for resolving user IDs.
- **Fabric gateways**: separate token for `https://api.fabric.microsoft.com`; gateway visibility depends on tenant and gateway permissions. This catalog is not proof of every Power Automate connection binding.

Never copy a token from one audience into requests for another. Use certificates with restricted private-key access, preferably managed in a secure execution environment.

## Prerequisites
1. Windows PowerShell 7.2+ with the `Az.Accounts` module, and an authorized `Connect-AzAccount` session for the delegated Inventory API.
2. Entra application registration with an RSA certificate. The certificate private key must be available under `Cert:\CurrentUser\My` or `Cert:\LocalMachine\My`.
3. Power Platform API service-principal RBAC assignment (Reader for supported read operations), and delegated API scopes/consent for the Inventory API.
4. Dataverse application user in each relevant organization with read privileges for solutions, solution components, workflows, bots and botcomponents.
5. Microsoft Graph application permission `User.Read.All` with administrator consent.
6. An optional `EnvironmentMapCsv` with headers `EnvironmentId,DataverseUrl,EnvironmentType`. Without Dataverse URLs, deep solution/flow/agent scans are incomplete.
7. Network egress to Entra login, Power Platform API, Graph, each Dataverse organization and Fabric gateway API.

## Example commands
First, authenticate the delegated user in an approved PowerShell session:

```powershell
Connect-AzAccount -Tenant 'SOURCE-TENANT-GUID'
```

Then run:

```powershell
.\Invoke-PowerPlatformDiscovery-Hybrid.ps1 `
  -TenantId 'SOURCE-TENANT-GUID' `
  -ClientId 'APP-CLIENT-GUID' `
  -CertificateThumbprint 'CERT-THUMBPRINT' `
  -EnvironmentMapCsv '.\environments.csv' `
  -OutputPath '.\discovery-output' `
  -MinimumPassPercent 80 `
  -MaximumReviewPercent 20 `
  -MaximumBlockedPercent 0
```

The delegated session may expire or be interrupted by conditional access. Do not assume unattended renewal is guaranteed without testing your identity configuration.

## Collector coverage
| Collector | Current behavior | Important limitation |
|---|---|---|
| Inventory | POST `/resourcequery/resources/query` with skip token | Delegated only; completeness must be reconciled |
| Dataverse solutions | Queries `solutions` and `solutioncomponents` | No Dataverse URL or permissions means unknown packaging |
| App permissions | Calls documented `powerapps/.../permissions` endpoint | Permission/RBAC failures are blockers |
| Flow definitions | Reads Dataverse `workflows.clientdata`, scans patterns | Solution-aware flows only; not all run-only/co-owner grants |
| Gateway | Reads Fabric gateway catalog | Does not prove Power Automate gateway bindings |
| Copilot | Reads `bots` and `botcomponents` | Some agent-to-component links, channels and knowledge sources remain unverified |
| Identity | Graph batches of up to 20 requests | Only IDs successfully collected are resolved; target mapping is blank |

## Output inventory
- `Inventory_Raw.json`: API resource-query payload, sensitive.
- `Migration_Master_Inventory.csv`: combined asset/component view; may include duplicate representations pending correlation.
- `Solution_Packaging.csv`, `Solution_Components.csv`: Dataverse packaging evidence.
- `Connections.csv`: connector metadata and destination reauthorization flag.
- `App_Permissions.csv`: app sharing and role assignments.
- `Flow_Permissions_Partial.csv`: Dataverse workflow owner evidence only.
- `Flow_Definition_Findings.csv`: pattern indicators without raw matched secrets or URLs.
- `Gateway_Catalog.csv`: accessible Fabric gateways.
- `Copilot_Components.csv`, `Copilot_Dependencies_Partial.csv`: component evidence.
- `UserMapping_Template.csv`: resolved source identities and blank destination mapping columns.
- `Action_Required_Blockers.csv`: API failures, unresolved coverage and packaging review.
- `Discovery_Summary.json`: counts and fail-closed assessment decision.

Empty collectors produce `.empty.txt` files instead of misleading empty CSVs. Raw inventory may contain personal or confidential metadata: restrict output access and retention.

## Migration readiness rules
The script is **read-only**. It never imports solutions, changes connections, disables flows, or approves cutover. A numerical threshold cannot override an incomplete inventory or permission failure. Treat `NOT APPROVED` as the default until a delivery lead validates discovery coverage, destination readiness, a representative pilot, rollback plan and business UAT.

## Known engineering gaps to close before production sign-off
1. Flow permissions: implement a tenant-validated endpoint for non-solution flows, co-owners and run-only principals; reconcile all discovered flows.
2. Gateway bindings: correlate each connection's gateway and data source identifiers, not just the gateway catalog.
3. Copilot Studio: resolve bot-to-component relationships, tools, channels, authentication and external knowledge sources; verify unsupported API surfaces.
4. Solution membership: normalize component IDs across API resource types and distinguish Default/Active from custom solutions before marking loose assets.
5. Reliability: add persisted checkpoints, bounded concurrency, redacted structured logs, per-audience 429 handling, and tenant-scale integration tests.
6. Authentication: test delegated renewal under conditional access, certificate rotation, least-privilege RBAC and regional/sovereign endpoints.
7. Security: avoid exporting raw `clientdata` or secrets; conduct code review and secret scanning before deployment.
8. Testing: validate with a non-production tenant, then compare counts with the Power Platform admin inventory and a controlled sample of each workload.

## Acceptance criteria for production certification
- 100% of source environments enumerated or explicitly excluded with evidence.
- All API failures recorded, none silently treated as absence.
- App/flow/agent inventories reconciled by environment and ID.
- Permission principals and destination identity mappings reviewed.
- Every flow dependency and gateway binding classified or flagged as unknown.
- Pilot test evidence for apps, flows, Dataverse, and Copilot Studio.
- Security approval for exported metadata, audit logging and certificate handling.

## Official references
- Inventory API: https://learn.microsoft.com/en-us/power-platform/admin/inventory-api
- Power Platform authentication: https://learn.microsoft.com/en-us/power-platform/admin/programmability-authentication-v2
- App permissions API: https://learn.microsoft.com/en-us/rest/api/power-platform/powerapps/apps/get-admin-app-permissions
- Dataverse flow management: https://learn.microsoft.com/en-us/power-automate/manage-flows-with-code
- Fabric gateway API: https://learn.microsoft.com/en-us/rest/api/fabric/core/gateways/list-gateways
- Copilot botcomponent schema: https://learn.microsoft.com/en-us/power-apps/developer/data-platform/webapi/reference/botcomponent
- Graph batching: https://learn.microsoft.com/en-us/graph/json-batching
