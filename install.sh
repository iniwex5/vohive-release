#!/bin/sh
set -eu

REPO="${VOHIVE_RELEASE_REPO:-iniwex5/vohive-release}"
API_BASE="${VOHIVE_API_BASE:-https://api.github.com}"
WEB_BASE="${VOHIVE_WEB_BASE:-https://github.com}"
CHANNEL="${VOHIVE_RELEASE_CHANNEL:-latest}"
VERSION=""
GH_PROXY="${VOHIVE_GH_PROXY:-}"
ARCH_OVERRIDE=""
LISTEN_ADDR=""
NO_UPX=0
NO_SERVICE=0
SKIP_CHECKSUM=0
DRY_RUN=0
FORCE=0

ROOT_DIR="${VOHIVE_INSTALL_ROOT:-/opt/vohive}"
SYSTEMD_SERVICE_PATH="${VOHIVE_SYSTEMD_SERVICE_PATH:-/etc/systemd/system/vohive.service}"
OPENWRT_INIT_PATH="${VOHIVE_OPENWRT_INIT_PATH:-/etc/init.d/vohive}"
OPENWRT_RELEASE_FILE="${VOHIVE_OPENWRT_RELEASE_FILE:-/etc/openwrt_release}"
PROCD_PATH="${VOHIVE_PROCD_PATH:-/sbin/procd}"
SYSTEMD_RUN_DIR="${VOHIVE_SYSTEMD_RUN_DIR:-/run/systemd/system}"

INSTALL_DIR=""
CONFIG_DIR=""
CONFIG_PATH=""
BIN_PATH=""
BACKUP_PATH=""

DOWNLOAD_CMD=""
TMP_DIR=""
STAGED_BIN=""
ACTIVE_PLATFORM="none"
RESOLVED_TAG=""
SELECTED_ASSET_NAME=""
SELECTED_ASSET_URL=""
SELECTED_ASSET_SHA256=""

log() { printf '[vohive-install] %s\n' "$*"; }
warn() { printf '[vohive-install] 警告: %s\n' "$*" >&2; }
err() { printf '[vohive-install] 错误: %s\n' "$*" >&2; }

cleanup() {
  if [ -n "${STAGED_BIN:-}" ] && [ -e "${STAGED_BIN}" ]; then
    run_root rm -f "${STAGED_BIN}" 2>/dev/null || true
  fi
  if [ -n "${TMP_DIR:-}" ] && [ -d "${TMP_DIR}" ]; then
    rm -rf "${TMP_DIR}"
  fi
}

usage() {
  cat <<'USAGE'
VoHive v2 (vohive-rs) Linux / OpenWrt 一键安装与升级脚本

用法:
  install.sh [选项]

选项:
  --version <tag|latest|stable>  安装指定 Release 版本（默认: latest，兼容 v2.4.2 / 2.4.2）
  --channel <stable|latest>      兼容参数，未指定 --version 时生效（默认: latest）
  --gh-proxy <url>               GitHub 加速镜像前缀（如 https://ghfast.top）
  --install-dir <dir>            安装根目录（默认: /opt/vohive）
  --listen <addr>                固定监听地址（如 0.0.0.0:7575 或 [::]:7575，默认由 config.toml 决定）
  --arch <amd64|arm64|armv7>     手动指定目标架构（默认自动检测）
  --no-upx                       优先选择非 UPX 二进制（若目标版本提供）
  --no-service, --no-systemd     仅安装二进制，跳过 systemd / OpenWrt procd 服务注册
  --skip-checksum                跳过 SHA-256 完整性校验（不推荐）
  --dry-run                      仅演练流程，不修改系统文件或服务状态
  --force                        强制重新下载并覆盖安装
  -h, --help                     显示本帮助信息

环境变量:
  VOHIVE_INSTALL_ROOT            默认安装根目录（默认: /opt/vohive）
  VOHIVE_GH_PROXY                默认 GitHub 加速镜像前缀
  VOHIVE_RELEASE_REPO            Release 仓库（默认: iniwex5/vohive-release）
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

install_file_root() {
  mode="$1"
  src="$2"
  dst="$3"
  dst_dir="$(dirname "${dst}")"
  tmp_dst="${dst}.tmp.$$"

  run_root mkdir -p "${dst_dir}"
  if ! run_root cp "${src}" "${tmp_dst}"; then
    run_root rm -f "${tmp_dst}" 2>/dev/null || true
    return 1
  fi
  if ! run_root chmod "${mode}" "${tmp_dst}"; then
    run_root rm -f "${tmp_dst}" 2>/dev/null || true
    return 1
  fi
  if ! run_root mv -f "${tmp_dst}" "${dst}"; then
    run_root rm -f "${tmp_dst}" 2>/dev/null || true
    return 1
  fi
  return 0
}

need_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    err "缺少必要命令: $1"
    exit 1
  fi
}

need_download_cmd() {
  if command -v curl >/dev/null 2>&1; then
    DOWNLOAD_CMD="curl"
    return 0
  fi
  if command -v wget >/dev/null 2>&1; then
    DOWNLOAD_CMD="wget"
    return 0
  fi
  err "缺少下载工具: 请先安装 curl 或 wget。"
  exit 1
}

