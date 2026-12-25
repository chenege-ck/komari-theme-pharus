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
