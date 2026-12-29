#!/usr/bin/env bash
set -euo pipefail

# ============================================================
# LLAMA.CPP ROUTER
# Linux / macOS | Bash
# ============================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

MODEL_DIR="$SCRIPT_DIR"
PRESET_FILE="$SCRIPT_DIR/models.ini"
PORT=1111
CONTEXT=0
THREADS=6
MODELS_MAX=1
IDLE_SECONDS=300
CACHE_RAM=2048
FLASH_ATTENTION="auto"
FIT_TARGET=512
LAN=0

usage() {
    cat <<EOF
Usage: $(basename "$0") [options]

Options:
  --model-dir DIR         Directory containing .gguf models (default: $SCRIPT_DIR)
  --preset-file FILE      INI preset file (default: $SCRIPT_DIR/models.ini)
  --port PORT             Listening port (default: 1111)
  --context N             Explicit -c override; 0 uses preset/fallback (default: 0)
  --threads N             CPU threads -t (default: 6)
  --models-max N          Max simultaneously loaded models (default: 1)
  --idle-seconds N        Idle unload timeout in seconds; -1 disables (default: 300)
  --cache-ram N           RAM prompt cache in MiB per model (default: 2048)
  --flash-attention MODE  Flash attention: auto, on, or off (default: auto)
  --fit-target N          VRAM fit margin in MiB when no preset (default: 512)
  --lan                   Bind to 0.0.0.0 and display LAN URLs
  -h, --help              Show this help message
EOF
}

require_arg() {
    if [[ "$1" -lt 2 ]]; then
        echo "Error: Option '$2' requires a value." >&2
        exit 1
    fi
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --model-dir)       require_arg $# "$1"; MODEL_DIR="$2"; shift 2 ;;
        --preset-file)     require_arg $# "$1"; PRESET_FILE="$2"; shift 2 ;;
        --port)            require_arg $# "$1"; PORT="$2"; shift 2 ;;
        --context)         require_arg $# "$1"; CONTEXT="$2"; shift 2 ;;
        --threads)         require_arg $# "$1"; THREADS="$2"; shift 2 ;;
        --models-max)      require_arg $# "$1"; MODELS_MAX="$2"; shift 2 ;;
        --idle-seconds)    require_arg $# "$1"; IDLE_SECONDS="$2"; shift 2 ;;
        --cache-ram)       require_arg $# "$1"; CACHE_RAM="$2"; shift 2 ;;
        --flash-attention) require_arg $# "$1"; FLASH_ATTENTION="$2"; shift 2 ;;
        --fit-target)      require_arg $# "$1"; FIT_TARGET="$2"; shift 2 ;;
        --lan)             LAN=1; shift ;;
        -h|--help)         usage; exit 0 ;;
        *)                 echo "Error: Unknown option '$1'" >&2; usage; exit 1 ;;
    esac
done

HOST_IP="127.0.0.1"
if [[ "$LAN" -eq 1 ]]; then
    HOST_IP="0.0.0.0"
fi
DISPLAY_URL="http://127.0.0.1:${PORT}"

# ------------------------------------------------------------
# 1. VALIDATION
# ------------------------------------------------------------

if [[ ! -d "$MODEL_DIR" ]]; then
    echo "Error: Model directory not found: $MODEL_DIR" >&2
    exit 1
fi
MODEL_DIR="${MODEL_DIR%/}"
[[ -z "$MODEL_DIR" ]] && MODEL_DIR="/"

if [[ ! "$MODELS_MAX" =~ ^[0-9]+$ ]] || [[ "$MODELS_MAX" -lt 1 ]]; then
    echo "Error: ModelsMax must be >= 1." >&2
    exit 1
fi
if [[ ! "$THREADS" =~ ^[0-9]+$ ]] || [[ "$THREADS" -lt 1 ]]; then
    echo "Error: Threads must be >= 1." >&2
    exit 1
fi
if [[ ! "$CACHE_RAM" =~ ^[0-9]+$ ]]; then
    echo "Error: CacheRam cannot be negative." >&2
    exit 1
