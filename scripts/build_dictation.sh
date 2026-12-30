#!/bin/bash
#
# build_dictation.sh — сборка и установка программы диктовки Transcribe Dictation (FEAT-9).
#
# Собирает Swift-пакет dictation/ (без Xcode, хватает Command Line Tools), складывает
# «Transcribe Dictation.app», подписывает и ставит в ~/Applications. Заодно кладёт свежий
# scripts/dictation_server.py в папку приложения Transcribe (сервер распознавания).
#
# Подпись: сертификатом «Transcribe Local Code Signing» из связки ключей, если он есть —
# тогда macOS опознаёт программу по сертификату и разрешения (Микрофон, Универсальный
# доступ, Мониторинг ввода) переживают пересборки. Без него — ad-hoc подпись, и после
# каждой пересборки macOS спросит разрешения заново.
#
# Использование: bash scripts/build_dictation.sh [--no-install] [--open] [--create-cert]
#   --create-cert — если сертификата нет, создать его в связке ключей «Вход» (самоподписанный,
#                   только для подписи программ, 10 лет; закрытый ключ не покидает связку ключей).

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PKG="$ROOT/dictation"
OUT="$PKG/build"
APP_NAME="Transcribe Dictation.app"
APP="$OUT/$APP_NAME"
DEST_DIR="$HOME/Applications"
INSTALL_DIR="$HOME/Library/Application Support/Transcribe"
IDENTITY_NAME="Transcribe Local Code Signing"
DO_INSTALL=1
DO_OPEN=0
DO_CERT=0
for arg in "$@"; do
    case "$arg" in
        --no-install) DO_INSTALL=0 ;;
        --open) DO_OPEN=1 ;;
        --create-cert) DO_CERT=1 ;;
        *) echo "Неизвестный параметр: $arg" >&2; exit 2 ;;
    esac
done

command -v swift >/dev/null 2>&1 || { echo "Нет swift: установите Command Line Tools (xcode-select --install)" >&2; exit 1; }

echo "→ Сборка Swift-пакета (release)…"
(cd "$PKG" && swift build -c release --product TranscribeDictation 2>&1 | grep -vE "ld: warning: search path" || true)
BIN="$PKG/.build/release/TranscribeDictation"
[ -x "$BIN" ] || { echo "Сборка не удалась: нет $BIN" >&2; exit 1; }

echo "→ Сборка $APP_NAME…"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/TranscribeDictation"
cp "$PKG/Info.plist" "$APP/Contents/Info.plist"
cp "$PKG/Icon/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"  # рисует dictation/Icon/make_icon.swift

have_identity() { grep -q "\"$IDENTITY_NAME\"" <<< "$(security find-identity -p codesigning 2>/dev/null)"; }

create_cert() {  # самоподписанный сертификат подписи кода → связка ключей «Вход»
    local d pass
    d="$(mktemp -d)"
    chmod 700 "$d"
    cat > "$d/cert.cnf" <<CNF
[ req ]
distinguished_name = dn
x509_extensions = ext
prompt = no
[ dn ]
CN = $IDENTITY_NAME
O = Local
[ ext ]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
subjectKeyIdentifier = hash
CNF
    pass="$(/usr/bin/openssl rand -hex 16)"
    /usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -keyout "$d/key.pem" -out "$d/cert.pem" \
        -days 3650 -config "$d/cert.cnf" >/dev/null 2>&1 \
        && /usr/bin/openssl pkcs12 -export -inkey "$d/key.pem" -in "$d/cert.pem" -name "$IDENTITY_NAME" \
            -out "$d/id.p12" -passout "pass:$pass" \
        && security import "$d/id.p12" -k "$HOME/Library/Keychains/login.keychain-db" -P "$pass" -T /usr/bin/codesign >/dev/null
    local rc=$?
    rm -rf "$d"
    return $rc
}

if ! have_identity && [ "$DO_CERT" = "1" ]; then
    echo "→ Создаю сертификат «$IDENTITY_NAME» в связке ключей «Вход»…"
    echo "  macOS может спросить, разрешить ли codesign доступ к ключу: введите пароль и «Разрешать всегда»."
    create_cert || echo "⚠ Сертификат не создан — будет ad-hoc подпись"
fi

IDENTITY="-"
if grep -q "\"$IDENTITY_NAME\"" <<< "$(security find-identity -p codesigning 2>/dev/null)"; then
    IDENTITY="$IDENTITY_NAME"
    echo "→ Подпись сертификатом «$IDENTITY_NAME»…"
else
    echo "⚠ Сертификата «$IDENTITY_NAME» нет — ad-hoc подпись (разрешения придётся выдавать после каждой сборки)"
fi
codesign --force --timestamp=none --identifier local.transcribe.dictation -s "$IDENTITY" "$APP"
codesign --verify --strict "$APP"

if [ "$DO_INSTALL" = "1" ]; then
    # Сервер распознавания — атомарно (mv), чтобы не сломать идущую диктовку.
    if [ -d "$INSTALL_DIR/bin" ]; then
        tmp="$INSTALL_DIR/bin/.dictation_server.py.$$"
        cp "$ROOT/scripts/dictation_server.py" "$tmp" && mv -f "$tmp" "$INSTALL_DIR/bin/dictation_server.py"
        echo "✓ Сервер распознавания обновлён: $INSTALL_DIR/bin/dictation_server.py"
    else
        echo "⚠ Нет $INSTALL_DIR/bin — сначала установите Transcribe (install.sh с WITH_GIGAAM_V4=1)"
    fi
    # Запущенную копию программы и сервер останавливаем, чтобы подхватились новые версии.
    pkill -x TranscribeDictation 2>/dev/null || true
    pkill -f "Transcribe/bin/dictation_server.py" 2>/dev/null || true
    # Ждём, пока старая копия завершится: иначе open попадёт в уходящий процесс (ошибка -600).
    for _ in $(seq 1 30); do pgrep -x TranscribeDictation >/dev/null || break; sleep 0.1; done
    mkdir -p "$DEST_DIR"
    rm -rf "${DEST_DIR:?}/$APP_NAME"
    cp -R "$APP" "$DEST_DIR/"
    echo "✓ Установлено: $DEST_DIR/$APP_NAME"
    [ "$DO_OPEN" = "1" ] && open "$DEST_DIR/$APP_NAME"
else
    echo "✓ Собрано: $APP"
    [ "$DO_OPEN" = "1" ] && open "$APP"
fi
exit 0
