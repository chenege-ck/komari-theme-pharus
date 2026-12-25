#!/usr/bin/env bash
# 一条命令全搞定：面板后端 + 本机节点解锁探测。
# 先判定 Komari 官方几种安装方式（Docker / 一键脚本 systemd / 手动二进制）
# 和反向代理（Caddy 宿主机·容器 / Nginx / OpenResty·1Panel·宝塔 / NPM / 无反代），
# 能自动配的自动配，面板类反代给中文手动步骤，不只针对某一台机器。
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

NODE="${1:-}"
PANEL_ADDR="${PANEL_ADDR:-}"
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

# ===== 安装方式判定（按 Komari 官方几种装法逐个识别，不只针对某一台机器）=====
# Komari 本体：Docker 容器 / 一键脚本 systemd 服务 / 手动二进制
# 反向代理：Caddy 宿主机 / Caddy 容器 / Nginx 宿主机 / OpenResty(1Panel·宝塔)
#           / Nginx Proxy Manager 容器 / 无反代直连端口
KOMARI_MODE="unknown"
PROXY_MODE="none"
CADDY_CONTAINER=""
DOCKER_PS=""
if command -v docker >/dev/null 2>&1; then
  DOCKER_PS="$(docker ps --format '{{.Names}} {{.Image}}' 2>/dev/null || true)"
fi
if echo "$DOCKER_PS" | grep -Eq '(^| )komari( |$)|komari-monitor/komari[: ]'; then
  KOMARI_MODE="docker"
elif command -v systemctl >/dev/null 2>&1 && systemctl list-unit-files komari.service >/dev/null 2>&1 \
     && systemctl list-unit-files komari.service 2>/dev/null | grep -q '^komari\.service'; then
  KOMARI_MODE="systemd"
elif [[ -x /opt/komari/komari ]]; then
  KOMARI_MODE="binary"
elif command -v ss >/dev/null 2>&1 && ss -tln 2>/dev/null | grep -q ":$KOMARI_PORT "; then
  KOMARI_MODE="port"
fi

if command -v caddy >/dev/null 2>&1; then
  PROXY_MODE="caddy-host"
elif echo "$DOCKER_PS" | grep -Eqi '(^| )caddy( |$)|(^| )caddy:'; then
  PROXY_MODE="caddy-docker"
  CADDY_CONTAINER="$(echo "$DOCKER_PS" | grep -Ei '(^| )caddy( |$)|(^| )caddy:' | head -1 | awk '{print $1}')"
elif echo "$DOCKER_PS" | grep -qi 'nginx-proxy-manager'; then
  PROXY_MODE="npm-docker"
elif command -v openresty >/dev/null 2>&1 || [[ -d /opt/1panel ]] || echo "$DOCKER_PS" | grep -qi openresty; then
  PROXY_MODE="openresty"
elif command -v nginx >/dev/null 2>&1; then
  PROXY_MODE="nginx-host"
fi

# 面板地址判定：环境变量 > Caddyfile 站点 > Nginx server_name > 本机端口
find_caddyfile() {
  local f
  for f in /etc/caddy/Caddyfile /usr/local/etc/caddy/Caddyfile /root/caddy/Caddyfile; do
    [[ -f "$f" ]] && { echo "$f"; return; }
  done
  if [[ "$PROXY_MODE" == "caddy-docker" && -n "$CADDY_CONTAINER" ]]; then
    docker inspect "$CADDY_CONTAINER" --format '{{json .Mounts}}' 2>/dev/null | python3 -c '
import json, sys
try:
    for m in json.load(sys.stdin):
        if m.get("Destination") == "/etc/caddy/Caddyfile":
            print(m.get("Source", ""))
            break
except Exception:
    pass
'
  fi
}
CADDYFILE="$(find_caddyfile)"
if [[ -z "$PANEL_ADDR" && -n "$CADDYFILE" && -f "$CADDYFILE" ]]; then
  PANEL_ADDR="$(grep -E '^[A-Za-z0-9*][^#]*\{' "$CADDYFILE" | head -1 | sed -E 's/[[:space:]]*\{.*$//; s/[[:space:]]+$//')"
fi
if [[ -z "$PANEL_ADDR" && "$PROXY_MODE" == "nginx-host" ]]; then
  PANEL_ADDR="$(grep -Rhs -E 'server_name[[:space:]]+[^;]+;' /etc/nginx/conf.d /etc/nginx/sites-enabled 2>/dev/null | head -1 | sed -E 's/.*server_name[[:space:]]+//; s/;.*//; s/[[:space:]]+$//')"
fi

# 节点名判定：参数 > 本机 Komari API 第一个节点 > 默认「德国」
if [[ -z "$NODE" ]]; then
  NODE="$(curl -fsS --max-time 5 "http://127.0.0.1:$KOMARI_PORT/api/nodes" 2>/dev/null | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
    nodes = d.get("data") or []
    print(nodes[0].get("name", "") if nodes else "")
except Exception:
    print("")
' 2>/dev/null || true)"
fi
[[ -n "$NODE" ]] || NODE="德国"

