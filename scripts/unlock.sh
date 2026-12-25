#!/usr/bin/env bash
# 节点安装时跑一次：探测流媒体 / AI 解锁，结果传到 Komari 面板服务器，
# pharus 主题从面板的 /unlock/<节点名>.json 拉取显示。
# 不定时重复探测；解锁状态变了，重跑这一条命令更新即可。
#
# 用法（在节点服务器上执行）：
#   curl -fsSL https://tz.393227705.xyz:2096/unlock/unlock.sh | sudo bash -s -- <节点名> <令牌>
# 节点名要和 Komari 面板里显示的名字一模一样（例如：德国）。
# 面板地址可用环境变量 UNLOCK_PANEL 覆盖。
#
# 探测用的是 ip-quality 脚本：https://github.com/Stance-git/ip-quality
# 只取它 JSON 输出里的解锁部分上传，不含节点 IP。
set -euo pipefail

NODE="${1:-}"
TOKEN="${2:-}"
PANEL="${UNLOCK_PANEL:-https://tz.393227705.xyz:2096}"

if [[ -z "$NODE" || -z "$TOKEN" ]]; then
  echo "用法: bash unlock.sh <节点名> <令牌>" >&2
  echo "节点名要和 Komari 面板里显示的名字一模一样" >&2
  exit 1
fi

# 依赖：curl + jq 必需；dig / openssl 可选（解锁方式判定用），装不上也不挡。
ensure_pkg() {
  local cmd="$1" apt_pkg="$2" apk_pkg="$3"
  command -v "$cmd" >/dev/null 2>&1 && return 0
  echo "安装依赖 $cmd ..."
  if command -v apt-get >/dev/null 2>&1; then
    apt-get update -qq && apt-get install -y -qq "$apt_pkg"
  elif command -v apk >/dev/null 2>&1; then
    apk add --no-cache "$apk_pkg"
  elif command -v dnf >/dev/null 2>&1; then
    dnf install -y -q "$apt_pkg"
  elif command -v yum >/dev/null 2>&1; then
    yum install -y -q "$apt_pkg"
  else
    echo "找不到包管理器，请手动安装 $cmd 后重跑" >&2
    return 1
  fi
}
ensure_pkg curl curl curl
ensure_pkg jq jq jq
ensure_pkg dig dnsutils bind-tools || true
ensure_pkg openssl openssl openssl || true

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

echo "下载探测脚本 ip-quality ..."
curl -fsSL https://raw.githubusercontent.com/Stance-git/ip-quality/main/ip.sh -o "$TMP/ip.sh"

echo "探测中（流媒体 + AI，约 1-3 分钟）..."
# -4 只测 IPv4；-I 不生成/上传报告图；-S 跳过邮局检测；-j 输出 JSON；-y 自动装缺失依赖
if command -v timeout >/dev/null 2>&1; then
  timeout 900 bash "$TMP/ip.sh" -4 -I -S -j -y >"$TMP/report.json"
else
  bash "$TMP/ip.sh" -4 -I -S -j -y >"$TMP/report.json"
fi

# 只取解锁部分 + 探测时间，不上传节点 IP / 风险分等其他信息。
jq -e '
  (if type == "array" then .[0] else . end) as $r
  | {
      time: (now | todate),
      countryCode: $r.basic.countryCode,
      isNative: $r.basic.isNative,
      ownership: $r.basic.ownership,
      unlock: $r.unlock
    }
' "$TMP/report.json" >"$TMP/unlock.json"

echo "上传结果到面板（节点：$NODE）..."
jq -cn --arg node "$NODE" --slurpfile data "$TMP/unlock.json" \
  '{node: $node, data: $data[0]}' >"$TMP/payload.json"
curl -fsSL -X POST "$PANEL/unlock-upload" \
  -H "Content-Type: application/json" \
  -H "X-Token: $TOKEN" \
  --data-binary @"$TMP/payload.json"
echo

echo "完成。解锁结果："
jq -r '
  .unlock
  | (.global // {}), (.ai // {}), (.regional // {})
  | to_entries[]
  | "  \(.key): \(.value.status)\(if .value.region then " (\(.value.region))" else "" end)"
' "$TMP/unlock.json"
echo "刷新面板，$NODE 卡片里会出现「流媒体与 AI 解锁」。"