normalize_gh_proxy() {
  proxy="$1"
  while [ "${proxy%/}" != "${proxy}" ]; do
    proxy="${proxy%/}"
  done
  case "${proxy}" in
    http://*|https://*)
      ;;
    *)
      err "无效的 --gh-proxy 地址（必须以 http:// 或 https:// 开头）: $1"
      exit 1
      ;;
  esac
  case "${proxy}" in
    *[[:space:]]*)
      err "无效的 --gh-proxy 地址（不能包含空白字符）: $1"
      exit 1
      ;;
  esac
  printf '%s\n' "${proxy}"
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
      err "拒绝使用系统关键目录作为安装根目录: ${dir}"
      exit 1
      ;;
  esac
  printf '%s\n' "${dir}"
}

validate_listen_addr() {
  addr="$1"
  if ! printf '%s\n' "${addr}" | awk '
    /^[0-9.]+:[0-9]+$/ || /^\[[0-9a-fA-F:.]+\]:[0-9]+$/ {
      n = split($0, parts, ":")
      port = parts[n] + 0
      if (port >= 1 && port <= 65535) exit 0
    }
    { exit 1 }
  '; then
    err "无效的 --listen 地址（示例: 0.0.0.0:7575、127.0.0.1:7575 或 [::]:7575）: $1"
    exit 1
  fi
  printf '%s\n' "${addr}"
}

apply_gh_proxy() {
  target_url="$1"
  if [ -n "${GH_PROXY}" ]; then
    printf '%s/%s\n' "${GH_PROXY}" "${target_url}"
  else
    printf '%s\n' "${target_url}"
  fi
}

download_meta() {
  url="$1"
  dest="$2"
  rm -f "${dest}"
  if [ "${DOWNLOAD_CMD}" = "curl" ]; then
    curl -fsSL --connect-timeout 10 --max-time 30 -o "${dest}" "${url}" 2>/dev/null
  else
    wget -q -T 30 -O "${dest}" "${url}" 2>/dev/null
  fi
}

download_binary() {
  url="$1"
  dest="$2"
  rm -f "${dest}"
  if [ "${DOWNLOAD_CMD}" = "curl" ]; then
    curl -fsSL --connect-timeout 15 --retry 2 --retry-delay 2 -o "${dest}" "${url}"
  else
    wget -q -O "${dest}" "${url}"
  fi
}

parse_args() {
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --version)
        if [ "$#" -lt 2 ]; then
          err "--version 缺少参数"
          usage
          exit 1
        fi
        VERSION="$2"
        shift 2
        ;;
      --version=*)
        VERSION="${1#*=}"
        shift
        ;;
      --channel)
        if [ "$#" -lt 2 ]; then
          err "--channel 缺少参数"
          usage
          exit 1
        fi
        CHANNEL="$2"
        shift 2
        ;;
      --channel=*)
        CHANNEL="${1#*=}"
        shift
        ;;
      --gh-proxy)
        if [ "$#" -lt 2 ]; then
          err "--gh-proxy 缺少参数"
          usage
          exit 1
        fi
        GH_PROXY="$2"
        shift 2
        ;;
      --gh-proxy=*)
        GH_PROXY="${1#*=}"
        shift
        ;;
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
      --listen)
        if [ "$#" -lt 2 ]; then
          err "--listen 缺少参数"
          usage
          exit 1
        fi
        LISTEN_ADDR="$2"
        shift 2
        ;;
      --listen=*)
        LISTEN_ADDR="${1#*=}"
        shift
        ;;
      --arch)
        if [ "$#" -lt 2 ]; then
          err "--arch 缺少参数"
          usage
          exit 1
        fi
        ARCH_OVERRIDE="$2"
        shift 2
        ;;
      --arch=*)
        ARCH_OVERRIDE="${1#*=}"
        shift
        ;;
      --no-upx)
        NO_UPX=1
        shift
        ;;
      --no-service|--no-systemd)
        NO_SERVICE=1
        shift
        ;;
      --skip-checksum)
        SKIP_CHECKSUM=1
        shift
        ;;
      --dry-run)
        DRY_RUN=1
        shift
        ;;
      --force)
        FORCE=1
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

detect_host_arch() {
  case "$(uname -m)" in
    x86_64|amd64) printf 'amd64\n' ;;
    aarch64|arm64) printf 'arm64\n' ;;
    armv7l|armv7|armv7hf|armhf) printf 'armv7\n' ;;
    *)
      err "不支持的 CPU 架构: $(uname -m)（仅支持 amd64、arm64、armv7）"
      exit 1
      ;;
  esac
}

normalize_arch() {
  case "$1" in
    x86_64|amd64) printf 'amd64\n' ;;
    aarch64|arm64) printf 'arm64\n' ;;
    armv7|armv7l|armv7hf|armhf) printf 'armv7\n' ;;
    *)
      err "不支持的目标架构: $1（可选: amd64, arm64, armv7）"
      exit 1
      ;;
  esac
}

arch_asset_prefix() {
  case "$1" in
    amd64) printf 'vohive2-linux-amd64-musl-\n' ;;
    arm64) printf 'vohive2-linux-arm64-musl-\n' ;;
    armv7) printf 'vohive2-linux-armv7-musleabihf-\n' ;;
    *)
      err "未知架构前缀: $1"
      exit 1
      ;;
  esac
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