fi
if [[ ! "$CONTEXT" =~ ^[0-9]+$ ]]; then
    echo "Error: Context cannot be negative." >&2
    exit 1
fi
if [[ ! "$IDLE_SECONDS" =~ ^-?[0-9]+$ ]] || [[ "$IDLE_SECONDS" -eq 0 ]] || [[ "$IDLE_SECONDS" -lt -1 ]]; then
    echo "Error: IdleSeconds must be -1 or greater than 0." >&2
    exit 1
fi
if [[ ! "$PORT" =~ ^[0-9]+$ ]] || [[ "$PORT" -lt 1 ]] || [[ "$PORT" -gt 65535 ]]; then
    echo "Error: Invalid port." >&2
    exit 1
fi
if [[ ! "$FIT_TARGET" =~ ^[0-9]+$ ]]; then
    echo "Error: FitTarget cannot be negative." >&2
    exit 1
fi
case "$FLASH_ATTENTION" in
    auto|on|off) ;;
    *) echo "Error: FlashAttention must be 'auto', 'on', or 'off'." >&2; exit 1 ;;
esac

SERVER_PATH="$(command -v llama-server || true)"
if [[ -z "$SERVER_PATH" ]]; then
    echo "Error: llama-server not found. Check PATH." >&2
    exit 1
fi

# ------------------------------------------------------------
# 2. PORT CHECK
# ------------------------------------------------------------

if command -v ss >/dev/null 2>&1; then
    if ss -ltn "sport = :$PORT" 2>/dev/null | tail -n +2 | grep -q .; then
        echo "Error: Port $PORT is already in use." >&2
        exit 1
    fi
elif command -v lsof >/dev/null 2>&1; then
    if lsof -iTCP:"$PORT" -sTCP:LISTEN -Pn >/dev/null 2>&1; then
        echo "Error: Port $PORT is already in use." >&2
        exit 1
    fi
fi

# ------------------------------------------------------------
# 3. VERSION
# ------------------------------------------------------------

VERSION="Unknown"
BUILD="Unknown"
VERSION_OUTPUT="$("$SERVER_PATH" --version 2>&1 || true)"
if [[ "$VERSION_OUTPUT" =~ version:[[:space:]]*([^[:space:]]+)[[:space:]]*\(build[[:space:]]*([0-9]+),[[:space:]]*commit[[:space:]]*([a-f0-9]+)\) ]]; then
    VERSION="${BASH_REMATCH[1]}"
    BUILD="${BASH_REMATCH[2]} (${BASH_REMATCH[3]})"
fi

# ------------------------------------------------------------
# 4. GPU INFORMATION
# ------------------------------------------------------------

GPU_INFO=()
if command -v nvidia-smi >/dev/null 2>&1; then
    while IFS= read -r raw_gpu; do
        [[ -z "$raw_gpu" ]] && continue
        IFS=',' read -r g_name g_used g_total g_temp <<< "$raw_gpu"
        g_name="$(echo "$g_name" | xargs)"
        g_used="$(echo "$g_used" | xargs)"
        g_total="$(echo "$g_total" | xargs)"
        g_temp="$(echo "$g_temp" | xargs)"
        if [[ -n "$g_name" && -n "$g_temp" ]]; then
            GPU_INFO+=("${g_name} | VRAM: ${g_used}/${g_total} MB | Temp: ${g_temp} C")
        fi
    done < <(nvidia-smi --query-gpu=name,memory.used,memory.total,temperature.gpu --format=csv,noheader,nounits 2>/dev/null || true)
fi

if [[ "${#GPU_INFO[@]}" -eq 0 ]]; then
    GPU_INFO=("Unavailable")
fi

# ------------------------------------------------------------
# 5. BACKEND / DEVICE DISCOVERY
# ------------------------------------------------------------

