#!/usr/bin/env bash
# Shared configuration and path helpers for agy pool cache relocation and cleanup.
#
# Config file: <config_dir>/agy-pool-cache (optional, key=value):
#   enabled=on|off      (default on)
#   root=<abs-path>     (default /mnt/hdd-storage/fm-pool-cache)
#   interval=<duration> (default 6h; supports <N>m 1-59, <N>h 1-24, or 1d)
#   shared_uv_cache=<abs-path>  (optional shared root-SSD uv cache; unset by default)
#   shared_hf_home=<abs-path>   (optional shared root-SSD Hugging Face cache; unset by default)
#
# Environment overrides:
#   FM_AGY_POOL_CACHE_CONF      explicit config file path
#   FM_AGY_POOL_CACHE_ENABLED   override enabled (on|off)
#   FM_AGY_POOL_CACHE_ROOT      override cache root directory
#   FM_AGY_POOL_CACHE_INTERVAL  override cleanup interval
#   FM_AGY_SHARED_UV_CACHE      override shared uv cache directory
#   FM_AGY_SHARED_HF_HOME       override shared Hugging Face cache directory

export FM_AGY_POOL_CACHE_DEFAULT_ROOT="/mnt/hdd-storage/fm-pool-cache"
export FM_AGY_POOL_CACHE_DEFAULT_INTERVAL="6h"
export FM_AGY_POOL_CACHE_CRON_TAG="# fm-agy-pool-cache-clean"

_fm_cache_trim() {
  local s=$1
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

fm_agy_pool_cache_cron_schedule() {
  local iv=$1 n
  case "$iv" in
    *m)
      n=${iv%m}
      [[ "$n" =~ ^[1-9][0-9]*$ ]] && (( n >= 1 && n <= 59 )) || return 1
      printf '*/%s * * * *' "$n"
      ;;
    *h)
      n=${iv%h}
      [[ "$n" =~ ^[1-9][0-9]*$ ]] && (( n >= 1 && n <= 24 )) || return 1
      if (( n == 24 )); then
        printf '0 0 * * *'
      else
        printf '0 */%s * * *' "$n"
      fi
      ;;
    *d)
      n=${iv%d}
      [[ "$n" =~ ^[1-9][0-9]*$ ]] && (( n == 1 )) || return 1
      printf '0 0 * * *'
      ;;
    *)
      return 1
      ;;
  esac
}

