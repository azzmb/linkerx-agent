#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INSTALL_DIR="${INSTALL_DIR:-/opt/LinkerX}"
PUBLIC_BASE_URL="${PUBLIC_BASE_URL:-}"
WEB_PORT="${WEB_PORT:-6443}"
GRPC_PORT="${GRPC_PORT:-6080}"
if ! [[ "${WEB_PORT}" =~ ^[0-9]+$ ]] || (( WEB_PORT < 1 || WEB_PORT > 65535 )); then
  echo "Invalid WEB_PORT: ${WEB_PORT}" >&2
  exit 2
fi
if ! [[ "${GRPC_PORT}" =~ ^[0-9]+$ ]] || (( GRPC_PORT < 1 || GRPC_PORT > 65535 )); then
  echo "Invalid GRPC_PORT: ${GRPC_PORT}" >&2
  exit 2
fi
INSTALL_MODE="${INSTALL_MODE:-}"
LINKERX_LIC_LICENSE_ID="${LINKERX_LIC_LICENSE_ID:-}"
LINKERX_LIC_ENROLL_TOKEN="${LINKERX_LIC_ENROLL_TOKEN:-}"

bundle="${LINKERX_BUNDLE_DIR:-}"
if [[ "${BASH_SOURCE[0]##*/}" == install_offline.sh ]]; then bundle="$SCRIPT_DIR"; fi
release_base=''
if [[ "$release_base" == @*@ ]]; then release_base=""; fi
release_base="${LINKERX_RELEASE_BASE_URL:-$release_base}"
if [[ "${1:-}" == --help || "${1:-}" == -h ]]; then
  echo "运行脚本后选择 1 仅升级，或设置 INSTALL_MODE=upgrade。INSTALL_DIR 默认 /opt/LinkerX。"
  echo "在线默认拉取 azzmb/linkerx-backend 和 azzmb/linkerx-frontend，可用 BACKEND_IMAGE、FRONTEND_IMAGE 指定完整镜像名。"
  exit 0
fi

check_sums() {
  if command -v sha256sum >/dev/null; then sha256sum -c "$1"; else shasum -a 256 -c "$1"; fi
}

