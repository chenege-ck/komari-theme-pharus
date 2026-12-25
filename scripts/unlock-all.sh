#!/usr/bin/env bash
# 一条命令全搞定：面板后端 + 本机节点解锁探测。
#
# 在 Komari 面板服务器上 root 跑一次：
#   bash unlock-all.sh          # 节点名默认「德国」
#   bash unlock-all.sh 节点名    # 本机节点叫别的名字时传参
#
# 它做四件事，全部自动，不用密钥、不用抄令牌：
#   1. 建 /root/komari/unlock/，生成令牌（只存在服务器上）
#   2. 装解锁结果接收服务（systemd，127.0.0.1:25775，令牌校验）
#   3. 改 Caddy：/unlock/* 静态文件 + /unlock-upload 转发，其余照旧
#      转发 Komari（改前备份，校验不过自动还原）
#   4. 用 ip-quality 探测本机流媒体/AI 解锁一次，结果直接写好，
#      刷新面板就能在卡片里看到「流媒体与 AI 解锁」标签
#
# 以后加新节点，在那台节点服务器上只跑一条（不用填令牌）：
#   curl -fsSL https://tz.393227705.xyz:2096/unlock/unlock.sh | sudo bash -s -- 节点名
# 注意：令牌写在 unlock.sh 里，脚本谁都能下载，等于令牌公开；
# 别人最多伪造解锁显示，动不了服务器。介意的话改回手动填令牌版。
set -euo pipefail

NODE="${1:-德国}"
PANEL_ADDR="${PANEL_ADDR:-tz.393227705.xyz:2096}"
KOMARI_PORT="${KOMARI_PORT:-25774}"
UPLOAD_PORT="${UPLOAD_PORT:-25775}"
UNLOCK_DIR="/root/komari/unlock"
TOKEN_FILE="/root/komari/.unlock-token"

START_TS=$(date +%s)
elapsed() { echo $(( $(date +%s) - START_TS )); }
step() { echo; echo "【$1】$2（已用时 $(elapsed) 秒）"; }
# 长时间步骤每 5 秒报一次进度，避免用户以为卡死。
run_heartbeat() {
  local desc="$1"; shift
  "$@" &
  local pid=$!
  while kill -0 "$pid" 2>/dev/null; do
    sleep 5
    if kill -0 "$pid" 2>/dev/null; then
      echo "  …${desc}进行中，已用时 $(elapsed) 秒，请稍等，不要关闭终端"
    fi
  done
  wait "$pid"
}

[[ $EUID -eq 0 ]] || { echo "请用 root 运行" >&2; exit 1; }
command -v python3 >/dev/null || { echo "需要 python3" >&2; exit 1; }
# Caddy 两种装法都支持：宿主机命令，或名为 caddy 的 Docker 容器。
CADDY_MODE=""
if command -v caddy >/dev/null; then
  CADDY_MODE="host"
elif command -v docker >/dev/null && docker ps --format '{{.Names}}' | grep -qx caddy; then
  CADDY_MODE="docker"
else
  echo "找不到 caddy（宿主机命令和名为 caddy 的 Docker 容器都没有）" >&2
  exit 1
fi

echo "开始安装解锁后端并探测本机节点「$NODE」，预计总时长约 1-3 分钟"
echo "（主要花在最后的解锁探测，缺依赖时装包会再多几十秒）"
step "第 1 步/共 4 步" "准备目录和令牌"
mkdir -p "$UNLOCK_DIR"
chmod 755 "$UNLOCK_DIR"
if [[ -s "$TOKEN_FILE" ]]; then
  echo "令牌已存在，沿用旧的"
else
  if command -v openssl >/dev/null; then
    openssl rand -hex 16 >"$TOKEN_FILE"
  else
    head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n' >"$TOKEN_FILE"
    echo >>"$TOKEN_FILE"
  fi
  chmod 600 "$TOKEN_FILE"
  echo "已生成令牌（只存在服务器上，不用你记）"
fi
TOKEN="$(cat "$TOKEN_FILE")"

