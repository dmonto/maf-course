#requires -Version 5.1
<#
.SYNOPSIS
  Tests the Unit 18 Azure SQL ledger and Application Insights end to end.
.DESCRIPTION
  Uses Azure CLI authentication. Reads process variables and simple .env files.
  Writes one explicitly marked START event (or rolls back with -RollbackSqlEvent).
  Never changes invoice or supplier assessment records. No MAF/model calls.
#>
[CmdletBinding()]
param(
    [switch]$RollbackSqlEvent,
    [switch]$EntraTelemetry,
    [ValidateRange(15,600)][int]$TelemetryWaitSeconds = 120
)
$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

function Say($state, $message) {
    $color = switch ($state) { 'PASS' {'Green'} 'FAIL' {'Red'} 'WARN' {'Yellow'} default {'Cyan'} }
    Write-Host "[$state] $message" -ForegroundColor $color
}

# Process environment wins. No execution of .env content or persistence of prompts.
$config = @{}
$dirs = @((Get-Location).Path, $PSScriptRoot)
foreach ($base in @($dirs)) {
    $d = Get-Item -LiteralPath $base -ErrorAction SilentlyContinue
    while ($d -and $d.PSIsContainer) {
        $dirs += $d.FullName
        if ($d.Name -eq 'maf-course') { break }
        $d = $d.Parent
    }
}
$seen = @{}
foreach ($dir in $dirs) {
    $file = Join-Path $dir '.env'
    if ($seen.ContainsKey($file) -or !(Test-Path -LiteralPath $file -PathType Leaf)) { continue }
    $seen[$file] = $true
    foreach ($line in Get-Content -LiteralPath $file) {
        if ($line -match '^\s*(?:export\s+)?([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*?)\s*$') {
            $key = $Matches[1]; $value = $Matches[2]
            if ($value.Length -ge 2 -and (($value.StartsWith('"') -and $value.EndsWith('"')) -or ($value.StartsWith("'") -and $value.EndsWith("'")))) {
                $value = $value.Substring(1,$value.Length-2)
            }
            if (!$config.ContainsKey($key)) { $config[$key] = $value }
        }
    }
    Say INFO "Read configuration: $file"
}
function Value([string[]]$names) {
    foreach ($n in $names) {
        $v = [Environment]::GetEnvironmentVariable($n)
        if (![string]::IsNullOrWhiteSpace($v)) { return $v.Trim() }
    }
    foreach ($n in $names) {
        if ($config.ContainsKey($n) -and ![string]::IsNullOrWhiteSpace($config[$n])) { return $config[$n].Trim() }
    }
    return ''
}
function Ask([string]$name,[string]$default = '') {
    $label = $name
    if ($default) { $label += " [$default]" }
    do {
        $v = (Read-Host $label).Trim()
        if (!$v) { $v = $default }
    } until ($v)
    return $v
}
function AzJson([string[]]$arguments) {
    $raw = & az @arguments --only-show-errors --output json 2>$null
    if ($LASTEXITCODE -ne 0) { throw "Azure CLI command failed: $($arguments[0]) $($arguments[1]). Check sign-in, scope and permissions." }
    if ($raw) { return ($raw -join "`n" | ConvertFrom-Json) }
}
function Token([string]$audience) {
    $r = AzJson @('account','get-access-token','--resource',$audience)
    if (!$r.accessToken) { throw "No access token for $audience" }
    return $r.accessToken
}
function Resources([string]$type) {
    $a = @('resource','list','--resource-type',$type)
    if ($script:rg) { $a += @('--resource-group',$script:rg) }
    try { AzJson $a } catch { Say WARN "Resource discovery failed for $type; enter assigned values manually." }
}
function Choose($items,[string]$label) {
    $items = @($items | Where-Object { $_ })
    if (!$items.Count) { return $null }
    Write-Host "Available $label resources:"
    for ($i=0; $i -lt $items.Count; $i++) {
        Write-Host ('  {0}. {1} ({2})' -f ($i+1),$items[$i].name,$items[$i].resourceGroup)
    }
    $pick = Read-Host "Select number, or Enter to enter values manually"
    $n = 0
    if ([int]::TryParse($pick,[ref]$n) -and $n -ge 1 -and $n -le $items.Count) { return $items[$n-1] }
    return $null
}
function ParseConnection([string]$text) {
    $map = @{}
    foreach ($part in $text.Split(';')) {
        $pair = $part.Split('=',2)
        if ($pair.Count -eq 2) { $map[$pair[0].Trim()] = $pair[1].Trim() }
    }
    return $map
}

