#!/bin/bash
# Установка Fortress (запускать от root: sudo ./install.sh, или из GUI-установщика).
set -uo pipefail
cd "$(dirname "$0")"
[ "$(id -u)" = 0 ] || { echo "Нужен root: sudo ./install.sh"; exit 1; }

# Диагностика: пишем в лог-файл, чтобы пользователь мог приложить его к багрепорту.
LOG_FILE="/Library/Application Support/Fortress/install.log"
mkdir -p "$(dirname "$LOG_FILE")"
exec > >(tee -a "$LOG_FILE") 2>&1
echo "=== install.sh started at $(date) ==="

DIR="/Library/Application Support/Fortress"
DEST_APP="/Applications/Fortress.app"
LABEL="com.dmitry.fortress.daemon"
PLIST_DST="/Library/LaunchDaemons/$LABEL.plist"
DAEMON_DST="/usr/local/libexec/fortressd"

# Источник артефактов: либо мы внутри установленного/собранного .app, либо dist.
FROM_BUNDLE=0
if [ -d "$(dirname "$0")/../MacOS" ]; then
    FROM_BUNDLE=1
    SRC_APP="$(cd "$(dirname "$0")/../.." && pwd -P)"
    SRC_DAEMON="$SRC_APP/Contents/MacOS/fortressd"
    SRC_RES="$SRC_APP/Contents/Resources"
else
    SRC_APP="$(pwd)/dist/Fortress.app"
    SRC_DAEMON="$(pwd)/dist/fortressd"
    SRC_RES="$(pwd)/resources"
fi

echo "Source app: $SRC_APP"
echo "Source daemon: $SRC_DAEMON"
echo "Source resources: $SRC_RES"

[ -x "$SRC_DAEMON" ] || { echo "Ошибка: не найден $SRC_DAEMON — сначала соберите: ./build.sh"; exit 1; }
[ -f "$SRC_RES/com.dmitry.fortress.daemon.plist" ] || {
    echo "Ошибка: нет $SRC_RES/com.dmitry.fortress.daemon.plist"; exit 1; }
plutil -lint "$SRC_RES/com.dmitry.fortress.daemon.plist" >/dev/null 2>&1 || {
    echo "Ошибка: plist не проходит plutil -lint"; exit 1; }
if [ -d "$SRC_APP" ]; then
    codesign --verify --deep --strict "$SRC_APP" 2>/dev/null || {
        echo "Ошибка проверки подписи Fortress.app"; exit 1; }
fi

TMP="$(mktemp -d)" || exit 1
trap 'rm -rf "$TMP"' EXIT
ERR="$TMP/bootstrap.err"
BACKUP="$TMP/backup"
STAGE_APP="$TMP/Fortress.app"
SUCCESS=0

restore() {
    echo "Установка не удалась — возвращаю предыдущую версию" >&2
    launchctl bootout "system/$LABEL" 2>/dev/null || true
    if [ -d "$BACKUP/Fortress.app" ]; then
        rm -rf "$DEST_APP"
        ditto "$BACKUP/Fortress.app" "$DEST_APP" 2>/dev/null || true
    fi
    if [ -f "$BACKUP/fortressd" ]; then
        cp -p "$BACKUP/fortressd" "$DAEMON_DST" 2>/dev/null || true
    fi
    if [ -f "$BACKUP/daemon.plist" ]; then
        cp -p "$BACKUP/daemon.plist" "$PLIST_DST" 2>/dev/null || true
    fi
}

cleanup() {
    rc=$?
    if [ "$SUCCESS" != 1 ]; then
        restore
    fi
    rm -rf "$TMP"
    echo "=== install.sh finished at $(date) with rc=$rc ==="
}
# До проверки копии не меняем работающую службу.
codesign --verify --strict "$SRC_DAEMON" || { echo "Ошибка подписи fortressd"; exit 1; }

mkdir -p "$BACKUP"

# --- staged-копия GUI ---
if [ -d "$SRC_APP" ]; then
    echo "Копируем исходник в staging…"
    ditto "$SRC_APP" "$STAGE_APP" || exit 1
    chmod -R a+rX "$STAGE_APP" || exit 1
    codesign --verify --deep --strict "$STAGE_APP" || exit 1
    SRC_DAEMON="$STAGE_APP/Contents/MacOS/fortressd"
    SRC_RES="$STAGE_APP/Contents/Resources"
fi

# --- backup ---
if [ -d "$DEST_APP" ]; then ditto "$DEST_APP" "$BACKUP/Fortress.app" || exit 1; fi
if [ -f "$DAEMON_DST" ]; then cp -p "$DAEMON_DST" "$BACKUP/fortressd" || exit 1; fi
if [ -f "$PLIST_DST" ]; then cp -p "$PLIST_DST" "$BACKUP/daemon.plist" || exit 1; fi