step "第 2 步/共 4 步" "安装解锁结果接收服务"
cat >/usr/local/bin/komari-unlock-upload <<'EOF_UPLOAD_PY'
#!/usr/bin/env python3
"""Komari pharus 主题的解锁结果接收服务（跑在面板服务器上）。

节点安装时 scripts/unlock.sh 探测一次流媒体/AI 解锁，把结果 JSON
POST 到面板的 /unlock-upload（带 X-Token 令牌），本服务校验令牌后
写成 /root/komari/unlock/<节点名>.json；主题同源拉取
/unlock/<节点名>.json 和 /unlock/unlock.sh 时，也由本服务直接发文件，
Caddy 只需把 /unlock/* 和 /unlock-upload 都转发过来，
不用给 Caddy（尤其是容器版）挂静态目录。

只监听 127.0.0.1，对外入口只有 Caddy 转发。
令牌在 /root/komari/.unlock-token（不在 web 目录里，访客拿不到）。
"""
import hmac
import json
import os
import re
import sys
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HOST = os.environ.get("UNLOCK_HOST", "127.0.0.1")
PORT = int(os.environ.get("UNLOCK_PORT", "25775"))
UNLOCK_DIR = os.environ.get("UNLOCK_DIR", "/root/komari/unlock")
TOKEN_FILE = os.environ.get("UNLOCK_TOKEN_FILE", "/root/komari/.unlock-token")
MAX_BODY = 256 * 1024
BAD_NAME = re.compile(r"[/\\\x00-\x1f]|\.\.")


def read_token():
    try:
        with open(TOKEN_FILE, "r", encoding="utf-8") as f:
            return f.read().strip()
    except OSError:
        return ""


class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        sys.stderr.write("%s - %s\n" % (self.address_string(), fmt % args))

    def reply(self, code, obj):
        body = json.dumps(obj, ensure_ascii=False).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        # 只发 unlock 目录里的 .json 和 unlock.sh，别的路径一律 404。
        path = urllib.parse.urlparse(self.path).path
        if not path.startswith("/unlock/"):
            self.reply(404, {"ok": False, "error": "not found"})
            return
        name = urllib.parse.unquote(path[len("/unlock/"):])
        if (
            not name
            or len(name) > 80
            or BAD_NAME.search(name)
            or not (name.endswith(".json") or name == "unlock.sh")
        ):
            self.reply(404, {"ok": False, "error": "not found"})
            return
        full = os.path.join(UNLOCK_DIR, name)
        try:
            with open(full, "rb") as f:
                body = f.read()
        except OSError:
            self.reply(404, {"ok": False, "error": "not found"})
            return
        ctype = (
            "application/json; charset=utf-8"
            if name.endswith(".json")
            else "text/x-shellscript; charset=utf-8"
        )
        self.send_response(200)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-cache")
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        token = read_token()
        given = self.headers.get("X-Token", "")
        if not token or not hmac.compare_digest(given, token):
            self.reply(403, {"ok": False, "error": "bad token"})
            return
        try:
            length = int(self.headers.get("Content-Length") or 0)
        except ValueError:
            length = 0
        if length <= 0 or length > MAX_BODY:
            self.reply(413, {"ok": False, "error": "bad size"})
            return
        try:
            payload = json.loads(self.rfile.read(length).decode("utf-8"))
            node = payload["node"]
            data = payload["data"]
        except Exception:
            self.reply(400, {"ok": False, "error": "bad json"})
            return
        if (
            not isinstance(node, str)
            or not (1 <= len(node) <= 64)
            or BAD_NAME.search(node)
            or not isinstance(data, dict)
            or not isinstance(data.get("unlock"), dict)
        ):
            self.reply(400, {"ok": False, "error": "bad node or data"})
            return
        os.makedirs(UNLOCK_DIR, exist_ok=True)
        path = os.path.join(UNLOCK_DIR, node + ".json")
        tmp = path + ".tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(data, f, ensure_ascii=False)
        os.replace(tmp, path)
        sys.stderr.write("unlock saved: %s\n" % path)
        self.reply(200, {"ok": True, "node": node})


if __name__ == "__main__":
    server = ThreadingHTTPServer((HOST, PORT), Handler)
    sys.stderr.write("komari-unlock-upload listening on %s:%d\n" % (HOST, PORT))
    server.serve_forever()
