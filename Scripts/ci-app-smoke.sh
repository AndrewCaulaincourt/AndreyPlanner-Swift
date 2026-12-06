#!/bin/bash
# Installs the packaged application into an isolated Applications directory and
# launches it through Launch Services with a fail-closed QA database.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SOURCE_APP="${1:-$ROOT/dist/AndreyPlanner.app}"
EXPECTED_INFO="$ROOT/Resources/Info.plist"
RUNNER_TEMP_ROOT="${RUNNER_TEMP:-/private/tmp}"
PRODUCTION_DATABASE="$HOME/Library/Application Support/AndreyPlanner/planner.sqlite3"
APP_PID=""
INSTALL_ROOT=""
QA_DIRECTORY=""

fail() {
    printf 'CI app smoke failed: %s\n' "$*" >&2
    for diagnostic_file in "${READY_LOG:-}" "${ERROR_LOG:-}"; do
        if [ -n "$diagnostic_file" ] && [ -s "$diagnostic_file" ]; then
            printf '%s\n' "--- $(/usr/bin/basename "$diagnostic_file") ---" >&2
            /usr/bin/tail -n 80 "$diagnostic_file" >&2 || true
        fi
    done
    exit 1
}

remove_owned_temporary_directory() {
    local candidate="$1"
    local required_prefix="$2"
    [ -n "$candidate" ] || return 0
    case "$candidate" in
        "$required_prefix"*) ;;
        *) return 0 ;;
    esac
    [ -d "$candidate" ] || return 0
    [ ! -L "$candidate" ] || return 0
    [ "$(/usr/bin/stat -f %u "$candidate")" = "$(/usr/bin/id -u)" ] || return 0
    /bin/rm -rf -- "$candidate"
}

