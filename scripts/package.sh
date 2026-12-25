#!/bin/bash
# 打出可安装的 Komari 主题 zip：根目录含 komari-theme.json + dist/
set -euo pipefail
cd "$(dirname "$0")/.."
VERSION=$(python3 -c "import json; print(json.load(open('komari-theme.json'))['version'])")
OUT="komari-theme-pharus-v${VERSION}.zip"
rm -f "$OUT"
zip -r "$OUT" komari-theme.json preview.png dist/ -x '*/.DS_Store' >/dev/null
unzip -l "$OUT"
echo "built: $OUT"
