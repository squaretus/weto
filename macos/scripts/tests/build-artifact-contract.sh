#!/bin/bash
# Контракт релизной сборки: она не трогает отслеживаемые файлы, кладёт версию
# в бандл и не тащит в payload документацию.
#
# Запуск: bash scripts/tests/build-artifact-contract.sh [версия]
# Скрипт делает настоящую сборку, поэтому его удобно запускать в отдельном
# worktree или копии репозитория.
set -euo pipefail

VERSION="${1:-9.9.9}"
PROJECT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$PROJECT_DIR"

# Имя пакета и архитектура — хоста: Apple Silicon и Intel собираются каждая на своей машине
# (или под Rosetta через `arch -x86_64`). Имена те же, что в `WetoUpdate.assetNameTemplate(for:)`.
HOST_ARCH="$(uname -m)"
case "$HOST_ARCH" in
    arm64) PKG=".build/release_build/Weto-$VERSION.pkg" ;;
    x86_64) PKG=".build/release_build/Weto-Intel-$VERSION.pkg" ;;
    *) echo "✗ неподдерживаемая архитектура macOS: $HOST_ARCH" >&2; exit 1 ;;
esac

fail() {
    echo "✗ $1" >&2
    exit 1
}

# Сравниваем контрольные суммы до и после: так проверяется именно сборка,
# а не состояние рабочего дерева (в нём могут быть чьи-то незакоммиченные правки).
VERSIONED_FILES=(Sources/WetoCore/Constants.swift Resources/Weto-Info.plist)
BEFORE="$(md5 -q "${VERSIONED_FILES[@]}")"

scripts/build.sh "$VERSION" > /dev/null

AFTER="$(md5 -q "${VERSIONED_FILES[@]}")"
[ "$BEFORE" = "$AFTER" ] || fail "сборка изменила отслеживаемые файлы версии"

# 2. Пакет собран.
[ -f "$PKG" ] || fail "пакет $PKG не собран"

# 3. В payload нет документации и картинок.
# Payload снимается в переменную: `grep -q` закрыл бы пайп на первом совпадении,
# `pkgutil` получил бы SIGPIPE, и при `set -o pipefail` проверка сообщила бы «чисто»
# именно тогда, когда документация в payload есть.
PAYLOAD="$(pkgutil --payload-files "$PKG" 2>/dev/null || true)"
if grep -q 'docs/' <<< "$PAYLOAD"; then
    fail "в payload попала документация"
fi

# 4. Версия оказалась в Info.plist приложения, а не только в имени файла.
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
pkgutil --expand-full "$PKG" "$WORK/pkg" > /dev/null
APP_PLIST="$(find "$WORK/pkg" -path '*/Weto.app/Contents/Info.plist' | head -1)"
[ -n "$APP_PLIST" ] || fail "в payload нет Weto.app/Contents/Info.plist"

# Приложение подписано с hardened runtime: иначе проверка клиента демона по cdhash
# обходится внедрением библиотеки.
APP_DIR="$(dirname "$(dirname "$APP_PLIST")")"
SIGNATURE_INFO="$(codesign -dv --verbose=4 "$APP_DIR" 2>&1)"
grep -q 'flags=0x[0-9a-f]*(.*runtime' <<< "$SIGNATURE_INFO" \
    || fail "Weto.app в пакете подписан без hardened runtime"

# С hardened runtime Apple Events приложения без entitlement отклоняются (-1743), а возврат
# цели в Terminal.app и iTerm2 идёт через `osascript`: без ключа кнопка и автоматический `fg`
# молча ничего не делают. `get-task-allow` в релизной подписи недопустим: он разрешает
# отладчику подключаться к процессу и снимает защиту, ради которой включён runtime.
ENTITLEMENTS="$(codesign -d --entitlements - --xml "$APP_DIR" 2>/dev/null || true)"
grep -q '<key>com.apple.security.automation.apple-events</key>' <<< "$ENTITLEMENTS" \
    || fail "в подписи Weto.app нет entitlement com.apple.security.automation.apple-events"
grep -q 'get-task-allow' <<< "$ENTITLEMENTS" \
    && fail "в подписи Weto.app есть get-task-allow — отладчик подключился бы к релизному процессу"

BUNDLED_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP_PLIST")"
[ "$BUNDLED_VERSION" = "$VERSION" ] \
    || fail "в бандле версия $BUNDLED_VERSION, а собирали $VERSION"

# 5. Установщик разрешает ровно архитектуру хоста сборки, и приложение, и демон
# в payload собраны под неё же: иначе пакет в релизе назвал бы ложью своё имя.
DISTRIBUTION="$(find "$WORK/pkg" -name Distribution -type f | head -1)"
[ -n "$DISTRIBUTION" ] || fail "в пакете нет Distribution"
grep -Fq "hostArchitectures=\"$HOST_ARCH\"" "$DISTRIBUTION" \
    || fail "архитектура установщика не $HOST_ARCH"

BUNDLED_EXECUTABLE="$(find "$WORK/pkg" -path '*/Weto.app/Contents/MacOS/WetoMenuBar' | head -1)"
[ -n "$BUNDLED_EXECUTABLE" ] || fail "в payload нет WetoMenuBar"
BUNDLED_ARCH="$(lipo -archs "$BUNDLED_EXECUTABLE")"
[ "$BUNDLED_ARCH" = "$HOST_ARCH" ] \
    || fail "WetoMenuBar собран под $BUNDLED_ARCH, а хост и установщик — $HOST_ARCH"

HELPER="$(find "$WORK/pkg" -path '*/Library/PrivilegedHelperTools/com.weto.helper' -type f | head -1)"
[ -n "$HELPER" ] || fail "в payload нет демона com.weto.helper"
HELPER_ARCH="$(lipo -archs "$HELPER")"
[ "$HELPER_ARCH" = "$HOST_ARCH" ] \
    || fail "демон собран под $HELPER_ARCH, а хост и установщик — $HOST_ARCH"

echo "✓ контракт релизной сборки соблюдён (версия $VERSION, дерево чистое)"