EOF_UPLOAD_PY
chmod +x /usr/local/bin/komari-unlock-upload
cat >/etc/systemd/system/komari-unlock-upload.service <<EOF
[Unit]
Description=Komari pharus unlock result receiver
After=network.target

[Service]
ExecStart=/usr/bin/python3 /usr/local/bin/komari-unlock-upload
Environment=UNLOCK_PORT=$UPLOAD_PORT
Restart=always
RestartSec=3
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ReadWritePaths=$UNLOCK_DIR

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable --now komari-unlock-upload
sleep 1
systemctl is-active --quiet komari-unlock-upload || {
  echo "接收服务没起来，看日志: journalctl -u komari-unlock-upload -n 20" >&2
  exit 1
}
echo "接收服务运行中"

# 节点脚本放进 /unlock/ 供以后下载，令牌预先写进去，不用抄。
cat >"$UNLOCK_DIR/unlock.sh" <<'EOF_UNLOCK_SH'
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
# 全程中文进度显示：每步报已用时，长步骤每 5 秒报一次进行中。
set -euo pipefail

NODE="${1:-}"
TOKEN="${2:-__UNLOCK_TOKEN__}"
PANEL="${UNLOCK_PANEL:-https://tz.393227705.xyz:2096}"

if [[ -z "$NODE" || -z "$TOKEN" ]]; then
  echo "用法: bash unlock.sh <节点名> <令牌>" >&2
  echo "节点名要和 Komari 面板里显示的名字一模一样" >&2
  exit 1
fi

START_TS=$(date +%s)
elapsed() { echo $(( $(date +%s) - START_TS )); }
step() { echo; echo "【$1】$2（已用时 $(elapsed) 秒）"; }
# 长时间步骤每 5 秒报一次进度，避免用户以为卡死。
run_heartbeat() {
  local desc="$1"; shift
  "$@" &
  local pid=$!
  while kill -0 "$pid" 2>/dev/null; do
    sleep 5
    if kill -0 "$pid" 2>/dev/null; then
      echo "  …${desc}进行中，已用时 $(elapsed) 秒，请稍等，不要关闭终端"
    fi
  done
  wait "$pid"
}

echo "开始探测节点「$NODE」的流媒体与 AI 解锁，预计总时长约 1-3 分钟"
echo "（主要花在探测本身，缺依赖时装包会再多几十秒）"

# 依赖：curl + jq 必需；dig / openssl 可选（解锁方式判定用），装不上也不挡。
ensure_pkg() {
  local cmd="$1" apt_pkg="$2" apk_pkg="$3"
  command -v "$cmd" >/dev/null 2>&1 && return 0
  echo "缺少依赖 $cmd，正在安装..."
  if command -v apt-get >/dev/null 2>&1; then
    run_heartbeat "安装 $cmd" bash -c "apt-get update -qq && apt-get install -y -qq $apt_pkg"
  elif command -v apk >/dev/null 2>&1; then
    run_heartbeat "安装 $cmd" apk add --no-cache "$apk_pkg"
  elif command -v dnf >/dev/null 2>&1; then
    run_heartbeat "安装 $cmd" dnf install -y -q "$apt_pkg"
  elif command -v yum >/dev/null 2>&1; then
    run_heartbeat "安装 $cmd" yum install -y -q "$apt_pkg"
  else
    echo "找不到包管理器，请手动安装 $cmd 后重跑" >&2
    return 1
  fi
}
step "第 1 步/共 4 步" "检查依赖（curl、jq、dig、openssl）"
ensure_pkg curl curl curl
ensure_pkg jq jq jq
ensure_pkg dig dnsutils bind-tools || true
ensure_pkg openssl openssl openssl || true
echo "依赖就绪（已用时 $(elapsed) 秒）"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

step "第 2 步/共 4 步" "下载探测脚本 ip-quality"
curl -fsSL https://raw.githubusercontent.com/Stance-git/ip-quality/main/ip.sh -o "$TMP/ip.sh"
echo "下载完成（已用时 $(elapsed) 秒）"

