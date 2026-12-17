# Azure TLS Version Report Script

This PowerShell script reads the configured minimum TLS version of Azure resources in all subscriptions you can see in a tenant. It writes a CSV and an HTML report.

The script only sends GET requests to Azure Resource Manager. It changes nothing in Azure.

**Test status:** The script was checked with the PowerShell parser and with mocked Azure responses, on PowerShell 5.1 and 7. This version has not been run against a live tenant yet. Compare the first report with a few resources in the portal.

## What it checks

| Service | Setting |
| --- | --- |
| App Service, Function Apps, Logic Apps (Standard) | `minTlsVersion` and `scmMinTlsVersion`, also for deployment slots |
| Storage accounts | `minimumTlsVersion` |
| Azure SQL servers, SQL Managed Instances | `minimalTlsVersion` |
| PostgreSQL flexible server | server parameter `ssl_min_protocol_version` |
| MySQL flexible server | server parameter `tls_version`, lowest version in the list |
| Azure Cache for Redis, Redis Enterprise / Managed Redis | `minimumTlsVersion` |
| Cosmos DB | `minimalTlsVersion` |
| Service Bus, Event Hubs | `minimumTlsVersion` |
| API Management | TLS 1.0 and 1.1 switches on the client side of the gateway |
| Application Gateway | `minProtocolVersion` or the predefined policy, also for SSL profiles |
| Front Door Standard/Premium | `minimumTlsVersion` of each custom domain |
| Front Door (classic) | `minimumTlsVersion` of each frontend endpoint |
| Key Vault | No such setting. Listed as `Not configurable`. |

All other services are not checked. CDN profiles without Front Door are listed as `Unknown`.

## Status values

| Status | Meaning |
| --- | --- |
| `OK` | The minimum is TLS 1.2 or later |
| `Below 1.2` | The minimum is TLS 1.0 or 1.1 |
| `Unknown` | No value is set, the value isn't recognised, or the read failed |
| `Not configurable` | The service has no minimum TLS setting |

Failed reads get their own row with the error in the `ReadError` column. The script also prints how many reads failed.

## Limits

- The script reads settings. It doesn't show which TLS version clients really use.
- Azure leaves out resources you have no access to, without an error. Use an account with Reader on every subscription you want to check.
- Some services no longer accept TLS 1.0 and 1.1, even if an old value is still set. The report shows the value that is set.

## Requirements

- PowerShell 5.1 or later
- The `Az.Accounts` module
- The Reader role on the subscriptions

```powershell
Install-Module -Name Az.Accounts -Scope CurrentUser
```

## Usage

```bash
git clone https://github.com/Timohone/azure-tls-version-checker
cd azure-tls-version-checker
```

```powershell
Connect-AzAccount
./AuditAzureTlsVersions.ps1
```

If you aren't signed in, the script starts the sign-in.

| Parameter | Meaning |
| --- | --- |
| `-TenantId` | Tenant to check. Default: the tenant of the current Az context. |
| `-SubscriptionId` | One or more subscription IDs. Default: all you can see in the tenant. |
| `-OutputDirectory` | Existing folder for the reports. Default: the current directory. |
| `-PassThru` | Also returns the rows as objects. |

The script writes `AzureTLSReport.csv` and `AzureTLSReport.html` and overwrites older reports with the same name.

```powershell
Import-Csv ./AzureTLSReport.csv |
    Where-Object { $_.Status -in "Below 1.2", "Unknown" } |
    Sort-Object SubscriptionName, Service
```

## Author

Timo Haldi