echo "判定结果：Komari 安装方式=$KOMARI_MODE，反向代理=$PROXY_MODE，面板地址=${PANEL_ADDR:-未识别}，本机节点=$NODE"
case "$KOMARI_MODE" in
  docker)  echo "  （Docker 容器版 Komari）" ;;
  systemd) echo "  （官方一键脚本 systemd 版，/opt/komari）" ;;
  binary)  echo "  （手动二进制版，/opt/komari/komari）" ;;
  port)    echo "  （只检测到 $KOMARI_PORT 端口在监听）" ;;
  *)       echo "  警告：没检测到 Komari 本体，继续安装后端；请确认这台是面板服务器" ;;
esac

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
if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
  systemctl daemon-reload
  systemctl enable --now komari-unlock-upload
  sleep 1
  systemctl is-active --quiet komari-unlock-upload || {
    echo "接收服务没起来，看日志: journalctl -u komari-unlock-upload -n 20" >&2
    exit 1
  }
else
  echo "没有 systemd，接收服务用 nohup 后台运行（重启后需手动再跑本脚本）"
  pkill -f komari-unlock-upload 2>/dev/null || true
  UNLOCK_PORT="$UPLOAD_PORT" nohup python3 /usr/local/bin/komari-unlock-upload >/var/log/komari-unlock-upload.log 2>&1 &
  sleep 1
