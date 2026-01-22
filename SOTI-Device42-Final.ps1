
<#
 SOTI → Device42 Sync (Custom Fields Only, Delta-Based)

 - Creates devices minimally (name, tag, optional serial)
 - Sets physical subtype to "Mobile"
 - Writes ONLY seven Device42 custom device fields:
   HardwareSerialNumber, ImeiOrMeid, Manufacturer, Model, OSVersion, PersonalizedName, Platform
 - Delta mode: pulls only SOTI devices whose LastAgentConnectTime > last successful run
 - CF writes are skipped unless values changed (hash comparison, cached locally)

 Notes:
 - SOTI /devices/search supports advanced filter expressions (used for LastAgentConnectTime delta).
 - Device42 supports device custom fields via REST; it’s safe to update selectively when values changed.
#>

param(
    [switch]$DryRun,
    [switch]$SyncDeletions,
    [switch]$Purge,

    # TEMP throttle for testing. Set to 0 (or remove) for full run.
    [int]$MaxDevices = 10,

    [string]$PreviewCsvPath = "C:\admin\Scripts\Soti-Device42",
    [string]$LogPath        = "C:\admin\Scripts\Soti-Device42\SOTI_Device42Log.log"
)

# =============================
# GLOBAL SETTINGS
# =============================
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$HttpTimeoutSec = 60
$MaxRetries     = 3
$SotiPageSize   = 50

# Ensure working directory exists
New-Item -ItemType Directory -Force -Path $PreviewCsvPath | Out-Null

# =============================
# STATE (last sync + CF hash cache)
# =============================
$StatePath   = Join-Path $PreviewCsvPath "SOTI_Missing_State.json"      # stores last_successful_sync_utc
$CfStatePath = Join-Path $PreviewCsvPath "SOTI_CF_Hash_State.json"      # stores per-device CF hashes

# Load last-successful sync timestamp (default: 30-day lookback on first run)
$state    = if (Test-Path $StatePath) { Get-Content $StatePath | ConvertFrom-Json } else { @{} }
$lastSync = if ($state.last_successful_sync_utc) { [DateTime]$state.last_successful_sync_utc } else { (Get-Date).AddDays(-30) }

# --- CF hash cache: ALWAYS make it a hashtable ---
$cfState = @{}
if (Test-Path $CfStatePath) {
    try {
        $raw = Get-Content $CfStatePath -Raw
        if (-not [string]::IsNullOrWhiteSpace($raw)) {
            $obj = $raw | ConvertFrom-Json
            if ($obj) {
                foreach ($p in $obj.PSObject.Properties) {
                    $cfState[$p.Name] = $p.Value
                }
            }
        }
    } catch {
        Write-Host "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')][ERROR] Warning: could not read/parse CF state file '$CfStatePath'. Starting fresh. $_"
        $cfState = @{}
    }
} else {
    $dir = Split-Path -Parent $CfStatePath
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    '{}' | Set-Content $CfStatePath
}

function Save-State {
    param([datetime]$When)

    # Save watermark
    $state.last_successful_sync_utc = $When.ToUniversalTime().ToString("o")

    try {
        $state   | ConvertTo-Json -Depth 5 | Set-Content $StatePath
    } catch {
        Write-Host "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')][ERROR] ERROR writing state file '$StatePath' : $_"
    }
    try {
        $cfState | ConvertTo-Json -Depth 5 | Set-Content $CfStatePath
    } catch {
        Write-Host "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')][ERROR] ERROR writing CF state file '$CfStatePath' : $_"
    }
}

# =============================
# LOGGING + ROTATION (10 MB)
# =============================
function Write-Log {
    param([string]$Message,[string]$Level="INFO")
    $ts   = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    $line = "[$ts][$Level] $Message"
    Write-Host $line
    Add-Content -Path $LogPath -Value $line
}
if (Test-Path $LogPath) {
    $logItem = Get-Item $LogPath
    if ($logItem.Length -gt 10MB) {
        $arch = ('{0}.{1:yyyyMMdd_HHmmss}.log' -f ($LogPath -replace '\.log$',''), (Get-Date))
        Move-Item $LogPath $arch -Force
    }
}