# Pure POSIX awk JSON extractor for GitHub Release payload.
# Prints:
#   ASSET<TAB><name><TAB><browser_download_url><TAB><digest>
#   TAG<TAB><tag_name>
parse_release_json() {
  json_file="$1"
  awk '
  BEGIN {
    in_str = 0
    esc = 0
    str = ""
    obj_depth = 0
    arr_depth = 0
    in_assets = 0
    assets_arr_depth = 0
    tag_name = ""
    a_name = ""
    a_url = ""
    a_digest = ""
  }
  {
    line = $0
    n = length(line)
    for (i = 1; i <= n; i++) {
      ch = substr(line, i, 1)
      if (in_str) {
        if (esc) {
          if (ch == "/" || ch == "\"" || ch == "\\") {
            str = str ch
          } else {
            str = str "\\" ch
          }
          esc = 0
        } else if (ch == "\\") {
          esc = 1
        } else if (ch == "\"") {
          in_str = 0
          if (expect_val[obj_depth] == 1) {
            k = cur_key[obj_depth]
            if (obj_depth == 1 && !in_assets && k == "tag_name") {
              tag_name = str
            } else if (in_assets && arr_depth == assets_arr_depth && obj_depth == 2) {
              if (k == "name") a_name = str
              else if (k == "browser_download_url") a_url = str
              else if (k == "digest") a_digest = str
            }
            expect_val[obj_depth] = 0
            cur_key[obj_depth] = ""
          } else {
            last_str[obj_depth] = str
          }
        } else {
          str = str ch
        }
        continue
      }

      if (ch == " " || ch == "\t" || ch == "\r" || ch == "\n") {
        continue
      } else if (ch == "\"") {
        in_str = 1
        esc = 0
        str = ""
      } else if (ch == ":") {
        cur_key[obj_depth] = last_str[obj_depth]
        expect_val[obj_depth] = 1
      } else if (ch == ",") {
        expect_val[obj_depth] = 0
        cur_key[obj_depth] = ""
        last_str[obj_depth] = ""
      } else if (ch == "{") {
        if (expect_val[obj_depth] == 1) {
          expect_val[obj_depth] = 0
        }
        obj_depth++
        expect_val[obj_depth] = 0
        cur_key[obj_depth] = ""
        last_str[obj_depth] = ""
        if (in_assets && arr_depth == assets_arr_depth && obj_depth == 2) {
          a_name = ""
          a_url = ""
          a_digest = ""
        }
      } else if (ch == "}") {
        if (in_assets && arr_depth == assets_arr_depth && obj_depth == 2) {
          if (a_name != "" && a_url != "") {
            printf "ASSET\t%s\t%s\t%s\n", a_name, a_url, a_digest
          }
          a_name = ""
          a_url = ""
          a_digest = ""
        }
        expect_val[obj_depth] = 0
        cur_key[obj_depth] = ""
        last_str[obj_depth] = ""
        if (obj_depth > 0) obj_depth--
      } else if (ch == "[") {
        arr_depth++
        if (obj_depth == 1 && cur_key[1] == "assets" && expect_val[1] == 1) {
          in_assets = 1
          assets_arr_depth = arr_depth
        }
        if (expect_val[obj_depth] == 1) {
          expect_val[obj_depth] = 0
        }
      } else if (ch == "]") {
        if (in_assets && arr_depth == assets_arr_depth) {
          in_assets = 0
          assets_arr_depth = 0
        }
        if (arr_depth > 0) arr_depth--
      }
    }
  }
  END {
    if (tag_name != "") {
      printf "TAG\t%s\n", tag_name
    }
  }
  ' "${json_file}"
}

# Fallback HTML parser for GitHub expanded_assets/<tag> when API is unreachable or rate-limited.
parse_expanded_assets_html() {
  html_file="$1"
  tag="$2"
  awk -v repo="${REPO}" -v web_base="${WEB_BASE}" -v tag="${tag}" '
  BEGIN {
    count = 0
    prefix = "/" repo "/releases/download/"
  }
  {
    line = $0
    p = index(line, "href=\"" prefix)
    if (p > 0) {
      rest = substr(line, p + 6)
      q = index(rest, "\"")
      if (q > 1) {
        rel = substr(rest, 1, q - 1)
        n = split(rel, parts, "/")
        name = parts[n]
        url_rel = rel
        gsub(/\+/, "%2B", url_rel)
        if (!(name in seen)) {
          seen[name] = 1
          order[++count] = name
          urls[name] = web_base url_rel
        }
      }
    }
    dpos = index(line, "digest for ")
    if (dpos > 0) {
      rest = substr(line, dpos + 11)
      q = index(rest, "\"")
      if (q > 1) {
        dname = substr(rest, 1, q - 1)
        vpos = index(rest, "value=\"sha256:")
        if (vpos > 0) {
          vrest = substr(rest, vpos + 7)
          vq = index(vrest, "\"")
          if (vq > 1) {
            digests[dname] = substr(vrest, 1, vq - 1)
          }
        }
      }
    }
  }
  END {
    for (i = 1; i <= count; i++) {
      name = order[i]
      printf "ASSET\t%s\t%s\t%s\n", name, urls[name], (name in digests ? digests[name] : "")
    }
    if (count > 0) {
      printf "TAG\t%s\n", tag
    }
  }
  ' "${html_file}"
}

extract_latest_tag_from_html() {
  html_file="$1"
  awk -v repo="${REPO}" '
  {
    line = $0
    marker = "expanded_assets/"
    p = index(line, marker)
    if (p > 0) {
      rest = substr(line, p + length(marker))
      tag = ""
      for (i = 1; i <= length(rest); i++) {
        c = substr(rest, i, 1)
        if (c == "\"" || c == "\047" || c == "<" || c == ">" || c == " " || c == "?" || c == "&") break
        tag = tag c
      }
      if (tag != "") {
        print tag
        exit 0
      }
    }
    marker2 = "/" repo "/releases/tag/"
    p2 = index(line, marker2)
    if (p2 > 0) {
      rest = substr(line, p2 + length(marker2))
      tag = ""
      for (i = 1; i <= length(rest); i++) {
        c = substr(rest, i, 1)
        if (c == "\"" || c == "\047" || c == "<" || c == ">" || c == " " || c == "?" || c == "&") break
        tag = tag c
      }
      if (tag != "") {
        print tag
        exit 0
      }
    }
  }
  ' "${html_file}"
}