# An explicitly configured archive publisher uses the same offline installer.
if [[ -z "$bundle" && -n "${LINKERX_BUNDLE_URL:-}$release_base" ]]; then
  case "$(uname -m)" in
    amd64|x86_64) arch=amd64; expected='f5e1a63fe210385a00644686094af970789773b56a19872fd974403b8a665807' ;;
    arm64|aarch64) arch=arm64; expected='9c7932f7ffcb41e4475c4409613b570c9ecfd4776f2a795813b73498d5ab6a9e' ;;
    *) echo "不支持的面板架构" >&2; exit 2 ;;
  esac
  expected="${LINKERX_BUNDLE_SHA256:-$expected}"
  url="${LINKERX_BUNDLE_URL:-${release_base%/}/linkerx-bundle-linux-${arch}.tar.gz}"
  [[ "$expected" =~ ^[[:xdigit:]]{64}$ && "$url" =~ ^https?:// ]] || { echo "需要发布归档的 URL 和 SHA-256" >&2; exit 2; }
  work="$(mktemp -d)"
  trap 'rm -rf -- "$work"' EXIT
  curl -fsSL --proto '=https,http' --proto-redir '=https' -o "$work/bundle.tar.gz" -- "$url"
  ( cd "$work"; printf '%s  bundle.tar.gz\n' "$expected" | check_sums - )
  tar -tzf "$work/bundle.tar.gz" | awk '/^\// || /(^|\/)\.\.(\/|$)/ {exit 1}'
  tar -tvzf "$work/bundle.tar.gz" | awk '!/^[-d]/ {exit 1}'
  tar -xzf "$work/bundle.tar.gz" -C "$work" --no-same-owner --no-same-permissions
  bundle="$work/linkerx-bundle-linux-$arch"
  if [[ ! -d "$bundle" ]]; then bundle="$work"; fi
fi

detect_host_ip() {
  local ip=""
  if command -v hostname >/dev/null 2>&1 && hostname -I >/dev/null 2>&1; then
    ip="$(hostname -I | awk '{print $1}')"
  fi
  if [[ -z "${ip}" ]] && command -v ip >/dev/null 2>&1; then
    ip="$(ip route get 1.1.1.1 2>/dev/null | awk '/src/ {for (i=1;i<=NF;i++) if ($i=="src") {print $(i+1); exit}}')"
  fi
  if [[ -z "${ip}" ]]; then
    ip="127.0.0.1"
  fi
  echo "${ip}"
}

host_from_url() {
  local u="$1"
  u="${u#http://}"
  u="${u#https://}"
  u="${u%%/*}"
  u="${u%%:*}"
  if [[ -z "${u}" ]]; then
    u="127.0.0.1"
  fi
  echo "${u}"
}

prompt_with_default() {
  local prompt="$1"
  local def="$2"
  local out=""
  if [[ -t 0 ]]; then
    read -r -p "${prompt} [${def}]: " out || true
  fi
  if [[ -z "${out}" ]]; then
    out="${def}"
  fi
  echo "${out}"
}

if [[ ! -w "$(dirname "$INSTALL_DIR")" && ! -d "$INSTALL_DIR" ]]; then
  INSTALL_DIR="${HOME}/LinkerX"
fi

run_as_root() {
  if [[ "$(id -u)" -eq 0 ]]; then
    "$@"
  elif command -v sudo >/dev/null 2>&1; then
    sudo "$@"
  else
    echo "需要 root 权限或 sudo 才能自动安装/启动 Docker" >&2
    return 1
  fi
}

install_curl_if_missing() {
  if command -v curl >/dev/null 2>&1 || command -v wget >/dev/null 2>&1; then
    return 0
  fi
  if command -v apt-get >/dev/null 2>&1; then
    run_as_root apt-get update && run_as_root apt-get install -y --no-install-recommends curl ca-certificates
  elif command -v dnf >/dev/null 2>&1; then
    run_as_root dnf install -y curl ca-certificates
  elif command -v yum >/dev/null 2>&1; then
    run_as_root yum install -y curl ca-certificates
  elif command -v zypper >/dev/null 2>&1; then
    run_as_root zypper --non-interactive install curl ca-certificates
  elif command -v apk >/dev/null 2>&1; then
    run_as_root apk add --no-cache curl ca-certificates
  else
    echo "缺少 curl/wget，且未识别到可用包管理器，请先手动安装 Docker" >&2
    return 1
  fi
}

install_docker_official() {
  install_curl_if_missing
  local tmp_script=""
  tmp_script="$(mktemp)"
  local dl_ok=0
  if command -v curl >/dev/null 2>&1; then
    if curl -fsSL --proto '=https' --proto-redir '=https' https://get.docker.com -o "$tmp_script"; then
      dl_ok=1
    fi
  elif command -v wget >/dev/null 2>&1; then
    if wget -qO "$tmp_script" https://get.docker.com; then
      dl_ok=1
    fi
  fi
  if [[ "$dl_ok" -ne 1 ]]; then
    rm -f -- "$tmp_script"
    echo "下载官方 Docker 安装脚本（https://get.docker.com）失败，请检查网络或手动安装 Docker" >&2
    return 1
  fi

  local rc=0
  if ! run_as_root sh "$tmp_script"; then
    rc=$?
  fi
  rm -f -- "$tmp_script"
  return "$rc"
}

install_compose_plugin() {
  if command -v apt-get >/dev/null 2>&1; then
    if run_as_root apt-get update && run_as_root apt-get install -y --no-install-recommends docker-compose-plugin; then
      return 0
    fi
  elif command -v dnf >/dev/null 2>&1; then
    if run_as_root dnf install -y docker-compose-plugin; then
      return 0
    fi
  elif command -v yum >/dev/null 2>&1; then
    if run_as_root yum install -y docker-compose-plugin; then
      return 0
    fi
  elif command -v zypper >/dev/null 2>&1; then
    if run_as_root zypper --non-interactive install docker-compose; then
      return 0
    fi
  elif command -v apk >/dev/null 2>&1; then
    if run_as_root apk add --no-cache docker-cli-compose; then
      return 0
    fi
  fi
  install_docker_official
}

ensure_docker_service() {
  if docker info >/dev/null 2>&1; then
    return 0
  fi
  if command -v systemctl >/dev/null 2>&1; then
    run_as_root systemctl enable --now docker >/dev/null 2>&1 || true
  elif command -v service >/dev/null 2>&1; then
    run_as_root service docker start >/dev/null 2>&1 || true
  fi
}

ensure_docker() {
  local is_offline=0
  if [[ "${BASH_SOURCE[0]##*/}" == install_offline.sh || -n "${LINKERX_BUNDLE_DIR:-}" ]]; then
    is_offline=1
  fi

  if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
    ensure_docker_service
    if ! docker info >/dev/null 2>&1; then
      echo "Docker 服务未运行或当前用户无权限访问 Docker Daemon；请启动 docker 服务或使用 root/sudo 重新运行。" >&2
      exit 1
    fi
    return 0
  fi

  if [[ "$is_offline" -eq 1 && "${AUTO_INSTALL_DOCKER:-0}" != "1" ]]; then
    echo "离线模式未检测到 Docker 或 Docker Compose，请先在目标机安装 Docker 后重试（如本机可联网，可设置 AUTO_INSTALL_DOCKER=1）。" >&2
    exit 1
  fi

  if [[ "$(uname -s)" != "Linux" ]]; then
    echo "当前系统非 Linux，请先手动安装 Docker 与 Docker Compose。" >&2
    exit 1
  fi

  if ! command -v docker >/dev/null 2>&1; then
    echo "未检测到 Docker，正在自动安装..."
    install_docker_official
  fi

  if ! docker compose version >/dev/null 2>&1; then
    echo "未检测到 docker compose 插件，正在自动安装..."
    install_compose_plugin
  fi

  ensure_docker_service

  if ! command -v docker >/dev/null 2>&1; then
    echo "docker not found" >&2
    exit 1
  fi
  if ! docker compose version >/dev/null 2>&1; then
    echo "docker compose not found" >&2
    exit 1
  fi
  if ! docker info >/dev/null 2>&1; then
    echo "Docker 已安装但当前用户无法连接 Docker Daemon；请使用 root/sudo 重新运行，或将当前用户加入 docker 组后重登。" >&2
    exit 1
  fi
}

ensure_docker

rand_b64() {
  if command -v openssl >/dev/null 2>&1; then
    openssl rand -base64 32 | tr -d '\n'
    return 0
  fi
  head -c 32 /dev/urandom | base64 | tr -d '\n'
}

gen_admin_password() {
  local raw="" candidate=""
  while true; do
    if command -v openssl >/dev/null 2>&1; then
      raw="$(openssl rand -base64 48 | tr -dc 'A-Za-z0-9')"
    else
      raw="$(head -c 128 /dev/urandom | LC_ALL=C tr -dc 'A-Za-z0-9')"
    fi
    candidate="${raw:0:16}"
    if [[ "${#candidate}" -eq 16 && "${candidate}" =~ [A-Z] && "${candidate}" =~ [a-z] && "${candidate}" =~ [0-9] ]]; then
      echo "${candidate}"
      return 0
    fi
  done
}

normalize_install_mode() {
  local v="$1"
  v="$(echo "${v}" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
  case "${v}" in
    1|upgrade|u) echo "upgrade" ;;
    2|reinstall|reset|r) echo "reinstall" ;;
    *) echo "" ;;
  esac
}

