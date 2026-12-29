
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
    [int]$FitTarget         = 512,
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

if ($ModelsMax -lt 1) { throw "ModelsMax must be >= 1." }
if ($Threads -lt 1) { throw "Threads must be >= 1." }
if ($CacheRam -lt 0) { throw "CacheRam cannot be negative." }
if ($Context -lt 0) { throw "Context cannot be negative." }
if ($IdleSeconds -eq 0 -or $IdleSeconds -lt -1) {
    throw "IdleSeconds must be -1 or greater than 0."
}
if ($Port -lt 1 -or $Port -gt 65535) {
    throw "Invalid port."
}

$Server = Get-Command llama-server -ErrorAction SilentlyContinue
if (-not $Server) {
    throw "llama-server not found. Check PATH."
}

$Executable = if ($Server.Source) { $Server.Source } else { $Server.Path }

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

$VersionOutput = (& llama-server --version 2>&1 | Out-String)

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

# ------------------------------------------------------------
# 5. BACKEND / DEVICE DISCOVERY
# ------------------------------------------------------------

$Backends = [System.Collections.Generic.List[string]]::new()
$Devices = [System.Collections.Generic.List[string]]::new()

$DeviceOutput = & llama-server --list-devices 2>&1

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
        $_.Name -notmatch '\d{5}-of-\d{5}'
    }
)

$Mmprojs = @(
    $AllGguf | Where-Object {
        $_.Name -match 'mmproj'
    }
)

$HasPreset = Test-Path -LiteralPath $PresetFile -PathType Leaf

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
    "Controlled by models.ini"
} else {
    $FlashAttention
}

$FitInfo = if ($HasPreset) {
    "Controlled by models.ini"
} else {
    "$FitTarget MiB"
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

foreach ($Device in $Devices) {
    Write-Host "  Device     : $Device"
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
Write-Host "  Fit Target : $FitInfo"
Write-Host "  Presets    : $(if ($HasPreset) { $PresetFile } else { 'Not configured' })"

Write-Host "`n[ MODEL INVENTORY ]" -ForegroundColor Yellow
Write-Host "  Models     : $($Models.Count)"
Write-Host "  MMProj     : $($Mmprojs.Count)"

foreach ($Model in $Models) {
    $SizeGB = [math]::Round($Model.Length / 1GB, 2)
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

    Write-Host "  WARNING    : LAN enabled without API key." -ForegroundColor DarkYellow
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

if ($HasPreset) {

    $ArgsList += @(
        "--models-preset", $PresetFile
    )

    # Explicit CLI context overrides per-model INI context.
    if ($Context -gt 0) {
        $ArgsList += @("-c", "$Context")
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
}

# ------------------------------------------------------------
# 10. START SERVER
# ------------------------------------------------------------

Write-Host "Command: llama-server $($ArgsList -join ' ')" -ForegroundColor DarkGray
Write-Host ""

& llama-server @ArgsList

$ExitCode = $LASTEXITCODE

if ($ExitCode -ne 0) {
    Write-Host "`nllama-server exited with code $ExitCode" -ForegroundColor Red
    exit $ExitCode
}
