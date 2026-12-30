
[CmdletBinding()]
param(
    [string]$ModelDir       = "C:\Models",
    [string]$PresetFile     = "C:\Models\models.ini",
    [int]$Port              = 1111,
    [int]$Context           = 0,
    [int]$Threads           = 6,
    [int]$ModelsMax         = 1,
    [int]$IdleSeconds       = 300,
    [int]$CacheRam          = 2048,
    [ValidateSet("auto", "on", "off")]
    [string]$FlashAttention = "auto",
    [string]$Device         = "",
    [int]$FitTarget         = 512,
    [ValidateSet("none", "ngram-mod")]
    [string]$SpecType       = "ngram-mod",
    [int]$SpecNgramMatch    = 16,
    [int]$SpecNgramMin      = 16,
    [int]$SpecNgramMax      = 32,
    [string]$ApiKey         = "",
    [switch]$Lan
)

$ErrorActionPreference = "Stop"

# ============================================================
# LLAMA.CPP ROUTER
# Windows | Vulkan | GTX 1650
# ============================================================

$HostIP = if ($Lan) { "0.0.0.0" } else { "127.0.0.1" }
$DisplayURL = "http://127.0.0.1:$Port"

try {
    $Host.UI.RawUI.WindowTitle = "llama.cpp Router :$Port"
} catch {}

# ------------------------------------------------------------
# 1. VALIDATION
# ------------------------------------------------------------

if (-not (Test-Path -LiteralPath $ModelDir -PathType Container)) {
    throw "Model directory not found: $ModelDir"
}
$ModelDir = (Resolve-Path -LiteralPath $ModelDir).Path
if ($ModelDir.Length -gt 3) {
    $ModelDir = $ModelDir.TrimEnd('\')
}

$Device = if ([string]::IsNullOrWhiteSpace($Device)) { "" } else { $Device.Trim() }
$ApiKey = if ([string]::IsNullOrWhiteSpace($ApiKey)) { "" } else { $ApiKey.Trim() }

if ($ModelsMax -lt 1) { throw "ModelsMax must be >= 1." }
if ($Threads -lt 1) { throw "Threads must be >= 1." }
if ($CacheRam -lt 0) { throw "CacheRam cannot be negative." }
if ($Context -lt 0) { throw "Context cannot be negative." }
if ($FitTarget -lt 0) { throw "FitTarget cannot be negative." }
if ($IdleSeconds -eq 0 -or $IdleSeconds -lt -1) {
    throw "IdleSeconds must be -1 or greater than 0."
}
if ($Port -lt 1 -or $Port -gt 65535) {
    throw "Invalid port."
}
if ($SpecNgramMatch -lt 1) { throw "SpecNgramMatch must be >= 1." }
if ($SpecNgramMin -lt 1) { throw "SpecNgramMin must be >= 1." }
if ($SpecNgramMax -lt $SpecNgramMin) { throw "SpecNgramMax must be >= SpecNgramMin." }

$Server = Get-Command llama-server -CommandType Application -ErrorAction SilentlyContinue
if (-not $Server) {
    throw "llama-server not found. Check PATH."
}

$Executable = if ($Server.Source) { $Server.Source } else { $Server.Path }

function Invoke-LlamaQuery {
    param([string[]]$QueryArgs)

    $PrevPref = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        & $Executable @QueryArgs 2>&1
    } finally {
        $ErrorActionPreference = $PrevPref
    }
}

# ------------------------------------------------------------
# 2. PORT CHECK
# ------------------------------------------------------------