cleanup() {
    local exit_status=$?
    trap - EXIT INT TERM
    if [ -n "$APP_PID" ] && /bin/kill -0 "$APP_PID" 2>/dev/null; then
        /bin/kill -TERM "$APP_PID" 2>/dev/null || true
        for _ in {1..20}; do
            /bin/kill -0 "$APP_PID" 2>/dev/null || break
            /bin/sleep 0.1
        done
        if /bin/kill -0 "$APP_PID" 2>/dev/null; then
            /bin/kill -KILL "$APP_PID" 2>/dev/null || true
        fi
    fi
    remove_owned_temporary_directory "$QA_DIRECTORY" "/private/tmp/andreyplanner-qa-ci-"
    remove_owned_temporary_directory "$INSTALL_ROOT" "${RUNNER_TEMP_ROOT%/}/andreyplanner-ci-install."
    exit "$exit_status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

find_installed_app_pid() {
    local candidate_pid
    local candidate_command
    while read -r candidate_pid candidate_command; do
        if [ "$candidate_command" = "$APP_EXECUTABLE" ] ||
           [[ "$candidate_command" == "$APP_EXECUTABLE "* ]]; then
            printf '%s\n' "$candidate_pid"
            return 0
        fi
    done < <(/bin/ps -axo pid=,command=)
    return 1
}

[ "$(/usr/bin/uname -s)" = "Darwin" ] || fail "macOS is required."
case "$RUNNER_TEMP_ROOT" in /*) ;; *) fail "RUNNER_TEMP must be an absolute path." ;; esac
[ -d "$RUNNER_TEMP_ROOT" ] || fail "RUNNER_TEMP does not exist: $RUNNER_TEMP_ROOT"
[ "${CI:-}" != "true" ] || { [ ! -e "$PRODUCTION_DATABASE" ] && [ ! -L "$PRODUCTION_DATABASE" ]; } ||
    fail "A production database exists on the CI runner; refusing to start the smoke test."
[ -d "$SOURCE_APP" ] || fail "Application bundle not found: $SOURCE_APP"
[ ! -L "$SOURCE_APP" ] || fail "Application bundle must not be a symbolic link."
[ -f "$EXPECTED_INFO" ] || fail "Expected Info.plist is missing."

SOURCE_INFO="$SOURCE_APP/Contents/Info.plist"
SOURCE_EXECUTABLE="$SOURCE_APP/Contents/MacOS/AndreyPlannerApp"
[ -f "$SOURCE_INFO" ] || fail "Packaged Info.plist is missing."
[ -x "$SOURCE_EXECUTABLE" ] || fail "Packaged executable is missing or not executable."

EXPECTED_IDENTIFIER="$(/usr/bin/plutil -extract CFBundleIdentifier raw "$EXPECTED_INFO")"
EXPECTED_VERSION="$(/usr/bin/plutil -extract CFBundleShortVersionString raw "$EXPECTED_INFO")"
EXPECTED_BUILD="$(/usr/bin/plutil -extract CFBundleVersion raw "$EXPECTED_INFO")"
[ "$(/usr/bin/plutil -extract CFBundleIdentifier raw "$SOURCE_INFO")" = "$EXPECTED_IDENTIFIER" ] ||
    fail "Packaged bundle identifier does not match Resources/Info.plist."
[ "$(/usr/bin/plutil -extract CFBundlePackageType raw "$SOURCE_INFO")" = "APPL" ] ||
    fail "Packaged product is not an application bundle."
[ "$(/usr/bin/plutil -extract CFBundleExecutable raw "$SOURCE_INFO")" = "AndreyPlannerApp" ] ||
    fail "Packaged executable metadata is invalid."
[ "$(/usr/bin/plutil -extract CFBundleShortVersionString raw "$SOURCE_INFO")" = "$EXPECTED_VERSION" ] ||
    fail "Packaged version does not match Resources/Info.plist."
[ "$(/usr/bin/plutil -extract CFBundleVersion raw "$SOURCE_INFO")" = "$EXPECTED_BUILD" ] ||
    fail "Packaged build number does not match Resources/Info.plist."
/usr/bin/codesign --verify --strict --verbose=2 "$SOURCE_APP"
SOURCE_SIGNATURE="$(/usr/bin/codesign -dv --verbose=4 "$SOURCE_APP" 2>&1)"
case "$SOURCE_SIGNATURE" in *"flags="*"runtime"*) ;; *) fail "Release bundle does not enable Hardened Runtime." ;; esac
if /usr/bin/codesign -d --entitlements :- "$SOURCE_APP" 2>/dev/null |
    /usr/bin/grep 'com.apple.security.get-task-allow' >/dev/null; then
    fail "Release bundle contains the debug get-task-allow entitlement."
fi
SOURCE_ARCHITECTURES="$(/usr/bin/lipo -archs "$SOURCE_EXECUTABLE")"
case " $SOURCE_ARCHITECTURES " in *" arm64 "*) ;; *) fail "Release bundle is missing arm64." ;; esac
case " $SOURCE_ARCHITECTURES " in *" x86_64 "*) ;; *) fail "Release bundle is missing x86_64." ;; esac
for source_architecture in arm64 x86_64; do
    SOURCE_SYMBOLS=""
    if ! SOURCE_SYMBOLS="$(/usr/bin/nm -arch "$source_architecture" "$SOURCE_EXECUTABLE" 2>/dev/null)"; then
        fail "Cannot inspect release symbols for $source_architecture."
    fi
    case "$SOURCE_SYMBOLS" in *___llvm_profile*)
        fail "Release bundle contains coverage instrumentation in $source_architecture."
        ;;
    esac
done

if /usr/bin/pgrep -x AndreyPlannerApp >/dev/null 2>&1; then
    fail "Another AndreyPlannerApp process is already running; refusing to target it."
fi

INSTALL_ROOT="$(/usr/bin/mktemp -d "${RUNNER_TEMP_ROOT%/}/andreyplanner-ci-install.XXXXXXXX")"
QA_DIRECTORY="$(/usr/bin/mktemp -d "/private/tmp/andreyplanner-qa-ci-XXXXXXXX")"
/bin/chmod 700 "$INSTALL_ROOT" "$QA_DIRECTORY"
[ "$(/usr/bin/stat -f %u "$INSTALL_ROOT")" = "$(/usr/bin/id -u)" ] || fail "Unexpected install directory owner."
[ "$(/usr/bin/stat -f %u "$QA_DIRECTORY")" = "$(/usr/bin/id -u)" ] || fail "Unexpected QA directory owner."

INSTALL_APPLICATIONS="$INSTALL_ROOT/Applications"
INSTALLED_APP="$INSTALL_APPLICATIONS/AndreyPlanner.app"
QA_DATABASE="$QA_DIRECTORY/planner.sqlite3"
/bin/mkdir -m 700 "$INSTALL_APPLICATIONS"
/usr/bin/ditto "$SOURCE_APP" "$INSTALLED_APP"

[ -d "$INSTALLED_APP" ] && [ ! -L "$INSTALLED_APP" ] || fail "Installed bundle is invalid."
INSTALLED_INFO="$INSTALLED_APP/Contents/Info.plist"
APP_EXECUTABLE="$INSTALLED_APP/Contents/MacOS/AndreyPlannerApp"
[ -f "$INSTALLED_APP/Contents/Resources/AppIcon.icns" ] || fail "Installed application icon is missing."
[ -x "$APP_EXECUTABLE" ] || fail "Installed executable is missing or not executable."
[ "$(/usr/bin/plutil -extract CFBundleIdentifier raw "$INSTALLED_INFO")" = "$EXPECTED_IDENTIFIER" ] ||
    fail "Installed bundle identifier changed during installation."
[ "$(/usr/bin/plutil -extract CFBundleShortVersionString raw "$INSTALLED_INFO")" = "$EXPECTED_VERSION" ] ||
    fail "Installed version changed during installation."
[ "$(/usr/bin/plutil -extract CFBundleVersion raw "$INSTALLED_INFO")" = "$EXPECTED_BUILD" ] ||
    fail "Installed build number changed during installation."
[ "$(/usr/bin/shasum -a 256 "$SOURCE_EXECUTABLE" | /usr/bin/awk '{print $1}')" = \
  "$(/usr/bin/shasum -a 256 "$APP_EXECUTABLE" | /usr/bin/awk '{print $1}')" ] ||
    fail "Installed executable differs from the packaged executable."
/usr/bin/codesign --verify --strict --verbose=2 "$INSTALLED_APP"

# `open` routes the bundle through Launch Services, the same subsystem Finder
# uses. The QA argument keeps this smoke test away from the user's live store.
SMOKE_USER_HOME="$QA_DIRECTORY/UserHome"
READY_LOG="$QA_DIRECTORY/ready.log"
ERROR_LOG="$QA_DIRECTORY/stderr.log"
/bin/mkdir -m 700 "$SMOKE_USER_HOME"
/usr/bin/touch "$READY_LOG" "$ERROR_LOG"
/bin/chmod 600 "$READY_LOG" "$ERROR_LOG"
EXPECTED_READY="ANDREYPLANNER_QA_READY /tmp/$(/usr/bin/basename "$QA_DIRECTORY")/planner.sqlite3"
/usr/bin/open -F -g -n \
    -o "$READY_LOG" \
    --stderr "$ERROR_LOG" \
    --env "CFFIXED_USER_HOME=$SMOKE_USER_HOME" \
    --env "ANDREYPLANNER_QA_SMOKE=1" \
    "$INSTALLED_APP" --args --qa-database "$QA_DATABASE"

SCHEMA_VERSION=""
READY_SEEN=""
for _ in {1..160}; do
    if [ -z "$APP_PID" ]; then APP_PID="$(find_installed_app_pid || true)"; fi
    if [ -n "$APP_PID" ] && ! /bin/kill -0 "$APP_PID" 2>/dev/null; then
        fail "The application exited before becoming ready."
    fi
    if [ -f "$QA_DATABASE" ] && [ ! -L "$QA_DATABASE" ]; then
        SCHEMA_VERSION="$(/usr/bin/sqlite3 -readonly -nofollow -cmd '.timeout 2000' \
            "$QA_DATABASE" 'PRAGMA user_version;' 2>/dev/null || true)"
    fi
    if /usr/bin/grep -Fqx "$EXPECTED_READY" "$READY_LOG"; then READY_SEEN="yes"; fi
    [ "$SCHEMA_VERSION" = "16" ] && [ "$READY_SEEN" = "yes" ] && break
    /bin/sleep 0.25
done

[ -n "$APP_PID" ] || fail "Launch Services did not start the installed executable."
/bin/kill -0 "$APP_PID" 2>/dev/null || fail "The installed application is not running."
APP_COMMAND="$(/bin/ps -p "$APP_PID" -o command=)"
[[ "$APP_COMMAND" == *"--qa-database $QA_DATABASE"* ]] ||
    fail "The installed application did not receive the isolated QA database argument."
[ "$SCHEMA_VERSION" = "16" ] || fail "The QA database did not reach schema version 16."
[ "$READY_SEEN" = "yes" ] || fail "The application did not report a completed QA startup."
[ -f "$QA_DATABASE" ] && [ ! -L "$QA_DATABASE" ] || fail "The QA database is not a regular file."
[ "$(/usr/bin/sqlite3 -readonly -nofollow -cmd '.timeout 5000' \
    "$QA_DATABASE" 'PRAGMA integrity_check;')" = "ok" ] ||
    fail "The QA database failed SQLite integrity_check."
[ -z "$(/usr/bin/sqlite3 -readonly -nofollow -cmd '.timeout 5000' \
    "$QA_DATABASE" 'PRAGMA foreign_key_check;')" ] ||
    fail "The QA database failed foreign_key_check."
[ "${CI:-}" != "true" ] || { [ ! -e "$PRODUCTION_DATABASE" ] && [ ! -L "$PRODUCTION_DATABASE" ]; } ||
    fail "The Finder smoke created or touched the production database path."

# Ask the launched application to quit normally. A failure is a failed smoke;
# the EXIT trap uses signals only to keep the runner clean.
/usr/bin/osascript \
    -e 'with timeout of 10 seconds' \
    -e "tell application id \"$EXPECTED_IDENTIFIER\" to quit" \
    -e 'end timeout' >/dev/null 2>&1 || fail "The application did not accept a normal quit Apple Event."
for _ in {1..80}; do
    /bin/kill -0 "$APP_PID" 2>/dev/null || break
    /bin/sleep 0.25
done
if /bin/kill -0 "$APP_PID" 2>/dev/null; then
    fail "The application did not terminate after the smoke test."
fi
APP_PID=""
[ "${CI:-}" != "true" ] || { [ ! -e "$PRODUCTION_DATABASE" ] && [ ! -L "$PRODUCTION_DATABASE" ]; } ||
    fail "The production database path appeared while the application was terminating."

printf 'Installed Finder smoke passed: %s (%s), schema v%s.\n' \
    "$EXPECTED_VERSION" "$EXPECTED_BUILD" "$SCHEMA_VERSION"
