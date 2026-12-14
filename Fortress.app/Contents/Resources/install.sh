#!/bin/bash
# Установка Fortress (запускать от root: sudo ./install.sh, или из GUI-установщика).
set -euo pipefail
cd "$(dirname "$0")"
[ "$(id -u)" = 0 ] || { echo "Нужен root: sudo ./install.sh"; exit 1; }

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

[ -x "$SRC_DAEMON" ] || { echo "Сначала соберите: ./build.sh"; exit 1; }
[ -f "$SRC_RES/com.dmitry.fortress.daemon.plist" ] || {
    echo "Нет plist в $SRC_RES"; exit 1; }
plutil -lint "$SRC_RES/com.dmitry.fortress.daemon.plist" >/dev/null || {
    echo "plist не проходит plutil -lint"; exit 1; }
if [ -d "$SRC_APP" ]; then
    codesign --verify --deep --strict "$SRC_APP" 2>/dev/null || {
        echo "Бандл не проходит проверку подписи: $SRC_APP"; exit 1; }
fi

TMP="$(mktemp -d)"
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
        launchctl bootstrap system "$PLIST_DST" 2>/dev/null || true
    fi
}

cleanup() {
    rc=$?
    if [ "$SUCCESS" != 1 ]; then
        set +e
        restore
    fi
    rm -rf "$TMP"
}
trap cleanup EXIT

mkdir -p "$BACKUP"

# --- staged-копия GUI ---
# Копируем источник ДО удаления цели: при повторной установке из /Applications
# источник и цель совпадали, и `rm -rf` уничтожал приложение раньше `cp`.
if [ -d "$SRC_APP" ]; then
    ditto "$SRC_APP" "$STAGE_APP"
    chmod -R a+rX "$STAGE_APP"
fi

# --- backup ---
if [ -d "$DEST_APP" ]; then ditto "$DEST_APP" "$BACKUP/Fortress.app"; fi
if [ -f "$DAEMON_DST" ]; then cp -p "$DAEMON_DST" "$BACKUP/fortressd"; fi
if [ -f "$PLIST_DST" ]; then cp -p "$PLIST_DST" "$BACKUP/daemon.plist"; fi

# --- GUI ---
if [ -d "$STAGE_APP" ]; then
    rm -rf "$DEST_APP"
    ditto "$STAGE_APP" "$DEST_APP"
    chown -R root:wheel "$DEST_APP" 2>/dev/null || true
    chmod -R a+rX "$DEST_APP"
    touch "$DEST_APP"
fi

# --- демон и ресурсы (конфиг НЕ перезаписываем) ---
install -d -o root -g wheel -m 755 /usr/local/libexec
install -m 755 -o root -g wheel "$SRC_DAEMON" "$DAEMON_DST"

# Каталог 0750 root:admin: демону (root) пишется, GUI (admin) проходит к сокету.
install -d -o root -g admin -m 750 "$DIR"
chown root:admin "$DIR"
chmod 750 "$DIR"
# seed — только при первой установке: пользовательские правки не теряем.
[ -f "$DIR/ad_domains.seed" ] || install -m 600 "$SRC_RES/ad_domains.seed" "$DIR/ad_domains.seed"
# sandbox-профиль никогда не применялся (в plist нет SandboxProfile) — убираем
# мёртвый файл из прошлых установок, чтобы он не выглядел действующей защитой.
rm -f "$DIR/fortressd.sb"
install -m 644 "$SRC_RES/com.dmitry.fortress.daemon.plist" "$PLIST_DST"
chown root:wheel "$PLIST_DST"

# Карантин, который навешивает распаковка архива (Keka, Safari, AirDrop), мешает
# и запуску бинарника, и загрузке демона: launchd отвечает на bootstrap
# бессмысленным «Bootstrap failed: 5: Input/output error». Снимаем его только с
# тех файлов, которые сами сюда и положили.
for q in "$DEST_APP" "$DAEMON_DST" "$PLIST_DST" "$DIR/ad_domains.seed"; do
    [ -e "$q" ] && xattr -r -d com.apple.quarantine "$q" 2>/dev/null || true
done

launchctl bootout "system/$LABEL" 2>/dev/null || true
# bootout асинхронен: если bootstrap прийти в ту же секунду, launchd отдаёт тот
# же 5: Input/output error, и понять, кто виноват, невозможно.
for _ in $(seq 1 20); do
    launchctl print "system/$LABEL" >/dev/null 2>&1 || break
    sleep 0.25
done
# Задача могла быть ранее отключена `launchctl disable`: без enable bootstrap
# падает, а сообщение ничего не объясняет.
launchctl enable "system/$LABEL" 2>/dev/null || true

bootstrapped=0
for i in $(seq 1 10); do
    if launchctl bootstrap system "$PLIST_DST" 2>"$ERR"; then bootstrapped=1; break; fi
    if [ "$i" = 10 ]; then
        echo "Не удалось поставить демон в launchd: $(cat "$ERR" 2>/dev/null)"
        plutil -lint "$PLIST_DST" || true
        echo "Проверьте: Label = $LABEL, владелец plist root:wheel, карантин снят."
        exit 1
    fi
    sleep 0.5
done
[ "$bootstrapped" = 1 ] || exit 1

launchctl kickstart -k "system/$LABEL" 2>/dev/null || true
sleep 1
# `launchctl print` успешен и для загруженной, но падающей задачи — проверяем,
# что процесс действительно работает.
if ! launchctl print "system/$LABEL" 2>/dev/null | grep -q 'state = running'; then
    echo "Демон загружен, но не работает; см. $DIR/fortressd.stderr.log"
    exit 1
fi

# --- запуск GUI от имени текущего пользователя (агент в меню-баре) ---
USER_NAME=${SUDO_USER:-}
if [ -z "$USER_NAME" ]; then USER_NAME=$(stat -f '%Su' /dev/console); fi
if [ "$USER_NAME" = "root" ]; then USER_NAME=$(stat -f '%Su' /dev/console); fi
if [ "$FROM_BUNDLE" = 1 ]; then
    # Установщик запущен из GUI: приложение перезапустит себя само.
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