$PortInUse = @(
    Get-NetTCPConnection -LocalPort $Port -State Listen `
        -ErrorAction SilentlyContinue
)

if ($PortInUse.Count -gt 0) {
    $ProcessId = $PortInUse[0].OwningProcess
    $Process = Get-Process -Id $ProcessId -ErrorAction SilentlyContinue
    $ProcessName = if ($Process) { $Process.ProcessName } else { "Unknown" }

    throw "Port $Port occupied by $ProcessName (PID: $ProcessId)."
}

# ------------------------------------------------------------
# 3. VERSION
# ------------------------------------------------------------

$VersionOutput = (Invoke-LlamaQuery @("--version") | Out-String)

$Version = "Unknown"
$Build = "Unknown"

if ($VersionOutput -match 'version:\s*([^\s]+)\s*\(build\s*(\d+),\s*commit\s*([a-f0-9]+)\)') {
    $Version = $Matches[1]
    $Build = "$($Matches[2]) ($($Matches[3]))"
}

# ------------------------------------------------------------
# 4. GPU INFORMATION
# ------------------------------------------------------------

$GpuInfo = @("Unavailable")

if (Get-Command nvidia-smi -ErrorAction SilentlyContinue) {

    $RawGpu = @(
        nvidia-smi --query-gpu=name,memory.used,memory.total,temperature.gpu `
            --format=csv,noheader,nounits 2>$null
    )

    if ($RawGpu.Count -gt 0 -and $RawGpu[0]) {

        $GpuInfo = @()

        foreach ($Gpu in $RawGpu) {
            $Parts = $Gpu -split ',\s*'

            if ($Parts.Count -ge 4) {
                $GpuInfo += "$($Parts[0]) | VRAM: $($Parts[1])/$($Parts[2]) MB | Temp: $($Parts[3]) C"
            }
        }
    }
}

if ($GpuInfo.Count -eq 0) {
    $GpuInfo = @("Unavailable")
}

# ------------------------------------------------------------
# 5. BACKEND / DEVICE DISCOVERY
# ------------------------------------------------------------

$Backends = [System.Collections.Generic.List[string]]::new()
$Devices = [System.Collections.Generic.List[string]]::new()

$DeviceOutput = Invoke-LlamaQuery @("--list-devices")

foreach ($Line in $DeviceOutput) {

    $Trimmed = "$Line".Trim()

    if ($Trimmed -match '^([A-Za-z]+)\d+:') {

        $Devices.Add($Trimmed)

        if (-not $Backends.Contains($Matches[1])) {
            $Backends.Add($Matches[1])
        }
    }
}

$BackendName = if ($Backends.Count -gt 0) {
    $Backends -join ", "
} else {
    "CPU / No accelerator detected"
}

# ------------------------------------------------------------
# 6. MODEL DISCOVERY
# ------------------------------------------------------------