existing_install_mode_default() {
  if [[ -f "${INSTALL_DIR}/docker-compose.yml" ]]; then
    echo "upgrade"
    return
  fi
  echo "reinstall"
}

MODE="$(normalize_install_mode "${INSTALL_MODE}")"
if [[ -z "${MODE}" ]]; then
  DEFAULT_MODE="$(existing_install_mode_default)"
  if [[ -t 0 ]]; then
    echo "安装模式:"
    echo "  1) 仅升级（更新容器，保留配置）"
    echo "  2) 重新安装（重置配置与安全项）"
    CHOICE="$(prompt_with_default '选择 (1/2 或 upgrade/reinstall)' "${DEFAULT_MODE}")"
    MODE="$(normalize_install_mode "${CHOICE}")"
  fi
  if [[ -z "${MODE}" ]]; then
    MODE="${DEFAULT_MODE}"
  fi
fi

if [[ "$MODE" == upgrade && ! -f "$INSTALL_DIR/docker-compose.yml" ]]; then
  echo "找不到已有面板 $INSTALL_DIR/docker-compose.yml" >&2
  exit 1
fi

if [[ "$MODE" == reinstall && ( -e "$INSTALL_DIR/data/linkerx.db" || -e "$INSTALL_DIR/data/linkerx.db-wal" || -e "$INSTALL_DIR/data/linkerx.db-shm" ) ]]; then
  echo "检测到目标目录已存在旧安装数据：$INSTALL_DIR/data/linkerx.db" >&2
  echo "为避免重置安全密钥导致原有数据无法登录，已退出重新安装。" >&2
  echo "如需更新容器并保留现有配置与数据，请选择 1 (upgrade)；如需全新重装，请先停止旧服务并备份或清理 $INSTALL_DIR 后再执行。" >&2
  exit 1
fi

load_image() {
  local output ref
  output="$(docker load -i "$1")" || return 1
  ref="$(printf '%s\n' "$output" | sed -n -e 's/^Loaded image: //p' -e 's/^Loaded image ID: //p')"
  [[ -n "$ref" && "$ref" != *$'\n'* ]] || { echo "无法识别 $1 的镜像" >&2; return 1; }
  docker image inspect -f '{{.Id}}' "$ref"
}

if [[ -n "$bundle" ]]; then
  ( cd "$bundle"; check_sums SHA256SUMS )
  BACKEND_IMAGE="$(load_image "$bundle/images/linkerx-backend.tar")"
  NGINX_IMAGE="$(load_image "$bundle/images/linkerx-frontend.tar")"
else
  BACKEND_IMAGE="${BACKEND_IMAGE:-azzmb/linkerx-backend:${IMAGE_TAG:-latest}}"
  NGINX_IMAGE="${FRONTEND_IMAGE:-azzmb/linkerx-frontend:${IMAGE_TAG:-latest}}"
  docker pull "$BACKEND_IMAGE"
  docker pull "$NGINX_IMAGE"
fi

# The backend can supply this public certificate to new nodes on self-signed panels.
stage_panel_certificate() {
  local cert="$INSTALL_DIR/config/nginx/certs/tls.crt" dest="$INSTALL_DIR/data/certs/panel-download.pem" identity subject issuer
  [[ -f "$cert" ]] || return 0
  identity="$(openssl x509 -in "$cert" -noout -subject -issuer -nameopt RFC2253)" || return 1
  subject="${identity%%$'\n'*}"
  issuer="${identity##*$'\n'}"
  if [[ "${subject#subject=}" == "${issuer#issuer=}" ]]; then
    mkdir -p "$INSTALL_DIR/data/certs"
    install -m 644 "$cert" "$dest"
  elif [[ -f "$dest" ]]; then
    rm -f -- "$dest"
  fi
}

