#!/usr/bin/env bash
#
# generate_pgtune.sh
# Auto-generate a PostgreSQL tuning file (99-pgtune.conf) for various use-cases,
# using integer MB/kB values so there are no fractional-GB tokens.

# Usage:
#   DB_TYPE=[web|oltp|dw|desktop|mixed] \
#   DB_VERSION=<major version: e.g. 9.6,10,11,...> \
#   TOTAL_MEMORY=<numeric> \
#   MEMORY_UNIT=[KB|MB|GB] \
#   CPU_COUNT=<number> \
#   CONNECTIONS=<number; optional> \
#   HD_TYPE=[ssd|hdd|san] \
#   ./generate_pgtune.sh

# If HD_TYPE is already set in the environment, respect it;
# otherwise auto-detect from /sys/block.
if [[ -z "${HD_TYPE:-}" ]]; then
  ROOT_FS_DEV=$(df --output=source / | tail -1)
  DEV_NAME=$(basename "$ROOT_FS_DEV" | sed 's/[0-9]\+$//')
  if [[ -r "/sys/block/$DEV_NAME/queue/rotational" ]]; then
    if [[ "$(cat /sys/block/$DEV_NAME/queue/rotational)" -eq 0 ]]; then
      DETECTED_HD_TYPE=ssd
    else
      DETECTED_HD_TYPE=hdd
    fi
  else
    DETECTED_HD_TYPE=ssd
  fi
  HD_TYPE="$DETECTED_HD_TYPE"
fi

echo "Using storage type: $HD_TYPE"

DB_TYPE="${DB_TYPE:-dw}"
DB_VERSION="${DB_VERSION:-${PG_MAJOR:-13}}"

# Handle memory detection and unit conversion properly
if [[ -n "${TOTAL_MEMORY:-}" ]]; then
    # User provided TOTAL_MEMORY, use their MEMORY_UNIT (or default to KB)
    MEMORY_UNIT="${MEMORY_UNIT:-KB}"
else
    # Auto-detect from /proc/meminfo (always in KB)
    TOTAL_MEMORY="$(awk '/MemTotal/ {print $2}' /proc/meminfo)"
    MEMORY_UNIT="KB"  # /proc/meminfo is always in KB, ignore user's MEMORY_UNIT for auto-detection
fi

CPU_COUNT="${CPU_COUNT:-$(nproc)}"
MAX_CONNECTIONS="${CONNECTIONS:-}"
HD_TYPE="${HD_TYPE:-ssd}"

# Convert TOTAL_MEMORY to MB for easier calculations
# Handle the conversion properly - /proc/meminfo gives KB, we need MB
if [[ "$MEMORY_UNIT" == "KB" ]]; then
    TOTAL_MEM_MB=$(( TOTAL_MEMORY / 1024 ))
elif [[ "$MEMORY_UNIT" == "MB" ]]; then
    TOTAL_MEM_MB=$TOTAL_MEMORY
elif [[ "$MEMORY_UNIT" == "GB" ]]; then
    TOTAL_MEM_MB=$(( TOTAL_MEMORY * 1024 ))
else
    echo "Error: Unknown memory unit $MEMORY_UNIT"
    exit 1
fi

echo "Detected total memory: ${TOTAL_MEM_MB}MB"

# Sanity check: Cap total memory at reasonable PostgreSQL limits
# PostgreSQL shared_buffers has practical limits, and very large values can be counterproductive
MAX_REASONABLE_MEM_MB=$((512 * 1024))  # 512GB should be more than enough for most cases
if (( TOTAL_MEM_MB > MAX_REASONABLE_MEM_MB )); then
    echo "Warning: Detected memory (${TOTAL_MEM_MB}MB) seems unusually large. Capping at ${MAX_REASONABLE_MEM_MB}MB for calculations."
    TOTAL_MEM_MB=$MAX_REASONABLE_MEM_MB
fi

# default max_connections by DB_TYPE
if [[ -z "$MAX_CONNECTIONS" ]]; then
  case "$DB_TYPE" in
    web)     MAX_CONNECTIONS=200 ;;
    oltp)    MAX_CONNECTIONS=300 ;;
    dw)      MAX_CONNECTIONS=40  ;;
    desktop) MAX_CONNECTIONS=20  ;;
    mixed)   MAX_CONNECTIONS=100 ;;
    *)       MAX_CONNECTIONS=100 ;;
  esac
