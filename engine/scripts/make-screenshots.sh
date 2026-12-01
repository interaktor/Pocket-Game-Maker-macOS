#!/bin/sh
# 重新生成 README 里的三张界面截图（docs/images/assets|script|layout.png）。
#
# 用法：
#   ./engine/scripts/make-screenshots.sh                 # 用仓库自带工程
#   ./engine/scripts/make-screenshots.sh /path/to/game   # 用别的工程取素材
#
# 截图由工作台自己完成（CGWindowListCreateImage 截自己的窗口），
# 不用 screencapture —— 那个需要“屏幕录制”权限，没权限只截得到壁纸。
set -e
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
APP="$ROOT/build/Release/pgm-studio"
OUT="$ROOT/docs/images"
PROJ="${1:-$ROOT}"
WIDTH="${2:-1760}"

if [ ! -x "$APP" ]; then
	echo "先编译工作台：./engine/scripts/build-studio.sh"
	exit 1
fi
if [ ! -d "$PROJ" ]; then
	echo "工程目录不存在：$PROJ"
	exit 1
fi

mkdir -p "$OUT"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

i=0
for name in assets script layout; do
	printf '>> %s.png（第 %d 页）\n' "$name" "$i"
	PGM_STUDIO_WINSHOT="$TMP/$name.png" \
	PGM_STUDIO_TAB="$i" \
	PGM_STUDIO_APPEARANCE=dark \
		"$APP" "$PROJ" >"$TMP/$name.log" 2>&1 || true
	if [ ! -s "$TMP/$name.png" ]; then
		echo "   截图失败，日志："
		cat "$TMP/$name.log"
		exit 1
	fi
	sips --resampleWidth "$WIDTH" "$TMP/$name.png" --out "$OUT/$name.png" >/dev/null
	printf '   写好 %s（%s）\n' "$OUT/$name.png" "$(du -h "$OUT/$name.png" | cut -f1)"
	i=$((i + 1))
done

echo "完成。三张图在 $OUT"