trap cleanup EXIT
# --- GUI ---
if [ -d "$STAGE_APP" ]; then
    echo "Устанавливаем приложение в ${DEST_APP}…"
    rm -rf "$DEST_APP"
    ditto "$STAGE_APP" "$DEST_APP"
    chown -R root:wheel "$DEST_APP" 2>/dev/null || true
    chmod -R a+rX "$DEST_APP"
    touch "$DEST_APP"
fi

# --- демон и ресурсы (конфиг НЕ перезаписываем) ---
install -d -o root -g wheel -m 755 /usr/local/libexec
install -m 755 -o root -g wheel "$SRC_DAEMON" "$DAEMON_DST"
# Зашифрованный демон лежит рядом с запускаемым бинарем
if [ -f "$SRC_RES/fortressd.enc" ]; then
    install -m 600 -o root -g wheel "$SRC_RES/fortressd.enc" "$DAEMON_DST.enc"
fi

install -d -o root -g admin -m 750 "$DIR"
chown root:admin "$DIR"
chmod 750 "$DIR"
[ -f "$DIR/ad_domains.seed" ] || install -m 600 "$SRC_RES/ad_domains.seed" "$DIR/ad_domains.seed"
rm -f "$DIR/fortressd.sb"
install -m 644 "$SRC_RES/com.dmitry.fortress.daemon.plist" "$PLIST_DST"
chown root:wheel "$PLIST_DST"

# Карантин
for q in "$DEST_APP" "$DAEMON_DST" "$PLIST_DST" "$DIR/ad_domains.seed"; do
    [ -e "$q" ] && xattr -r -d com.apple.quarantine "$q" 2>/dev/null || true
done

# --- launchd ---
echo "Останавливаем старый демон (если есть)…"
launchctl bootout "system/$LABEL" 2>/dev/null || true
for _ in $(seq 1 20); do
    launchctl print "system/$LABEL" >/dev/null 2>&1 || break
    sleep 0.25
done
launchctl enable "system/$LABEL" 2>/dev/null || true

echo "Регистрируем демон в launchd…"
bootstrapped=0
for i in $(seq 1 10); do
    if launchctl bootstrap system "$PLIST_DST" 2>"$ERR"; then bootstrapped=1; break; fi
    if [ "$i" = 10 ]; then
        echo "Не удалось поставить демон в launchd: $(cat "$ERR" 2>/dev/null)"
        echo "Попробуем альтернативный способ…"
        # Альтернатива: launchctl load (устарел, но иногда работает)
        launchctl load "$PLIST_DST" 2>/dev/null && bootstrapped=1 || true
    fi
    sleep 0.5
done
[ "$bootstrapped" = 1 ] || { echo "Ошибка: не удалось зарегистрировать демон"; exit 1; }

launchctl kickstart -k "system/$LABEL" 2>/dev/null || true
sleep 2
# Проверяем, что процесс действительно запустился (до 10 секунд)
daemon_running=0
for _ in $(seq 1 20); do
    if launchctl print "system/$LABEL" 2>/dev/null | grep -q 'state = running'; then
        daemon_running=1
        break
    fi
    sleep 0.5
done
if [ "$daemon_running" != 1 ]; then
    echo "Предупреждение: демон загружен, но state != running (см. $DIR/fortressd.stderr.log)"
    # Не выходим с ошибкой — демон мог стартовать позже
fi

# --- запуск GUI от имени текущего пользователя ---
USER_NAME=${SUDO_USER:-}
if [ -z "$USER_NAME" ]; then USER_NAME=$(stat -f '%Su' /dev/console); fi
if [ "$USER_NAME" = "root" ]; then USER_NAME=$(stat -f '%Su' /dev/console); fi
if [ "$FROM_BUNDLE" = 1 ]; then
    echo "Готово. Fortress перезапустится из /Applications."
elif [ -n "$USER_NAME" ] && [ "$USER_NAME" != "root" ]; then
    UID_N=$(id -u "$USER_NAME")
    if [ "$(id -u)" = "$UID_N" ]; then
        open "/Applications/Fortress.app" || true
    else
        launchctl asuser "$UID_N" sudo -iu "$USER_NAME" open "/Applications/Fortress.app" || true
    fi
    echo "GUI: /Applications/Fortress.app — значок в меню-баре (пользователь $USER_NAME)."
else
    echo "GUI: /Applications/Fortress.app (откройте вручную; значок появится в меню-баре)"
fi

SUCCESS=1
echo "FORTRESS_INSTALL_OK"