$AllGguf = @(
    Get-ChildItem -LiteralPath $ModelDir -Recurse -File `
        -Filter "*.gguf" -ErrorAction SilentlyContinue
)

$Models = @(
    $AllGguf | Where-Object {
        $_.Name -notmatch 'mmproj' -and
        ($_.Name -notmatch '\d{5}-of-\d{5}' -or $_.Name -match '00001-of-\d{5}')
    }
)

$Mmprojs = @(
    $AllGguf | Where-Object {
        $_.Name -match 'mmproj'
    }
)

$HasPreset = Test-Path -LiteralPath $PresetFile -PathType Leaf
if ($PSBoundParameters.ContainsKey('PresetFile') -and -not $HasPreset) {
    throw "Preset file not found: $PresetFile"
}
if ($HasPreset) {
    $PresetFile = (Resolve-Path -LiteralPath $PresetFile).Path
}

$HasFlashOverride     = $PSBoundParameters.ContainsKey('FlashAttention')
$HasDeviceOverride    = $PSBoundParameters.ContainsKey('Device') -and [bool]$Device
$HasFitOverride       = $PSBoundParameters.ContainsKey('FitTarget')
$HasSpecTypeOverride  = $PSBoundParameters.ContainsKey('SpecType')
$HasSpecMatchOverride = $PSBoundParameters.ContainsKey('SpecNgramMatch')
$HasSpecMinOverride   = $PSBoundParameters.ContainsKey('SpecNgramMin')
$HasSpecMaxOverride   = $PSBoundParameters.ContainsKey('SpecNgramMax')

# ------------------------------------------------------------
# 7. EFFECTIVE CONFIGURATION
# ------------------------------------------------------------

$ContextInfo = if ($Context -gt 0) {
    "$Context (CLI override)"
} elseif ($HasPreset) {
    "Per-model INI"
} else {
    "8192 (fallback)"
}

$FlashInfo = if ($HasPreset) {
    if ($HasFlashOverride) { "$FlashAttention (CLI override)" } else { "Controlled by models.ini" }
} else {
    $FlashAttention
}

$DeviceInfo = if ($HasPreset) {
    if ($HasDeviceOverride) { "$Device (CLI override)" } else { "Controlled by models.ini" }
} elseif ($Device) {
    $Device
} else {
    "auto"
}

$FitInfo = if ($HasPreset) {
    if ($HasFitOverride) { "$FitTarget MiB (CLI override)" } else { "Controlled by models.ini" }
} else {
    "$FitTarget MiB"
}

$SpecSummary = if ($SpecType -eq "none") {
    "none"
} else {
    "$SpecType (match=$SpecNgramMatch, min=$SpecNgramMin, max=$SpecNgramMax)"
}

$SpecParamOverrides = [System.Collections.Generic.List[string]]::new()
if ($SpecType -ne "none") {
    if ($HasSpecMatchOverride) { $SpecParamOverrides.Add("n-match=$SpecNgramMatch") }
    if ($HasSpecMinOverride)   { $SpecParamOverrides.Add("n-min=$SpecNgramMin") }
    if ($HasSpecMaxOverride)   { $SpecParamOverrides.Add("n-max=$SpecNgramMax") }
}

$SpecInfo = if ($HasPreset) {
    if ($HasSpecTypeOverride) {
        if ($SpecParamOverrides.Count -gt 0) {
            "$SpecType ($($SpecParamOverrides -join ', ')) (CLI override)"
        } else {
            "$SpecType (CLI override)"
        }
    } elseif ($SpecParamOverrides.Count -gt 0) {
        "Controlled by models.ini (CLI override: $($SpecParamOverrides -join ', '))"
    } else {
        "Controlled by models.ini"
    }
} else {
    $SpecSummary
}

# ------------------------------------------------------------
# 8. BANNER
# ------------------------------------------------------------

Clear-Host

Write-Host "========================================================" -ForegroundColor Cyan
Write-Host "                LLAMA.CPP MODEL ROUTER                  " -ForegroundColor Cyan
Write-Host "========================================================" -ForegroundColor Cyan

Write-Host "`n[ VERSION ]" -ForegroundColor Yellow
Write-Host "  Version    : $Version"
Write-Host "  Build      : $Build"
Write-Host "  Executable : $Executable"

Write-Host "`n[ HARDWARE ]" -ForegroundColor Yellow
Write-Host "  Backend    : $BackendName"

foreach ($DeviceItem in $Devices) {
    Write-Host "  Device     : $DeviceItem"
}

foreach ($Gpu in $GpuInfo) {
    Write-Host "  GPU        : $Gpu"
}

Write-Host "`n[ ROUTER CONFIGURATION ]" -ForegroundColor Yellow
Write-Host "  Model Dir  : $ModelDir"
Write-Host "  Models Max : $ModelsMax"
Write-Host "  Context    : $ContextInfo"
Write-Host "  Threads    : $Threads"
Write-Host "  RAM Cache  : $CacheRam MiB per model"
Write-Host "  Idle Sleep : $IdleSeconds seconds"
Write-Host "  Flash Attn : $FlashInfo"
Write-Host "  Device     : $DeviceInfo"
Write-Host "  Fit Target : $FitInfo"
Write-Host "  Speculative: $SpecInfo"
Write-Host "  Presets    : $(if ($HasPreset) { $PresetFile } else { 'Not configured' })"

Write-Host "`n[ MODEL INVENTORY ]" -ForegroundColor Yellow
Write-Host "  Models     : $($Models.Count)"
Write-Host "  MMProj     : $($Mmprojs.Count)"

foreach ($Model in $Models) {
    $TotalBytes = if ($Model.Name -match '^(.*)-\d{5}-of-(\d{5})\.gguf$') {
        $Prefix = [regex]::Escape($Matches[1])
        $TotalShards = [regex]::Escape($Matches[2])
        $ShardPattern = "^${Prefix}-\d{5}-of-${TotalShards}\.gguf$"
        ($AllGguf | Where-Object { $_.DirectoryName -eq $Model.DirectoryName -and $_.Name -match $ShardPattern } | Measure-Object -Property Length -Sum).Sum
    } else {
        $Model.Length
    }
    $SizeGB = [math]::Round($TotalBytes / 1GB, 2)
    $RelativePath = $Model.FullName.Substring($ModelDir.Length).TrimStart('\')
    Write-Host ("  - {0,-48} {1,6} GB" -f $RelativePath, $SizeGB)
}

foreach ($Mmproj in $Mmprojs) {
    Write-Host "  MMProj     : $($Mmproj.Name)" -ForegroundColor DarkGray
}

Write-Host "`n[ ENDPOINTS ]" -ForegroundColor Yellow
Write-Host "  Web UI     : $DisplayURL"
Write-Host "  OpenAI API : $DisplayURL/v1"
Write-Host "  Chat       : $DisplayURL/v1/chat/completions"
Write-Host "  Models     : $DisplayURL/v1/models"
Write-Host "  Embeddings : $DisplayURL/v1/embeddings"
Write-Host "  Health     : $DisplayURL/health"
Write-Host "  Props      : $DisplayURL/props?model=<id>"

if ($ApiKey) {
    Write-Host "  Security   : API key enabled" -ForegroundColor DarkGreen
}

if ($Lan) {

    $LanIPs = @(
        Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Where-Object {
            $_.IPAddress -ne "127.0.0.1" -and
            $_.IPAddress -notlike "169.254.*"
        } |
        Select-Object -ExpandProperty IPAddress -Unique
    )

    foreach ($IP in $LanIPs) {
        Write-Host "  LAN URL    : http://${IP}:$Port"
    }

    if (-not $ApiKey) {
        Write-Host "  WARNING    : LAN enabled without API key." -ForegroundColor DarkYellow
    }
}

Write-Host "`n[ STATUS ] Starting router... Ctrl+C to stop." -ForegroundColor Green
Write-Host "========================================================`n" -ForegroundColor Cyan

# ------------------------------------------------------------
# 9. BUILD ARGUMENTS
# ------------------------------------------------------------

$ArgsList = @(
    "--models-dir", $ModelDir,
    "--models-max", "$ModelsMax",
    "-t", "$Threads",
    "--cache-ram", "$CacheRam",
    "--sleep-idle-seconds", "$IdleSeconds",
    "--host", $HostIP,
    "--port", "$Port"
)

if ($ApiKey) {
    $ArgsList += @("--api-key", $ApiKey)
}

if ($HasPreset) {

    $ArgsList += @(
        "--models-preset", $PresetFile
    )

    # Explicit CLI arguments override per-model INI settings.
    if ($Context -gt 0) {
        $ArgsList += @("-c", "$Context")
    }
    if ($HasFlashOverride) {
        $ArgsList += @("-fa", $FlashAttention)
    }
    if ($HasDeviceOverride) {
        $ArgsList += @("-dev", $Device)
    }
    if ($HasFitOverride) {
        $ArgsList += @("--fit-target", "$FitTarget")
    }
    if ($HasSpecTypeOverride) {
        $ArgsList += @("--spec-type", $SpecType)
    }
    if ($SpecType -ne "none") {
        if ($HasSpecMatchOverride) { $ArgsList += @("--spec-ngram-mod-n-match", "$SpecNgramMatch") }
        if ($HasSpecMinOverride)   { $ArgsList += @("--spec-ngram-mod-n-min", "$SpecNgramMin") }
        if ($HasSpecMaxOverride)   { $ArgsList += @("--spec-ngram-mod-n-max", "$SpecNgramMax") }
    }

} else {

    $EffectiveContext = if ($Context -gt 0) { $Context } else { 8192 }

    $ArgsList += @(
        "--fit", "on",
        "--fit-target", "$FitTarget",
        "--fit-ctx", "4096",
        "-ngl", "auto",
        "-fa", $FlashAttention,
        "-ctk", "q8_0",
        "-ctv", "q8_0",
        "--parallel", "1",
        "-c", "$EffectiveContext"
    )

    if ($Device) {
        $ArgsList += @("-dev", $Device)
    }

    if ($SpecType -eq "ngram-mod") {
        $ArgsList += @(
            "--spec-type", "ngram-mod",
            "--spec-ngram-mod-n-match", "$SpecNgramMatch",
            "--spec-ngram-mod-n-min", "$SpecNgramMin",
            "--spec-ngram-mod-n-max", "$SpecNgramMax"
        )
    }
}

# ------------------------------------------------------------
# 10. START SERVER
# ------------------------------------------------------------

$DisplayArgs = if ($ApiKey) {
    $Idx = [array]::IndexOf($ArgsList, "--api-key")
    $Copy = $ArgsList.Clone()
    if ($Idx -ge 0 -and ($Idx + 1) -lt $Copy.Count) {
        $Copy[$Idx + 1] = "***"
    }
    $Copy
} else {
    $ArgsList
}

Write-Host "Command: llama-server $($DisplayArgs -join ' ')" -ForegroundColor DarkGray
Write-Host ""

& $Executable @ArgsList

$ExitCode = $LASTEXITCODE

if ($ExitCode -ne 0) {
    Write-Host "`nllama-server exited with code $ExitCode" -ForegroundColor Red
    exit $ExitCode
}