if (!(Get-Command az -ErrorAction SilentlyContinue)) { throw 'Azure CLI is required.' }
try { $account = AzJson @('account','show') } catch {
    $tenant = Value @('TENANT_ID','AZURE_TENANT_ID')
    if ($tenant) { & az login --tenant $tenant --output none } else { & az login --output none }
    if ($LASTEXITCODE -ne 0) { throw 'Azure sign-in failed.' }
    $account = AzJson @('account','show')
}
$subscription = Value @('SUBSCRIPTION_ID','AZURE_SUBSCRIPTION_ID')
if (!$subscription) { $subscription = Ask 'SUBSCRIPTION_ID' $account.id }
if ($subscription -ne $account.id) {
    & az account set --subscription $subscription
    if ($LASTEXITCODE -ne 0) { throw 'Cannot select subscription.' }
    $account = AzJson @('account','show')
}
$expectedTenant = Value @('TENANT_ID','AZURE_TENANT_ID')
if ($expectedTenant -and $account.tenantId -ne $expectedTenant) { throw 'Active Azure tenant differs from configured TENANT_ID. Sign in to the assigned tenant.' }
Say INFO "Azure subscription: $($account.name) ($($account.id))"
Say INFO "Azure tenant: $($account.tenantId)"
$script:rg = Value @('RESOURCE_GROUP','AZURE_RESOURCE_GROUP','RESOURCE_GROUP_NAME','RG_NAME')
if (!$script:rg) { $script:rg = Ask 'RESOURCE_GROUP (assigned training resource group)' 'training-maf-nov2026' }
$team = Value @('TEAM_ID')
if (!$team) { $team = Ask 'TEAM_ID' }
$businessTenant = Value @('FINAL_BUSINESS_TENANT')
if (!$businessTenant) { $businessTenant = Ask 'FINAL_BUSINESS_TENANT' 'training-a' }
if ($team.Length -gt 40 -or $businessTenant.Length -gt 40) { throw 'Team and business tenant must be at most 40 characters.' }
$run = [guid]::NewGuid()
Say INFO "Correlation run ID: $run"