fi

# Calculate shared_buffers (in MB)
case "$DB_TYPE" in
  desktop)
    SB_MB=$(( TOTAL_MEM_MB / 16 )) ;;
  *)
    SB_MB=$(( TOTAL_MEM_MB / 4  )) ;;
esac

# No capping of shared_buffers - let it be calculated based on total memory

# On Windows (< v10), cap SB to 512MB
if [[ "$(uname -s)" == "MINGW"* || "$(echo "$DB_VERSION < 10" | bc 2>/dev/null || test "$DB_VERSION" -lt 10)" -eq 1 ]]; then
  WIN_LIMIT_MB=512
  if (( SB_MB > WIN_LIMIT_MB )); then
      echo "Capping shared_buffers at ${WIN_LIMIT_MB}MB for Windows/old PostgreSQL"
      SB_MB=$WIN_LIMIT_MB
  fi
fi

# effective_cache_size
case "$DB_TYPE" in
  desktop)
    EC_MB=$(( TOTAL_MEM_MB / 4 )) ;;
  *)
    EC_MB=$(( TOTAL_MEM_MB * 3 / 4 )) ;;
esac

# No capping of effective_cache_size - let it be calculated based on total memory

# maintenance_work_mem
case "$DB_TYPE" in
  dw)      MW_MB=$(( TOTAL_MEM_MB / 8  )) ;;
  desktop) MW_MB=$(( TOTAL_MEM_MB / 16 )) ;;
  *)       MW_MB=$(( TOTAL_MEM_MB / 16 )) ;;
esac
# cap at 2GB
LIMIT_MB=2048
if (( MW_MB > LIMIT_MB )); then
  if [[ "$(uname -s)" == "MINGW"* ]]; then
    MW_MB=$(( LIMIT_MB - 1 ))
  else
    MW_MB=$LIMIT_MB
  fi
fi

# checkpoint sizes (MB)
declare -A MIN_WAL_MB=( [web]=1024 [oltp]=2048 [dw]=4096 [desktop]=100 [mixed]=1024 )
declare -A MAX_WAL_MB=( [web]=4096 [oltp]=8192 [dw]=16384 [desktop]=2048 [mixed]=4096 )
MIN_WAL_MB=${MIN_WAL_MB[$DB_TYPE]}
MAX_WAL_MB=${MAX_WAL_MB[$DB_TYPE]}

# checkpoint_completion_target
CCT=0.9

# wal_buffers: 3% of shared_buffers, capped at 16MB, minimum 32kB
WB_MB=$(( SB_MB * 3 / 100 ))
MAX_WB_MB=16
(( WB_MB > MAX_WB_MB )) && WB_MB=$MAX_WB_MB
NEAR_MB=14
(( WB_MB > NEAR_MB && WB_MB < MAX_WB_MB )) && WB_MB=$MAX_WB_MB
if (( WB_MB < 1 )); then
    WB_KB=32  # Use kB for very small values
    WB_UNIT="kB"
else
    WB_KB=""
    WB_UNIT="MB"
fi

# default_statistics_target
case "$DB_TYPE" in
  dw)      DST=500 ;;
  *)       DST=100 ;;
esac

# random_page_cost
case "$HD_TYPE" in
  hdd) rpg=4   ;;
  ssd) rpg=1.1 ;;
  san) rpg=1.1 ;;
esac

# effective_io_concurrency (Linux only)
if [[ "$(uname -s)" == "Linux" ]]; then
  case "$HD_TYPE" in
    hdd) eio=2   ;;
    ssd) eio=200 ;;
    san) eio=300 ;;
  esac
else
  eio=""
fi

# huge_pages
HPAGE=$(( TOTAL_MEM_MB >= 32768 ? 1 : 0 ))  # 32GB
HUGE_PAGES=$([[ $HPAGE -eq 1 ]] && echo "try" || echo "off")

