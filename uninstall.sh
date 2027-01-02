#!/bin/sh
set -eu

DRY_RUN=0
PURGE=0
KEEP_CONFIG=0

ROOT_DIR="${VOHIVE_INSTALL_ROOT:-/opt/vohive}"
SYSTEMD_SERVICE_PATH="${VOHIVE_SYSTEMD_SERVICE_PATH:-/etc/systemd/system/vohive.service}"
OPENWRT_INIT_PATH="${VOHIVE_OPENWRT_INIT_PATH:-/etc/init.d/vohive}"
OPENWRT_RELEASE_FILE="${VOHIVE_OPENWRT_RELEASE_FILE:-/etc/openwrt_release}"
PROCD_PATH="${VOHIVE_PROCD_PATH:-/sbin/procd}"
SYSTEMD_RUN_DIR="${VOHIVE_SYSTEMD_RUN_DIR:-/run/systemd/system}"

INSTALL_DIR=""
BIN_PATH=""
BACKUP_PATH=""
CONFIG_DIR=""
LEGACY_DATA_DIR=""
LEGACY_LOG_DIR=""

log() { printf '[vohive-uninstall] %s\n' "$*"; }
err() { printf '[vohive-uninstall] 错误: %s\n' "$*" >&2; }

usage() {
  cat <<'USAGE'
VoHive v2 (vohive-rs) 一键卸载脚本

用法:
  uninstall.sh [选项]

选项:
  --install-dir <dir>   安装根目录（默认: /opt/vohive）
  --purge               彻底删除配置、数据库、TLS 证书与日志
  --keep-config         与 --purge 配合使用：保留 config.toml，仅清理运行数据、日志与证书
  --dry-run             仅演练流程，不修改系统文件或服务
  -h, --help            显示本帮助信息

环境变量:
  VOHIVE_INSTALL_ROOT   默认安装根目录（默认: /opt/vohive）
USAGE
}

run_root() {
  if [ "${DRY_RUN}" = "1" ]; then
    printf '[dry-run]'
    for arg in "$@"; do
      printf ' %s' "${arg}"
    done
    printf '\n'
    return 0
  fi

  if [ "$(id -u)" -eq 0 ]; then
    "$@"
  elif command -v sudo >/dev/null 2>&1; then
    sudo "$@"
  else
    err "需要 root 权限（请切换到 root 用户或安装 sudo）。"
    exit 1
  fi
}

validate_install_root() {
  dir="$1"
  while [ "${dir}" != "/" ] && [ "${dir%/}" != "${dir}" ]; do
    dir="${dir%/}"
  done
  case "${dir}" in
    /*) ;;
    *)
      err "--install-dir 必须是绝对路径: $1"
      exit 1
      ;;
  esac
  case "${dir}" in
    *[[:space:]]*)
      err "--install-dir 不能包含空白字符: $1"
      exit 1
      ;;
    */../*|*/..|..)
      err "--install-dir 不能包含路径穿越段 '..': $1"
      exit 1
      ;;
  esac
  case "${dir}" in
    /|/bin|/sbin|/usr|/usr/bin|/usr/sbin|/usr/local|/etc|/opt|/var|/home|/root|/tmp|/dev|/proc|/sys|/lib|/lib64)
      err "拒绝卸载系统关键目录: ${dir}"
      exit 1
      ;;
  esac
  printf '%s\n' "${dir}"
}

parse_args() {
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --install-dir)
        if [ "$#" -lt 2 ]; then
          err "--install-dir 缺少参数"
          usage
          exit 1
        fi
        ROOT_DIR="$2"
        shift 2
        ;;
      --install-dir=*)
        ROOT_DIR="${1#*=}"
        shift
        ;;
      --purge)
        PURGE=1
        shift
        ;;
      --keep-config)
        KEEP_CONFIG=1
        shift
        ;;
      --dry-run)
        DRY_RUN=1
        shift
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        err "未知参数: $1"
        usage
        exit 1
        ;;
    esac
  done
}

