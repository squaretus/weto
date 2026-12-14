#!/bin/bash
# Контракт скриптов установки pkg: preinstall и postinstall.
#
# 1. Повторная установка не пересоздаёт файлы фоновых элементов.
#
#    Background Task Management держит выданное разрешение за конкретной записью,
#    а запись — за файлом в LaunchAgents/LaunchDaemons. Удалили файл и написали
#    заново — разрешение относилось к записи, которой больше нет, и macOS показывает
#    «Weto добавила элементы, которые могут работать в фоне» после каждого обновления.
#
#    Выгрузка задания (`bootout`) при этом остаётся: без неё launchd с `KeepAlive`
#    поднимет копию приложения прямо посреди подмены бандла. Выгружать задание
#    и удалять его файл — разные вещи, и BTM держится за файл.
#
# 2. postinstall не пишет от root в домашний каталог пользователя. Каталог в песочнице
#    закрыт на запись, и открывает его только заглушка `sudo -u`, то есть процесс
#    пользователя: любая запись напрямую, от root, упала бы на правах.
#
# 3. Демон обновления не остаётся выключенным: preinstall его не выгружает,
#    postinstall перезапускает в самом конце, а при сбое раньше `trap` поднимает
#    его обратно. В plist демона `AbandonProcessGroup`, чтобы установщик —
#    потомок демона — пережил его перезапуск. Настоящую установку с паролем
#    администратора автотест не заменяет: см. процедуру ручной проверки в отчёте задачи.
#
# 4. postinstall закрепляет cdhash приложения для проверки клиента XPC
#    и регистрирует право на удаление.
#
# Запуск: bash scripts/tests/install-idempotency-contract.sh
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$PROJECT_DIR"

SANDBOX="$(mktemp -d)"
# Домашний каталог в песочнице закрыт на запись — перед удалением его надо открыть.
trap 'chmod -R u+w "$SANDBOX" 2>/dev/null || true; rm -rf "$SANDBOX"' EXIT

fail() {
    echo "✗ $1" >&2
    exit 1
}

# Песочница повторяет раскладку установленной системы: и payload, и домашний
# каталог пользователя графического сеанса.
mkdir -p "$SANDBOX/Applications/Weto.app/Contents/MacOS" \
         "$SANDBOX/Library/PrivilegedHelperTools" \
         "$SANDBOX/Library/LaunchDaemons" \
         "$SANDBOX/home/Library/LaunchAgents" \
         "$SANDBOX/bin"

printf '#!/bin/bash\nexit 0\n' > "$SANDBOX/Applications/Weto.app/Contents/MacOS/WetoMenuBar"
printf '#!/bin/bash\nexit 0\n' > "$SANDBOX/Library/PrivilegedHelperTools/com.weto.helper"
chmod +x "$SANDBOX/Applications/Weto.app/Contents/MacOS/WetoMenuBar" \
         "$SANDBOX/Library/PrivilegedHelperTools/com.weto.helper"