$sqlOk = $false; $ingestOk = $false; $queryOk = $false
$conn = $null; $tx = $null
try {
    Write-Host "`n=== AZURE SQL DATABASE ==="
    $server = Value @('AZURE_SQL_SERVER','SQL_SERVER','SQL_SERVER_NAME')
    $database = Value @('AZURE_SQL_DATABASE','SQL_DATABASE','SQL_DATABASE_NAME')
    $cs = Value @('SQL_CONNECTION_STRING')
    if ($cs) {
        # Generic builder accepts modern Microsoft.Data.SqlClient keywords.
        $rawBuilder = New-Object System.Data.Common.DbConnectionStringBuilder
        $rawBuilder.ConnectionString = $cs
        foreach ($key in @('Data Source','Server','Address','Addr','Network Address')) {
            if ($rawBuilder.ContainsKey($key)) { $server = [string]$rawBuilder[$key]; break }
        }
        foreach ($key in @('Initial Catalog','Database')) {
            if ($rawBuilder.ContainsKey($key)) { $database = [string]$rawBuilder[$key]; break }
        }
        Say INFO 'Using server/database from SQL_CONNECTION_STRING; authentication uses the current Azure CLI identity.'
    }
    if (!$server -or !$database) {
        $dbs = @(Resources 'Microsoft.Sql/servers/databases' | Where-Object { $_.name -notmatch '(^|/)master$' -and $_.id -match '/servers/([^/]+)/databases/([^/]+)$' })
        if ($server) {
            $short = ($server -replace '^tcp:','' -replace ',1433$','' -replace '\.database\.windows\.net$','')
            $dbs = @($dbs | Where-Object { $_.id -match '/servers/([^/]+)/databases/([^/]+)$' -and $Matches[1] -eq $short })
        }
        $db = Choose $dbs 'Azure SQL database'
        if ($db -and $db.id -match '/servers/([^/]+)/databases/([^/]+)$') {
            if (!$server) { $server = $Matches[1] + '.database.windows.net' }
            if (!$database) { $database = $Matches[2] }
        }
    }
    if (!$server) { $server = Ask 'AZURE_SQL_SERVER (server.database.windows.net)' }
    if (!$database) { $database = Ask 'AZURE_SQL_DATABASE' }
    $server = $server -replace '^tcp:','' -replace ',1433$',''
    if ($server -notmatch '\.') { $server += '.database.windows.net' }
    if ($server -notmatch '^[a-zA-Z0-9-]+\.database\.windows\.net$') { throw 'Expected an Azure public-cloud SQL server hostname.' }
    Say INFO "SQL target: $server / $database; business tenant: $businessTenant; team: $team"
    if ((Read-Host 'Confirm this is the assigned training database (Y/N)') -notmatch '^[Yy]$') { throw 'SQL test cancelled by operator.' }
    Add-Type -AssemblyName System.Data
    $quotedDatabase = '"' + $database.Replace('"', '""') + '"'

    $sqlConnectionString = "Server=tcp:$server,1433;Database=$quotedDatabase;Encrypt=True;TrustServerCertificate=False;Connect Timeout=15;"

    $conn = [System.Data.SqlClient.SqlConnection]::new(
        $sqlConnectionString
    )

    $conn.AccessToken = Token 'https://database.windows.net/'
    $conn.Open()
    Say PASS 'SQL connection and Entra authentication'
    function Sql([string]$query,[bool]$scalar = $true) {
        $cmd = $conn.CreateCommand()
        try {
            $cmd.CommandText = $query; $cmd.CommandTimeout = 20
            if ($tx) { $cmd.Transaction = $tx }
            if ($query.Contains('@tenant')) { $cmd.Parameters.Add('@tenant',[System.Data.SqlDbType]::NVarChar,40).Value = $businessTenant }
            if ($query.Contains('@team')) { $cmd.Parameters.Add('@team',[System.Data.SqlDbType]::NVarChar,40).Value = $team }
            if ($query.Contains('@run')) { $cmd.Parameters.Add('@run',[System.Data.SqlDbType]::UniqueIdentifier).Value = $run }
            if ($scalar) { return $cmd.ExecuteScalar() }
            return $cmd.ExecuteNonQuery()
        } finally { $cmd.Dispose() }
    }
    $dbName = Sql 'SELECT DB_NAME()'
    Say PASS "SELECT DB_NAME(): $dbName"
    $inv = Sql 'SELECT COUNT_BIG(*) FROM maf_ap.invoice_snapshots WHERE tenant_id=@tenant'
    $ratings = Sql 'SELECT COUNT_BIG(*) FROM maf_ap.supplier_assessments WHERE tenant_id=@tenant'
    Say PASS "SELECT maf_ap.invoice_snapshots: $inv revision rows"
    Say PASS "SELECT maf_ap.supplier_assessments: $ratings revision rows"
    if ($inv -eq 0 -or $ratings -eq 0) { Say WARN 'Baseline data is missing for the selected business tenant.' }
    $tx = $conn.BeginTransaction()
    $written = Sql @'
INSERT INTO maf_ap.run_events (team_id,run_id,step,tenant_id,status,result_json)
VALUES (@team,@run,'START',@tenant,'OK',N'{"kind":"smoke-test","source":"Smoke-FinalProject.ps1"}');
'@ $false
    if ($written -ne 1) { throw 'Unexpected SQL write count.' }
    $read = Sql "SELECT COUNT(*) FROM maf_ap.run_events WHERE team_id=@team AND run_id=@run AND step='START' AND tenant_id=@tenant"
    if ($read -ne 1) { throw 'SQL ledger read-back did not find exactly one row.' }
    Say PASS 'INSERT and SELECT maf_ap.run_events'
    if ($RollbackSqlEvent) { $tx.Rollback(); $tx.Dispose(); $tx=$null; Say INFO 'Smoke event rolled back; no SQL row retained.' }
    else {
        $tx.Commit(); $tx.Dispose(); $tx=$null
        if ((Sql "SELECT COUNT(*) FROM maf_ap.run_events WHERE team_id=@team AND run_id=@run AND step='START' AND tenant_id=@tenant") -ne 1) { throw 'Committed event could not be read back.' }
        Say PASS "Smoke START event committed and verified: $run"
    }
    $sqlOk = $true
} catch { Say FAIL "SQL: $($_.Exception.Message)"; Say INFO 'Check SQL firewall, Entra database user, maf_ap schema and SELECT/INSERT grants.' }
finally {
    if ($tx) { try { $tx.Rollback() } catch {}; $tx.Dispose(); $tx=$null }
    if ($conn) { $conn.Dispose() }
}