detect_platform() {
  if [ -n "${VOHIVE_PLATFORM_OVERRIDE:-}" ]; then
    printf '%s\n' "${VOHIVE_PLATFORM_OVERRIDE}"
    return 0
  fi
  if [ -f "${OPENWRT_RELEASE_FILE}" ] || [ -x "${PROCD_PATH}" ]; then
    printf 'openwrt\n'
    return 0
  fi
  if command -v systemctl >/dev/null 2>&1 && { [ -d "${SYSTEMD_RUN_DIR}" ] || [ -f "${SYSTEMD_RUN_DIR}" ]; }; then
    printf 'systemd\n'
    return 0
  fi
  printf 'none\n'
}

remove_service_systemd() {
  run_root systemctl stop vohive 2>/dev/null || true
  run_root systemctl disable vohive 2>/dev/null || true
  run_root rm -f "${SYSTEMD_SERVICE_PATH}"
  run_root systemctl daemon-reload 2>/dev/null || true
}

remove_service_openwrt() {
  if [ -f "${OPENWRT_INIT_PATH}" ]; then
    run_root "${OPENWRT_INIT_PATH}" stop 2>/dev/null || true
    run_root "${OPENWRT_INIT_PATH}" disable 2>/dev/null || true
    run_root rm -f "${OPENWRT_INIT_PATH}"
  fi
}

purge_runtime_keep_config() {
  for sub in data logs tls aka-reauth carrier-profiles plmn-index mcc-mnc-table.json .config.toml.lock; do
    run_root rm -rf "${CONFIG_DIR}/${sub}"
  done
  run_root rm -rf "${LEGACY_DATA_DIR}" "${LEGACY_LOG_DIR}"
}

main() {
  parse_args "$@"

  ROOT_DIR="$(validate_install_root "${ROOT_DIR}")"
  INSTALL_DIR="${ROOT_DIR}/bin"
  BIN_PATH="${INSTALL_DIR}/vohive"
  BACKUP_PATH="${INSTALL_DIR}/vohive.bak"
  CONFIG_DIR="${ROOT_DIR}/config"
  LEGACY_DATA_DIR="${ROOT_DIR}/data"
  LEGACY_LOG_DIR="${ROOT_DIR}/logs"

  platform="$(detect_platform)"
  case "${platform}" in
    openwrt)
      remove_service_openwrt
      ;;
    systemd)
      remove_service_systemd
      ;;
    none)
      log "未检测到 systemd 或 OpenWrt procd，跳过系统服务卸载。"
      ;;
    *)
      err "未知服务管理平台: ${platform}"
      exit 1
      ;;
  esac

  run_root rm -f "${BIN_PATH}" "${BACKUP_PATH}"
  if [ "${DRY_RUN}" = "0" ] && [ -d "${INSTALL_DIR}" ]; then
    for leftover in "${INSTALL_DIR}"/.vohive*; do
      if [ -e "${leftover}" ]; then
        run_root rm -f "${leftover}"
      fi
    done
  fi
  run_root rmdir "${INSTALL_DIR}" 2>/dev/null || true

  if [ "${PURGE}" = "1" ]; then
    if [ "${KEEP_CONFIG}" = "1" ]; then
      purge_runtime_keep_config
      log "已清理运行数据、日志与证书，已保留配置文件: ${CONFIG_DIR}/config.toml"
    else
      run_root rm -rf "${CONFIG_DIR}" "${LEGACY_DATA_DIR}" "${LEGACY_LOG_DIR}"
      run_root rmdir "${ROOT_DIR}" 2>/dev/null || true
      log "已彻底清除安装目录及全部配置与数据: ${ROOT_DIR}"
    fi
  else
    log "已移除程序与系统服务；配置与数据已保留于: ${CONFIG_DIR}（如需一并删除请加 --purge）"
  fi

  log "卸载完成。"
}

main "$@"