meta_has_record() {
  record_type="$1"
  meta_path="$2"
  awk -F '\t' -v t="${record_type}" '$1 == t && $2 != "" { found = 1; exit } END { exit !found }' "${meta_path}" 2>/dev/null
}

fetch_release_api() {
  endpoint="$1"
  out_meta="$2"
  raw_json="${TMP_DIR}/release.json"
  direct_url="${API_BASE}/repos/${REPO}/${endpoint}"

  if download_meta "${direct_url}" "${raw_json}"; then
    parse_release_json "${raw_json}" >"${out_meta}"
    if meta_has_record "TAG" "${out_meta}"; then
      return 0
    fi
  fi

  if [ -n "${GH_PROXY}" ]; then
    proxied_url="$(apply_gh_proxy "${direct_url}")"
    if download_meta "${proxied_url}" "${raw_json}"; then
      parse_release_json "${raw_json}" >"${out_meta}"
      if meta_has_record "TAG" "${out_meta}"; then
        return 0
      fi
    fi
  fi

  return 1
}

fetch_release_html_fallback() {
  req_tag="$1"
  out_meta="$2"
  latest_html="${TMP_DIR}/latest.html"
  assets_html="${TMP_DIR}/expanded_assets.html"
  resolved="${req_tag}"

  if [ -z "${resolved}" ]; then
    latest_url="${WEB_BASE}/${REPO}/releases/latest"
    if [ -n "${GH_PROXY}" ] && download_meta "$(apply_gh_proxy "${latest_url}")" "${latest_html}"; then
      resolved="$(extract_latest_tag_from_html "${latest_html}")"
    fi
    if [ -z "${resolved}" ] && download_meta "${latest_url}" "${latest_html}"; then
      resolved="$(extract_latest_tag_from_html "${latest_html}")"
    fi
    if [ -z "${resolved}" ]; then
      return 1
    fi
  fi

  expanded_url="${WEB_BASE}/${REPO}/releases/expanded_assets/${resolved}"
  if [ -n "${GH_PROXY}" ] && download_meta "$(apply_gh_proxy "${expanded_url}")" "${assets_html}"; then
    parse_expanded_assets_html "${assets_html}" "${resolved}" >"${out_meta}"
    if meta_has_record "ASSET" "${out_meta}"; then
      return 0
    fi
  fi
  if download_meta "${expanded_url}" "${assets_html}"; then
    parse_expanded_assets_html "${assets_html}" "${resolved}" >"${out_meta}"
    if meta_has_record "ASSET" "${out_meta}"; then
      return 0
    fi
  fi

  return 1
}

build_tag_candidates() {
  raw="$1"
  printf '%s\n' "${raw}"
  case "${raw}" in
    v*)
      stripped="${raw#v}"
      printf '%s\n' "${stripped}"
      printf 'V%s\n' "${stripped}"
      ;;
    V*)
      stripped="${raw#V}"
      printf 'v%s\n' "${stripped}"
      printf '%s\n' "${stripped}"
      ;;
    *)
      printf 'v%s\n' "${raw}"
      printf 'V%s\n' "${raw}"
      ;;
  esac
}

resolve_release_metadata() {
  requested="$1"
  out_meta="$2"

  if [ -z "${requested}" ]; then
    requested="${CHANNEL}"
  fi

  case "${requested}" in
    latest|stable)
      if fetch_release_api "releases/latest" "${out_meta}"; then
        return 0
      fi
      warn "GitHub Release API 获取失败或受限，尝试通过 Release 页面回退解析..."
      if fetch_release_html_fallback "" "${out_meta}"; then
        return 0
      fi
      err "无法获取 ${REPO} 最新 Release 信息。请检查网络连通性、CA 证书（OpenWrt 可安装 ca-bundle 与 curl），或尝试通过 --gh-proxy 指定加速镜像。"
      exit 1
      ;;
    *)
      for candidate in $(build_tag_candidates "${requested}"); do
        if fetch_release_api "releases/tags/${candidate}" "${out_meta}"; then
          return 0
        fi
      done
      warn "GitHub Release API 未获取到版本 ${requested}，尝试通过 Release 页面回退解析..."
      for candidate in $(build_tag_candidates "${requested}"); do
        if fetch_release_html_fallback "${candidate}" "${out_meta}"; then
          return 0
        fi
      done
      err "未找到 Release 版本: ${requested}（仓库: ${REPO}）"
      exit 1
      ;;
  esac
}

