#!/usr/bin/env bash
# 在 Komari 面板服务器上跑一次：给 pharus 主题装「流媒体与 AI 解锁」后端。
#
# 做四件事：
#   1. 建 /root/komari/unlock/ 目录（存每个节点的解锁结果 JSON）
#   2. 装接收服务 komari-unlock-upload（127.0.0.1:25775，令牌校验）
#   3. 改 Caddy：/unlock/* 静态文件、/unlock-upload 转发接收服务、
#      其余照旧转发 Komari（改之前备份，校验不过自动还原）
#   4. 把节点用的 unlock.sh 放进 /unlock/ 供下载，打印令牌和节点命令
#
# 用法（面板服务器 root 执行）：
#   bash panel-setup.sh
# 可用环境变量覆盖：PANEL_ADDR（默认 tz.393227705.xyz:2096）
set -euo pipefail

PANEL_ADDR="${PANEL_ADDR:-tz.393227705.xyz:2096}"
KOMARI_PORT="${KOMARI_PORT:-25774}"
UPLOAD_PORT="${UPLOAD_PORT:-25775}"
UNLOCK_DIR="/root/komari/unlock"
TOKEN_FILE="/root/komari/.unlock-token"
RAW_BASE="https://raw.githubusercontent.com/chenege-ck/komari-theme-pharus/main/scripts"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd || echo .)"

[[ $EUID -eq 0 ]] || { echo "请用 root 运行" >&2; exit 1; }
command -v python3 >/dev/null || { echo "需要 python3" >&2; exit 1; }
command -v caddy >/dev/null || { echo "找不到 caddy" >&2; exit 1; }

fetch() { # fetch <文件名> <目标路径>
  if [[ -f "$SCRIPT_DIR/$1" ]]; then
    cp "$SCRIPT_DIR/$1" "$2"
  else
    curl -fsSL "$RAW_BASE/$1" -o "$2"
  fi
}

echo "== 1. 目录和令牌 =="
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
  echo "已生成新令牌"
fi
TOKEN="$(cat "$TOKEN_FILE")"

echo "== 2. 接收服务 =="
fetch unlock-upload.py /usr/local/bin/komari-unlock-upload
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
echo "接收服务运行中（127.0.0.1:$UPLOAD_PORT）"

echo "== 3. 节点脚本 =="
fetch unlock.sh "$UNLOCK_DIR/unlock.sh"
chmod 644 "$UNLOCK_DIR/unlock.sh"

echo "== 4. Caddy =="
CADDYFILE=""
for f in /etc/caddy/Caddyfile /usr/local/etc/caddy/Caddyfile; do
  [[ -f "$f" ]] && CADDYFILE="$f" && break
done
[[ -n "$CADDYFILE" ]] || { echo "找不到 Caddyfile" >&2; exit 1; }
echo "Caddyfile: $CADDYFILE"
if grep -q "/unlock" "$CADDYFILE"; then
  echo "Caddy 已经有 /unlock 配置，跳过"
else
  # 安全检查：只处理「单个站点、只转发 Komari」的简单配置；
  # 有其他站点就停下来让人手动改，别把别的站改坏。
  SITES="$(grep -E '^[A-Za-z0-9*].*\{' "$CADDYFILE" | grep -v '^[[:space:]]*#' || true)"
  if [[ "$(echo "$SITES" | grep -c .)" -ne 1 ]] || ! echo "$SITES" | grep -qF "$PANEL_ADDR"; then
    echo "Caddyfile 不是预期的单站点配置，为安全起见不自动改。当前内容：" >&2
    cat "$CADDYFILE" >&2
    echo "请手动把下面三段加进 $PANEL_ADDR 站点块里（handle 顺序不能乱）：" >&2
    cat >&2 <<EOF
    handle_path /unlock/* {
        root * $UNLOCK_DIR
        file_server
    }
    handle /unlock-upload {
        reverse_proxy 127.0.0.1:$UPLOAD_PORT
    }
    handle {
        reverse_proxy 127.0.0.1:$KOMARI_PORT
    }
EOF
    exit 1
  fi
  BACKUP="$CADDYFILE.bak-$(date +%Y%m%d-%H%M%S)"
  cp "$CADDYFILE" "$BACKUP"
  echo "已备份: $BACKUP"
  cat >"$CADDYFILE" <<EOF
$PANEL_ADDR {
    handle_path /unlock/* {
        root * $UNLOCK_DIR
        file_server
    }
    handle /unlock-upload {
        reverse_proxy 127.0.0.1:$UPLOAD_PORT
    }
    handle {
        reverse_proxy 127.0.0.1:$KOMARI_PORT
    }
}
EOF
  if ! caddy validate --config "$CADDYFILE" >/dev/null 2>&1; then
    echo "新 Caddy 配置校验失败，已还原备份" >&2
    cp "$BACKUP" "$CADDYFILE"
    exit 1
  fi
  systemctl reload caddy 2>/dev/null || systemctl restart caddy
  sleep 1
  echo "Caddy 已更新并重载"
fi

echo "== 5. 自检 =="
PANEL_URL="https://$PANEL_ADDR"
code="$(curl -sk -o /dev/null -w '%{http_code}' "$PANEL_URL/")"
echo "面板首页: HTTP $code"
code="$(curl -sk -o /dev/null -w '%{http_code}' "$PANEL_URL/unlock/unlock.sh")"
echo "节点脚本下载: HTTP $code"
code="$(curl -sk -o /dev/null -w '%{http_code}' -X POST "$PANEL_URL/unlock-upload" -d '{}')"
echo "无令牌上传（应为 403）: HTTP $code"

echo
echo "装好了。以后每加一个节点，在那台节点服务器上跑这一条（节点名换成面板里的名字）："
echo
echo "curl -fsSL $PANEL_URL/unlock/unlock.sh | sudo bash -s -- 节点名 $TOKEN"
echo
echo "令牌只用来上传解锁结果，存在 $TOKEN_FILE，丢了看这个文件。"
