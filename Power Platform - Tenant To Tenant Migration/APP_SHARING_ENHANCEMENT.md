# App sharing audit enhancement

Three new outputs: App_Sharing_Details.csv, App_Group_Members_Expanded.csv, App_Sharing_Migration_Readiness.csv.

Graph app permissions: User.Read.All for user resolution; GroupMember.Read.All for group transitive membership, potentially Directory.Read.All for full directory object properties. Admin consent required. Group membership API may return limited objects without sufficient permissions.

Destination mappings are intentionally blank until a destination identity source is supplied; therefore readiness stays REVIEW/BLOCKED. No sharing changes are made. Group expansion uses Graph transitiveMembers with pagination; it does not imply that all members can actually launch an app, since licensing, environment roles, Dataverse security, conditional access and other gates apply. Validate source permissions endpoint behavior and report completeness before production use.
