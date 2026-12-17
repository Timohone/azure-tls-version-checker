<#
.SYNOPSIS
    Reports the configured minimum TLS version of Azure resources across subscriptions.

.DESCRIPTION
    Reads the minimum TLS setting of the services below and writes a CSV and an HTML report.
    The script only sends GET requests to Azure Resource Manager. It changes nothing in Azure.

    The report has one row per setting. Each row has one of these statuses:
    - OK                The minimum is TLS 1.2 or later.
    - Below 1.2         The minimum is TLS 1.0 or 1.1.
    - Unknown           No value is set, the value isn't recognised, or the read failed.
    - Not configurable  The service has no minimum TLS setting.

    Failed reads are never hidden. They get a row with a text in the ReadError column,
    and the script prints how many there were.

    Services:
    - App Service, Function Apps, Logic Apps (Standard): app and SCM endpoint, with deployment slots
    - Storage accounts
    - Azure SQL servers and SQL Managed Instances
    - PostgreSQL and MySQL flexible servers
    - Azure Cache for Redis and Redis Enterprise / Managed Redis
    - Cosmos DB
    - Service Bus and Event Hubs namespaces
    - API Management (client side of the gateway)
    - Application Gateway: gateway policy and SSL profiles
    - Front Door Standard/Premium (custom domains) and Front Door (classic)
    - Key Vault (listed as Not configurable)

    The script reads settings. It doesn't show which TLS version clients really use.

.PARAMETER TenantId
    Tenant to check. Default: the tenant of the current Az context.

.PARAMETER SubscriptionId
    One or more subscription IDs. Default: all subscriptions you can see in the tenant.

.PARAMETER OutputDirectory
    Folder for the reports. It must exist. Default: the current directory.

.PARAMETER PassThru
    Also returns the report rows as objects.

.EXAMPLE
    ./AuditAzureTlsVersions.ps1

    Checks all subscriptions in the current tenant.

.EXAMPLE
    ./AuditAzureTlsVersions.ps1 -SubscriptionId "00000000-0000-0000-0000-000000000000" -OutputDirectory ./reports

    Checks one subscription and writes the reports to ./reports.

.NOTES
    Author: Timo Haldi
    Needs PowerShell 5.1 or later, the Az.Accounts module and the Reader role.
#>
[CmdletBinding()]
param (
    [string]$TenantId,
    [string[]]$SubscriptionId,
    [string]$OutputDirectory = ".",
    [switch]$PassThru
)

$script:ReportColumns = @(
    "SubscriptionName", "SubscriptionId", "ResourceGroup", "Service", "ResourceName", "Setting",
    "RawValue", "TlsVersion", "Status", "Location", "Details", "ReadError", "ResourceId"
)

# Minimum protocol version of the predefined Application Gateway policies.
# https://learn.microsoft.com/azure/application-gateway/application-gateway-ssl-policy-overview
$script:AppGatewayPolicies = @{
    "AppGwSslPolicy20150501"  = "1.0"
    "AppGwSslPolicy20170401"  = "1.1"
    "AppGwSslPolicy20170401S" = "1.2"
    "AppGwSslPolicy20220101"  = "1.2"
    "AppGwSslPolicy20220101S" = "1.2"
}

##############################
# Functions without Azure calls
##############################

# Turns 1.2, TLS1_2, TLSv1_2, TLSv1.2, TLS12 and Tls12 into 1.2.
# For a list such as "TLSv1.2,TLSv1.3" it returns the lowest version.
# Returns an empty string if the value is empty or not recognised.
function ConvertTo-TlsVersion {
    param ([string]$Value)

    if ([string]::IsNullOrWhiteSpace($Value)) { return "" }

    $minors = @()
    foreach ($part in $Value.Split(",")) {
        $text = $part.Trim()
        if ($text -match '^(tls)?v?1[._]?([0-3])$') { $minors += [int]$Matches[2] }
        elseif ($text -match '^tls(v1)?$') { $minors += 0 }
        else { return "" }
    }
    return "1.$(($minors | Measure-Object -Minimum).Minimum)"
}