# =============================
# RETRY HELPER
# =============================
function Invoke-WithRetry {
    param([scriptblock]$b)
    for ($i=1; $i -le $MaxRetries; $i++) {
        try { return & $b }
        catch {
            if ($i -eq $MaxRetries) { throw }
            Start-Sleep -Seconds ([Math]::Min(15, [Math]::Pow(2,$i)))
        }
    }
}

# =============================
# SECRET SERVER
# =============================
$SecretServerBase = "https://drivetime.secretservercloud.com"
$SotiSecretId = 10567
$D42SecretId  = 10577
$CredFile     = "$PSScriptRoot\.ss_api_cred.xml"

$ssCred     = Import-Clixml $CredFile
$SS_ApiUser = $ssCred.UserName
$SS_ApiPass = $ssCred.GetNetworkCredential().Password

function Get-SS-Token {
    Invoke-WithRetry {
        Invoke-RestMethod -Method POST `
            -Uri "$SecretServerBase/oauth2/token" `
            -Body @{ username=$SS_ApiUser; password=$SS_ApiPass; grant_type="password" } `
            -TimeoutSec $HttpTimeoutSec
    }
}
function Get-Secret($tok,$id) {
    Invoke-WithRetry {
        Invoke-RestMethod `
            -Uri "$SecretServerBase/api/v1/secrets/$id" `
            -Headers @{ Authorization="Bearer $tok" } `
            -TimeoutSec $HttpTimeoutSec
    }
}
function Get-Field($sec,$name) {
    ($sec.items | Where-Object {
        $_.slug -eq $name -or $_.fieldName -eq $name -or $_.displayName -eq $name
    }).itemValue
}

$token = (Get-SS-Token).access_token
$soti  = Get-Secret $token $SotiSecretId
$d42   = Get-Secret $token $D42SecretId

$BaseUrl      = Get-Field $soti 'Base Url'
$ClientId     = Get-Field $soti 'Client ID'
$ClientSecret = Get-Field $soti 'Client Secret'
$Username     = Get-Field $soti 'Username'
$Password     = Get-Field $soti 'Password'

$D42User     = Get-Field $d42 'Username'
$D42Password = Get-Field $d42 'Password'
$D42BaseUrl  = "https://device42.coexist.local"

# =============================
# NORMALIZE SOTI API ROOT
# =============================
$BaseUrl = $BaseUrl.Trim().TrimEnd('/')
if     ($BaseUrl -match '/MobiControl/api$') { $ApiRoot = $BaseUrl }
elseif ($BaseUrl -match '/MobiControl/?$')   { $ApiRoot = "$BaseUrl/api" }
else                                         { $ApiRoot = "$BaseUrl/MobiControl/api" }
Write-Log "Using SOTI API root: $ApiRoot"

# =============================
# AUTH — SOTI
# =============================
function Get-BasicAuth($i,$s){ "Basic " + [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes("$i`:$s")) }
$sotiToken = Invoke-WithRetry {
    Invoke-RestMethod -Method POST `
        -Uri "$ApiRoot/token" `
        -Headers @{ Authorization = Get-BasicAuth $ClientId $ClientSecret } `
        -Body @{ grant_type="password"; username=$Username; password=$Password } `
        -TimeoutSec $HttpTimeoutSec
}
$headers = @{ Authorization="Bearer $($sotiToken.access_token)"; Accept="application/json" }

# =============================
# HELPERS
# =============================
function Pick { param($o,$p) foreach($x in $p){ $v = $o | Select-Object -ExpandProperty $x -ErrorAction SilentlyContinue; if ($v) { return $v } } $null }
function Get-D42Auth { "Basic " + [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes("$D42User`:$D42Password")) }