# launchctl подменяется журналирующей заглушкой: контракт проверяет файлы
# и порядок вызовов, а не поведение launchd. `asuser <uid> <команда…>` выполняет
# команду — так в песочнице отрабатывают записи от имени пользователя.
cat > "$SANDBOX/bin/launchctl" <<'STUB'
#!/bin/bash
echo "$*" >> "$WETO_LAUNCHCTL_LOG"
case "${1:-}" in
    asuser) shift 2; exec "$@" ;;
    bootstrap) case "${2:-}" in gui/*) [ -z "${WETO_LAUNCHCTL_FAIL_BOOTSTRAP_GUI:-}" ] || exit 1 ;; esac ;;
    print)  exit "${WETO_LAUNCHCTL_PRINT_STATUS:-0}" ;;
esac
exit 0
STUB

# `sudo -u <пользователь> <команда…>`: домашний каталог открыт на запись только
# на время команды. Это и есть «процесс пользователя»: root-скрипт вне этой
# заглушки писать в домашний каталог не может.
#
# Обратное тоже проверяется: настоящий пользователь не пишет ни в /Library, ни в /var/db,
# а песочница этого не воспроизводит (каталоги принадлежат тому же, кто запускает тест).
# Поэтому заглушка отказывает любой команде, чей аргумент — путь в песочнице вне дома:
# так plist демона, отправленный «от пользователя», падает, как падал бы на настоящей системе.
cat > "$SANDBOX/bin/sudo" <<'STUB'
#!/bin/bash
echo "sudo $*" >> "$WETO_SUDO_LOG"
[ "${1:-}" = "-u" ] || { echo "sudo без -u" >&2; exit 2; }
shift 2
[ -z "${WETO_SUDO_FAIL:-}" ] || { echo "sudo: отказ по условию теста" >&2; exit 1; }
for arg in "$@"; do
    case "$arg" in
        "$WETO_TEST_SANDBOX"/*)
            case "$arg" in
                "$WETO_INSTALL_HOME"/*) ;;
                *) echo "sudo: пользователь не может писать вне домашнего каталога: $arg" >&2; exit 13 ;;
            esac ;;
    esac
done
chmod -R u+w "$WETO_INSTALL_HOME"
"$@"
status=$?
chmod -R u-w "$WETO_INSTALL_HOME"
exit "$status"
STUB

cat > "$SANDBOX/bin/chown" <<'STUB'
#!/bin/bash
echo "$*" >> "$WETO_CHOWN_LOG"
exit 0
STUB

# codesign -d --verbose=4: хэш печатается в стандартный поток ошибок, как у настоящего.
cat > "$SANDBOX/bin/codesign" <<'STUB'
#!/bin/bash
echo "codesign $*" >> "$WETO_CODESIGN_LOG"
[ -z "${WETO_CODESIGN_FAIL:-}" ] || exit 1
{
    echo "Identifier=com.weto.app"
    echo "CDHash=${WETO_CDHASH:-3d8d2e5be50d86f53ed0ed5d054a4506361c3220}"
    echo "Signature=adhoc"
} >&2
STUB

cat > "$SANDBOX/bin/security" <<'STUB'
#!/bin/bash
echo "$*" >> "$WETO_SECURITY_LOG"
exit "${WETO_SECURITY_STATUS:-0}"
STUB
chmod +x "$SANDBOX"/bin/*

AGENT_PLIST="$SANDBOX/home/Library/LaunchAgents/com.weto.app.plist"
DAEMON_PLIST="$SANDBOX/Library/LaunchDaemons/com.weto.helper.plist"
PIN_DIR="$SANDBOX/var/db/weto"
PIN="$PIN_DIR/client-cdhash"

export WETO_TEST_SANDBOX="$SANDBOX"
export WETO_INSTALL_ROOT="$SANDBOX"
export WETO_INSTALL_HOME="$SANDBOX/home"
export WETO_CONSOLE_USER="$(id -un)"
export WETO_LAUNCHCTL="$SANDBOX/bin/launchctl"
export WETO_SUDO="$SANDBOX/bin/sudo"
export WETO_CHOWN="$SANDBOX/bin/chown"
export WETO_CODESIGN="$SANDBOX/bin/codesign"
export WETO_SECURITY="$SANDBOX/bin/security"
export WETO_KILLALL="/usr/bin/true"
export WETO_LAUNCHCTL_LOG="$SANDBOX/launchctl.log"
export WETO_SUDO_LOG="$SANDBOX/sudo.log"
export WETO_CHOWN_LOG="$SANDBOX/chown.log"
export WETO_CODESIGN_LOG="$SANDBOX/codesign.log"
export WETO_SECURITY_LOG="$SANDBOX/security.log"

reset_logs() {
    : > "$WETO_LAUNCHCTL_LOG"
    : > "$WETO_SUDO_LOG"
    : > "$WETO_CHOWN_LOG"
    : > "$WETO_CODESIGN_LOG"
    : > "$WETO_SECURITY_LOG"
}
reset_logs

# Домашний каталог закрывается на запись сразу: каждая запись в него дальше
# обязана пройти через заглушку sudo.
chmod -R u-w "$SANDBOX/home"

identity() {
    # Инода, время правки и размер: пересозданный файл меняет иноду, даже если
    # содержимое совпало байт в байт.
    /usr/bin/stat -f '%i %m %z' "$1"
}

# Вызовы launchctl, которые не обёртка `asuser`: только то, что действительно просили.
direct_calls() {
    grep -v '^asuser ' "$WETO_LAUNCHCTL_LOG" || true
}

echo "=== первая установка ==="
bash scripts/preinstall >/dev/null || fail "preinstall упал на первой установке"
bash scripts/postinstall >/dev/null || fail "postinstall упал на первой установке"

[ -f "$AGENT_PLIST" ] || fail "postinstall не создал агент автозапуска"
[ -f "$DAEMON_PLIST" ] || fail "postinstall не создал LaunchDaemon демона обновления"

AGENT_BEFORE="$(identity "$AGENT_PLIST")"
DAEMON_BEFORE="$(identity "$DAEMON_PLIST")"

# --- 2. root не пишет в домашний каталог ---------------------------------------
grep -q '^sudo -u '"$WETO_CONSOLE_USER" "$WETO_SUDO_LOG" \
    || fail "агент записан не процессом пользователя (sudo -u <пользователь>)"
grep -q "^asuser $(id -u) $WETO_SUDO -u $WETO_CONSOLE_USER" "$WETO_LAUNCHCTL_LOG" \
    || fail "запись пользователю идёт мимо launchctl asuser <uid> sudo -u <пользователь>"
if grep -q "$SANDBOX/home" "$WETO_CHOWN_LOG"; then
    fail "postinstall делает chown от root по пути в домашнем каталоге: $(grep "$SANDBOX/home" "$WETO_CHOWN_LOG")"
fi
[ ! -w "$SANDBOX/home/Library/LaunchAgents" ] \
    || fail "домашний каталог остался открытым на запись — проверка записи от root недействительна"
# Обратная сторона: /Library/LaunchDaemons принадлежит root, пользователь туда писать не может.
# Plist демона пишет сам root, а не процесс пользователя.
if grep -q "$SANDBOX/Library" "$WETO_SUDO_LOG"; then
    fail "системный файл записан от имени пользователя: $(grep "$SANDBOX/Library" "$WETO_SUDO_LOG")"
fi
[ "$(grep -c '^sudo ' "$WETO_SUDO_LOG")" = "1" ] \
    || fail "от имени пользователя пишется не один файл (агент): $(cat "$WETO_SUDO_LOG")"
grep -q "root:wheel $SANDBOX/Library/LaunchDaemons/" "$WETO_CHOWN_LOG" \
    || fail "plist демона не отдан root до подмены файла"
if ls -A "$SANDBOX/Library/LaunchDaemons" | grep -v '^com\.weto\.helper\.plist$' | grep -q .; then
    fail "в LaunchDaemons остался посторонний файл: $(ls -A "$SANDBOX/Library/LaunchDaemons")"
fi
[ "$(/usr/bin/stat -f '%Lp' "$DAEMON_PLIST")" = "644" ] || fail "права plist демона должны быть 644"
# Временные файлы записи не остаются.
if ls -A "$SANDBOX/home/Library/LaunchAgents" | grep -v '^com\.weto\.app\.plist$' | grep -q .; then
    fail "в LaunchAgents остался посторонний файл: $(ls -A "$SANDBOX/home/Library/LaunchAgents")"
fi
[ "$(/usr/bin/stat -f '%Lp' "$AGENT_PLIST")" = "444" ] || [ "$(/usr/bin/stat -f '%Lp' "$AGENT_PLIST")" = "644" ] \
    || fail "права агента неожиданные"
plutil -lint "$AGENT_PLIST" >/dev/null || fail "plist агента не читается как plist"

# --- 4. закрепление cdhash и право на удаление ----------------------------------
[ -f "$PIN" ] || fail "postinstall не закрепил cdhash приложения ($PIN)"
[ "$(cat "$PIN")" = "3d8d2e5be50d86f53ed0ed5d054a4506361c3220" ] \
    || fail "в закреплении не тот cdhash: $(cat "$PIN")"
[ "$(/usr/bin/stat -f '%Lp' "$PIN")" = "600" ] || fail "закрепление должно быть 0600, а не $(/usr/bin/stat -f '%Lp' "$PIN")"
[ "$(/usr/bin/stat -f '%Lp' "$PIN_DIR")" = "700" ] || fail "каталог закрепления должен быть 0700"
grep -q "codesign -d --verbose=4 $SANDBOX/Applications/Weto.app" "$WETO_CODESIGN_LOG" \
    || fail "cdhash взят не у установленного приложения"
grep -qx 'authorizationdb write com.weto.helper.uninstall authenticate-admin' "$WETO_SECURITY_LOG" \
    || fail "право com.weto.helper.uninstall не зарегистрировано с правилом «администратор»"
grep -q "root:wheel $PIN_DIR" "$WETO_CHOWN_LOG" || fail "каталог закрепления не отдан root"
if ls -A "$PIN_DIR" | grep -v '^client-cdhash$' | grep -q .; then
    fail "в каталоге закрепления остались временные файлы"
fi

# --- 3. демон: AbandonProcessGroup, перезапуск в самом конце ---------------------
[ "$(plutil -extract AbandonProcessGroup raw "$DAEMON_PLIST" 2>/dev/null)" = "true" ] \
    || fail "в plist демона нет AbandonProcessGroup = true: установщик — потомок демона и умер бы вместе с ним"

# Последние два прямых вызова postinstall — выгрузка и загрузка демона, и после них
# больше ничего: перезапуск «в самом конце».
LAST_TWO="$(direct_calls | tail -n 2)"
[ "$LAST_TWO" = "$(printf 'bootout system/com.weto.helper\nbootstrap system %s' "$DAEMON_PLIST")" ] \
    || fail "демон не перезапускается в самом конце postinstall; последние вызовы: $LAST_TWO"

# Секунда паузы: `stat -f %m` отдаёт целые секунды, и правка внутри той же
# секунды прошла бы незамеченной.
sleep 1

echo "=== обновление: preinstall ==="
reset_logs
bash scripts/preinstall >/dev/null || fail "preinstall упал на обновлении"

[ -f "$AGENT_PLIST" ] \
    || fail "preinstall удалил агент автозапуска — BTM заведёт новую запись и спросит разрешение заново"
[ "$AGENT_BEFORE" = "$(identity "$AGENT_PLIST")" ] \
    || fail "preinstall тронул файл агента: было «${AGENT_BEFORE}», стало «$(identity "$AGENT_PLIST")»"

# --- 3. preinstall не выгружает демон ------------------------------------------
# Демон — тот, кто запустил установку: выгрузка в preinstall убивала его, а с ним
# и установщик, и оставляла обновление без демона, если дальше что-то падало.
if grep -q 'com\.weto\.helper' "$WETO_LAUNCHCTL_LOG"; then
    fail "preinstall трогает демон обновления: $(grep 'com\.weto\.helper' "$WETO_LAUNCHCTL_LOG")"
fi
grep -q 'bootout gui/' "$WETO_LAUNCHCTL_LOG" \
    || fail "preinstall перестал выгружать агент приложения перед подменой бандла"

echo "=== обновление: postinstall ==="
reset_logs
bash scripts/postinstall >/dev/null || fail "postinstall упал на обновлении"

AGENT_AFTER="$(identity "$AGENT_PLIST")"
DAEMON_AFTER="$(identity "$DAEMON_PLIST")"

[ "$AGENT_BEFORE" = "$AGENT_AFTER" ] \
    || fail "агент пересоздан при обновлении: было «${AGENT_BEFORE}», стало «${AGENT_AFTER}»"
[ "$DAEMON_BEFORE" = "$DAEMON_AFTER" ] \
    || fail "LaunchDaemon пересоздан при обновлении: было «${DAEMON_BEFORE}», стало «${DAEMON_AFTER}»"
[ ! -s "$WETO_SUDO_LOG" ] \
    || fail "на обновлении агент не менялся, а postinstall всё равно писал от имени пользователя: $(cat "$WETO_SUDO_LOG")"

# Идемпотентности нельзя добиться, не написав ничего вовсе: содержимое обязано
# указывать на установленное.
grep -q "$SANDBOX/Applications/Weto.app/Contents/MacOS/WetoMenuBar" "$AGENT_PLIST" \
    || fail "агент не указывает на установленный бинарник"
grep -q "com.weto.helper" "$DAEMON_PLIST" \
    || fail "в plist демона нет его MachService"

# Закрепление обновляется на каждой установке: у новой сборки другой cdhash.
echo "=== новая сборка приложения: закрепление обновляется ==="
reset_logs
WETO_CDHASH="aaaabbbbccccddddeeeeffff0000111122223333" bash scripts/postinstall >/dev/null \
    || fail "postinstall упал при новой сборке"
[ "$(cat "$PIN")" = "aaaabbbbccccddddeeeeffff0000111122223333" ] \
    || fail "закрепление не обновилось на новый cdhash: $(cat "$PIN")"
sleep 1

# Сменился путь к бинарнику — файл обязан обновиться, иначе автозапуск указывает
# в пустоту. Проверка ровно противоположная предыдущим: «не трогать» относится
# только к совпадающему содержимому.
mkdir -p "$SANDBOX/moved/Applications/Weto.app/Contents/MacOS" \
         "$SANDBOX/moved/Library/PrivilegedHelperTools" \
         "$SANDBOX/moved/Library/LaunchDaemons"
cp "$SANDBOX/Applications/Weto.app/Contents/MacOS/WetoMenuBar" \
   "$SANDBOX/moved/Applications/Weto.app/Contents/MacOS/WetoMenuBar"
cp "$SANDBOX/Library/PrivilegedHelperTools/com.weto.helper" \
   "$SANDBOX/moved/Library/PrivilegedHelperTools/com.weto.helper"
reset_logs
WETO_INSTALL_ROOT="$SANDBOX/moved" bash scripts/postinstall >/dev/null \
    || fail "postinstall упал при смене пути бандла"
grep -q "$SANDBOX/moved/Applications/Weto.app/Contents/MacOS/WetoMenuBar" "$AGENT_PLIST" \
    || fail "postinstall не переписал агент при смене пути к бинарнику"
grep -q '^sudo -u ' "$WETO_SUDO_LOG" || fail "агент при смене пути переписан не процессом пользователя"

# --- 3. сбой установки не оставляет демон выключенным -----------------------------
echo "=== сбой postinstall: демон поднимается обратно ==="

# Сбой посреди скрипта: приложение не подписывается — cdhash взять неоткуда.
reset_logs
export WETO_LAUNCHCTL_PRINT_STATUS=1     # демон «не загружен»
if WETO_CODESIGN_FAIL=1 bash scripts/postinstall >/dev/null 2>&1; then
    fail "postinstall не упал, хотя cdhash приложения получить не удалось"
fi
direct_calls | grep -qx "bootstrap system $DAEMON_PLIST" \
    || fail "после сбоя postinstall демон не поднят обратно (trap … EXIT); вызовы: $(direct_calls | tr '\n' ';')"

# Демон уже загружен — второй загрузкой его не трогаем.
reset_logs
export WETO_LAUNCHCTL_PRINT_STATUS=0
if WETO_CODESIGN_FAIL=1 bash scripts/postinstall >/dev/null 2>&1; then
    fail "postinstall не упал (демон загружен)"
fi
if direct_calls | grep -q '^bootstrap system'; then
    fail "демон был загружен, а trap загрузил его ещё раз"
fi

# Сбой в самом начале, до всякой работы: нет пользователя графического сеанса.
reset_logs
export WETO_LAUNCHCTL_PRINT_STATUS=1
if WETO_CONSOLE_USER=root bash scripts/postinstall >/dev/null 2>&1; then
    fail "postinstall не упал без пользователя графического сеанса"
fi
direct_calls | grep -qx "bootstrap system $DAEMON_PLIST" \
    || fail "после раннего сбоя демон не поднят обратно"

# --- 2. закрепление не зависит от шагов, которые могут упасть ----------------------
# У новой сборки приложения новый cdhash, и старое закрепление при уже новом Weto.app
# отвергало бы его навсегда: демон принял бы только прежнюю сборку. Поэтому cdhash
# закрепляется сразу после проверки бинарника, до шагов, зависящих от пользователя
# и от launchd; любой ранний сбой оставляет закрепление уже новым.
echo "=== ранний сбой: закрепление уже новое ==="
NEW_HASH="0123456789abcdef0123456789abcdef01234567"
reset_logs
if WETO_CDHASH="$NEW_HASH" WETO_CONSOLE_USER=root bash scripts/postinstall >/dev/null 2>&1; then
    fail "postinstall не упал без пользователя графического сеанса (закрепление)"
fi
[ "$(cat "$PIN")" = "$NEW_HASH" ] \
    || fail "ранний сбой (нет пользователя) оставил старое закрепление: $(cat "$PIN")"

NEWER_HASH="fedcba9876543210fedcba9876543210fedcba98"
reset_logs
if WETO_CDHASH="$NEWER_HASH" WETO_INSTALL_HOME="$SANDBOX/нет-такого-дома" bash scripts/postinstall >/dev/null 2>&1; then
    fail "postinstall не упал без домашнего каталога"
fi
[ "$(cat "$PIN")" = "$NEWER_HASH" ] \
    || fail "ранний сбой (нет HOME) оставил старое закрепление: $(cat "$PIN")"

LAST_HASH="00112233445566778899aabbccddeeff00112233"
reset_logs
export WETO_LAUNCHCTL_FAIL_BOOTSTRAP_GUI=1
if WETO_CDHASH="$LAST_HASH" bash scripts/postinstall >/dev/null 2>&1; then
    fail "postinstall не упал при отказе bootstrap агента"
fi
unset WETO_LAUNCHCTL_FAIL_BOOTSTRAP_GUI
[ "$(cat "$PIN")" = "$LAST_HASH" ] \
    || fail "отказ bootstrap агента оставил старое закрепление: $(cat "$PIN")"

# --- 1. сбой записи не глотается ----------------------------------------------------
# Раньше `write_if_changed … || true` гасил и «не менялся», и «не записался»: свежая
# установка падала позже и далеко от причины, а при обновлении старый plist оставался
# навсегда. Теперь это разные коды, и сбой записи прерывает установку.
echo "=== сбой записи файла: установка прерывается ==="
reset_logs
if WETO_INSTALL_ROOT="$SANDBOX/moved" WETO_SUDO_FAIL=1 bash scripts/postinstall >/dev/null 2>&1; then
    fail "postinstall не упал, хотя агент записать не удалось (сбой записи проглочен)"
fi
# Файл демона: каталог закрыт на запись для самого процесса — root-запись не удалась.
if [ "$(id -u)" != "0" ]; then
    DAEMON_BACKUP="$(cat "$DAEMON_PLIST")"
    rm -f "$DAEMON_PLIST"
    chmod u-w "$SANDBOX/Library/LaunchDaemons"
    reset_logs
    if bash scripts/postinstall >/dev/null 2>&1; then
        chmod u+w "$SANDBOX/Library/LaunchDaemons"
        fail "postinstall не упал, хотя plist демона записать не удалось (сбой записи проглочен)"
    fi
    chmod u+w "$SANDBOX/Library/LaunchDaemons"
    printf '%s\n' "$DAEMON_BACKUP" > "$DAEMON_PLIST"
fi

# Успешная установка trap'ом ничего лишнего не делает: демон загружен ровно один раз.
reset_logs
export WETO_LAUNCHCTL_PRINT_STATUS=1
bash scripts/postinstall >/dev/null || fail "postinstall упал в сбойной проверке успеха"
[ "$(direct_calls | grep -c '^bootstrap system')" = "1" ] \
    || fail "на успешной установке демон загружен не один раз: $(direct_calls | tr '\n' ';')"
unset WETO_LAUNCHCTL_PRINT_STATUS

# Мусор вместо cdhash не закрепляется.
reset_logs
BEFORE_PIN="$(cat "$PIN")"
if OUTPUT="$(WETO_CDHASH='abc" or anchor apple' bash -x scripts/postinstall 2>&1)"; then
    printf '%s\n' "$OUTPUT" | tail -40 >&2
    echo "--- codesign: $(cat "$WETO_CODESIGN_LOG")" >&2
    fail "postinstall принял мусор за cdhash"
fi
[ "$(cat "$PIN")" = "$BEFORE_PIN" ] || fail "мусор записан в закрепление"

echo "✓ установка идемпотентна, не пишет от root в домашний каталог и не оставляет демон выключенным"