# parallel settings
if (( CPU_COUNT >= 4 )); then
  # max_worker_processes
  MWP=$CPU_COUNT
  # workers_per_gather
  WPG=$(( (CPU_COUNT + 1) / 2 ))
  if [[ "$DB_TYPE" != "dw" && WPG -gt 4 ]]; then
    WPG=4
  fi
  PPWPG="$WPG"
  # max_parallel_workers
  MPW=$CPU_COUNT
  if command -v bc >/dev/null 2>&1; then
      if (( $(echo "$DB_VERSION < 10" | bc) == 1 )); then
          MPW=""
      fi
  else
      if (( DB_VERSION < 10 )); then
          MPW=""
      fi
  fi
  # max_parallel_maintenance_workers (v11+)
  if command -v bc >/dev/null 2>&1; then
      if (( $(echo "$DB_VERSION >= 11" | bc) == 1 )); then
          PMW=$(( (CPU_COUNT + 1) / 2 ))
          (( PMW > 4 )) && PMW=4
      else
          PMW=""
      fi
  else
      if (( DB_VERSION >= 11 )); then
          PMW=$(( (CPU_COUNT + 1) / 2 ))
          (( PMW > 4 )) && PMW=4
      else
          PMW=""
      fi
  fi
else
  MWP=""
  PPWPG=""
  MPW=""
  PMW=""
fi

# work_mem: (total - sb) / ((max_conn + max_workers) * 3), floor, then per-DB_TYPE fraction
PARALLEL_FOR_WM=${MWP:-1}
BASE_WM_MB=$(( (TOTAL_MEM_MB - SB_MB) / ( (MAX_CONNECTIONS + PARALLEL_FOR_WM) * 3 ) ))
case "$DB_TYPE" in
  dw)      WM_MB=$(( BASE_WM_MB / 2 )) ;;
  desktop) WM_MB=$(( BASE_WM_MB / 6 )) ;;
  mixed)   WM_MB=$(( BASE_WM_MB / 2 )) ;;
  *)       WM_MB=$BASE_WM_MB      ;;
esac

# Convert work_mem to kB if it's less than 1MB, otherwise keep in MB
if (( WM_MB < 1 )); then
    WM_KB=64  # minimum 64kB
    WM_UNIT="kB"
else
    # No capping of work_mem - let it be calculated based on available memory
    WM_KB=$(( WM_MB * 1024 ))
    WM_UNIT="kB"
fi

# Write out configuration
cat > 99-pgtune.conf <<EOF
# Auto-generated pgtune settings for DB_TYPE=$DB_TYPE, DB_VERSION=$DB_VERSION
max_connections = ${MAX_CONNECTIONS}
shared_buffers = ${SB_MB}MB
effective_cache_size = ${EC_MB}MB
maintenance_work_mem = ${MW_MB}MB
checkpoint_completion_target = ${CCT}
min_wal_size = ${MIN_WAL_MB}MB
max_wal_size = ${MAX_WAL_MB}MB
$(if [[ -n "$WB_KB" ]]; then echo "wal_buffers = ${WB_KB}${WB_UNIT}"; else echo "wal_buffers = ${WB_MB}${WB_UNIT}"; fi)
default_statistics_target = ${DST}
random_page_cost = ${rpg}
$(if [[ -n "$eio" ]]; then echo "effective_io_concurrency = ${eio}"; fi)
work_mem = ${WM_KB}${WM_UNIT}
huge_pages = ${HUGE_PAGES}
$( (( MWP )) && echo "max_worker_processes = ${MWP}" )
$( (( PPWPG )) && echo "max_parallel_workers_per_gather = ${PPWPG}" )
$( [[ -n "$MPW" ]] && echo "max_parallel_workers = ${MPW}" )
$( [[ -n "$PMW" ]] && echo "max_parallel_maintenance_workers = ${PMW}" )
EOF

echo "Generated 99-pgtune.conf for DB_TYPE=${DB_TYPE}:"
echo "  shared_buffers = ${SB_MB}MB"
echo "  effective_cache_size = ${EC_MB}MB"
echo "  maintenance_work_mem = ${MW_MB}MB"
if [[ -n "$WB_KB" ]]; then
    echo "  wal_buffers = ${WB_KB}${WB_UNIT}"
else
    echo "  wal_buffers = ${WB_MB}${WB_UNIT}"
fi
echo "  work_mem = ${WM_KB}${WB_UNIT}"
echo ""
echo "Total memory used for calculations: ${TOTAL_MEM_MB}MB"
