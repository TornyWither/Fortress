#!/bin/bash
# Полное удаление Fortress (запускать от root: sudo ./uninstall.sh).
# Скрипт не убивает GUI: он запущен как дочерний процесс AppleScript внутри
# приложения, и `pkill` в начале обрывал само удаление. Приложение завершится
# само, получив строку FORTRESS_UNINSTALL_OK.
set -uo pipefail
cd "$(dirname "$0")"
[ "$(id -u)" = 0 ] || { echo "Нужен root: sudo ./uninstall.sh"; exit 1; }

DIR="/Library/Application Support/Fortress"
LABEL="com.dmitry.fortress.daemon"
CHILD="com.apple/firewall/com.fortress"
PARENT="com.apple/firewall"

# 1. Останавливаем демон и ждём, пока launchd его отпустит.
launchctl bootout "system/$LABEL" 2>/dev/null || true
for _ in $(seq 1 20); do
    launchctl print "system/$LABEL" >/dev/null 2>&1 || break
    sleep 0.25
done
if pgrep -x fortressd >/dev/null 2>&1; then
    echo "fortressd всё ещё работает — удаление остановлено, чтобы не оставить правила без демона" >&2
    exit 1
fi

# 2. Правила и таблицы — только свои. Родительский якорь компилируем не «на всякий
#    случай»: чужие правила там переживут нас, и стирать их нельзя.
pfctl -a "$CHILD" -F rules 2>/dev/null || true
for t in $(pfctl -a "$CHILD" -s Tables -vv 2>/dev/null \
           | awk -v a="$CHILD" '$3 == a { print $2 }'); do
    pfctl -a "$CHILD" -t "$t" -T kill 2>/dev/null || true
done
# Наследие прошлых сборок (таблица верхнего уровня).
pfctl -t fort_ads -T kill 2>/dev/null || true
pfctl -a "$CHILD" -t fort_ads -T kill 2>/dev/null || true

# Монтирующую строку убираем, только если родительский якорь состоит из неё одной.
parent="$(pfctl -a "$PARENT" -s rules 2>/dev/null || true)"
top_lines="$(printf '%s\n' "$parent" | grep -c '^[^[:space:]#]' || true)"
if [ "$top_lines" = "1" ] && printf '%s\n' "$parent" | grep -q '^anchor "com.fortress"'; then
    pfctl -a "$PARENT" -F rules 2>/dev/null || true
fi

# 3. Освобождаем нашу ссылку на pf по токену. Без токена `pfctl -d` выключил бы
#    фильтрацию всем, поэтому оставляем pf как есть и честно сообщаем.
TOKEN=""
if [ -f "$DIR/config.json" ]; then
    TOKEN="$(plutil -extract pfToken raw -o - "$DIR/config.json" 2>/dev/null || true)"
    if [ -z "$TOKEN" ]; then
        TOKEN="$(grep -o '"pfToken"[[:space:]]*:[[:space:]]*"[0-9]*"' "$DIR/config.json" 2>/dev/null \
                 | grep -o '[0-9]*' | tail -1 || true)"
    fi
fi
if [ -n "$TOKEN" ]; then
    pfctl -X "$TOKEN" 2>/dev/null || echo "Не удалось снять ссылку pf -X $TOKEN" >&2
else
    echo "Токен pf не найден — pf мог остаться включённым (это безопасно: наши правила сняты)" >&2
fi

# 4. Файлы.
rm -f /usr/local/libexec/fortressd
rm -f "/Library/LaunchDaemons/$LABEL.plist"
rm -rf /Applications/Fortress.app

# 5. Пользовательские данные: по умолчанию сохраняем рядом, чтобы удаление нельзя
#    было отменить только переустановкой. FORTRESS_PURGE=1 — удалить полностью.
if [ -d "$DIR" ]; then
    if [ "${FORTRESS_PURGE:-0}" = "1" ]; then
        rm -rf "$DIR"
    else
        MOVED="$DIR.removed.$(date +%s)"
        mv "$DIR" "$MOVED" && echo "Настройки сохранены: $MOVED (FORTRESS_PURGE=1 — не сохранять)"
    fi
fi

# 6. Пользовательские артефакты (legacy LaunchAgent, prefs, login item).
USER_NAME=${SUDO_USER:-}
if [ -z "$USER_NAME" ]; then USER_NAME=$(stat -f '%Su' /dev/console); fi
if [ -n "$USER_NAME" ] && [ "$USER_NAME" != "root" ]; then
    UH=$(dscl . -read "/Users/$USER_NAME" NFSHomeDirectory 2>/dev/null | awk '{print $2}')
    [ -n "$UH" ] || UH="/Users/$USER_NAME"
    rm -f "$UH/Library/LaunchAgents/com.dmitry.fortress.app.plist"
    rm -rf "$UH/Library/Caches/com.dmitry.fortress.app"
    rm -rf "$UH/Library/Saved Application State/com.dmitry.fortress.app.savedState"
    sudo -u "$USER_NAME" defaults delete com.dmitry.fortress.app 2>/dev/null || true
fi

echo "Fortress удалён."
echo "FORTRESS_UNINSTALL_OK"
