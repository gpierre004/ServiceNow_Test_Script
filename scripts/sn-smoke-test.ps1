[CmdletBinding()]
param(
  [Parameter(Mandatory = $false)]
  [string]$ConfigPath,

  [Parameter(Mandatory = $false)]
  [string]$Scope = "x_1796514_portfo_0",

  [Parameter(Mandatory = $false)]
  [string]$TestTable,

  [Parameter(Mandatory = $false)]
  [int]$Limit = 5
)

$ErrorActionPreference = 'Stop'

if ([string]::IsNullOrWhiteSpace($ConfigPath)) {
  $scriptDir = Split-Path -Parent $PSCommandPath
  $ConfigPath = Join-Path $scriptDir "..\\servicenow.config.json"
}

function Normalize-SNString {
  param([AllowNull()][string]$Value)
  if ($null -eq $Value) { return '' }
  # Remove control / non-printable unicode chars that can break URI parsing.
  return ($Value -replace '\p{C}', '').Trim()
}

function Get-SNConfig {
  param([Parameter(Mandatory = $true)][string]$Path)

  if (-not (Test-Path -LiteralPath $Path)) {
    throw "Config file not found: $Path"
  }

  $raw = Get-Content -LiteralPath $Path -Raw
  try {
    return $raw | ConvertFrom-Json
  } catch {
    throw "Failed to parse JSON config at $Path. $($_.Exception.Message)"
  }
}

function Get-BasicAuthHeader {
  param(
    [Parameter(Mandatory = $true)][string]$Username,
    [Parameter(Mandatory = $true)][string]$Password
  )

  $bytes = [System.Text.Encoding]::UTF8.GetBytes("$Username`:$Password")
  $b64 = [System.Convert]::ToBase64String($bytes)
  return @{ Authorization = "Basic $b64" }
}

function Join-Url {
  param(
    [Parameter(Mandatory = $true)][string]$Base,
    [Parameter(Mandatory = $true)][string]$Path
  )

  $baseTrimmed = $Base.Trim().TrimEnd('/')
  $pathTrimmed = $Path.Trim().TrimStart('/')
  return "$baseTrimmed/$pathTrimmed"
}

function Invoke-SN {
  param(
    [Parameter(Mandatory = $true)][string]$Method,
    [Parameter(Mandatory = $true)][string]$Url,
    [Parameter(Mandatory = $true)][hashtable]$Headers,
    [Parameter(Mandatory = $false)][hashtable]$Query
  )

  Write-Host "DEBUG: URL at start of Invoke-SN: '$Url'" -ForegroundColor Yellow

  if ($null -ne $Query -and $Query.Count -gt 0) {
    $qs = ($Query.GetEnumerator() | ForEach-Object {
      $k = [System.Uri]::EscapeDataString([string]$_.Key)
      $v = [System.Uri]::EscapeDataString([string]$_.Value)
      "$k=$v"
    }) -join '&'
    # Use subexpression to avoid PowerShell parsing `$Url?` as a single token and dropping the base URL.
    $Url = "$($Url)?$qs"
  }

  Write-Host "DEBUG: After query: '$Url'" -ForegroundColor Yellow

  Write-Host "DEBUG: Final URL: '$Url'" -ForegroundColor Yellow

  $allHeaders = @{
    Accept       = 'application/json'
    'User-Agent' = 'ServiceNow_Test_Script/1.0'
  }
  foreach ($k in $Headers.Keys) { $allHeaders[$k] = $Headers[$k] }

  try {
    $uri = [Uri]$Url
  } catch {
    Write-Host "DEBUG: Failed to parse URL: '$Url'" -ForegroundColor Yellow
    throw "Invalid URL built by script: [$Url]"
  }

  try {
    return Invoke-RestMethod -Method $Method -Uri $uri -Headers $allHeaders
  } catch [System.UriFormatException] {
    throw ("URI format error calling ServiceNow. Host=[{0}] Url=[{1}]" -f $uri.Host, $uri.AbsoluteUri)
  } catch {
    throw
  }
}

function Assert-HasResult {
  param(
    [Parameter(Mandatory = $true)][string]$Name,
    [Parameter(Mandatory = $true)]$Response
  )

  if ($null -eq $Response -or $null -eq $Response.result) {
    throw "[$Name] Unexpected response shape (missing .result)."
  }

  $count = 0
  if ($Response.result -is [System.Array]) {
    $count = $Response.result.Count
  } else {
    $count = 1
  }

  if ($count -lt 1) {
    throw "[$Name] No results returned."
  }

  return $count
}

$config = Get-SNConfig -Path $ConfigPath
$instanceUrl = Normalize-SNString ([string]$config.instanceUrl)
$username = Normalize-SNString ([string]$config.username)
$pwdVar = Normalize-SNString ([string]$config.passwordEnvVar)