ensure_nginx_backup_limits() {
  local conf="$INSTALL_DIR/config/nginx.conf"
  [[ -f "$conf" ]] || return 0
  if ! grep -q 'client_max_body_size' "$conf"; then
    local tmp
    tmp="$(mktemp "$INSTALL_DIR/config/nginx.conf.XXXXXX")"
    if awk '
      /^[[:space:]]*location[[:space:]]+\/api\/[[:space:]]*\{/ && !done {
        print
        print "      client_max_body_size 512m;"
        print "      proxy_read_timeout 300s;"
        print "      proxy_send_timeout 300s;"
        done = 1
        next
      }
      { print }
    ' "$conf" > "$tmp"; then
      chmod 644 "$tmp" || true
      mv -f -- "$tmp" "$conf"
    else
      rm -f -- "$tmp"
    fi
  fi
  if ! grep -q '/api/downloads/agent/' "$conf"; then
    local tmp2
    tmp2="$(mktemp "$INSTALL_DIR/config/nginx.conf.XXXXXX")"
    if awk '
      /^[[:space:]]*location[[:space:]]+\/api\/[[:space:]]*\{/ && !done {
        print "    location ^~ /api/downloads/agent/ {"
        print "      proxy_http_version 1.1;"
        print "      proxy_set_header Connection \"\";"
        print "      proxy_buffering off;"
        print "      proxy_max_temp_file_size 0;"
        print "      proxy_read_timeout 600s;"
        print "      proxy_send_timeout 600s;"
        print "      proxy_pass http://backend:8000;"
        print "      proxy_set_header Host $http_host;"
        print "      proxy_set_header X-Real-IP $remote_addr;"
      print "      proxy_set_header X-Forwarded-Proto $scheme;"
      print "      proxy_set_header X-Forwarded-For $remote_addr;"
      print "      add_header X-Accel-Buffering \"no\" always;"
      print "    }"
      print ""
      done = 1
    }
    { print }
  ' "$conf" > "$tmp2"; then
      chmod 644 "$tmp2" || true
      mv -f -- "$tmp2" "$conf"
    else
      rm -f -- "$tmp2"
    fi
  fi
  if ! grep -q 'zone=panel_auth_limit' "$conf"; then
    local tmp3
    tmp3="$(mktemp "$INSTALL_DIR/config/nginx.conf.XXXXXX")"
    if awk '
      /^[[:space:]]*http[[:space:]]*\{/ && !done {
        print
        print "  limit_req_zone $binary_remote_addr zone=panel_auth_limit:10m rate=12r/m;"
        done = 1
        next
      }
      { print }
    ' "$conf" > "$tmp3"; then
      chmod 644 "$tmp3" || true
      mv -f -- "$tmp3" "$conf"
    else
      rm -f -- "$tmp3"
    fi
  fi
  if ! grep -Eq 'location[[:space:]]+=[[:space:]]+/api/user/login[[:space:]]*\{' "$conf"; then
    local tmp4
    tmp4="$(mktemp "$INSTALL_DIR/config/nginx.conf.XXXXXX")"
    if awk '
      /^[[:space:]]*location[[:space:]]+\/api\/[[:space:]]*\{/ && !done {
        print "    location = /api/user/login {"
        print "      limit_req zone=panel_auth_limit burst=20 nodelay;"
        print "      limit_req_status 429;"
        print "      client_max_body_size 1m;"
        print "      proxy_pass http://backend:8000;"
        print "      proxy_set_header Host $http_host;"
        print "      proxy_set_header X-Real-IP $remote_addr;"
        print "      proxy_set_header X-Forwarded-Proto $scheme;"
        print "      proxy_set_header X-Forwarded-For $remote_addr;"
        print "    }"
        print ""
        done = 1
      }
      { print }
    ' "$conf" > "$tmp4"; then
      chmod 644 "$tmp4" || true
      mv -f -- "$tmp4" "$conf"
    else
      rm -f -- "$tmp4"
    fi
  fi
  if ! grep -Eq 'location[[:space:]]+=[[:space:]]+/api/user/login/mfa[[:space:]]*\{' "$conf"; then
    local tmp5
    tmp5="$(mktemp "$INSTALL_DIR/config/nginx.conf.XXXXXX")"
    if awk '
      /^[[:space:]]*location[[:space:]]+\/api\/[[:space:]]*\{/ && !done {
        print "    location = /api/user/login/mfa {"
        print "      limit_req zone=panel_auth_limit burst=20 nodelay;"
        print "      limit_req_status 429;"
        print "      client_max_body_size 1m;"
        print "      proxy_pass http://backend:8000;"
        print "      proxy_set_header Host $http_host;"
        print "      proxy_set_header X-Real-IP $remote_addr;"
        print "      proxy_set_header X-Forwarded-Proto $scheme;"
        print "      proxy_set_header X-Forwarded-For $remote_addr;"
        print "    }"
        print ""
        done = 1
      }
      { print }
    ' "$conf" > "$tmp5"; then
      chmod 644 "$tmp5" || true
      mv -f -- "$tmp5" "$conf"
    else
      rm -f -- "$tmp5"
    fi
  fi
}

if [[ "$MODE" == upgrade ]]; then
  cd "$INSTALL_DIR"
  INSTALL_DIR="$PWD"
  compose=docker-compose.yml
  frontend_service="$(docker compose config --services | awk '/^(frontend|nginx)$/')"
  [[ "$frontend_service" == nginx || "$frontend_service" == frontend ]] || { echo "无法识别前端服务" >&2; exit 1; }
  candidate="$(mktemp ./docker-compose.upgrade.XXXXXXXX)"
  # Preserve the original permissions, mounts, ports, comments and other services.
  if ! ( cp -p "$compose" "$candidate" &&
    awk -v backend="$BACKEND_IMAGE" -v frontend="$NGINX_IMAGE" -v web="$frontend_service" '
      /^[^[:space:]#]/ { services = ($0 ~ /^services:[[:space:]]*(#.*)?$/); service = "" }
      services && /^  [[:alnum:]_.-]+:/ { service = $1; sub(/:$/, "", service) }
      services && (service == "backend" || service == web) && /^    image:[[:space:]]/ {
        comment = match($0, /[[:space:]]+#/) ? substr($0, RSTART) : ""
        $0 = "    image: " (service == "backend" ? backend : frontend) comment
        seen[service]++
      }
      { print }
      END { if (seen["backend"] != 1 || seen[web] != 1) exit 1 }
    ' "$compose" > "$candidate" &&
    docker compose -f "$candidate" config --quiet &&
    stage_panel_certificate &&
    ensure_nginx_backup_limits ); then
    rm -f -- "$candidate"
    echo "无法更新原 Compose 配置，请检查 backend 和 $frontend_service 的 image 字段。" >&2
    exit 1
  fi
  mv -f -- "$candidate" "$compose"
  docker compose up -d --no-build --no-deps --force-recreate --pull never backend "$frontend_service"
  echo "前后端容器已更新。节点 Agent 可在主机管理中按需升级。"
  exit 0
fi

mkdir -p "${INSTALL_DIR}/config" "${INSTALL_DIR}/data/downloads/agent" "${INSTALL_DIR}/data/certs/monitor-grpc"

if [[ -z "${PUBLIC_BASE_URL}" ]]; then
  HOST_IP="$(detect_host_ip)"
  PUBLIC_BASE_URL="$(prompt_with_default 'PUBLIC_BASE_URL (用于前端访问/agent 下载链接)' "https://${HOST_IP}:${WEB_PORT}")"
fi

if [[ -z "${LINKERX_LIC_LICENSE_ID}" ]]; then
  LINKERX_LIC_LICENSE_ID="$(prompt_with_default 'License ID（可留空，留空则只读）' "")"
fi
if [[ -z "${LINKERX_LIC_ENROLL_TOKEN}" ]]; then
  LINKERX_LIC_ENROLL_TOKEN="$(prompt_with_default 'Enroll Token（可留空）' "")"
fi

DOWNLOAD_SECRET="${DOWNLOAD_SECRET:-$(rand_b64)}"
PASSWORD_PEPPER="${PASSWORD_PEPPER:-$(rand_b64)}"

if command -v openssl >/dev/null 2>&1; then
  CERT_DIR="${INSTALL_DIR}/data/certs/monitor-grpc"
  CA_KEY="${CERT_DIR}/ca.key"
  CA_CRT="${CERT_DIR}/ca.crt"
  SVR_KEY="${CERT_DIR}/server.key"
  SVR_CRT="${CERT_DIR}/server.crt"

  HOST_FOR_CERT="$(host_from_url "${PUBLIC_BASE_URL}")"
  MONITOR_GRPC_CERT_DNS_DEFAULT="localhost"
  MONITOR_GRPC_CERT_IPS_DEFAULT="127.0.0.1"
  if [[ "${HOST_FOR_CERT}" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    MONITOR_GRPC_CERT_IPS_DEFAULT="${HOST_FOR_CERT},127.0.0.1"
  else
    if [[ -n "${HOST_FOR_CERT}" && "${HOST_FOR_CERT}" != "localhost" ]]; then
      MONITOR_GRPC_CERT_DNS_DEFAULT="localhost,${HOST_FOR_CERT}"
    fi
  fi
  MONITOR_GRPC_CERT_DNS="$(prompt_with_default 'gRPC 证书 SAN DNS（逗号分隔）' "${MONITOR_GRPC_CERT_DNS_DEFAULT}")"
  MONITOR_GRPC_CERT_IPS="$(prompt_with_default 'gRPC 证书 SAN IP（逗号分隔）' "${MONITOR_GRPC_CERT_IPS_DEFAULT}")"

  if [[ ! -f "${CA_KEY}" || ! -f "${CA_CRT}" || ! -f "${SVR_KEY}" || ! -f "${SVR_CRT}" ]]; then
    openssl genrsa -out "${CA_KEY}" 2048 >/dev/null 2>&1
    openssl req -x509 -new -nodes -key "${CA_KEY}" -sha256 -days 3650 -subj "/CN=LinkerX Monitor CA" -out "${CA_CRT}" >/dev/null 2>&1
    openssl genrsa -out "${SVR_KEY}" 2048 >/dev/null 2>&1
    TMP_CNF="$(mktemp)"
    CN="linkerx-monitor"
    if [[ -n "${MONITOR_GRPC_CERT_DNS}" ]]; then
      CN="${MONITOR_GRPC_CERT_DNS%%,*}"
    elif [[ -n "${MONITOR_GRPC_CERT_IPS}" ]]; then
      CN="${MONITOR_GRPC_CERT_IPS%%,*}"
    fi
    CN="${CN// /}"
    if [[ -z "${CN}" ]]; then
      CN="linkerx-monitor"
    fi
    cat > "${TMP_CNF}" <<EOF
[req]
distinguished_name=req_distinguished_name
req_extensions=v3_req
prompt=no
[req_distinguished_name]
CN=${CN}
[v3_req]
keyUsage = keyEncipherment, dataEncipherment, digitalSignature
extendedKeyUsage = serverAuth
subjectAltName = @alt_names
[alt_names]
EOF
    dns_i=0
    IFS=',' read -ra dns_arr <<< "${MONITOR_GRPC_CERT_DNS}"
    for d in "${dns_arr[@]}"; do
      dd="${d// /}"
      if [[ -z "${dd}" ]]; then
        continue
      fi
      dns_i=$((dns_i+1))
      echo "DNS.${dns_i} = ${dd}" >> "${TMP_CNF}"
    done
    ip_i=0
    IFS=',' read -ra ip_arr <<< "${MONITOR_GRPC_CERT_IPS}"
    for p in "${ip_arr[@]}"; do
      pp="${p// /}"
      if [[ -z "${pp}" ]]; then
        continue
      fi
      ip_i=$((ip_i+1))
      echo "IP.${ip_i} = ${pp}" >> "${TMP_CNF}"
    done
    openssl req -new -key "${SVR_KEY}" -out "${CERT_DIR}/server.csr" -config "${TMP_CNF}" >/dev/null 2>&1
    openssl x509 -req -in "${CERT_DIR}/server.csr" -CA "${CA_CRT}" -CAkey "${CA_KEY}" -CAcreateserial -out "${SVR_CRT}" -days 3650 -sha256 -extensions v3_req -extfile "${TMP_CNF}" >/dev/null 2>&1
    chmod 600 "${CA_KEY}" "${SVR_KEY}" || true
    rm -f "${CERT_DIR}/server.csr" "${CERT_DIR}/ca.srl" "${TMP_CNF}"
  fi
fi

ARTIFACTS_JSON="[]"


NGINX_CERT_DIR="${INSTALL_DIR}/config/nginx/certs"
NGINX_TLS_CRT="${NGINX_CERT_DIR}/tls.crt"
NGINX_TLS_KEY="${NGINX_CERT_DIR}/tls.key"
mkdir -p "${NGINX_CERT_DIR}"

HOST_IP="$(host_from_url "${PUBLIC_BASE_URL}")"
DEFAULT_DNS="localhost"
DEFAULT_IPS="${HOST_IP},127.0.0.1"
NGINX_TLS_DNS="$(prompt_with_default 'Nginx TLS 证书 SAN DNS（逗号分隔）' "${DEFAULT_DNS}")"
NGINX_TLS_IPS="$(prompt_with_default 'Nginx TLS 证书 SAN IP（逗号分隔）' "${DEFAULT_IPS}")"

if [[ ! -f "${NGINX_TLS_CRT}" || ! -f "${NGINX_TLS_KEY}" ]]; then
  if ! command -v openssl >/dev/null 2>&1; then
    echo "openssl not found; please provide ${NGINX_TLS_CRT} and ${NGINX_TLS_KEY}"
    exit 1
  fi

  CN="${DEFAULT_DNS}"
  if [[ -n "${NGINX_TLS_DNS}" ]]; then
    CN="${NGINX_TLS_DNS%%,*}"
  elif [[ -n "${NGINX_TLS_IPS}" ]]; then
    CN="${NGINX_TLS_IPS%%,*}"
  fi
  CN="${CN// /}"
  if [[ -z "${CN}" ]]; then
    CN="linkerx"
  fi

  TMP_CNF="$(mktemp)"
  cat > "${TMP_CNF}" <<EOF
[req]
distinguished_name=req_distinguished_name
req_extensions=v3_req
prompt=no
[req_distinguished_name]
CN=${CN}
[v3_req]
keyUsage = keyEncipherment, dataEncipherment, digitalSignature
extendedKeyUsage = serverAuth
subjectAltName = @alt_names
[alt_names]
EOF
  dns_i=0
  IFS=',' read -ra dns_arr <<< "${NGINX_TLS_DNS}"
  for d in "${dns_arr[@]}"; do
    dd="${d// /}"
    if [[ -z "${dd}" ]]; then
      continue
    fi
    dns_i=$((dns_i+1))
    echo "DNS.${dns_i} = ${dd}" >> "${TMP_CNF}"
  done
  ip_i=0
  IFS=',' read -ra ip_arr <<< "${NGINX_TLS_IPS}"
  for p in "${ip_arr[@]}"; do
    pp="${p// /}"
    if [[ -z "${pp}" ]]; then
      continue
    fi
    ip_i=$((ip_i+1))
    echo "IP.${ip_i} = ${pp}" >> "${TMP_CNF}"
  done

  openssl req -x509 -newkey rsa:2048 -sha256 -days 3650 -nodes -keyout "${NGINX_TLS_KEY}" -out "${NGINX_TLS_CRT}" -config "${TMP_CNF}" -extensions v3_req >/dev/null 2>&1
  chmod 600 "${NGINX_TLS_KEY}" || true
  rm -f "${TMP_CNF}"
fi

json_escape() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  s="${s//$'\n'/\\n}"
  s="${s//$'\r'/\\r}"
  s="${s//$'\t'/\\t}"
  printf '%s' "$s"
}

cat > "${INSTALL_DIR}/config/linkerx_conf.json" <<EOF
{
  "http_addr": ":8000",
  "monitor_grpc": {
    "addr": ":${GRPC_PORT}",
    "tls_cert_file": "/data/certs/monitor-grpc/server.crt",
    "tls_key_file": "/data/certs/monitor-grpc/server.key",
    "tls_ca_file": "/data/certs/monitor-grpc/ca.crt",
    "cert_out_dir": "/data/certs/monitor-grpc",
    "cert_ips": "$(json_escape "${MONITOR_GRPC_CERT_IPS}")",
    "cert_dns": "$(json_escape "${MONITOR_GRPC_CERT_DNS}")",
    "ca_compat_minutes": 1440,
    "ca_version": 0,
    "ca_rotation_pending_until_unix_millis": 0
  },
  "retention": {
    "raw_retention_days": 7,
    "rollup_retention_days": 30,
    "rollup_bucket": "1m",
    "loop_interval": "10m",
    "vacuum_interval": "24h"
  },
  "agent_update": {
    "base_url": "$(json_escape "${PUBLIC_BASE_URL}")",
    "expires_seconds": 1800,
    "download_path_prefix": "/downloads/agent",
    "download_secret": "$(json_escape "${DOWNLOAD_SECRET}")",
    "release": {
      "artifacts": ${ARTIFACTS_JSON}
    }
  },
  "licensing": {
    "license_id": "$(json_escape "${LINKERX_LIC_LICENSE_ID}")",
    "enroll_token": "$(json_escape "${LINKERX_LIC_ENROLL_TOKEN}")"
  },
  "auth": {
    "password_pepper": "$(json_escape "${PASSWORD_PEPPER}")"
  }
}
EOF
chmod 600 "${INSTALL_DIR}/config/linkerx_conf.json" || true

cat > "${INSTALL_DIR}/config/nginx.conf" <<EOF
events {}

http {
  include /etc/nginx/mime.types;
  default_type application/octet-stream;
  charset utf-8;
  server_tokens off;
  limit_req_zone \$binary_remote_addr zone=panel_auth_limit:10m rate=12r/m;
  map \$http_upgrade \$connection_upgrade {
    default upgrade;
    '' close;
  }

  server {
    listen 443 ssl;
    http2 on;
    server_name _;
    root /usr/share/nginx/html;
    index index.html;
    absolute_redirect off;

    ssl_certificate /etc/nginx/certs/tls.crt;
    ssl_certificate_key /etc/nginx/certs/tls.key;
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_prefer_server_ciphers on;
    ssl_session_timeout 1d;
    ssl_session_cache shared:SSL:10m;
    ssl_session_tickets off;

    add_header Strict-Transport-Security "max-age=31536000; includeSubDomains" always;
    add_header X-Content-Type-Options "nosniff" always;
    add_header X-Frame-Options "DENY" always;
    add_header Referrer-Policy "strict-origin-when-cross-origin" always;

    client_max_body_size 4m;

    location /_next/ {
      try_files \$uri =404;
    }

    location ^~ /api/downloads/agent/ {
      proxy_http_version 1.1;
      proxy_set_header Connection "";
      proxy_buffering off;
      proxy_max_temp_file_size 0;
      proxy_read_timeout 600s;
      proxy_send_timeout 600s;
      proxy_pass http://backend:8000;
      proxy_set_header Host \$http_host;
      proxy_set_header X-Real-IP \$remote_addr;
      proxy_set_header X-Forwarded-Proto \$scheme;
      proxy_set_header X-Forwarded-For \$remote_addr;
      add_header X-Accel-Buffering "no" always;
    }

    location = /api/system/backup/inspect-file {
      client_max_body_size 512m;
      proxy_read_timeout 300s;
      proxy_send_timeout 300s;
      proxy_pass http://backend:8000;
      proxy_set_header Host \$http_host;
      proxy_set_header X-Real-IP \$remote_addr;
      proxy_set_header X-Forwarded-Proto \$scheme;
      proxy_set_header X-Forwarded-For \$remote_addr;
    }

    location = /api/user/login {
      limit_req zone=panel_auth_limit burst=20 nodelay;
      limit_req_status 429;
      client_max_body_size 1m;
      proxy_pass http://backend:8000;
      proxy_set_header Host \$http_host;
      proxy_set_header X-Real-IP \$remote_addr;
      proxy_set_header X-Forwarded-Proto \$scheme;
      proxy_set_header X-Forwarded-For \$remote_addr;
    }

    location = /api/user/login/mfa {
      limit_req zone=panel_auth_limit burst=20 nodelay;
      limit_req_status 429;
      client_max_body_size 1m;
      proxy_pass http://backend:8000;
      proxy_set_header Host \$http_host;
      proxy_set_header X-Real-IP \$remote_addr;
      proxy_set_header X-Forwarded-Proto \$scheme;
      proxy_set_header X-Forwarded-For \$remote_addr;
    }

    location /api/ {
      client_max_body_size 4m;
      proxy_read_timeout 300s;
      proxy_send_timeout 300s;
      proxy_pass http://backend:8000;
      proxy_set_header Host \$http_host;
      proxy_set_header X-Real-IP \$remote_addr;
      proxy_set_header X-Forwarded-Proto \$scheme;
      proxy_set_header X-Forwarded-For \$remote_addr;
    }

    location /downloads/agent/ {
      secure_link \$arg_md5,\$arg_exp;
      secure_link_md5 "\$secure_link_expires\${uri}${DOWNLOAD_SECRET}";
      if (\$secure_link = "") { return 403; }
      if (\$secure_link = "0") { return 410; }
      alias /srv/downloads/agent/;
      add_header Content-Disposition "attachment";
    }

    location = / {
      return 302 /dashboard/user;
    }

    location ^~ /server/monitor/ {
      try_files /server/monitor/[id].html =404;
    }

    location ^~ /user/group/ {
      try_files /user/group/[id].html =404;
    }

    location / {
      try_files \$uri \$uri.html \$uri/ /index.html;
    }
  }
}
EOF

if [[ -f "${INSTALL_DIR}/docker-compose.yml" ]]; then
  ( cd "${INSTALL_DIR}" && docker compose down >/dev/null 2>&1 || true )
fi

cat > "${INSTALL_DIR}/docker-compose.yml" <<EOF
name: linkerx

services:
  backend:
    image: ${BACKEND_IMAGE}
    working_dir: /data
    command: ["-c", "/etc/linkerx/linkerx_conf.json"]
    volumes:
      - ./data:/data
      - ./config/linkerx_conf.json:/etc/linkerx/linkerx_conf.json
    ports:
      - "${GRPC_PORT}:${GRPC_PORT}"
    security_opt:
      - no-new-privileges:true
    cap_drop:
      - ALL
    restart: unless-stopped

  nginx:
    image: ${NGINX_IMAGE}
    depends_on:
      - backend
    volumes:
      - ./config/nginx.conf:/etc/nginx/nginx.conf:ro
      - ./config/nginx/certs:/etc/nginx/certs:ro
      - ./data/downloads/agent:/srv/downloads/agent:ro
    ports:
      - "${WEB_PORT}:443"
    command: ["nginx","-g","daemon off;"]
    security_opt:
      - no-new-privileges:true
    restart: unless-stopped
EOF

ADMIN_USERNAME="admin"
ADMIN_PASSWORD="$(gen_admin_password)"

stage_panel_certificate
cd "${INSTALL_DIR}"
INSTALL_DIR="$PWD"
INIT_ENV_FILE="$(mktemp)"
chmod 600 "${INIT_ENV_FILE}"
printf 'LINKERX_INIT_ADMIN_PASSWORD=%s\n' "${ADMIN_PASSWORD}" > "${INIT_ENV_FILE}"
docker run --rm --network none -w /data \
  -v "${INSTALL_DIR}/data:/data" \
  -v "${INSTALL_DIR}/config/linkerx_conf.json:/etc/linkerx/linkerx_conf.json:ro" \
  --env-file "${INIT_ENV_FILE}" \
  "${BACKEND_IMAGE}" init-admin -c /etc/linkerx/linkerx_conf.json
rm -f -- "${INIT_ENV_FILE}"
docker compose up -d --force-recreate --pull never

echo "ok"
echo "ui: ${PUBLIC_BASE_URL}"
echo "grpc: $(host_from_url "${PUBLIC_BASE_URL}"):${GRPC_PORT}"
echo "username: ${ADMIN_USERNAME}"
echo "password: ${ADMIN_PASSWORD}"
