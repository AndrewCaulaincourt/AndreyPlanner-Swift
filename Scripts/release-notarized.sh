#!/bin/bash
# Builds a universal Developer ID release, notarizes the distribution image,
# staples Apple tickets, and emits independently verifiable DMG and ZIP files.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PROJECT="$ROOT/AndreyPlanner.xcodeproj"
SCHEME="AndreyPlanner"
INFO_PLIST="$ROOT/Resources/Info.plist"
RUNNER_TEMP_ROOT="${RUNNER_TEMP:-/private/tmp}"
OUTPUT_DIRECTORY="$ROOT/dist/release"
SIGNING_IDENTITY="${DEVELOPER_ID_APPLICATION:-}"
NOTARY_PROFILE="${ANDREYPLANNER_NOTARY_PROFILE:-}"
PREFLIGHT_ONLY="no"
WORK_ROOT=""
PUBLISH_STAGE=""
RELEASE_LOCK=""
MOUNT_POINT=""
DMG_MOUNTED="no"
DIAGNOSTICS_PRESERVED="no"

usage() {
    cat <<'EOF'
Usage: bash Scripts/release-notarized.sh [options]

Options:
  --preflight                 Validate release prerequisites without building.
  --identity VALUE            Developer ID Application identity name or SHA-1.
  --notary-profile NAME       notarytool Keychain profile.
  --output-directory PATH     Destination for release artifacts.
  -h, --help                  Show this help.

The script never accepts an Apple password or API private key. Store notarization
credentials in Keychain with `xcrun notarytool store-credentials` and pass only
the profile name. Existing release artifacts are never overwritten.
EOF
}

fail() {
    printf 'Release failed: %s\n' "$*" >&2
    exit 1
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --preflight)
            PREFLIGHT_ONLY="yes"
            shift
            ;;
        --identity)
            [ "$#" -ge 2 ] || fail "--identity requires a value."
            SIGNING_IDENTITY="$2"
            shift 2
            ;;
        --notary-profile)
            [ "$#" -ge 2 ] || fail "--notary-profile requires a value."
            NOTARY_PROFILE="$2"
            shift 2
            ;;
        --output-directory)
            [ "$#" -ge 2 ] || fail "--output-directory requires a value."
            OUTPUT_DIRECTORY="$2"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            fail "Unknown option: $1"
            ;;
    esac
done

case "$SIGNING_IDENTITY$NOTARY_PROFILE" in
    *$'\n'*) fail "Identity and profile names must each fit on one line." ;;