try {
    Write-Host "`n=== APPLICATION INSIGHTS ==="
    $aiCs = Value @('APPLICATIONINSIGHTS_CONNECTION_STRING','APPINSIGHTS_CONNECTION_STRING','APPLICATION_INSIGHTS_CONNECTION_STRING')
    $appId = Value @('APPLICATIONINSIGHTS_APP_ID','APPINSIGHTS_APP_ID','APPLICATION_INSIGHTS_APP_ID')
    $aiName = Value @('APPLICATIONINSIGHTS_NAME','APPINSIGHTS_NAME','APPLICATION_INSIGHTS_NAME','AI_NAME')
    $map = ParseConnection $aiCs
    if (!$appId -and $map['ApplicationId']) { $appId = $map['ApplicationId'] }
    $ai = $null
    if (!$aiCs -or !$appId -or $aiName) {
        $components = @(Resources 'Microsoft.Insights/components')
        if ($aiName) { $components = @($components | Where-Object { $_.name -eq $aiName }) }
        $selected = Choose $components 'Application Insights'
        if ($selected) {
            $ai = AzJson @('resource','show','--ids',$selected.id)
            $discoveredCs = $ai.properties.ConnectionString
            $discoveredMap = ParseConnection ([string]$discoveredCs)
            if ($aiCs -and $map['InstrumentationKey'] -ne $discoveredMap['InstrumentationKey']) { throw 'Discovered App Insights does not match the configured connection string.' }
            if ($appId -and $appId -ne $ai.properties.AppId) { throw 'Discovered App Insights does not match the configured Application ID.' }
            if (!$aiCs) { $aiCs = $discoveredCs }
            if (!$appId) { $appId = $ai.properties.AppId }
        }
    }
    if (!$aiCs) { $aiCs = Ask 'APPLICATIONINSIGHTS_CONNECTION_STRING (Overview)' }
    $map = ParseConnection $aiCs
    if (!$appId -and $map['ApplicationId']) { $appId = $map['ApplicationId'] }
    if (!$appId) { $appId = Ask 'APPLICATIONINSIGHTS_APP_ID (API Access / Application ID)' }
    $appGuid = [guid]::Empty; $ikeyGuid = [guid]::Empty
    if (![guid]::TryParse($appId,[ref]$appGuid) -or ![guid]::TryParse([string]$map['InstrumentationKey'],[ref]$ikeyGuid)) { throw 'Invalid Application ID or instrumentation key.' }
    if ($map['ApplicationId'] -and $map['ApplicationId'] -ne $appId) { throw 'Connection string ApplicationId differs from the selected Application ID.' }
    $endpoint = $map['IngestionEndpoint']
    if (!$endpoint) { $endpoint = 'https://dc.services.visualstudio.com/' }
    $uri = [uri]$endpoint
    if ($uri.Scheme -ne 'https' -or ($uri.Host -notmatch '\.applicationinsights\.azure\.com$' -and $uri.Host -ne 'dc.services.visualstudio.com') -or $uri.UserInfo -or $uri.Query -or $uri.Fragment -or $uri.AbsolutePath -ne '/') { throw 'Unexpected Azure public-cloud ingestion endpoint.' }
    $useEntra = $EntraTelemetry.IsPresent -or ($ai -and $ai.properties.DisableLocalAuth -eq $true)
    if (!$useEntra -and !$ai) { $useEntra = (Read-Host 'App Insights requires Entra-only ingestion? (Y/N) [N]') -match '^[Yy]$' }
    $mode = if ($useEntra) {'Entra ID'} else {'connection string / local ingestion'}
    Say INFO "Application ID: $appId; ingestion host: $($uri.Host); auth: $mode"
    if ((Read-Host 'Confirm this is the assigned training App Insights resource (Y/N)') -notmatch '^[Yy]$') { throw 'Telemetry test cancelled by operator.' }
    $headers = @{}
    $path = 'v2/track'
    if ($useEntra) { $headers.Authorization = 'Bearer ' + (Token 'https://monitor.azure.com/'); $path = 'v2.1/track' }
    $envelope = @{
        name='Microsoft.ApplicationInsights.Event'; time=[DateTime]::UtcNow.ToString('o'); iKey=$ikeyGuid.ToString(); ver=1
        tags=@{'ai.cloud.role'='maf-unit18-smoke'}
        data=@{baseType='EventData';baseData=@{ver=2;name='MAF.FinalProject.Smoke';properties=@{run_id=$run.ToString();team_id=$team;sql_ok=$sqlOk.ToString();kind='smoke-test'}}}
    } | ConvertTo-Json -Depth 8 -Compress
    $trackUri = $endpoint.TrimEnd('/') + '/' + $path
    $ack = Invoke-RestMethod -Uri $trackUri -Method Post -Headers $headers -ContentType 'application/json' -Body $envelope -TimeoutSec 20
    if ($ack.itemsAccepted -ne 1 -or $ack.itemsReceived -ne 1) { throw 'Telemetry was not fully accepted by the ingestion endpoint.' }
    $ingestOk = $true
    Say PASS "POST /$path accepted one synthetic custom event"
} catch { Say FAIL "Application Insights ingestion: $($_.Exception.Message)"; Say INFO 'Check endpoint/network, local authentication policy or Monitoring Metrics Publisher for Entra ingestion.' }