function Get-TlsStatus {
    param ([string]$TlsVersion)

    if ($TlsVersion -in "1.0", "1.1") { return "Below 1.2" }
    if ($TlsVersion -in "1.2", "1.3") { return "OK" }
    return "Unknown"
}

function Get-ResourceGroupFromId {
    param ([string]$ResourceId)

    if ($ResourceId -match '/resourceGroups/([^/]+)') { return $Matches[1] }
    return ""
}

function New-TlsRow {
    param (
        $Subscription,
        [string]$Service,
        $Resource,
        [string]$ResourceName,
        [string]$Setting = "Minimum TLS version",
        [string]$RawValue,
        [string]$TlsVersion,
        [string]$Status,
        [string]$Details,
        [string]$ReadError
    )

    if (-not $TlsVersion) { $TlsVersion = ConvertTo-TlsVersion $RawValue }
    if (-not $Status) { $Status = Get-TlsStatus $TlsVersion }
    if (-not $ResourceName) { $ResourceName = $Resource.name }
    if ($Status -eq "Unknown" -and -not $Details -and -not $ReadError) {
        $Details = if ($RawValue) { "Value not recognised" } else { "No value set" }
    }

    [PSCustomObject]@{
        SubscriptionName = $Subscription.Name
        SubscriptionId   = $Subscription.Id
        ResourceGroup    = Get-ResourceGroupFromId $Resource.id
        Service          = $Service
        ResourceName     = $ResourceName
        Setting          = $Setting
        RawValue         = $RawValue
        TlsVersion       = $TlsVersion
        Status           = $Status
        Location         = $Resource.location
        Details          = $Details
        ReadError        = $ReadError
        ResourceId       = $Resource.id
    }
}

function Get-WebAppServiceName {
    param ([string]$Kind)

    if ($Kind -match 'workflowapp') { return "Logic App (Standard)" }
    if ($Kind -match 'functionapp') { return "Function App" }
    return "App Service"
}

# Returns the raw value and the version for one Application Gateway SSL policy.
function Resolve-AppGatewayPolicy {
    param ($SslPolicy, [string]$DefaultPolicyName)

    if ($SslPolicy.minProtocolVersion) {
        return [PSCustomObject]@{
            RawValue   = $SslPolicy.minProtocolVersion
            TlsVersion = ConvertTo-TlsVersion $SslPolicy.minProtocolVersion
            Details    = "$($SslPolicy.policyType) policy"
        }
    }

    $name = $SslPolicy.policyName
    $details = "Predefined policy"
    if (-not $name -and $DefaultPolicyName) {
        $name = $DefaultPolicyName
        $details = "No policy set, default policy applies"
    }
    if (-not $name) {
        return [PSCustomObject]@{ RawValue = ""; TlsVersion = ""; Details = "No policy set, default policy not reported by Azure" }
    }

    $version = $script:AppGatewayPolicies[$name]
    if (-not $version) { $details = "Policy name not known to this script" }
    return [PSCustomObject]@{ RawValue = $name; TlsVersion = [string]$version; Details = $details }
}

# API Management has one switch per protocol instead of a minimum version.
function Resolve-ApiManagementTls {
    param ($CustomProperties)

    $prefix = "Microsoft.WindowsAzure.ApiManagement.Gateway.Security.Protocols."
    $tls10 = [string]$CustomProperties."$($prefix)Tls10"
    $tls11 = [string]$CustomProperties."$($prefix)Tls11"

    $version = ""
    if ($tls10 -eq "true") { $version = "1.0" }
    elseif ($tls11 -eq "true") { $version = "1.1" }
    elseif ($tls10 -eq "false" -and $tls11 -eq "false") { $version = "1.2" }

    $raw = if ($tls10 -or $tls11) { "Tls10=$tls10; Tls11=$tls11" } else { "" }
    $details = if ($version) { "Client side of the gateway" } else { "Azure didn't return both protocol switches" }
    return [PSCustomObject]@{ RawValue = $raw; TlsVersion = $version; Details = $details }
}