fi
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
# 自动清理：以文件方式运行时删掉自己；管道运行本来就不留文件。
# 面板上供下载的那份（/root/komari/unlock/unlock.sh）不删。
if [[ -f "$0" && "$0" == *unlock.sh && "$0" != /root/komari/unlock/* ]]; then
  rm -f -- "$0" && echo "已自动删除探测脚本 $0"
fi
echo "刷新面板，$NODE 卡片里会出现「流媒体与 AI 解锁」。"
EOF_UNLOCK_SH
sed -i "s/__UNLOCK_TOKEN__/$TOKEN/" "$UNLOCK_DIR/unlock.sh"
if [[ -n "$PANEL_ADDR" ]]; then
  sed -i "s|https://tz.393227705.xyz:2096|https://$PANEL_ADDR|" "$UNLOCK_DIR/unlock.sh"
fi
chmod 644 "$UNLOCK_DIR/unlock.sh"

step "第 3 步/共 4 步" "配置反向代理（$PROXY_MODE）"
manual_proxy_hint() {
  echo "这种反代本脚本不自动改配置，请手动加两条转发（加完刷新面板即可）："
  echo "  Nginx / OpenResty / 1Panel / 宝塔，在面板站点的反代配置里加："
  echo "    location /unlock/ { proxy_pass http://127.0.0.1:$UPLOAD_PORT; }"
  echo "    location /unlock-upload { proxy_pass http://127.0.0.1:$UPLOAD_PORT; }"
  echo "  Caddy，在面板站点块里加："
  echo "    handle /unlock/* { reverse_proxy 127.0.0.1:$UPLOAD_PORT }"
  echo "    handle /unlock-upload { reverse_proxy 127.0.0.1:$UPLOAD_PORT }"
  echo "  Nginx Proxy Manager：在该 Proxy Host 的 Custom locations 里加"
  echo "    /unlock/ 和 /unlock-upload，都转发到 127.0.0.1:$UPLOAD_PORT"
  echo "  没有反代、直连 $KOMARI_PORT 端口访问面板的：主题同源拉不到解锁数据，"
  echo "    请先给面板加一个反代域名，再按上面加转发。"
}
configure_caddy() {
  [[ -n "$CADDYFILE" && -f "$CADDYFILE" ]] || { echo "找不到 Caddyfile"; manual_proxy_hint; return; }
  echo "Caddy 配置文件：$CADDYFILE"
  if grep -q "/unlock" "$CADDYFILE"; then
    echo "Caddy 已经有 /unlock 配置，跳过"
    return
  fi
  local backup="$CADDYFILE.bak-$(date +%Y%m%d-%H%M%S)"
  cp "$CADDYFILE" "$backup"
  echo "已备份: $backup"
  # 单站点整文件重写；多站点只往面板站点块里插入 handle，不动其他站点。
  python3 - "$CADDYFILE" "$PANEL_ADDR" "$KOMARI_PORT" "$UPLOAD_PORT" <<'PYEOF'
import re, sys
path, addr, komari_port, upload_port = sys.argv[1:5]
text = open(path).read()
handles = (
    "    handle /unlock/* {\n"
    f"        reverse_proxy 127.0.0.1:{upload_port}\n"
    "    }\n"
    "    handle /unlock-upload {\n"
    f"        reverse_proxy 127.0.0.1:{upload_port}\n"
    "    }\n"
)
sites = re.findall(r"(?m)^[A-Za-z0-9*][^#\n]*\{", text)
if len(sites) == 1 and addr and addr in text:
    open(path, "w").write(
        f"{addr} {{\n{handles}"
        f"    handle {{\n        reverse_proxy 127.0.0.1:{komari_port}\n    }}\n}}\n"
    )
elif addr and addr in text:
    # 找到面板站点块的开括号行，在其后插入
    lines = text.splitlines(keepends=True)
    for i, line in enumerate(lines):
        if addr in line and "{" in line and not line.lstrip().startswith("#"):
            lines.insert(i + 1, handles)
            break
    text = "".join(lines)
    # 站点里原有的裸 reverse_proxy 包进 handle，避免和新 handle 抢顺序
    bare = f"    reverse_proxy 127.0.0.1:{komari_port}\n"
    if bare in text:
        text = text.replace(
            bare,
            f"    handle {{\n        reverse_proxy 127.0.0.1:{komari_port}\n    }}\n",
            1,
        )
    open(path, "w").write(text)
else:
    sys.exit(2)
PYEOF
  if [[ $? -ne 0 ]]; then
    echo "Caddyfile 结构没识别出来，已还原备份，不自动改。"
    cp "$backup" "$CADDYFILE"
    manual_proxy_hint
    return
  fi
  local ok=0
  if [[ "$PROXY_MODE" == "caddy-docker" ]]; then
    docker exec "$CADDY_CONTAINER" caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile >/dev/null 2>&1 && ok=1
  else
    caddy validate --config "$CADDYFILE" >/dev/null 2>&1 && ok=1
  fi
  if [[ $ok -ne 1 ]]; then
    echo "新 Caddy 配置校验失败，已还原备份"
    cp "$backup" "$CADDYFILE"
    manual_proxy_hint
    return
  fi
  if [[ "$PROXY_MODE" == "caddy-docker" ]]; then
    docker exec "$CADDY_CONTAINER" caddy reload --config /etc/caddy/Caddyfile --adapter caddyfile 2>/dev/null || docker restart "$CADDY_CONTAINER" >/dev/null
  else
    systemctl reload caddy 2>/dev/null || systemctl restart caddy
  fi
  sleep 1
  echo "Caddy 已更新"
}
configure_nginx() {
  local conf=""
  conf="$(grep -Rls -E "proxy_pass[[:space:]]+http://(127\.0\.0\.1|localhost):$KOMARI_PORT" /etc/nginx/conf.d /etc/nginx/sites-enabled 2>/dev/null | head -1 || true)"
  if [[ -z "$conf" ]]; then
    echo "Nginx 配置里没找到转发到 $KOMARI_PORT 的站点，不自动改。"
    manual_proxy_hint
    return
  fi
  echo "Nginx 配置文件：$conf"
  if grep -q "/unlock" "$conf"; then
    echo "Nginx 已经有 /unlock 配置，跳过"
    return
  fi
  local backup="$conf.bak-$(date +%Y%m%d-%H%M%S)"
  cp "$conf" "$backup"
  echo "已备份: $backup"
  python3 - "$conf" "$UPLOAD_PORT" <<'PYEOF'
import sys
path, upload_port = sys.argv[1:3]
text = open(path).read()
loc = (
    f"    location /unlock/ {{ proxy_pass http://127.0.0.1:{upload_port}; }}\n"
    f"    location /unlock-upload {{ proxy_pass http://127.0.0.1:{upload_port}; }}\n"
)
idx = text.find("location /")
if idx == -1:
    sys.exit(2)
open(path, "w").write(text[:idx] + loc + text[idx:])
PYEOF
  if [[ $? -ne 0 ]] || ! nginx -t >/dev/null 2>&1; then
    echo "Nginx 配置校验失败，已还原备份"
    cp "$backup" "$conf"
    manual_proxy_hint
    return
  fi
  systemctl reload nginx 2>/dev/null || nginx -s reload
  echo "Nginx 已更新"
}
case "$PROXY_MODE" in
  caddy-host|caddy-docker) configure_caddy ;;
  nginx-host) configure_nginx ;;
  *) manual_proxy_hint ;;
esac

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
if [[ -n "$PANEL_ADDR" ]]; then
  PANEL_URL="https://$PANEL_ADDR"
  echo "自检：面板 $(curl -sk -o /dev/null -w '%{http_code}' "$PANEL_URL/")，解锁数据 $(curl -sk -o /dev/null -w '%{http_code}' "$PANEL_URL/unlock/$NODE.json")（都应为 200）"
else
  PANEL_URL="https://你的面板域名"
  echo "自检：本机接收服务解锁数据 $(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$UPLOAD_PORT/unlock/$NODE.json")（应为 200）；面板地址未识别，请按上面提示手动加反代转发"
fi
echo "刷新面板，$NODE 卡片里就有「流媒体与 AI 解锁」了（节点还没加的话，加好且名字叫 $NODE 就会显示）。"
# 自动清理：删掉下载下来的安装脚本本身，不留残留。
# 刷新/重装时卡片命令会重新下载，所以删掉不影响再次安装。
if [[ -f "$0" && "$0" == *unlock-all.sh ]]; then
  rm -f -- "$0" && echo "已自动删除安装脚本 $0（刷新重装会重新下载）"
fi
echo "以后加新节点，在那台机器上只跑一条（不用令牌）："
echo "curl -fsSL $PANEL_URL/unlock/unlock.sh | sudo bash -s -- 节点名"