step "第 3 步/共 4 步" "探测流媒体与 AI 解锁（这步最久，约 1-3 分钟）"
# -4 只测 IPv4；-I 不生成/上传报告图；-S 跳过邮局检测；-j 输出 JSON；-y 自动装缺失依赖
probe_node() {
  if command -v timeout >/dev/null 2>&1; then
    timeout 900 bash "$TMP/ip.sh" -4 -I -S -j -y >"$TMP/report.json"
  else
    bash "$TMP/ip.sh" -4 -I -S -j -y >"$TMP/report.json"
  fi
}
run_heartbeat "解锁探测" probe_node
echo "探测完成（已用时 $(elapsed) 秒）"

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

step "第 4 步/共 4 步" "上传结果到面板（节点：$NODE）"
jq -cn --arg node "$NODE" --slurpfile data "$TMP/unlock.json" \
  '{node: $node, data: $data[0]}' >"$TMP/payload.json"
curl -fsSL -X POST "$PANEL/unlock-upload" \
  -H "Content-Type: application/json" \
  -H "X-Token: $TOKEN" \
  --data-binary @"$TMP/payload.json"
echo

echo
echo "全部完成，总用时 $(elapsed) 秒。解锁结果："
jq -r '
  .unlock
  | (.global // {}), (.ai // {}), (.regional // {})
  | to_entries[]
  | "  \(.key): \(.value.status)\(if .value.region then " (\(.value.region))" else "" end)"
' "$TMP/unlock.json"
echo "刷新面板，$NODE 卡片里会出现「流媒体与 AI 解锁」。"
EOF_UNLOCK_SH
sed -i "s/__UNLOCK_TOKEN__/$TOKEN/" "$UNLOCK_DIR/unlock.sh"
chmod 644 "$UNLOCK_DIR/unlock.sh"

step "第 3 步/共 4 步" "配置 Caddy 转发"
CADDYFILE=""
for f in /etc/caddy/Caddyfile /usr/local/etc/caddy/Caddyfile /root/caddy/Caddyfile; do
  [[ -f "$f" ]] && CADDYFILE="$f" && break
done
if [[ -z "$CADDYFILE" && "$CADDY_MODE" == "docker" ]]; then
  # 从容器挂载里找宿主机上的 Caddyfile 路径
  CADDYFILE="$(docker inspect caddy --format '{{json .Mounts}}' | python3 -c '
import json, sys
for m in json.load(sys.stdin):
    if m.get("Destination") == "/etc/caddy/Caddyfile":
        print(m.get("Source", ""))
        break
')"
fi
[[ -n "$CADDYFILE" && -f "$CADDYFILE" ]] || { echo "找不到 Caddyfile" >&2; exit 1; }
echo "Caddy 模式：$CADDY_MODE，配置文件：$CADDYFILE"
caddy_validate() {
  if [[ "$CADDY_MODE" == "docker" ]]; then
    docker exec caddy caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile >/dev/null 2>&1
  else
    caddy validate --config "$CADDYFILE" >/dev/null 2>&1
  fi
}
caddy_reload() {
  if [[ "$CADDY_MODE" == "docker" ]]; then
    docker exec caddy caddy reload --config /etc/caddy/Caddyfile --adapter caddyfile 2>/dev/null || docker restart caddy >/dev/null
  else
    systemctl reload caddy 2>/dev/null || systemctl restart caddy
  fi
}
if grep -q "/unlock" "$CADDYFILE"; then
  echo "Caddy 已经有 /unlock 配置，跳过"
else
  SITES="$(grep -E '^[A-Za-z0-9*].*\{' "$CADDYFILE" | grep -v '^[[:space:]]*#' || true)"
  if [[ "$(echo "$SITES" | grep -c .)" -ne 1 ]] || ! echo "$SITES" | grep -qF "$PANEL_ADDR"; then
    echo "Caddyfile 不是预期的单站点配置，为安全起见不自动改。当前内容：" >&2
    cat "$CADDYFILE" >&2
    exit 1
  fi
  BACKUP="$CADDYFILE.bak-$(date +%Y%m%d-%H%M%S)"
  cp "$CADDYFILE" "$BACKUP"
  echo "已备份: $BACKUP"
  cat >"$CADDYFILE" <<EOF
$PANEL_ADDR {
    handle /unlock/* {
        reverse_proxy 127.0.0.1:$UPLOAD_PORT
    }
    handle /unlock-upload {
        reverse_proxy 127.0.0.1:$UPLOAD_PORT
    }
    handle {
        reverse_proxy 127.0.0.1:$KOMARI_PORT
    }
}
EOF
  if ! caddy_validate; then
    echo "新 Caddy 配置校验失败，已还原备份" >&2
    cp "$BACKUP" "$CADDYFILE"
    exit 1
  fi
  caddy_reload
  sleep 1
  echo "Caddy 已更新"
fi

step "第 4 步/共 4 步" "探测本机解锁（节点：$NODE，这步最久，约 1-3 分钟）"
# 本机就是面板服务器，结果直接写文件，不走上传。
ensure_pkg() {
  local cmd="$1" apt_pkg="$2" apk_pkg="$3"
  command -v "$cmd" >/dev/null 2>&1 && return 0
  echo "缺少依赖 $cmd，正在安装..."
  if command -v apt-get >/dev/null 2>&1; then
    run_heartbeat "安装 $cmd" bash -c "apt-get update -qq && apt-get install -y -qq $apt_pkg"
  elif command -v apk >/dev/null 2>&1; then
    run_heartbeat "安装 $cmd" apk add --no-cache "$apk_pkg"
  elif command -v dnf >/dev/null 2>&1; then
    run_heartbeat "安装 $cmd" dnf install -y -q "$apt_pkg"
  elif command -v yum >/dev/null 2>&1; then
    run_heartbeat "安装 $cmd" yum install -y -q "$apt_pkg"
  else
    echo "找不到包管理器，请手动安装 $cmd 后重跑" >&2
    return 1
  fi
}
echo "检查依赖（curl、jq、dig、openssl）..."
ensure_pkg curl curl curl
ensure_pkg jq jq jq
ensure_pkg dig dnsutils bind-tools || true
ensure_pkg openssl openssl openssl || true
echo "依赖就绪（已用时 $(elapsed) 秒），下载探测脚本 ip-quality..."
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
curl -fsSL https://raw.githubusercontent.com/Stance-git/ip-quality/main/ip.sh -o "$TMP/ip.sh"
echo "下载完成，开始探测（已用时 $(elapsed) 秒）..."
probe_local() {
  if command -v timeout >/dev/null 2>&1; then
    timeout 900 bash "$TMP/ip.sh" -4 -I -S -j -y >"$TMP/report.json"
  else
    bash "$TMP/ip.sh" -4 -I -S -j -y >"$TMP/report.json"
  fi
}
run_heartbeat "解锁探测" probe_local
echo "探测完成（已用时 $(elapsed) 秒）"
jq -e '
  (if type == "array" then .[0] else . end) as $r
  | {
      time: (now | todate),
      countryCode: $r.basic.countryCode,
      isNative: $r.basic.isNative,
      ownership: $r.basic.ownership,
      unlock: $r.unlock
    }
' "$TMP/report.json" >"$UNLOCK_DIR/$NODE.json"
chmod 644 "$UNLOCK_DIR/$NODE.json"

echo
echo "全部完成，总用时 $(elapsed) 秒。$NODE 解锁结果："
jq -r '
  .unlock
  | (.global // {}), (.ai // {}), (.regional // {})
  | to_entries[]
  | "  \(.key): \(.value.status)\(if .value.region then " (\(.value.region))" else "" end)"
' "$UNLOCK_DIR/$NODE.json"
echo
PANEL_URL="https://$PANEL_ADDR"
echo "自检：面板 $(curl -sk -o /dev/null -w '%{http_code}' "$PANEL_URL/")，解锁数据 $(curl -sk -o /dev/null -w '%{http_code}' "$PANEL_URL/unlock/$NODE.json")（都应为 200）"
echo "刷新面板，$NODE 卡片里就有「流媒体与 AI 解锁」了（节点还没加的话，加好且名字叫 $NODE 就会显示）。"
echo "以后加新节点，在那台机器上只跑一条（不用令牌）："
echo "curl -fsSL $PANEL_URL/unlock/unlock.sh | sudo bash -s -- 节点名"