Write-Host "DEBUG: instanceUrl: '$instanceUrl'" -ForegroundColor Yellow

if ([string]::IsNullOrWhiteSpace($instanceUrl) -or [string]::IsNullOrWhiteSpace($username) -or [string]::IsNullOrWhiteSpace($pwdVar)) {
  throw "Config must include instanceUrl, username, passwordEnvVar. See servicenow.config.json."
}

$password = (Get-Item -Path "Env:$pwdVar" -ErrorAction SilentlyContinue).Value
if ([string]::IsNullOrWhiteSpace($password)) {
  throw ("Environment variable {0} is not set. Example: `$env:{0} = 'your_password'" -f $pwdVar)
}

$auth = Get-BasicAuthHeader -Username $username -Password $password

Write-Host "ServiceNow instance: $instanceUrl"
Write-Host "User: $username"
Write-Host "Testing scope: $Scope"
if (-not [string]::IsNullOrWhiteSpace($TestTable)) {
  Write-Host "Testing table: $TestTable"
}
Write-Host "---"

# 1) Verify scope exists
$scopeUrl = Join-Url -Base $instanceUrl -Path '/api/now/table/sys_scope'
Write-Host "DEBUG: scopeUrl: '$scopeUrl'" -ForegroundColor Yellow
$scopeResp = Invoke-SN -Method 'GET' -Url $scopeUrl -Headers $auth -Query @{
  sysparm_limit = 1
  sysparm_query = "scope=$Scope"
  sysparm_fields = 'sys_id,scope,name'
}
$scopeCount = Assert-HasResult -Name 'Scope lookup' -Response $scopeResp
$foundScope = $scopeResp.result[0]
Write-Host "[OK] Scope exists: $($foundScope.scope) ($($foundScope.name))"

# 2) Verify user exists
$userUrl = Join-Url -Base $instanceUrl -Path '/api/now/table/sys_user'
$userResp = Invoke-SN -Method 'GET' -Url $userUrl -Headers $auth -Query @{
  sysparm_limit = 1
  sysparm_query = "user_name=$username"
  sysparm_fields = 'sys_id,user_name,name,active'
}
$userCount = Assert-HasResult -Name 'User lookup' -Response $userResp
$foundUser = $userResp.result[0]
Write-Host "[OK] User exists: $($foundUser.user_name) (active=$($foundUser.active))"

# 3) List a few tables in that scope (custom tables typically appear here)
$dbObjectUrl = Join-Url -Base $instanceUrl -Path '/api/now/table/sys_db_object'
$dbObjectResp = Invoke-SN -Method 'GET' -Url $dbObjectUrl -Headers $auth -Query @{
  sysparm_limit = $Limit
  sysparm_query = "sys_scope.scope=$Scope"
  sysparm_fields = 'name,label,super_class'
}

if ($null -ne $dbObjectResp -and $null -ne $dbObjectResp.result -and ($dbObjectResp.result | Measure-Object).Count -gt 0) {
  Write-Host "[OK] Found table definitions in scope (showing up to $Limit):"
  $dbObjectResp.result | ForEach-Object {
    Write-Host "  - $($_.name) ($($_.label))"
  }
} else {
  Write-Host "[WARN] No table definitions found in scope via sys_db_object. This can be normal if the user lacks access or the app has no custom tables."
}

# 4) Optional: verify a specific app table is accessible via Table API
if (-not [string]::IsNullOrWhiteSpace($TestTable)) {
  $tableName = Normalize-SNString $TestTable

  # Confirm the table definition exists in the expected scope (best-effort)
  $tableDefResp = Invoke-SN -Method 'GET' -Url $dbObjectUrl -Headers $auth -Query @{
    sysparm_limit = 1
    sysparm_query = "name=$tableName^sys_scope.scope=$Scope"
    sysparm_fields = 'name,label'
  }

  if ($null -ne $tableDefResp -and $null -ne $tableDefResp.result -and ($tableDefResp.result | Measure-Object).Count -gt 0) {
    Write-Host "[OK] Table definition found in scope: $tableName"
  } else {
    Write-Host "[WARN] Table definition not found in sys_db_object for scope $($Scope): $($tableName)"
  }

  $tableUrl = Join-Url -Base $instanceUrl -Path ("/api/now/table/{0}" -f $tableName)
  try {
    $tableResp = Invoke-SN -Method 'GET' -Url $tableUrl -Headers $auth -Query @{
      sysparm_limit = 1
      sysparm_fields = 'sys_id'
    }

    if ($null -ne $tableResp -and $null -ne $tableResp.result) {
      Write-Host "[OK] Table API reachable for $tableName"
    } else {
      Write-Host "[WARN] Table API response missing .result for $tableName"
    }
  } catch {
    Write-Host "[WARN] Table API check failed for $($tableName): $($_.Exception.Message)"
  }
}

Write-Host "---"
Write-Host "Smoke test complete."