# --- CF Hash helper (skip unchanged writes) ---
function Get-CFHash {
    param([hashtable]$Fields)
    $ordered = $Fields.GetEnumerator() | Sort-Object Key
    $concat  = ($ordered | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join '|'
    $sha1    = [System.Security.Cryptography.SHA1]::Create()
    $bytes   = [Text.Encoding]::UTF8.GetBytes($concat)
    ($sha1.ComputeHash($bytes) | ForEach-Object ToString x2) -join ''
}

# =============================
# FETCH SOTI DELTA (by LastAgentConnectTime)
# =============================
function Get-SotiDeltaDevices {
    param([datetime]$SinceUtc)

    # Advanced filter on /devices/search: quote datetime literal
    # Example: LastAgentConnectTime>'2025-12-23T17:32:35Z'
    $ts  = $SinceUtc.ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
    $flt = [System.Uri]::EscapeDataString("LastAgentConnectTime>'$ts'")
    $url = "$ApiRoot/devices/search?filter=$flt"

    Write-Log "SOTI delta fetch: LastAgentConnectTime > '$ts'"
    $resp = Invoke-WithRetry {
        Invoke-RestMethod -Uri $url -Headers $headers -TimeoutSec $HttpTimeoutSec
    }

    if     ($resp -is [System.Array]) { $resp }
    elseif ($resp.value)               { $resp.value }
    elseif ($resp)                     { @($resp) }
    else                               { @() }
}

# (Old) Full scan kept for reference; not used in delta mode
function Get-AllSotiDevices {
    $skip = 0
    $all  = New-Object System.Collections.Generic.List[object]
    while ($true) {
        Write-Log "Fetching SOTI devices (skip=$skip)..."
        $resp = Invoke-WithRetry {
            Invoke-RestMethod `
                -Uri "$ApiRoot/devices?skip=$skip" `
                -Headers $headers `
                -TimeoutSec $HttpTimeoutSec
        }
        $items = if ($resp -is [System.Array]) { $resp }
                 elseif ($resp.value) { $resp.value }
                 else { @($resp) }
        if ($items.Count -eq 0) { break }
        foreach ($i in $items) { $all.Add($i) }
        Write-Log "Fetched $($all.Count) SOTI devices so far"
        $skip += $SotiPageSize
    }
    Write-Log "Total SOTI devices fetched: $($all.Count)"
    return $all
}

# =============================
# PRELOAD DEVICE42 (DEDUP INDEX)
# =============================
Write-Log "Loading existing Device42 SOTI inventory"
$d42Index = @{}
$existing = Invoke-WithRetry {
    Invoke-RestMethod `
        -Uri "$D42BaseUrl/api/1.0/devices/?tags=soti" `
        -Headers @{ Authorization = Get-D42Auth } `
        -TimeoutSec $HttpTimeoutSec
}
foreach ($d in $existing) {
    if ($d.serial_no) { $d42Index[$d.serial_no] = $true }
    elseif ($d.name)  { $d42Index[$d.name]      = $true }
}

# =============================
# D42 CUSTOM FIELDS HELPER
# =============================
function Set-D42CustomFields {
    param(
        [Parameter(Mandatory=$true)][string]$DeviceName,
        [Parameter(Mandatory=$true)][hashtable]$Fields
    )
    foreach ($k in $Fields.Keys) {
        $v = $Fields[$k]
        if ([string]::IsNullOrWhiteSpace($v)) { continue }
        try {
            Invoke-WithRetry {
                Invoke-RestMethod -Method PUT `
                    -Uri "$D42BaseUrl/api/1.0/device/custom_field/" `
                    -Headers @{ Authorization = Get-D42Auth } `
                    -ContentType 'application/x-www-form-urlencoded' `
                    -Body @{ name = $DeviceName; key = $k; value = $v } `
                    -TimeoutSec $HttpTimeoutSec
            }
            Write-Log "CF → $DeviceName [$k]=$v"
        } catch {
            Write-Log "CF ERROR → $DeviceName [$k]: $_" "ERROR"
        }
    }
}

# =============================
# MAIN SYNC (delta + CF change detection)
# =============================

# --- Get only changed SOTI devices since last successful run ---
$devices = Get-SotiDeltaDevices -SinceUtc $lastSync

# Optional temporary throttle (random subset) remains commented out
#if ($MaxDevices -gt 0 -and $devices.Count -gt $MaxDevices) {
#    Write-Log "TEMP LIMIT ENABLED → Randomly selecting $MaxDevices of $($devices.Count) devices"
#    $devices = $devices | Get-Random -Count $MaxDevices
#}

if (-not $devices -or $devices.Count -eq 0) {
    Write-Log "No SOTI changes since $($lastSync.ToUniversalTime().ToString('o')) — exiting."
    Save-State -When (Get-Date)
    Write-Log "=== SCRIPT COMPLETE ==="
    return
}

Write-Log "Delta sync: processing $($devices.Count) changed device(s) since $($lastSync.ToUniversalTime().ToString('o'))"

$counter = 0
foreach ($d in $devices) {
    $counter++

    # Prefer SOTI's PersonalizedName when present
    $rawName = Pick $d @("DeviceName","PersonalizedName","Name")
    if (-not $rawName) { continue }

    # Ensure 'SOTI - ' prefix idempotently
    if ($rawName -notmatch '^SOTI\s*-\s*') { $name = "SOTI - $rawName" } else { $name = $rawName }

    # ----- Collect SOTI properties (safe fallbacks) -----
    $hwSerial     = Pick $d @("HardwareSerialNumber","ManufacturerSerialNumber","SerialNumber","SERIALNUM")
    $imeiOrMeid   = Pick $d @("ImeiOrMeid","IMEI_MEID_ESN","IMEI","MEID","ESN")
    $manufacturer = Pick $d @("Manufacturer","DeviceManufacturer","Vendor")
    $model        = Pick $d @("Model","DeviceModel","ModelName")
    $platform     = Pick $d @("Platform","OperatingSystem","Family")
    $osVersion    = Pick $d @("OSVersion","OS","OperatingSystemVersion")
    $personalized = Pick $d @("PersonalizedName","PersonalizedDeviceName")

    # Use serial if present to dedupe; otherwise fall back to name
    $serial = if ($hwSerial) { $hwSerial } else { Pick $d @("IMEI_MEID_ESN","ICCID") }
    $key    = if ($serial)   { $serial }  else { $name }

    # Minimal body for create; set physical subtype to Mobile
    $body = @{
        name    = $name
        tags    = "soti"
        type    = "physical"
        type_id = 2
        subtype = "Mobile"
    }
    if ($serial) { $body.serial_no = $serial }

    # Create in Device42 if not present
    if (-not $d42Index.ContainsKey($key)) {
        if (-not $DryRun) {
            try {
                Invoke-WithRetry {
                    Invoke-RestMethod -Method POST `
                        -Uri "$D42BaseUrl/api/1.0/devices/" `
                        -Headers @{ Authorization = Get-D42Auth } `
                        -ContentType 'application/x-www-form-urlencoded' `
                        -Body $body `
                        -TimeoutSec $HttpTimeoutSec
                }
                $d42Index[$key] = $true
            } catch {
                Write-Log "ERROR creating device $name : $_" "ERROR"
                continue
            }
        }
        Write-Log ("[{0}] CREATE → {1}" -f $counter, $name)
    } else {
        Write-Log ("[{0}] FOUND (exists) → {1}" -f $counter, $name)
    }

    # ----- Push seven custom fields ONLY if changed -----
    if (-not $DryRun) {
        $cf = @{
            "HardwareSerialNumber" = $hwSerial
            "ImeiOrMeid"           = $imeiOrMeid
            "Manufacturer"         = $manufacturer
            "Model"                = $model
            "OSVersion"            = $osVersion
            "PersonalizedName"     = $personalized
            "Platform"             = $platform
        }
        $hash = Get-CFHash -Fields $cf

        if ($cfState.ContainsKey($key)) {
            if ($cfState[$key] -ne $hash) {
                Set-D42CustomFields -DeviceName $name -Fields $cf
                if ([string]::IsNullOrWhiteSpace($key)) {
                    Write-Log "CF state not updated: missing device key for '$name'." "ERROR"
                } else {
                    $cfState[$key] = $hash
                }
            } else {
                Write-Log "CF skipped (unchanged) → $name"
            }
        } else {
            # First time we've seen this key in the cache
            Set-D42CustomFields -DeviceName $name -Fields $cf
            if ([string]::IsNullOrWhiteSpace($key)) {
                Write-Log "CF state not updated: missing device key for '$name'." "ERROR"
            } else {
                $cfState[$key] = $hash
            }
        }
    }
}

Write-Log "=== SYNC COMPLETE ==="

# =============================
# OPTIONAL RECONCILIATION (placeholder)
# =============================
if ($SyncDeletions) {
    Write-Log "Reconciliation logic unchanged from prior hardened version"
}

# Advance watermark only after successful run and persist CF hash cache
Save-State -When (Get-Date)
Write-Log "=== SCRIPT COMPLETE ==="