select_asset() {
  meta_file="$1"
  target_arch="$2"
  prefix="$(arch_asset_prefix "${target_arch}")"

  RESOLVED_TAG="$(awk -F '\t' '$1 == "TAG" { print $2; exit }' "${meta_file}")"
  if [ -z "${RESOLVED_TAG}" ]; then
    err "Release 元数据中缺少版本号。"
    exit 1
  fi

  selected_line="$(awk -F '\t' -v prefix="${prefix}" -v no_upx="${NO_UPX}" '
    $1 == "ASSET" {
      name = $2
      url = $3
      digest = $4
      if (index(name, prefix) != 1) next
      if (name ~ /\.(sha256|sha256sum|sig|asc|txt|json|dmg|exe|zip|gz)$/) next
      if (name ~ /-upx$/) {
        if (upx_line == "") upx_line = name "\t" url "\t" digest
      } else {
        if (plain_line == "") plain_line = name "\t" url "\t" digest
      }
    }
    END {
      if (no_upx == 1) {
        if (plain_line != "") print plain_line
      } else {
        if (upx_line != "") print upx_line
        else if (plain_line != "") print plain_line
      }
    }
  ' "${meta_file}")"

  if [ -z "${selected_line}" ]; then
    if [ "${NO_UPX}" = "1" ] && awk -F '\t' -v prefix="${prefix}" '$1 == "ASSET" && index($2, prefix) == 1 && $2 ~ /-upx$/ { found=1 } END { exit !found }' "${meta_file}"; then
      err "版本 ${RESOLVED_TAG} 仅提供 UPX 压缩包，未发布非 UPX 产物；请移除 --no-upx 后重试。"
      exit 1
    fi
    if awk -F '\t' '$1 == "ASSET" && $2 ~ /^vohive_.*_linux_/ { found=1 } END { exit !found }' "${meta_file}"; then
      err "版本 ${RESOLVED_TAG} 为旧版 VoHive v1 产物，本脚本仅适用于 VoHive v2 (vohive-rs)。"
      exit 1
    fi
    available="$(awk -F '\t' '$1 == "ASSET" { printf "%s%s", (c++ ? ", " : ""), $2 }' "${meta_file}")"
    err "版本 ${RESOLVED_TAG} 中未找到匹配架构 ${target_arch} (${prefix}*) 的 Linux 二进制。当前资产: ${available:-无}"
    exit 1
  fi

  tab="$(printf '\t')"
  SELECTED_ASSET_NAME="${selected_line%%${tab}*}"
  rest="${selected_line#*${tab}}"
  SELECTED_ASSET_URL="${rest%%${tab}*}"
  raw_digest="${rest#*${tab}}"
  case "${raw_digest}" in
    sha256:*)
      SELECTED_ASSET_SHA256="$(printf '%s' "${raw_digest#sha256:}" | tr '[:upper:]' '[:lower:]')"
      ;;
    *)
      SELECTED_ASSET_SHA256=""
      ;;
  esac
}

extract_expected_build_version() {
  asset_name="$1"
  target_arch="$2"
  prefix="$(arch_asset_prefix "${target_arch}")"
  ver="${asset_name#${prefix}}"
  ver="${ver%-upx}"
  printf '%s\n' "${ver}"
}

compute_sha256() {
  file="$1"
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "${file}" | awk '{print tolower($1)}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "${file}" | awk '{print tolower($1)}'
  elif command -v openssl >/dev/null 2>&1; then
    openssl dgst -sha256 "${file}" | awk '{print tolower($NF)}'
  else
    printf '\n'
  fi
}

verify_elf_magic() {
  file="$1"
  magic=""
  if command -v od >/dev/null 2>&1; then
    magic="$(dd if="${file}" bs=1 count=4 2>/dev/null | od -An -tx1 2>/dev/null | tr -d ' \t\r\n' | tr '[:upper:]' '[:lower:]')"
  elif command -v hexdump >/dev/null 2>&1; then
    magic="$(dd if="${file}" bs=1 count=4 2>/dev/null | hexdump -v -e '1/1 "%02x"' 2>/dev/null | tr '[:upper:]' '[:lower:]')"
  else
    return 0
  fi

  if [ "${magic}" != "7f454c46" ]; then
    err "下载的文件不是有效的 Linux ELF 二进制（文件头: ${magic:-空}）。如使用了 --gh-proxy，请确认镜像未返回错误页面。"
    return 1
  fi
  return 0
}

verify_checksum() {
  file="$1"
  expected="$2"

  if [ "${SKIP_CHECKSUM}" = "1" ]; then
    warn "已按 --skip-checksum 跳过 SHA-256 校验。"
    return 0
  fi
  if [ -z "${expected}" ]; then
    warn "Release 元数据未提供 SHA-256 摘要，跳过摘要校验。"
    return 0
  fi

  actual="$(compute_sha256 "${file}")"
  if [ -z "${actual}" ]; then
    warn "系统未找到 sha256sum / shasum / openssl，跳过 SHA-256 校验。"
    return 0
  fi
  if [ "${actual}" != "${expected}" ]; then
    err "SHA-256 校验失败！"
    err "  期望: ${expected}"
    err "  实际: ${actual}"
    return 1
  fi
  log "SHA-256 校验通过: ${actual}"
  return 0
}

render_systemd_unit() {
  out_path="$1"
  exec_cmd="${BIN_PATH} -c ${CONFIG_PATH}"
  if [ -n "${LISTEN_ADDR}" ]; then
    exec_cmd="${exec_cmd} --listen ${LISTEN_ADDR}"
  fi
  cat >"${out_path}" <<EOF
[Unit]
Description=VoHive Management Service
Documentation=https://github.com/${REPO}
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=root
WorkingDirectory=${ROOT_DIR}
ExecStart=${exec_cmd}
Restart=always
RestartSec=3
KillSignal=SIGTERM
TimeoutStopSec=15
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF
}