esac
case "$RUNNER_TEMP_ROOT" in /*) ;; *) fail "RUNNER_TEMP must be an absolute path." ;; esac
[ "$([ -x /usr/bin/uname ] && /usr/bin/uname -s)" = "Darwin" ] || fail "macOS is required."
[ -d "$RUNNER_TEMP_ROOT" ] && [ ! -L "$RUNNER_TEMP_ROOT" ] || fail "Unsafe RUNNER_TEMP: $RUNNER_TEMP_ROOT"
[ -f "$INFO_PLIST" ] || fail "Missing Info.plist: $INFO_PLIST"
for tool in /usr/bin/codesign /usr/bin/ditto /usr/bin/hdiutil /usr/bin/lipo /usr/bin/nm \
            /usr/bin/plutil /usr/bin/security /usr/bin/shasum /usr/sbin/spctl; do
    [ -x "$tool" ] || fail "Required tool is unavailable: $tool"
done
/usr/bin/xcrun --find notarytool >/dev/null
/usr/bin/xcrun --find stapler >/dev/null
/usr/bin/xcodebuild -version >/dev/null

resolve_signing_identity() {
    local discovered=""
    local count=0
    local candidate=""
    if [ -n "$SIGNING_IDENTITY" ]; then
        /usr/bin/security find-identity -v -p codesigning 2>/dev/null |
            /usr/bin/grep -F -- "$SIGNING_IDENTITY" |
            /usr/bin/grep -F '"Developer ID Application:' >/dev/null || return 1
        return 0
    fi
    while IFS= read -r candidate; do
        [ -n "$candidate" ] || continue
        discovered="$candidate"
        count=$((count + 1))
    done < <(/usr/bin/security find-identity -v -p codesigning 2>/dev/null |
        /usr/bin/sed -n 's/.*"\(Developer ID Application:.*\)"/\1/p')
    [ "$count" -eq 1 ] || return 1
    SIGNING_IDENTITY="$discovered"
}

preflight_release() {
    local failed=0
    local release_version=""
    printf 'Release preflight:\n'
    if resolve_signing_identity; then
        printf '  OK  Developer ID Application identity is available.\n'
    else
        printf '  FAIL  Install one valid Developer ID Application certificate with its private key.\n' >&2
        failed=1
    fi
    if [ -n "$NOTARY_PROFILE" ]; then
        if /usr/bin/xcrun notarytool history \
            --keychain-profile "$NOTARY_PROFILE" \
            --output-format json >/dev/null 2>&1; then
            printf '  OK  notarytool Keychain profile is valid.\n'
        else
            printf '  FAIL  notarytool cannot authenticate with profile %s.\n' "$NOTARY_PROFILE" >&2
            failed=1
        fi
    else
        printf '  FAIL  Set ANDREYPLANNER_NOTARY_PROFILE or pass --notary-profile.\n' >&2
        failed=1
    fi
    if [ -z "$(/usr/bin/git -C "$ROOT" status --porcelain --untracked-files=normal)" ]; then
        printf '  OK  Git working tree is clean.\n'
    else
        printf '  FAIL  Git working tree is not clean; release inputs must be committed.\n' >&2
        failed=1
    fi
    release_version="$(/usr/bin/plutil -extract CFBundleShortVersionString raw "$INFO_PLIST")"
    if /usr/bin/git -C "$ROOT" tag --points-at HEAD | /usr/bin/grep -Fx "v$release_version" >/dev/null; then
        printf '  OK  HEAD is tagged v%s.\n' "$release_version"
    else
        printf '  FAIL  HEAD must carry the release tag v%s.\n' "$release_version" >&2
        failed=1
    fi
    if [ "$failed" -ne 0 ]; then return 1; fi
}

if ! preflight_release; then
    fail "Release prerequisites are incomplete. No package was produced or uploaded."
fi
if [ "$PREFLIGHT_ONLY" = "yes" ]; then
    printf 'Preflight passed. No package was produced or uploaded.\n'
    exit 0
fi

OUTPUT_DIRECTORY="$(/bin/mkdir -p "$OUTPUT_DIRECTORY" && cd "$OUTPUT_DIRECTORY" && pwd -P)"
WORK_ROOT="$(/usr/bin/mktemp -d "${RUNNER_TEMP_ROOT%/}/andreyplanner-release.XXXXXXXX")"
/bin/chmod 700 "$WORK_ROOT"

preserve_notary_diagnostics() {
    local diagnostics_directory=""
    [ "$DIAGNOSTICS_PRESERVED" = "no" ] || return 0
    if { [ -n "${NOTARY_RESULT:-}" ] && [ -s "$NOTARY_RESULT" ]; } ||
       { [ -n "${NOTARY_LOG:-}" ] && [ -s "$NOTARY_LOG" ]; }; then
        diagnostics_directory="$(/usr/bin/mktemp -d \
            "$OUTPUT_DIRECTORY/${ARTIFACT_BASE:-AndreyPlanner}-failed.XXXXXXXX")"
        /bin/chmod 700 "$diagnostics_directory"
        if [ -n "${NOTARY_RESULT:-}" ] && [ -s "$NOTARY_RESULT" ]; then
            /usr/bin/ditto "$NOTARY_RESULT" "$diagnostics_directory/notary-result.json"
        fi
        if [ -n "${NOTARY_LOG:-}" ] && [ -s "$NOTARY_LOG" ]; then
            /usr/bin/ditto "$NOTARY_LOG" "$diagnostics_directory/notary-log.json"
        fi
        DIAGNOSTICS_PRESERVED="yes"
        printf 'Notarization diagnostics preserved at: %s\n' "$diagnostics_directory" >&2
    fi
}

cleanup() {
    local exit_status=$?
    trap - EXIT INT TERM
    if [ "$DMG_MOUNTED" = "yes" ] && [ -n "$MOUNT_POINT" ]; then
        /usr/bin/hdiutil detach "$MOUNT_POINT" >/dev/null 2>&1 ||
            /usr/bin/hdiutil detach -force "$MOUNT_POINT" >/dev/null 2>&1 || true
        DMG_MOUNTED="no"
    fi
    if [ "$exit_status" -ne 0 ]; then preserve_notary_diagnostics; fi
    if [ -n "$PUBLISH_STAGE" ] && [ -d "$PUBLISH_STAGE" ] && [ ! -L "$PUBLISH_STAGE" ]; then
        case "$PUBLISH_STAGE" in
            "$OUTPUT_DIRECTORY/.AndreyPlanner-"*.partial.*)
                if [ "$(/usr/bin/stat -f %u "$PUBLISH_STAGE")" = "$(/usr/bin/id -u)" ]; then
                    /bin/rm -rf -- "$PUBLISH_STAGE"
                fi
                ;;
        esac
    fi
    if [ -n "$RELEASE_LOCK" ] && [ -d "$RELEASE_LOCK" ] && [ ! -L "$RELEASE_LOCK" ]; then
        case "$RELEASE_LOCK" in
            "$OUTPUT_DIRECTORY/.AndreyPlanner-"*.lock)
                if [ "$(/usr/bin/stat -f %u "$RELEASE_LOCK")" = "$(/usr/bin/id -u)" ]; then
                    /bin/rmdir "$RELEASE_LOCK" >/dev/null 2>&1 || true
                fi
                ;;
        esac
    fi
    if [ -n "$WORK_ROOT" ] && [ -d "$WORK_ROOT" ] && [ ! -L "$WORK_ROOT" ]; then
        case "$WORK_ROOT" in
            "${RUNNER_TEMP_ROOT%/}/andreyplanner-release."*)
                if [ "$(/usr/bin/stat -f %u "$WORK_ROOT")" = "$(/usr/bin/id -u)" ]; then
                    /bin/rm -rf -- "$WORK_ROOT"
                fi
                ;;
        esac
    fi
    exit "$exit_status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

VERSION="$(/usr/bin/plutil -extract CFBundleShortVersionString raw "$INFO_PLIST")"
BUILD="$(/usr/bin/plutil -extract CFBundleVersion raw "$INFO_PLIST")"
BUNDLE_ID="$(/usr/bin/plutil -extract CFBundleIdentifier raw "$INFO_PLIST")"
case "$VERSION$BUILD" in *[!0-9A-Za-z._-]*) fail "Unsafe version/build metadata." ;; esac
ARTIFACT_BASE="AndreyPlanner-${VERSION}-build${BUILD}-universal"
FINAL_RELEASE_DIRECTORY="$OUTPUT_DIRECTORY/$ARTIFACT_BASE"
RELEASE_LOCK="$OUTPUT_DIRECTORY/.$ARTIFACT_BASE.lock"
if ! /bin/mkdir -m 700 "$RELEASE_LOCK" 2>/dev/null; then
    fail "Another release is running or needs cleanup: $RELEASE_LOCK"
fi
[ ! -e "$FINAL_RELEASE_DIRECTORY" ] && [ ! -L "$FINAL_RELEASE_DIRECTORY" ] ||
    fail "Refusing to overwrite: $FINAL_RELEASE_DIRECTORY"

ARCHIVE_PATH="$WORK_ROOT/AndreyPlanner.xcarchive"
DERIVED_DATA="$WORK_ROOT/DerivedData"
UNSIGNED_APP="$ARCHIVE_PATH/Products/Applications/AndreyPlanner.app"
UNSIGNED_DSYM="$ARCHIVE_PATH/dSYMs/AndreyPlanner.app.dSYM"
SIGNED_APP="$WORK_ROOT/AndreyPlanner.app"
DMG_STAGE="$WORK_ROOT/dmg-root"
UNSTAPLED_DMG="$WORK_ROOT/$ARTIFACT_BASE.dmg"
NOTARY_RESULT="$WORK_ROOT/notary-result.json"
NOTARY_LOG="$WORK_ROOT/notary-log.json"
PUBLISH_CONTENT="$WORK_ROOT/publish"
MOUNT_POINT="$WORK_ROOT/mounted-dmg"

printf '1/6  Archiving stripped universal Release application…\n'
/usr/bin/xcodebuild archive \
    -project "$PROJECT" \
    -scheme "$SCHEME" \
    -configuration Release \
    -destination 'generic/platform=macOS' \
    -archivePath "$ARCHIVE_PATH" \
    -derivedDataPath "$DERIVED_DATA" \
    ARCHS='arm64 x86_64' \
    ONLY_ACTIVE_ARCH=NO \
    ENABLE_CODE_COVERAGE=NO \
    CLANG_ENABLE_CODE_COVERAGE=NO \
    DEAD_CODE_STRIPPING=YES \
    CODE_SIGNING_ALLOWED=NO \
    SWIFT_TREAT_WARNINGS_AS_ERRORS=YES
[ -d "$UNSIGNED_APP" ] && [ ! -L "$UNSIGNED_APP" ] || fail "Xcode did not produce AndreyPlanner.app."
[ -d "$UNSIGNED_DSYM" ] && [ ! -L "$UNSIGNED_DSYM" ] || fail "Xcode did not produce release dSYM."
/usr/bin/ditto "$UNSIGNED_APP" "$SIGNED_APP"

APP_EXECUTABLE="$SIGNED_APP/Contents/MacOS/AndreyPlannerApp"
[ -f "$SIGNED_APP/Contents/Info.plist" ] || fail "The release Info.plist is missing."
[ -f "$SIGNED_APP/Contents/Resources/AppIcon.icns" ] || fail "The release icon is missing."
/usr/bin/plutil -lint "$SIGNED_APP/Contents/Info.plist" >/dev/null
ARCHITECTURES="$(/usr/bin/lipo -archs "$APP_EXECUTABLE")"
case " $ARCHITECTURES " in *" arm64 "*) ;; *) fail "arm64 is missing from the release." ;; esac
case " $ARCHITECTURES " in *" x86_64 "*) ;; *) fail "x86_64 is missing from the release." ;; esac
for release_architecture in arm64 x86_64; do
    RELEASE_SYMBOLS=""
    if ! RELEASE_SYMBOLS="$(/usr/bin/nm -arch "$release_architecture" "$APP_EXECUTABLE" 2>/dev/null)"; then
        fail "Cannot inspect release symbols for $release_architecture."
    fi
    case "$RELEASE_SYMBOLS" in *___llvm_profile*)
        fail "Coverage instrumentation is present in $release_architecture."
        ;;
    esac
done
[ "$(/usr/bin/plutil -extract CFBundleIdentifier raw "$SIGNED_APP/Contents/Info.plist")" = "$BUNDLE_ID" ] ||
    fail "The built bundle identifier does not match Info.plist."
[ "$(/usr/bin/plutil -extract CFBundleShortVersionString raw "$SIGNED_APP/Contents/Info.plist")" = "$VERSION" ] ||
    fail "The built version does not match Info.plist."
[ "$(/usr/bin/plutil -extract CFBundleVersion raw "$SIGNED_APP/Contents/Info.plist")" = "$BUILD" ] ||
    fail "The built build number does not match Info.plist."

printf '2/6  Signing nested code and application with Hardened Runtime…\n'
if [ -d "$SIGNED_APP/Contents/Frameworks" ]; then
    while IFS= read -r -d '' nested_file; do
        /usr/bin/codesign --force --sign "$SIGNING_IDENTITY" --timestamp --options runtime "$nested_file"
    done < <(/usr/bin/find "$SIGNED_APP/Contents/Frameworks" -type f -name '*.dylib' -print0)
fi
while IFS= read -r -d '' nested_bundle; do
    /usr/bin/codesign --force --sign "$SIGNING_IDENTITY" --timestamp --options runtime "$nested_bundle"
done < <(/usr/bin/find "$SIGNED_APP/Contents" -depth -type d \
    \( -name '*.framework' -o -name '*.xpc' -o -name '*.appex' -o -name '*.app' \) -print0)
/usr/bin/codesign --force --sign "$SIGNING_IDENTITY" --timestamp --options runtime "$SIGNED_APP"
/usr/bin/codesign --verify --deep --strict --verbose=4 "$SIGNED_APP"
SIGNATURE_DETAILS="$(/usr/bin/codesign -dv --verbose=4 "$SIGNED_APP" 2>&1)"
case "$SIGNATURE_DETAILS" in *"Authority=Developer ID Application:"*) ;; *) fail "Developer ID authority is missing." ;; esac
case "$SIGNATURE_DETAILS" in *"flags="*"runtime"*) ;; *) fail "Hardened Runtime is missing." ;; esac
if /usr/bin/codesign -d --entitlements :- "$SIGNED_APP" 2>/dev/null |
    /usr/bin/grep 'com.apple.security.get-task-allow' >/dev/null; then
    fail "Release contains the debug get-task-allow entitlement."
fi

printf '3/6  Creating and signing distribution image…\n'
/bin/mkdir -m 700 "$DMG_STAGE"
/usr/bin/ditto "$SIGNED_APP" "$DMG_STAGE/AndreyPlanner.app"
/bin/ln -s /Applications "$DMG_STAGE/Applications"
/usr/bin/hdiutil create \
    -volname "AndreyPlanner $VERSION" \
    -srcfolder "$DMG_STAGE" \
    -format UDZO \
    -imagekey zlib-level=9 \
    "$UNSTAPLED_DMG" >/dev/null
/usr/bin/hdiutil verify "$UNSTAPLED_DMG" >/dev/null
/usr/bin/codesign --force --sign "$SIGNING_IDENTITY" --timestamp \
    --identifier "$BUNDLE_ID.dmg" "$UNSTAPLED_DMG"
/usr/bin/codesign --verify --strict --verbose=4 "$UNSTAPLED_DMG"

printf '4/6  Uploading DMG to Apple Notary Service…\n'
if ! /usr/bin/xcrun notarytool submit "$UNSTAPLED_DMG" \
    --keychain-profile "$NOTARY_PROFILE" \
    --wait \
    --timeout 2h \
    --output-format json >"$NOTARY_RESULT"; then
    fail "notarytool submission failed."
fi
SUBMISSION_ID="$(/usr/bin/plutil -extract id raw "$NOTARY_RESULT" 2>/dev/null || true)"
NOTARY_STATUS="$(/usr/bin/plutil -extract status raw "$NOTARY_RESULT" 2>/dev/null || true)"
[ -n "$SUBMISSION_ID" ] || fail "Apple response does not contain a submission ID."
/usr/bin/xcrun notarytool log "$SUBMISSION_ID" \
    --keychain-profile "$NOTARY_PROFILE" "$NOTARY_LOG" >/dev/null
[ -s "$NOTARY_LOG" ] || fail "Apple notarization log is empty."
[ "$NOTARY_STATUS" = "Accepted" ] || fail "Apple notarization status is '$NOTARY_STATUS'."

printf '5/6  Stapling tickets and validating Gatekeeper…\n'
/usr/bin/xcrun stapler staple "$SIGNED_APP"
/usr/bin/xcrun stapler validate "$SIGNED_APP"
/usr/bin/xcrun stapler staple "$UNSTAPLED_DMG"
/usr/bin/xcrun stapler validate "$UNSTAPLED_DMG"
/usr/bin/codesign --verify --deep --strict --verbose=4 "$SIGNED_APP"
/usr/bin/hdiutil verify "$UNSTAPLED_DMG" >/dev/null
/usr/sbin/spctl --assess --type execute --verbose=4 "$SIGNED_APP"
/usr/sbin/spctl --assess --type open --context context:primary-signature --verbose=4 "$UNSTAPLED_DMG"

/bin/mkdir -m 700 "$MOUNT_POINT"
/usr/bin/hdiutil attach -readonly -nobrowse -mountpoint "$MOUNT_POINT" "$UNSTAPLED_DMG" >/dev/null
DMG_MOUNTED="yes"
MOUNTED_APP="$MOUNT_POINT/AndreyPlanner.app"
[ -d "$MOUNTED_APP" ] && [ ! -L "$MOUNTED_APP" ] || fail "The DMG does not contain AndreyPlanner.app."
[ -L "$MOUNT_POINT/Applications" ] || fail "The DMG does not contain the Applications shortcut."
/usr/bin/codesign --verify --deep --strict --verbose=4 "$MOUNTED_APP"
/usr/sbin/spctl --assess --type execute --verbose=4 "$MOUNTED_APP"
/bin/bash "$ROOT/Scripts/ci-app-smoke.sh" "$MOUNTED_APP"
/usr/bin/hdiutil detach "$MOUNT_POINT" >/dev/null
DMG_MOUNTED="no"

printf '6/6  Publishing final artifacts transactionally…\n'
/bin/mkdir -m 700 "$PUBLISH_CONTENT"
PUBLISH_DMG="$PUBLISH_CONTENT/$ARTIFACT_BASE.dmg"
PUBLISH_ZIP="$PUBLISH_CONTENT/$ARTIFACT_BASE.zip"
PUBLISH_DSYM="$PUBLISH_CONTENT/$ARTIFACT_BASE.dSYM.zip"
PUBLISH_HASHES="$PUBLISH_CONTENT/$ARTIFACT_BASE.sha256"
PUBLISH_NOTARY_RESULT="$PUBLISH_CONTENT/$ARTIFACT_BASE-notary-result.json"
PUBLISH_NOTARY_LOG="$PUBLISH_CONTENT/$ARTIFACT_BASE-notary-log.json"
/usr/bin/ditto "$UNSTAPLED_DMG" "$PUBLISH_DMG"
/usr/bin/ditto -c -k --sequesterRsrc --keepParent "$SIGNED_APP" "$PUBLISH_ZIP"
/usr/bin/ditto -c -k --keepParent "$UNSIGNED_DSYM" "$PUBLISH_DSYM"
/usr/bin/ditto "$NOTARY_RESULT" "$PUBLISH_NOTARY_RESULT"
/usr/bin/ditto "$NOTARY_LOG" "$PUBLISH_NOTARY_LOG"
(
    cd "$PUBLISH_CONTENT"
    /usr/bin/shasum -a 256 \
        "$(/usr/bin/basename "$PUBLISH_DMG")" \
        "$(/usr/bin/basename "$PUBLISH_ZIP")" \
        "$(/usr/bin/basename "$PUBLISH_DSYM")" \
        "$(/usr/bin/basename "$PUBLISH_NOTARY_RESULT")" \
        "$(/usr/bin/basename "$PUBLISH_NOTARY_LOG")" >"$(/usr/bin/basename "$PUBLISH_HASHES")"
    /usr/bin/shasum -a 256 -c "$(/usr/bin/basename "$PUBLISH_HASHES")"
)
/usr/bin/hdiutil verify "$PUBLISH_DMG" >/dev/null
/usr/bin/xcrun stapler validate "$PUBLISH_DMG"

PUBLISH_STAGE="$(/usr/bin/mktemp -d \
    "$OUTPUT_DIRECTORY/.$ARTIFACT_BASE.partial.XXXXXXXX")"
/bin/chmod 700 "$PUBLISH_STAGE"
/usr/bin/ditto "$PUBLISH_CONTENT" "$PUBLISH_STAGE"
/bin/chmod 755 "$PUBLISH_STAGE"
/usr/bin/find "$PUBLISH_STAGE" -type f -exec /bin/chmod 644 {} +
[ ! -e "$FINAL_RELEASE_DIRECTORY" ] && [ ! -L "$FINAL_RELEASE_DIRECTORY" ] ||
    fail "Refusing to overwrite: $FINAL_RELEASE_DIRECTORY"
/bin/mv "$PUBLISH_STAGE" "$FINAL_RELEASE_DIRECTORY"
PUBLISH_STAGE=""

printf '\nRelease accepted and ready for distribution:\n'
printf '  Directory: %s\n' "$FINAL_RELEASE_DIRECTORY"
printf '  DMG: %s/%s\n' "$FINAL_RELEASE_DIRECTORY" "$(/usr/bin/basename "$PUBLISH_DMG")"
printf '  ZIP: %s/%s\n' "$FINAL_RELEASE_DIRECTORY" "$(/usr/bin/basename "$PUBLISH_ZIP")"
printf '  SHA: %s/%s\n' "$FINAL_RELEASE_DIRECTORY" "$(/usr/bin/basename "$PUBLISH_HASHES")"
printf '  Notary submission: %s\n' "$SUBMISSION_ID"
printf '  Architectures: %s\n' "$ARCHITECTURES"
