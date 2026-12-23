#!/usr/bin/env bash
set -euo pipefail
umask 077

amd_url='' arm_url='' amd_sha='' arm_sha=''
action=install
legacy_config=""
base_download_opts=(--fail --location --retry 2 --proto '=http,https' --proto-redir '=https')
if [[ -t 2 ]]; then
  progress_opts=()
else
  progress_opts=(--silent --show-error)
fi
download_opts=("${base_download_opts[@]}")
install_args=()
while (( $# )); do
  case "$1" in
    --url-amd64) amd_url="${2:?missing amd64 URL}"; shift 2 ;;
    --url-arm64) arm_url="${2:?missing arm64 URL}"; shift 2 ;;
    --sha256-amd64) amd_sha="${2:?missing amd64 digest}"; shift 2 ;;
    --sha256-arm64) arm_sha="${2:?missing arm64 digest}"; shift 2 ;;
    --uninstall-legacy) action=uninstall-legacy; legacy_config="${2:?missing legacy config}"; shift 2 ;;
    --download-ca) download_opts+=(--cacert "${2:?missing download CA}"); shift 2 ;;
    --insecure-download) download_opts+=(--insecure); shift ;;
    --server|--token|--instance|--ca-b64) install_args+=("$1" "${2:?missing install argument}"); shift 2 ;;
    --allow-exec|--insecure-grpc) install_args+=("$1"); shift ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
done
raw_arch="$(uname -m)"
case "$raw_arch" in
  x86_64|amd64) arch_label="linux/amd64"; url="$amd_url"; digest="$amd_sha" ;;
  aarch64|arm64) arch_label="linux/arm64"; url="$arm_url"; digest="$arm_sha" ;;
  *) echo "Unsupported CPU architecture: $raw_arch" >&2; exit 2 ;;
esac
if [[ -z "$url" || ! "$digest" =~ ^[[:xdigit:]]{64}$ ]]; then
  echo 'Missing verified Agent release URL or SHA-256 digest' >&2
  exit 2
fi
echo "==> [1/4] 检测到系统架构: ${arch_label}"
echo "==> [2/4] 正在下载 LinkerX Agent 二进制包 ..."
agent_file="$(mktemp)"
trap 'rm -f -- "$agent_file"' EXIT
dl_stats=""
if ! dl_stats="$(curl "${download_opts[@]}" "${progress_opts[@]}" -w '%{size_download} %{speed_download} %{time_total}' --output "$agent_file" -- "$url")"; then
  echo "==> 切换证书兼容模式重新下载 ..."
  dl_stats="$(curl "${base_download_opts[@]}" "${progress_opts[@]}" --insecure -w '%{size_download} %{speed_download} %{time_total}' --output "$agent_file" -- "$url")"
fi
if [[ -n "$dl_stats" ]]; then
  echo "$dl_stats" | awk '{mb=$1/1048576; spd=$2/1048576; if (spd>=1) printf "==> 下载完成: %.2f MB | 耗时: %.1fs | 平均速度: %.2f MB/s\n", mb, $3, spd; else printf "==> 下载完成: %.2f MB | 耗时: %.1fs | 平均速度: %.1f KB/s\n", mb, $3, $2/1024}'
fi
echo "==> [3/4] 正在校验 SHA-256 完整性 ..."
if command -v sha256sum >/dev/null 2>&1; then
  printf '%s  %s\n' "$digest" "$agent_file" | sha256sum -c - >/dev/null
else
  printf '%s  %s\n' "$digest" "$agent_file" | shasum -a 256 -c - >/dev/null
fi
chmod 700 "$agent_file"
echo "==> [4/4] 校验通过，正在执行 ${action} ..."
if [[ "$action" == uninstall-legacy ]]; then
  "$agent_file" uninstall-legacy -c "$legacy_config"
else
  "$agent_file" install "${install_args[@]}"
fi