render_openwrt_init() {
  out_path="$1"
  listen_args=""
  if [ -n "${LISTEN_ADDR}" ]; then
    listen_args=" --listen ${LISTEN_ADDR}"
  fi
  cat >"${out_path}" <<EOF
#!/bin/sh /etc/rc.common

START=99
STOP=10
USE_PROCD=1

start_service() {
  procd_open_instance vohive
  procd_set_param command ${BIN_PATH} -c ${CONFIG_PATH}${listen_args}
  procd_set_param workdir ${ROOT_DIR}
  procd_set_param respawn 3600 5 5
  procd_set_param term_timeout 15
  procd_set_param limits nofile="65536 65536"
  procd_set_param stdout 1
  procd_set_param stderr 1
  procd_close_instance
}
EOF
}

verify_systemd_running() {
  if [ "${DRY_RUN}" = "1" ]; then
    run_root systemctl is-active --quiet vohive
    return $?
  fi
  sleep 1
  if ! run_root systemctl is-active --quiet vohive; then
    return 1
  fi
  sleep 1
  run_root systemctl is-active --quiet vohive
}

install_service_systemd() {
  tmp_unit_path="$1"
  need_restart="$2"
  render_systemd_unit "${tmp_unit_path}"

  unit_changed=1
  if [ -f "${SYSTEMD_SERVICE_PATH}" ] && command -v cmp >/dev/null 2>&1 && cmp -s "${tmp_unit_path}" "${SYSTEMD_SERVICE_PATH}" 2>/dev/null; then
    unit_changed=0
  fi

  if [ "${unit_changed}" = "1" ]; then
    install_file_root 0644 "${tmp_unit_path}" "${SYSTEMD_SERVICE_PATH}"
    run_root systemctl daemon-reload
  fi
  run_root systemctl enable vohive

  if [ "${need_restart}" = "1" ] || [ "${unit_changed}" = "1" ]; then
    run_root systemctl restart vohive
    verify_systemd_running
  elif [ "${DRY_RUN}" = "1" ]; then
    run_root systemctl start vohive
  elif ! run_root systemctl is-active --quiet vohive; then
    run_root systemctl start vohive
    verify_systemd_running
  fi
}

install_service_openwrt() {
  tmp_init_path="$1"
  need_restart="$2"
  render_openwrt_init "${tmp_init_path}"

  init_changed=1
  if [ -f "${OPENWRT_INIT_PATH}" ] && command -v cmp >/dev/null 2>&1 && cmp -s "${tmp_init_path}" "${OPENWRT_INIT_PATH}" 2>/dev/null; then
    init_changed=0
  fi

  if [ "${init_changed}" = "1" ]; then
    install_file_root 0755 "${tmp_init_path}" "${OPENWRT_INIT_PATH}"
  fi
  run_root "${OPENWRT_INIT_PATH}" enable

  if [ "${need_restart}" = "1" ] || [ "${init_changed}" = "1" ]; then
    run_root "${OPENWRT_INIT_PATH}" restart
  elif [ "${DRY_RUN}" = "1" ]; then
    run_root "${OPENWRT_INIT_PATH}" start
  elif ! run_root "${OPENWRT_INIT_PATH}" running >/dev/null 2>&1; then
    run_root "${OPENWRT_INIT_PATH}" start
  fi
}

restart_service() {
  case "$1" in
    systemd)
      run_root systemctl restart vohive || true
      ;;
    openwrt)
      run_root "${OPENWRT_INIT_PATH}" restart || true
      ;;
  esac
}

read_access_scheme_and_port() {
  scheme="https"
  port="7575"
  cfg_content=""

  if [ -f "${CONFIG_PATH}" ]; then
    if [ -r "${CONFIG_PATH}" ]; then
      cfg_content="$(cat "${CONFIG_PATH}" 2>/dev/null || true)"
    elif [ "${DRY_RUN}" = "0" ]; then
      cfg_content="$(run_root cat "${CONFIG_PATH}" 2>/dev/null || true)"
    fi
  fi

  if [ -n "${cfg_content}" ]; then
    parsed="$(printf '%s\n' "${cfg_content}" | awk '
      BEGIN { sec = ""; port = ""; tls_mode = "" }
      {
        line = $0
        sub(/#.*/, "", line)
        gsub(/^[ \t]+|[ \t]+$/, "", line)
        if (line == "") next
        if (substr(line, 1, 1) == "[" && substr(line, length(line), 1) == "]") {
          sec = substr(line, 2, length(line) - 2)
          gsub(/[ \t]/, "", sec)
          next
        }
        eq = index(line, "=")
        if (eq == 0) next
        key = substr(line, 1, eq - 1)
        val = substr(line, eq + 1)
        gsub(/^[ \t]+|[ \t]+$/, "", key)
        gsub(/^[ \t]+|[ \t]+$/, "", val)
        gsub(/^"|"$/, "", val)
        if (sec == "server" && key == "port" && val ~ /^[0-9]+$/) {
          port = val
        } else if (sec == "server.tls" && key == "mode") {
          tls_mode = val
        }
      }
      END {
        printf "%s %s\n", (tls_mode == "off" ? "http" : "https"), (port != "" ? port : "7575")
      }
    ' 2>/dev/null || true)"
    if [ -n "${parsed}" ]; then
      scheme="${parsed%% *}"
      port="${parsed#* }"
    fi
  fi

  if [ -n "${LISTEN_ADDR}" ]; then
    port="${LISTEN_ADDR##*:}"
  fi

  printf '%s %s\n' "${scheme}" "${port}"
}

collect_ips() {
  ips=""
  if command -v hostname >/dev/null 2>&1; then
    ips="$(hostname -I 2>/dev/null || true)"
  fi
  if [ -n "${ips}" ]; then
    printf '%s\n' "${ips}"
    return 0
  fi
  if command -v ip >/dev/null 2>&1; then
    ip -o -4 addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1
    return 0
  fi
  if command -v ifconfig >/dev/null 2>&1; then
    ifconfig 2>/dev/null | awk '/inet / {
      for (i = 1; i <= NF; i++) {
        if ($i == "inet" && i < NF) {
          ip = $(i + 1)
          sub(/^addr:/, "", ip)
          print ip
        } else if (index($i, "addr:") == 1) {
          ip = substr($i, 6)
          print ip
        }
      }
    }'
  fi
}

