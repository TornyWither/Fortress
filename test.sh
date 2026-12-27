#!/bin/bash
# Логические тесты Fortress: ./test.sh
# Тесты компилируются одним модулем с исходниками демона (кроме main.swift),
# поэтому видят внутренние типы без публичных обёрток. Ни pf, ни файлов конфига
# тесты не трогают — проверяется только чистая логика.
set -uo pipefail
cd "$(dirname "$0")"
export DEVELOPER_DIR=${DEVELOPER_DIR:-$(xcode-select -p)}
SWIFTC="$DEVELOPER_DIR/usr/bin/swiftc"
[ -x "$SWIFTC" ] || SWIFTC=$(command -v swiftc) || { echo "swiftc не найден"; exit 1; }

SRCS=()
for f in Sources/fortressd/*.swift; do
    [ "$(basename "$f")" = "main.swift" ] && continue
    SRCS+=("$f")
done
SRCS+=(Sources/FortressGUI/NetworkClassifier.swift Tests/main.swift)

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
BIN="$TMP/fortress-logic-tests"
echo "Компиляция тестов…"
# swiftc вне SwiftPM не получает ни SDK, ни версию ОС сам — без этого он падает
# на «unable to load standard library»
SDK=$(xcrun --sdk macosx --show-sdk-path 2>/dev/null)
[ -n "$SDK" ] || { echo "Не найден macOS SDK (xcode-select)"; exit 1; }
TARGET="$(uname -m)-apple-macosx13.0"
# -warnings-as-errors: два предупреждения (неиспользуемый pin и сравнение
# non-optional с nil) жили в коде месяцами ровно потому, что их не видел CI.
if ! "$SWIFTC" -swift-version 5 -warnings-as-errors -sdk "$SDK" -target "$TARGET" \
        -o "$BIN" "${SRCS[@]}"; then
    echo "Тесты не собрались"; exit 1
fi
"$BIN"