fm_agy_pool_cache_load_config() {
  local config_dir=${1:-}
  local conf_file="${FM_AGY_POOL_CACHE_CONF:-${config_dir%/}/agy-pool-cache}"

  FM_CACHE_ENABLED="on"
  FM_CACHE_ROOT="$FM_AGY_POOL_CACHE_DEFAULT_ROOT"
  FM_CACHE_INTERVAL="$FM_AGY_POOL_CACHE_DEFAULT_INTERVAL"
  FM_SHARED_UV_CACHE=""
  FM_SHARED_HF_HOME=""

  if [[ -n "$conf_file" && -e "$conf_file" ]]; then
    if [[ ! -f "$conf_file" || -L "$conf_file" || ! -r "$conf_file" ]]; then
      echo "agy-pool-cache config must be a readable regular file: $conf_file" >&2
      return 1
    fi
    local line key val
    while IFS= read -r line || [[ -n "$line" ]]; do
      line=$(_fm_cache_trim "$line")
      [[ -z "$line" || "$line" == \#* ]] && continue
      [[ "$line" == *=* ]] || { echo "invalid line in $conf_file: $line" >&2; return 1; }
      key=$(_fm_cache_trim "${line%%=*}")
      val=$(_fm_cache_trim "${line#*=}")
      case "$key" in
        enabled) FM_CACHE_ENABLED=$val ;;
        root) FM_CACHE_ROOT=$val ;;
        interval) FM_CACHE_INTERVAL=$val ;;
        shared_uv_cache) FM_SHARED_UV_CACHE=$val ;;
        shared_hf_home) FM_SHARED_HF_HOME=$val ;;
        *) echo "unknown key '$key' in $conf_file" >&2; return 1 ;;
      esac
    done < "$conf_file"
  fi

  [[ -n "${FM_AGY_POOL_CACHE_ENABLED:-}" ]] && FM_CACHE_ENABLED="$FM_AGY_POOL_CACHE_ENABLED"
  [[ -n "${FM_AGY_POOL_CACHE_ROOT:-}" ]] && FM_CACHE_ROOT="$FM_AGY_POOL_CACHE_ROOT"
  [[ -n "${FM_AGY_POOL_CACHE_INTERVAL:-}" ]] && FM_CACHE_INTERVAL="$FM_AGY_POOL_CACHE_INTERVAL"
  [[ -n "${FM_AGY_SHARED_UV_CACHE+x}" ]] && FM_SHARED_UV_CACHE="$FM_AGY_SHARED_UV_CACHE"
  [[ -n "${FM_AGY_SHARED_HF_HOME+x}" ]] && FM_SHARED_HF_HOME="$FM_AGY_SHARED_HF_HOME"

  case "$FM_CACHE_ENABLED" in
    on|true|1|yes) FM_CACHE_ENABLED="on" ;;
    off|false|0|no) FM_CACHE_ENABLED="off" ;;
    *) echo "invalid enabled value '$FM_CACHE_ENABLED' (expected on|off)" >&2; return 1 ;;
  esac

  if [[ "$FM_CACHE_ROOT" != /* || "$FM_CACHE_ROOT" == *[[:space:]]* ]]; then
    echo "invalid cache root '$FM_CACHE_ROOT' (must be an absolute path without whitespace)" >&2
    return 1
  fi
  FM_CACHE_ROOT="${FM_CACHE_ROOT%/}"
  [[ -n "$FM_CACHE_ROOT" ]] || FM_CACHE_ROOT="/"

  FM_CACHE_CRON_SCHED=$(fm_agy_pool_cache_cron_schedule "$FM_CACHE_INTERVAL") || {
    echo "invalid cache interval '$FM_CACHE_INTERVAL' (expected <N>m, <N>h, or 1d)" >&2
    return 1
  }
  if [[ -n "$FM_SHARED_UV_CACHE" ]]; then
    if [[ "$FM_SHARED_UV_CACHE" != /* || "$FM_SHARED_UV_CACHE" == *[[:space:]]* ]]; then
      echo "invalid shared_uv_cache '$FM_SHARED_UV_CACHE' (must be an absolute path without whitespace)" >&2
      return 1
    fi
    FM_SHARED_UV_CACHE="${FM_SHARED_UV_CACHE%/}"
    [[ -n "$FM_SHARED_UV_CACHE" ]] || FM_SHARED_UV_CACHE="/"
  fi
  if [[ -n "$FM_SHARED_HF_HOME" ]]; then
    if [[ "$FM_SHARED_HF_HOME" != /* || "$FM_SHARED_HF_HOME" == *[[:space:]]* ]]; then
      echo "invalid shared_hf_home '$FM_SHARED_HF_HOME' (must be an absolute path without whitespace)" >&2
      return 1
    fi
    FM_SHARED_HF_HOME="${FM_SHARED_HF_HOME%/}"
    [[ -n "$FM_SHARED_HF_HOME" ]] || FM_SHARED_HF_HOME="/"
  fi
  export FM_CACHE_ENABLED FM_CACHE_ROOT FM_CACHE_INTERVAL FM_CACHE_CRON_SCHED FM_SHARED_UV_CACHE FM_SHARED_HF_HOME
  return 0
}

fm_agy_pool_cache_subdirs() {
  printf '%s\n' go-pkg-mod go-build m2-repository ms-playwright npm
}

fm_agy_pool_cache_lock_path() {
  printf '%s/cache-clean.%s.lock\n' "${1%/}" "$2"
}