print_access_info() {
  was_fresh="$1"
  access="$(read_access_scheme_and_port)"
  scheme="${access%% *}"
  port="${access#* }"

  log "配置文件: ${CONFIG_PATH}（数据、TLS 证书与日志位于 ${CONFIG_DIR}/ 下）"
  if [ "${was_fresh}" = "1" ]; then
    log "首次启动将自动生成 config.toml、数据库与自签 HTTPS 证书"
    log "默认登录凭据: admin / admin（请登录后立即修改密码）"
  else
    log "已保留现有配置与数据目录: ${CONFIG_DIR}"
  fi
  if [ "${scheme}" = "https" ]; then
    log "提示: 默认启用自签 HTTPS 证书，浏览器首次访问提示证书风险属正常现象"
  fi
  if [ -n "${LISTEN_ADDR}" ]; then
    listen_host="${LISTEN_ADDR%:*}"
    case "${listen_host}" in
      0.0.0.0|"[::]")
        log "本机访问地址: ${scheme}://127.0.0.1:${port}"
        for ip in $(collect_ips); do
          case "${ip}" in
            127.*|::1|""|*:*)
              continue
              ;;
          esac
          log "局域网访问地址: ${scheme}://${ip}:${port}"
        done
        ;;
      *)
        log "监听访问地址: ${scheme}://${LISTEN_ADDR}"
        ;;
    esac
  else
    log "本机访问地址: ${scheme}://127.0.0.1:${port}"
    for ip in $(collect_ips); do
      case "${ip}" in
        127.*|::1|""|*:*)
          continue
          ;;
      esac
      log "局域网访问地址: ${scheme}://${ip}:${port}"
    done
  fi
}