if ($ingestOk) {
    try {
        $kql = "customEvents | where timestamp > ago(1h) | where name == 'MAF.FinalProject.Smoke' | where tostring(customDimensions.run_id) == '$run' | project timestamp, name, customDimensions | take 1"
        $queryUri = 'https://api.applicationinsights.io/v1/apps/' + $appGuid.ToString() + '/query'
        $headers = @{ Authorization = 'Bearer ' + (Token 'https://api.applicationinsights.io') }
        $body = @{query=$kql;timespan='PT1H'} | ConvertTo-Json -Compress
        Say INFO "POST /query; polling for the exact run ID (up to $TelemetryWaitSeconds seconds)"
        $deadline = [DateTime]::UtcNow.AddSeconds($TelemetryWaitSeconds)
        do {
            $result = Invoke-RestMethod -Uri $queryUri -Method Post -Headers $headers -ContentType 'application/json' -Body $body -TimeoutSec 20
            if ($result.error) { throw "Query API returned an error: $($result.error.code)" }
            if ($result.tables -and $result.tables[0].rows.Count -gt 0) { $queryOk=$true; break }
            if ([DateTime]::UtcNow -lt $deadline) { Start-Sleep -Seconds 5 }
        } while ([DateTime]::UtcNow -lt $deadline)
        if ($queryOk) { Say PASS "KQL found the correlated custom event: $run" }
        else { Say WARN 'Ingestion accepted, but event not yet queryable. Check sampling, ingestion delay and Application ID. Query verification remains incomplete.' }
        Write-Host "`nKQL for Application Insights > Logs:`n$kql"
    } catch { Say FAIL "Application Insights query: $($_.Exception.Message)"; Say INFO 'Check query permissions (Monitoring Reader or appropriate workspace access), Application ID and network.' }
}
Write-Host "`n=== SUMMARY ==="
Write-Host "Run ID: $run"
Write-Host "SQL read/write: $sqlOk | AI accepted: $ingestOk | AI query verified: $queryOk"
if ($sqlOk -and $ingestOk -and $queryOk) { Say PASS 'End-to-end infrastructure smoke test'; exit 0 }
Say FAIL 'One or more checks failed or remain unverified.'
exit 1
