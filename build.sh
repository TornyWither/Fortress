#!/bin/bash
# Сборка Fortress: демон + GUI .app (агент в меню-баре, со своей иконкой).
# Бандл собирается и подписывается в нативной temp-папке: на exFAT-томах
# появляются AppleDouble-файлы ._, из-за которых codesign --deep падает.
set -euo pipefail
cd "$(dirname "$0")"
export DEVELOPER_DIR="${DEVELOPER_DIR:-$(xcode-select -p)}"

# Сначала собираем release, и только потом спрашиваем путь. `--show-bin-path`
# сам по себе НЕ собирает: без этой строки в dist уезжал бинарник прошлой
# сборки (на практике — от 14 декабря), и исправления не попадали в релиз.
echo "Сборка release…"
swift build -c release
BIN="$(swift build -c release --show-bin-path)"
for f in fortressd FortressGUI; do
    [ -x "$BIN/$f" ] || { echo "release-сборка не найдена: $BIN/$f" >&2; exit 1; }
done

rm -rf dist
mkdir -p dist

ditto "$BIN/fortressd" dist/fortressd
codesign --force --options runtime --sign - dist/fortressd
codesign --verify --strict dist/fortressd

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# --- иконка (в TMP, исходники не трогаем) ---
ICON=""
if swift resources/draw-icon.swift "$TMP/icon.png" 1024 >/dev/null 2>&1; then
    ICONSET="$TMP/AppIcon.iconset"
    mkdir -p "$ICONSET"
    for s in 16 32 128 256 512; do
        sips -z "$s" "$s" "$TMP/icon.png" --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
        d=$((s * 2))
        sips -z "$d" "$d" "$TMP/icon.png" --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
    done
    iconutil -c icns "$ICONSET" -o "$TMP/AppIcon.icns"
    ICON="$TMP/AppIcon.icns"
else
    echo "WARNING: иконка не сгенерирована" >&2
fi

# --- бандл ---
APP="$TMP/Fortress.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
ditto "$BIN/FortressGUI" "$APP/Contents/MacOS/Fortress"
ditto "$BIN/fortressd" "$APP/Contents/MacOS/fortressd"
ditto resources/Info.plist "$APP/Contents/Info.plist"
ditto install.sh "$APP/Contents/Resources/install.sh"
ditto uninstall.sh "$APP/Contents/Resources/uninstall.sh"
ditto resources/ad_domains.seed "$APP/Contents/Resources/ad_domains.seed"
ditto resources/com.dmitry.fortress.daemon.plist "$APP/Contents/Resources/com.dmitry.fortress.daemon.plist"
chmod 644 "$APP/Contents/Info.plist" "$APP/Contents/Resources/"*.plist
# Скрипты в бандле запускаются от root через bash; на exFAT они приходят с 700,
# и пользователь-администратор не смог бы их прочитать для диагностики.
chmod 755 "$APP/Contents/Resources/install.sh" "$APP/Contents/Resources/uninstall.sh"
[ -n "$ICON" ] && ditto "$ICON" "$APP/Contents/Resources/AppIcon.icns"
printf 'APPL????' > "$APP/Contents/PkgInfo"

codesign --force --options runtime --sign - "$APP/Contents/MacOS/fortressd"
codesign --force --options runtime --sign - "$APP/Contents/MacOS/Fortress"
codesign --force --options runtime --sign - "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"

# Debug-сборка тащит get-task-allow: с ним любой может отладить и внедрить код
# в подписанное приложение. В release-артефакте этого быть не должно.
if codesign -d --entitlements - "$APP/Contents/MacOS/Fortress" 2>&1 | grep -q "get-task-allow"; then
    echo "release-сборка содержит get-task-allow — отказываюсь паковать" >&2
    exit 1
fi

ditto "$APP" dist/Fortress.app
[ -n "$ICON" ] && ditto "$ICON" dist/AppIcon.icns
find dist -name '._*' -delete 2>/dev/null || true
find dist -name '.DS_Store' -delete 2>/dev/null || true

echo "Собрано: dist/fortressd, dist/Fortress.app (иконка: dist/AppIcon.icns)"