main() {
  parse_args "$@"

  ROOT_DIR="$(validate_install_root "${ROOT_DIR}")"
  if [ -n "${GH_PROXY}" ]; then
    GH_PROXY="$(normalize_gh_proxy "${GH_PROXY}")"
  fi
  if [ -n "${LISTEN_ADDR}" ]; then
    LISTEN_ADDR="$(validate_listen_addr "${LISTEN_ADDR}")"
  fi

  INSTALL_DIR="${ROOT_DIR}/bin"
  CONFIG_DIR="${ROOT_DIR}/config"
  CONFIG_PATH="${CONFIG_DIR}/config.toml"
  BIN_PATH="${INSTALL_DIR}/vohive"
  BACKUP_PATH="${INSTALL_DIR}/vohive.bak"

  need_cmd uname
  need_cmd mktemp
  need_cmd awk
  need_cmd tr
  need_download_cmd

  os="$(uname -s | tr '[:upper:]' '[:lower:]')"
  if [ "${os}" != "linux" ]; then
    err "本脚本仅支持 Linux / OpenWrt（当前系统: ${os}）。macOS / Windows 请直接前往 ${WEB_BASE}/${REPO}/releases 下载桌面安装包。"
    exit 1
  fi

  host_arch="$(detect_host_arch)"
  if [ -n "${ARCH_OVERRIDE}" ]; then
    target_arch="$(normalize_arch "${ARCH_OVERRIDE}")"
  else
    target_arch="${host_arch}"
  fi

  TMP_DIR="$(mktemp -d)"
  trap cleanup EXIT
  trap 'cleanup; exit 130' INT
  trap 'cleanup; exit 143' TERM

  ACTIVE_PLATFORM="$(detect_platform)"
  meta_file="${TMP_DIR}/release.meta"
  log "正在查询 Release 信息（仓库: ${REPO}，架构: ${target_arch}）..."
  resolve_release_metadata "${VERSION}" "${meta_file}"
  select_asset "${meta_file}" "${target_arch}"

  expected_build_ver="$(extract_expected_build_version "${SELECTED_ASSET_NAME}" "${target_arch}")"
  download_url="$(apply_gh_proxy "${SELECTED_ASSET_URL}")"

  log "目标版本: ${RESOLVED_TAG}"
  log "目标资产: ${SELECTED_ASSET_NAME}"
  if [ -n "${SELECTED_ASSET_SHA256}" ]; then
    log "官方 SHA-256: ${SELECTED_ASSET_SHA256}"
  fi

  was_fresh=0
  if [ ! -f "${CONFIG_PATH}" ]; then
    was_fresh=1
    if [ -f "${CONFIG_DIR}/config.yaml" ]; then
      warn "检测到旧版 VoHive v1 配置文件 ${CONFIG_DIR}/config.yaml；VoHive v2 使用 config.toml 与 redb 数据库，不会自动迁移旧数据，首次启动将自动生成新配置。"
    fi
  fi

  skip_binary_update=0
  if [ "${FORCE}" = "0" ] && [ -x "${BIN_PATH}" ] && [ "${target_arch}" = "${host_arch}" ]; then
    installed_ver_out="$("${BIN_PATH}" --version 2>/dev/null || true)"
    if [ "${installed_ver_out}" = "vohive ${expected_build_ver}" ]; then
      log "当前已安装相同版本（${installed_ver_out}），跳过二进制下载（如需强制重装请加 --force）。"
      skip_binary_update=1
    fi
  fi

  rollback_needed=0
  rollback() {
    if [ "${rollback_needed}" = "1" ] && [ -f "${BACKUP_PATH}" ]; then
      err "检测到服务启动失败，正在回滚至上一个版本..."
      install_file_root 0755 "${BACKUP_PATH}" "${BIN_PATH}" || true
      if [ "${NO_SERVICE}" = "0" ]; then
        restart_service "${ACTIVE_PLATFORM}"
      fi
    fi
  }

  if [ "${skip_binary_update}" = "0" ]; then
    downloaded="${TMP_DIR}/${SELECTED_ASSET_NAME}"
    if [ "${DRY_RUN}" = "1" ]; then
      log "[dry-run] 将下载: ${download_url}"
      run_root mkdir -p "${INSTALL_DIR}" "${CONFIG_DIR}"
      if [ -x "${BIN_PATH}" ]; then
        log "[dry-run] 将备份已有程序到: ${BACKUP_PATH}"
      fi
      run_root mv -f "${INSTALL_DIR}/.vohive.new.$$" "${BIN_PATH}"
    else
      log "正在下载: ${download_url}"
      if ! download_binary "${download_url}" "${downloaded}"; then
        err "下载失败: ${download_url}"
        err "请检查网络连通性、CA 证书（OpenWrt 可安装 ca-bundle 与 curl）或更换 --gh-proxy 镜像。"
        exit 1
      fi
      if [ ! -s "${downloaded}" ]; then
        err "下载的文件为空。"
        exit 1
      fi

      verify_elf_magic "${downloaded}"
      verify_checksum "${downloaded}" "${SELECTED_ASSET_SHA256}"

      run_root mkdir -p "${INSTALL_DIR}" "${CONFIG_DIR}"
      STAGED_BIN="${INSTALL_DIR}/.vohive.new.$$"
      run_root cp "${downloaded}" "${STAGED_BIN}"
      run_root chmod 0755 "${STAGED_BIN}"

      if [ "${target_arch}" = "${host_arch}" ] && [ "${VOHIVE_SKIP_SELF_TEST:-0}" != "1" ]; then
        staged_ver="$("${STAGED_BIN}" --version 2>/dev/null || true)"
        if [ -z "${staged_ver}" ]; then
          run_root rm -f "${STAGED_BIN}" || true
          STAGED_BIN=""
          err "新二进制自检（--version）失败，可能与当前系统架构或内核不兼容，已中止且未改动现有程序。"
          exit 1
        fi
        log "新二进制自检通过: ${staged_ver}"
      fi

      if [ -x "${BIN_PATH}" ]; then
        log "备份现有程序至: ${BACKUP_PATH}"
        install_file_root 0755 "${BIN_PATH}" "${BACKUP_PATH}"
      fi

      run_root mv -f "${STAGED_BIN}" "${BIN_PATH}"
      STAGED_BIN=""
      rollback_needed=1
    fi
  else
    run_root mkdir -p "${INSTALL_DIR}" "${CONFIG_DIR}"
  fi

  service_registered=0
  need_restart=0
  if [ "${skip_binary_update}" = "0" ] || [ "${FORCE}" = "1" ]; then
    need_restart=1
  fi

  if [ "${NO_SERVICE}" = "0" ]; then
    case "${ACTIVE_PLATFORM}" in
      openwrt)
        if ! install_service_openwrt "${TMP_DIR}/vohive.init" "${need_restart}"; then
          rollback
          err "OpenWrt procd 服务注册或启动失败，请使用 logread 查看日志。"
          exit 1
        fi
        service_registered=1
        ;;
      systemd)
        if ! install_service_systemd "${TMP_DIR}/vohive.service" "${need_restart}"; then
          rollback
          err "systemd 服务注册或启动失败，请运行 journalctl -u vohive -n 50 --no-pager 查看原因。"
          exit 1
        fi
        service_registered=1
        ;;
      none)
        log "未检测到 systemd 或 OpenWrt procd，跳过系统服务注册。"
        ;;
      *)
        err "未知服务管理平台: ${ACTIVE_PLATFORM}"
        exit 1
        ;;
    esac
  else
    log "已跳过系统服务注册（--no-service）。"
  fi

  rollback_needed=0
  log "安装完成: ${BIN_PATH} (${RESOLVED_TAG})"

  if [ "${service_registered}" = "1" ]; then
    case "${ACTIVE_PLATFORM}" in
      openwrt)
        log "服务状态: 已托管于 OpenWrt procd（查看状态: ${OPENWRT_INIT_PATH} status，查看日志: logread -f）"
        ;;
      systemd)
        log "服务状态: 运行中（systemd，查看状态: systemctl status vohive，查看日志: journalctl -u vohive -f）"
        ;;
    esac
  else
    manual_cmd="${BIN_PATH} -c ${CONFIG_PATH}"
    if [ -n "${LISTEN_ADDR}" ]; then
      manual_cmd="${manual_cmd} --listen ${LISTEN_ADDR}"
    fi
    log "手动启动命令: ${manual_cmd}"
  fi

  print_access_info "${was_fresh}"
}

main "$@"