function Get-TlsSummary {
    param ([object[]]$Rows)

    $parts = foreach ($status in "OK", "Below 1.2", "Unknown", "Not configurable") {
        "${status}: $(@($Rows | Where-Object { $_.Status -eq $status }).Count)"
    }
    $errors = @($Rows | Where-Object { $_.ReadError }).Count
    $total = @($Rows | Where-Object { $_ }).Count
    return "Rows: $total. $($parts -join ', '). Read errors: $errors."
}

function ConvertTo-TlsHtml {
    param ([object[]]$Rows)

    $classes = @{ "OK" = "ok"; "Below 1.2" = "bad"; "Unknown" = "unknown"; "Not configurable" = "none" }
    $columns = $script:ReportColumns | Where-Object { $_ -notin "SubscriptionId", "ResourceId" }

    $html = [System.Text.StringBuilder]::new()
    [void]$html.AppendLine(@"
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<title>Azure TLS Version Report</title>
<style>
    body { font-family: Arial, sans-serif; }
    table { border-collapse: collapse; width: 100%; margin-top: 20px; }
    th, td { border: 1px solid #999; padding: 6px; text-align: left; }
    th { background-color: #f2f2f2; }
    .ok { background-color: #d9f2d9; }
    .bad { background-color: #f8c9c9; }
    .unknown { background-color: #fdeeba; }
    .none { background-color: #e8e8e8; }
</style>
</head>
<body>
<h1>Azure TLS Version Report</h1>
<p>Created: $(Get-Date -Format "yyyy-MM-dd HH:mm"). $(Get-TlsSummary $Rows)</p>
<table>
"@)
    [void]$html.AppendLine("<tr>" + (($columns | ForEach-Object { "<th>$_</th>" }) -join "") + "</tr>")
    foreach ($row in $Rows) {
        $cells = foreach ($column in $columns) {
            $class = if ($column -eq "Status") { " class=`"$($classes[$row.Status])`"" } else { "" }
            "<td$class>$([System.Net.WebUtility]::HtmlEncode([string]$row.$column))</td>"
        }
        [void]$html.AppendLine("<tr>" + ($cells -join "") + "</tr>")
    }
    [void]$html.AppendLine("</table></body></html>")
    return $html.ToString()
}

function Export-TlsReport {
    param ([object[]]$Rows, [string]$Directory)

    $csvPath = Join-Path $Directory "AzureTLSReport.csv"
    $htmlPath = Join-Path $Directory "AzureTLSReport.html"

    if (@($Rows | Where-Object { $_ }).Count -gt 0) {
        $csv = @{ Path = $csvPath; Encoding = "UTF8"; ErrorAction = "Stop" }
        # Windows PowerShell needs the switch. Newer versions warn that it is obsolete.
        if ($PSVersionTable.PSVersion.Major -lt 6) { $csv.NoTypeInformation = $true }
        $Rows | Select-Object $script:ReportColumns | Export-Csv @csv
    }
    else {
        # Export-Csv writes no header without input.
        ($script:ReportColumns | ForEach-Object { "`"$_`"" }) -join "," |
            Out-File -FilePath $csvPath -Encoding UTF8 -ErrorAction Stop
    }
    ConvertTo-TlsHtml $Rows | Out-File -FilePath $htmlPath -Encoding UTF8 -ErrorAction Stop

    return [PSCustomObject]@{ Csv = $csvPath; Html = $htmlPath }
}

##############################
# Read access to Azure (GET only)
##############################

function Invoke-ArmGet {
    param ([string]$Path)

    $maxAttempts = 4
    for ($attempt = 1; $attempt -le $maxAttempts; $attempt++) {
        $response = Invoke-AzRestMethod -Path $Path -Method GET -ErrorAction Stop
        $code = [int]$response.StatusCode
        if ($code -ge 200 -and $code -lt 300) { return ($response.Content | ConvertFrom-Json) }
        if (($code -eq 429 -or $code -ge 500) -and $attempt -lt $maxAttempts) {
            Start-Sleep -Seconds (5 * $attempt)
            continue
        }

        $message = "No readable error text"
        try {
            $body = ($response.Content | ConvertFrom-Json -ErrorAction Stop).error
            if ($body) { $message = "$($body.code) $($body.message)".Trim() }
        }
        catch { Write-Verbose "The error response isn't JSON." }
        throw "HTTP $code $message"
    }
}

# Reads all pages. If a page fails, it keeps the items read so far and returns the error.
function Get-ArmList {
    param ([string]$Path)

    $items = [System.Collections.Generic.List[object]]::new()
    $errorText = ""
    try {
        while ($Path) {
            $page = Invoke-ArmGet $Path
            foreach ($item in $page.value) { $items.Add($item) }
            $Path = if ($page.nextLink) { ([uri]$page.nextLink).PathAndQuery } else { "" }
        }
    }
    catch { $errorText = $_.Exception.Message }

    return [PSCustomObject]@{ Items = $items.ToArray(); Error = $errorText }
}

# Lists one resource type and runs the script block for each resource.
# A failed list or a failed resource becomes a row with ReadError.
function Get-TlsRowsForType {
    param (
        $Subscription,
        [string]$Service,
        [string]$Type,
        [string]$ApiVersion,
        [scriptblock]$Reader
    )

    $list = Get-ArmList "/subscriptions/$($Subscription.Id)/providers/$($Type)?api-version=$ApiVersion"
    if ($list.Error) {
        New-TlsRow -Subscription $Subscription -Service $Service -ResourceName "(list incomplete)" -ReadError $list.Error
    }
    foreach ($resource in $list.Items) {
        try { & $Reader $Subscription $Service $resource }
        catch {
            New-TlsRow -Subscription $Subscription -Service $Service -Resource $resource -ReadError $_.Exception.Message
        }
    }
}

function Get-WebAppRows {
    param ($Subscription, $App)

    $api = "api-version=2024-04-01"
    $service = Get-WebAppServiceName $App.kind

    $slots = Get-ArmList "$($App.id)/slots?$api"
    if ($slots.Error) {
        New-TlsRow -Subscription $Subscription -Service $service -Resource $App -Setting "Deployment slots" -ReadError $slots.Error
    }

    foreach ($target in @($App) + $slots.Items) {
        $row = @{ Subscription = $Subscription; Service = $service; Resource = $target }
        try {
            $config = (Invoke-ArmGet "$($target.id)/config/web?$api").properties
            New-TlsRow @row -RawValue $config.minTlsVersion
            New-TlsRow @row -Setting "SCM minimum TLS version" -RawValue $config.scmMinTlsVersion
        }
        catch {
            New-TlsRow @row -Setting "App and SCM minimum TLS version" -ReadError $_.Exception.Message
        }
    }
}

function Get-FrontDoorRows {
    param ($Subscription, $CdnProfile)

    $row = @{ Subscription = $Subscription; Service = "Front Door Standard/Premium"; Resource = $CdnProfile }
    if ($CdnProfile.sku.name -notmatch 'AzureFrontDoor$') {
        $row.Service = "CDN (classic)"
        New-TlsRow @row -Details "CDN profiles without Front Door are not checked"
        return
    }

    $domains = Get-ArmList "$($CdnProfile.id)/customDomains?api-version=2024-02-01"
    if ($domains.Error) {
        New-TlsRow @row -Setting "Custom domains" -ReadError $domains.Error
    }
    elseif ($domains.Items.Count -eq 0) {
        New-TlsRow @row -Details "No custom domain, so there is no value to read"
    }
    foreach ($domain in $domains.Items) {
        $row.Resource = $domain
        New-TlsRow @row -ResourceName "$($CdnProfile.name)/$($domain.properties.hostName)" -RawValue $domain.properties.tlsSettings.minimumTlsVersion
    }
}

function Get-TlsRowsForSubscription {
    param ($Subscription)

    # Services with one property on the resource itself.
    $simple = @(
        @("Storage account", "Microsoft.Storage/storageAccounts", "2023-05-01", "minimumTlsVersion"),
        @("SQL server", "Microsoft.Sql/servers", "2021-11-01", "minimalTlsVersion"),
        @("SQL Managed Instance", "Microsoft.Sql/managedInstances", "2021-11-01", "minimalTlsVersion"),
        @("Azure Cache for Redis", "Microsoft.Cache/redis", "2024-03-01", "minimumTlsVersion"),
        @("Redis Enterprise / Managed Redis", "Microsoft.Cache/redisEnterprise", "2024-10-01", "minimumTlsVersion"),
        @("Cosmos DB", "Microsoft.DocumentDB/databaseAccounts", "2024-11-15", "minimalTlsVersion"),
        @("Service Bus", "Microsoft.ServiceBus/namespaces", "2024-01-01", "minimumTlsVersion"),
        @("Event Hubs", "Microsoft.EventHub/namespaces", "2024-01-01", "minimumTlsVersion")
    )
    foreach ($entry in $simple) {
        $property = $entry[3]
        Get-TlsRowsForType $Subscription $entry[0] $entry[1] $entry[2] {
            param ($sub, $service, $resource)
            New-TlsRow -Subscription $sub -Service $service -Resource $resource -RawValue $resource.properties.$property
        }
    }

    Get-TlsRowsForType $Subscription "App Service / Functions / Logic Apps" "Microsoft.Web/sites" "2024-04-01" {
        param ($sub, $service, $resource)
        Get-WebAppRows $sub $resource
    }

    # Flexible servers keep the setting in a server parameter.
    Get-TlsRowsForType $Subscription "PostgreSQL flexible server" "Microsoft.DBforPostgreSQL/flexibleServers" "2024-08-01" {
        param ($sub, $service, $resource)
        $parameter = Invoke-ArmGet "$($resource.id)/configurations/ssl_min_protocol_version?api-version=2024-08-01"
        New-TlsRow -Subscription $sub -Service $service -Resource $resource -Setting "ssl_min_protocol_version" -RawValue $parameter.properties.value
    }
    Get-TlsRowsForType $Subscription "MySQL flexible server" "Microsoft.DBforMySQL/flexibleServers" "2023-12-30" {
        param ($sub, $service, $resource)
        $parameter = Invoke-ArmGet "$($resource.id)/configurations/tls_version?api-version=2023-12-30"
        New-TlsRow -Subscription $sub -Service $service -Resource $resource -Setting "tls_version" -RawValue $parameter.properties.value
    }

    Get-TlsRowsForType $Subscription "API Management" "Microsoft.ApiManagement/service" "2022-08-01" {
        param ($sub, $service, $resource)
        $tls = Resolve-ApiManagementTls $resource.properties.customProperties
        New-TlsRow -Subscription $sub -Service $service -Resource $resource -Setting "Gateway protocols" `
            -RawValue $tls.RawValue -TlsVersion $tls.TlsVersion -Details $tls.Details
    }

    Get-TlsRowsForType $Subscription "Application Gateway" "Microsoft.Network/applicationGateways" "2024-05-01" {
        param ($sub, $service, $resource)
        $tls = Resolve-AppGatewayPolicy $resource.properties.sslPolicy $resource.properties.defaultPredefinedSslPolicy
        New-TlsRow -Subscription $sub -Service $service -Resource $resource -Setting "SSL policy" `
            -RawValue $tls.RawValue -TlsVersion $tls.TlsVersion -Details $tls.Details
        # Only profiles with their own policy get a row.
        foreach ($sslProfile in ($resource.properties.sslProfiles | Where-Object { $_.properties.sslPolicy })) {
            $tls = Resolve-AppGatewayPolicy $sslProfile.properties.sslPolicy ""
            New-TlsRow -Subscription $sub -Service $service -Resource $resource -Setting "SSL profile $($sslProfile.name)" `
                -RawValue $tls.RawValue -TlsVersion $tls.TlsVersion -Details $tls.Details
        }
    }

    Get-TlsRowsForType $Subscription "Front Door Standard/Premium" "Microsoft.Cdn/profiles" "2024-02-01" {
        param ($sub, $service, $resource)
        Get-FrontDoorRows $sub $resource
    }
    Get-TlsRowsForType $Subscription "Front Door (classic)" "Microsoft.Network/frontDoors" "2021-06-01" {
        param ($sub, $service, $resource)
        foreach ($endpoint in $resource.properties.frontendEndpoints) {
            New-TlsRow -Subscription $sub -Service $service -Resource $resource -ResourceName "$($resource.name)/$($endpoint.properties.hostName)" `
                -RawValue $endpoint.properties.customHttpsConfiguration.minimumTlsVersion
        }
    }

    Get-TlsRowsForType $Subscription "Key Vault" "Microsoft.KeyVault/vaults" "2023-07-01" {
        param ($sub, $service, $resource)
        New-TlsRow -Subscription $sub -Service $service -Resource $resource -Status "Not configurable" `
            -Details "Key Vault has no minimum TLS setting. Microsoft documents support for TLS 1.2 and 1.3."
    }
}

function Invoke-TlsAudit {
    param ([string]$TenantId, [string[]]$SubscriptionId, [string]$OutputDirectory = ".", [switch]$PassThru)

    if (-not (Get-Command Invoke-AzRestMethod -ErrorAction SilentlyContinue)) {
        throw "The Az.Accounts module is missing. Run: Install-Module -Name Az.Accounts -Scope CurrentUser"
    }
    if (-not (Test-Path -LiteralPath $OutputDirectory -PathType Container)) {
        throw "Output directory not found: $OutputDirectory"
    }

    $context = Get-AzContext
    if (-not $context -or ($TenantId -and $context.Tenant.Id -ne $TenantId)) {
        $connect = @{ ErrorAction = "Stop" }
        if ($TenantId) { $connect.Tenant = $TenantId }
        Connect-AzAccount @connect | Out-Null
        $context = Get-AzContext
    }

    $subscriptions = @(Get-AzSubscription -TenantId $context.Tenant.Id -ErrorAction Stop)
    if ($SubscriptionId) {
        $missing = @($SubscriptionId | Where-Object { $_ -notin $subscriptions.Id })
        if ($missing) { throw "Subscription not found in tenant $($context.Tenant.Id): $($missing -join ', ')" }
        $subscriptions = @($subscriptions | Where-Object { $_.Id -in $SubscriptionId })
    }
    if ($subscriptions.Count -eq 0) { Write-Warning "No subscription found. The report will be empty." }

    $rows = @(
        foreach ($subscription in $subscriptions) {
            Write-Host "Processing subscription: $($subscription.Name) ($($subscription.Id))"
            Get-TlsRowsForSubscription $subscription
        }
    )

    $files = Export-TlsReport -Rows $rows -Directory $OutputDirectory
    Write-Host (Get-TlsSummary $rows)
    Write-Host "Reports: $($files.Csv), $($files.Html)"

    $errorCount = @($rows | Where-Object { $_.ReadError }).Count
    if ($errorCount -gt 0) {
        Write-Warning "Failed reads: $errorCount. The report is incomplete. See the ReadError column."
    }
    if ($PassThru) { $rows }
}

# Dot-sourcing loads the functions without running the audit.
if ($MyInvocation.InvocationName -ne ".") {
    Invoke-TlsAudit -TenantId $TenantId -SubscriptionId $SubscriptionId -OutputDirectory $OutputDirectory -PassThru:$PassThru
}
