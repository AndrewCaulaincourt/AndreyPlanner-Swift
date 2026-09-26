#!/bin/bash
# Local, auditable build. No sudo, network downloads, security-policy changes, or database deletion.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
MODE="${1:---build-only}"
case "$MODE" in --install|--build-only) ;; *) echo "Usage: bash Scripts/build.sh [--install|--build-only]"; exit 2 ;; esac
if [ "$(uname -s)" != Darwin ]; then
    echo "Для .app нужна macOS. В Linux доступны только: swift test и PlannerTool."
    exit 1
fi
MAC_MAJOR="$(/usr/bin/sw_vers -productVersion | cut -d. -f1)"
if [ "$MAC_MAJOR" -lt 13 ]; then
    echo "Эта версия использует SwiftUI для macOS 13 Ventura или новее. Текущая система: $(sw_vers -productVersion)"
    exit 1
fi
if ! /usr/bin/xcode-select -p >/dev/null 2>&1; then
    printf '\nНужны инструменты Apple. Выполни отдельно:\n  xcode-select --install\n'
    printf 'Дождись завершения установки и снова запусти Install.command.\n'
    exit 1
fi
SWIFT="$(/usr/bin/xcrun --find swift)"
if ! /usr/bin/xcrun --sdk macosx --show-sdk-path >/dev/null 2>&1; then
    echo "Не найден macOS SDK. Установи совместимые Command Line Tools или Xcode."
    exit 1
fi
VERSION="$($SWIFT --version | head -1)"
if [[ "$VERSION" =~ Swift[[:space:]]version[[:space:]]([0-9]+)\.([0-9]+) ]]; then
    MAJOR="${BASH_REMATCH[1]}"; MINOR="${BASH_REMATCH[2]}"
    if [ "$MAJOR" -lt 5 ] || { [ "$MAJOR" -eq 5 ] && [ "$MINOR" -lt 9 ]; }; then
        echo "Нужен Swift 5.9 или новее (Command Line Tools/Xcode 15+). Найден: $VERSION"; exit 1
    fi
else
    echo "Не удалось определить версию Swift: $VERSION"; exit 1
fi
printf '\n  Планировщик Андрея · SwiftUI 0.6.0\n  %s\n\n' "$VERSION"
echo "1/4  Проверяю Swift-ядро…"
"$SWIFT" test -j 4

echo "2/4  Собираю нативный интерфейс для этого Mac…"
"$SWIFT" build -c release --product AndreyPlannerApp -j 4
BIN_DIR="$("$SWIFT" build -c release --show-bin-path)"
APP="$ROOT/dist/AndreyPlanner.app"
# Only replace a bundle in our own build output directory, never the data directory.
mkdir -p "$ROOT/dist"
if [ -e "$APP" ]; then
    ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP/Contents/Info.plist" 2>/dev/null || true)"
    if [ "$ID" != local.andrey.planner ]; then echo "Неизвестное содержимое dist/AndreyPlanner.app — остановка."; exit 1; fi
    rm -rf "$APP"
fi
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/AndreyPlannerApp" "$APP/Contents/MacOS/AndreyPlannerApp"
cp "$ROOT/Resources/Info.plist" "$APP/Contents/Info.plist"
chmod 755 "$APP/Contents/MacOS/AndreyPlannerApp"
/usr/bin/plutil -lint "$APP/Contents/Info.plist"

echo "3/4  Создаю значок и локальную подпись…"
ICONSET="$ROOT/.build/PlannerIcon.iconset"
"$SWIFT" "$ROOT/Tools/MakeIcon.swift" "$ICONSET"
/usr/bin/iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
/usr/bin/codesign --force --sign - --timestamp=none "$APP"
/usr/bin/codesign --verify --strict --verbose=2 "$APP"

if [ "$MODE" = --build-only ]; then
    echo "4/4  Сборка готова: $APP"
    exit 0
fi

echo "4/4  Устанавливаю в папку приложений твоей учётной записи…"
DEST_PARENT="$HOME/Applications"
DEST="$DEST_PARENT/AndreyPlanner.app"
mkdir -p "$DEST_PARENT"
if /usr/bin/pgrep -f '/Contents/MacOS/AndreyPlannerApp([[:space:]]|$)' >/dev/null 2>&1; then
    echo "Планировщик уже открыт. Закрой его через ⌘Q и повтори установку."
    echo "Собранный файл остаётся в $APP"; exit 1
fi
STAGE="$(mktemp -d "$DEST_PARENT/.AndreyPlanner-install.XXXXXX")"
trap 'if [ -n "${STAGE:-}" ] && [ -d "$STAGE" ]; then rm -rf "$STAGE"; fi' EXIT
/usr/bin/ditto "$APP" "$STAGE/AndreyPlanner.app"
/usr/bin/codesign --verify --strict "$STAGE/AndreyPlanner.app"
PREVIOUS=""
if [ -e "$DEST" ]; then
    ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$DEST/Contents/Info.plist" 2>/dev/null || true)"
    if [ "$ID" != local.andrey.planner ]; then echo "Уже есть другое приложение с таким именем. Ничего не заменено."; exit 1; fi
    mkdir -p "$DEST_PARENT/.AndreyPlanner-PreviousBuilds"
    PREVIOUS="$DEST_PARENT/.AndreyPlanner-PreviousBuilds/AndreyPlanner-$(date +%Y%m%d-%H%M%S)-$$.app"
    mv "$DEST" "$PREVIOUS"
fi
if ! mv "$STAGE/AndreyPlanner.app" "$DEST"; then
    if [ -n "$PREVIOUS" ]; then mv "$PREVIOUS" "$DEST"; fi
    echo "Не удалось установить приложение. Предыдущая версия возвращена."; exit 1
fi
printf '\nГотово: %s\nБаза данных не удалялась и не переносилась.\n' "$DEST"
printf 'Дальше запускай приложение из Finder или Dock. Терминал держать открытым не нужно.\n\n'
/usr/bin/open "$DEST"