BACKENDS=()
DEVICES=()
while IFS= read -r line; do
    trimmed="$(echo "$line" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
    if [[ "$trimmed" =~ ^([A-Za-z]+)[0-9]+: ]]; then
        DEVICES+=("$trimmed")
        b="${BASH_REMATCH[1]}"
        already=0
        for existing in "${BACKENDS[@]+"${BACKENDS[@]}"}"; do
            if [[ "$existing" == "$b" ]]; then
                already=1
                break
            fi
        done
        if [[ "$already" -eq 0 ]]; then
            BACKENDS+=("$b")
        fi
    fi
done < <("$SERVER_PATH" --list-devices 2>&1 || true)

if [[ "${#BACKENDS[@]}" -gt 0 ]]; then
    BACKEND_NAME="$(IFS=', '; echo "${BACKENDS[*]}")"
else
    BACKEND_NAME="CPU / No accelerator detected"
fi

# ------------------------------------------------------------
# 6. MODEL DISCOVERY
# ------------------------------------------------------------

MODELS=()
MMPROJS=()
while IFS= read -r f; do
    base="$(basename "$f")"
    if [[ "$base" == *mmproj* ]]; then
        MMPROJS+=("$base")
    elif [[ ! "$base" =~ [0-9]{5}-of-[0-9]{5} ]]; then
        MODELS+=("$f")
    fi
done < <(find "$MODEL_DIR" -type f -name "*.gguf" 2>/dev/null | sort)

HAS_PRESET=0
if [[ -f "$PRESET_FILE" ]]; then
    HAS_PRESET=1
fi

# ------------------------------------------------------------
# 7. EFFECTIVE CONFIGURATION
# ------------------------------------------------------------

if [[ "$CONTEXT" -gt 0 ]]; then
    CONTEXT_INFO="$CONTEXT (CLI override)"
elif [[ "$HAS_PRESET" -eq 1 ]]; then
    CONTEXT_INFO="Per-model INI"
else
    CONTEXT_INFO="8192 (fallback)"
fi

if [[ "$HAS_PRESET" -eq 1 ]]; then
    FLASH_INFO="Controlled by models.ini"
    FIT_INFO="Controlled by models.ini"
    PRESET_INFO="$PRESET_FILE"
else
    FLASH_INFO="$FLASH_ATTENTION"
    FIT_INFO="$FIT_TARGET MiB"
    PRESET_INFO="Not configured"
fi

# ------------------------------------------------------------
# 8. BANNER
# ------------------------------------------------------------

CYAN='\033[0;36m'
YELLOW='\033[1;33m'
GREEN='\033[0;32m'
DARK_GRAY='\033[0;90m'
DARK_YELLOW='\033[0;33m'
NC='\033[0m'

clear 2>/dev/null || true

echo -e "${CYAN}========================================================${NC}"
echo -e "${CYAN}                LLAMA.CPP MODEL ROUTER                  ${NC}"
echo -e "${CYAN}========================================================${NC}"

echo -e "\n${YELLOW}[ VERSION ]${NC}"
echo "  Version    : $VERSION"
echo "  Build      : $BUILD"
echo "  Executable : $SERVER_PATH"

echo -e "\n${YELLOW}[ HARDWARE ]${NC}"
echo "  Backend    : $BACKEND_NAME"
for device in "${DEVICES[@]+"${DEVICES[@]}"}"; do
    echo "  Device     : $device"
done
for gpu in "${GPU_INFO[@]}"; do
    echo "  GPU        : $gpu"
done

echo -e "\n${YELLOW}[ ROUTER CONFIGURATION ]${NC}"
echo "  Model Dir  : $MODEL_DIR"
echo "  Models Max : $MODELS_MAX"
echo "  Context    : $CONTEXT_INFO"
echo "  Threads    : $THREADS"
echo "  RAM Cache  : $CACHE_RAM MiB per model"
echo "  Idle Sleep : $IDLE_SECONDS seconds"
echo "  Flash Attn : $FLASH_INFO"
echo "  Fit Target : $FIT_INFO"
echo "  Presets    : $PRESET_INFO"

echo -e "\n${YELLOW}[ MODEL INVENTORY ]${NC}"
echo "  Models     : ${#MODELS[@]}"
echo "  MMProj     : ${#MMPROJS[@]}"

