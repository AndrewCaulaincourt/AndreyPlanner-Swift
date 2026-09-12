#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")" && pwd)"
cd "$ROOT"
mkdir -p "$ROOT/Docs"
# The log contains compiler diagnostics, not task contents or conversations.
if bash "$ROOT/Scripts/build.sh" --install 2>&1 | tee "$ROOT/Docs/build-last.log"; then
    printf '\nМожно закрыть это окно Терминала.\n'
else
    printf '\nУстановка остановлена. Данные планировщика не удалены.\n'
    printf 'Диагностика: %s/Docs/build-last.log\n' "$ROOT"
    exit 1
fi