for m in "${MODELS[@]+"${MODELS[@]}"}"; do
    bytes="$(wc -c < "$m" | tr -d '[:space:]')"
    size_gb="$(awk -v b="$bytes" 'BEGIN { printf "%.2f", b / 1073741824 }')"
    rel_path="${m#"$MODEL_DIR"/}"
    printf "  - %-48s %6s GB\n" "$rel_path" "$size_gb"
done

for mmproj in "${MMPROJS[@]+"${MMPROJS[@]}"}"; do
    echo -e "  ${DARK_GRAY}MMProj     : $mmproj${NC}"
done

echo -e "\n${YELLOW}[ ENDPOINTS ]${NC}"
echo "  Web UI     : $DISPLAY_URL"
echo "  OpenAI API : $DISPLAY_URL/v1"
echo "  Chat       : $DISPLAY_URL/v1/chat/completions"
echo "  Models     : $DISPLAY_URL/v1/models"
echo "  Embeddings : $DISPLAY_URL/v1/embeddings"

if [[ "$LAN" -eq 1 ]]; then
    LAN_IPS=()
    if command -v hostname >/dev/null 2>&1 && hostname -I >/dev/null 2>&1; then
        for ip in $(hostname -I 2>/dev/null); do
            if [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ && "$ip" != "127.0.0.1" && "$ip" != 169.254.* ]]; then
                LAN_IPS+=("$ip")
            fi
        done
    elif command -v ip >/dev/null 2>&1; then
        while IFS= read -r ip; do
            if [[ "$ip" != "127.0.0.1" && "$ip" != 169.254.* ]]; then
                LAN_IPS+=("$ip")
            fi
        done < <(ip -4 -o addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1)
    elif command -v ifconfig >/dev/null 2>&1; then
        while IFS= read -r ip; do
            if [[ "$ip" != "127.0.0.1" && "$ip" != 169.254.* ]]; then
                LAN_IPS+=("$ip")
            fi
        done < <(ifconfig 2>/dev/null | awk '/inet / {print $2}')
    fi

    for ip in "${LAN_IPS[@]+"${LAN_IPS[@]}"}"; do
        echo "  LAN URL    : http://${ip}:${PORT}"
    done

    echo -e "  ${DARK_YELLOW}WARNING    : LAN enabled without API key.${NC}"
fi

echo -e "\n${GREEN}[ STATUS ] Starting router... Ctrl+C to stop.${NC}"
echo -e "${CYAN}========================================================${NC}\n"

# ------------------------------------------------------------
# 9. BUILD ARGUMENTS
# ------------------------------------------------------------

ARGS=(
    "--models-dir" "$MODEL_DIR"
    "--models-max" "$MODELS_MAX"
    "-t" "$THREADS"
    "--cache-ram" "$CACHE_RAM"
    "--sleep-idle-seconds" "$IDLE_SECONDS"
    "--host" "$HOST_IP"
    "--port" "$PORT"
)

if [[ "$HAS_PRESET" -eq 1 ]]; then
    ARGS+=("--models-preset" "$PRESET_FILE")
    if [[ "$CONTEXT" -gt 0 ]]; then
        ARGS+=("-c" "$CONTEXT")
    fi
else
    EFFECTIVE_CONTEXT=8192
    if [[ "$CONTEXT" -gt 0 ]]; then
        EFFECTIVE_CONTEXT="$CONTEXT"
    fi
    ARGS+=(
        "--fit" "on"
        "--fit-target" "$FIT_TARGET"
        "--fit-ctx" "4096"
        "-ngl" "auto"
        "-fa" "$FLASH_ATTENTION"
        "-ctk" "q8_0"
        "-ctv" "q8_0"
        "--parallel" "1"
        "-c" "$EFFECTIVE_CONTEXT"
    )
fi

# ------------------------------------------------------------
# 10. START SERVER
# ------------------------------------------------------------

echo -e "${DARK_GRAY}Command: llama-server ${ARGS[*]}${NC}\n"

exec "$SERVER_PATH" "${ARGS[@]}"
