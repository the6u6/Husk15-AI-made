#!/bin/bash
# Build Husk and package one IPA for every installer, validating the bundle before shipping it.
#
# No signing team is needed: AltStore / SideStore re-sign at install with the
# user's own profile. The IPA is signed ad hoc with Husk.entitlements embedded
# anyway.
#
# When packaging for TrollStore, use the `--trollstore` option (or specify a
# `.tipa` output). This strips entitlements such as dynamic-codesigning, which
# cause launch validation failures on devices where PPL/TXM is not disabled.
# For standard sideloaders, the app is re-signed against a new Apple development
# provisioning profile, so unsupported entitlements such as dynamic-codesigning
# are normally not preserved in the final signature.
#
# The validation step exists because a bundle missing CFBundleIdentifier or
# CFBundleExecutable builds and zips perfectly happily, and then fails to install
# with no useful message. Xcode does not inject those keys when a custom
# INFOPLIST_FILE is supplied without GENERATE_INFOPLIST_FILE, which is exactly how
# this project is set up.
set -euo pipefail

HUSK_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DD="${DD:-/tmp/husk_ipa}"
TROLLSTORE=false
OUT=""
for arg in "$@"; do
    case "$arg" in
        --trollstore|--tipa) TROLLSTORE=true ;;
        *) OUT="${OUT:-$arg}" ;;
    esac
done
[[ "$OUT" == *.tipa ]] && TROLLSTORE=true
if [ -z "$OUT" ]; then
    OUT="$HOME/Desktop/Husk.$([ "$TROLLSTORE" = true ] && echo tipa || echo ipa)"
fi
mkdir -p "$DD"

# The .app is not the only thing that can be stale. The Xcode target links the
# dylib staged in build/ios-arm64/lib, which is filled in by build_ios.sh's qemu
# stage -- so rebuilding QEMU with plain ninja produces a new dylib that never
# reaches the app, and the IPA ships the previous one with no warning at all.
# That happened once and looked exactly like a fix that did not work.
#
# REMOVED (VM removal): the libqemu staleness check above. There is no libqemu
# any more, so there is nothing to compare a stale staged copy against. The
# explanation of the hazard it guarded is kept, because the same shape applies
# to ANGLE and MoltenVK.

# Regenerate the project first.
#
# project.yml globs src/app/Husk, so adding a source file there is meant to be
# all it takes -- but the checked-in .pbxproj is a build artefact of that glob,
# and nothing was regenerating it. A new file was therefore silently absent from
# the target, and the only symptom was "cannot find X in scope" for a type that
# is plainly right there on disk.
if command -v xcodegen >/dev/null 2>&1; then
    echo "==> regenerating the project from project.yml"
    (cd "$HUSK_ROOT/src/app" && xcodegen generate --quiet)
else
    echo "==> xcodegen not installed; using the checked-in project as-is" >&2
fi

echo "==> building"
xcodebuild -project "$HUSK_ROOT/src/app/Husk.xcodeproj" -scheme Husk \
    -sdk iphoneos -configuration Release -derivedDataPath "$DD" \
    CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" \
    build 2>&1 | tee "$DD/build.log" | grep -E "error:|BUILD (SUCCEEDED|FAILED)" || true

# A failed build used to sail straight past this: the previous .app is still in
# DerivedData, so validation and packaging both succeed and produce an IPA of
# the LAST build. Shipping a stale binary silently is the worst outcome here --
# it looks exactly like a fix that did not work.
if ! grep -q "BUILD SUCCEEDED" "$DD/build.log"; then
    echo "build failed; refusing to package a stale app" >&2
    grep -E "error:" "$DD/build.log" | head -10 >&2
    exit 1
fi

APP="$DD/Build/Products/Release-iphoneos/Husk.app"

# The Java runtime in the app must be the one just built (build_java_runtime.sh): copied again here, and checked, so an IPA can
# never carry an older one -- which looks exactly like Java fixes that did not work.
JRT="$HUSK_ROOT/build/java-runtime"
if [ -f "$JRT/husk-framework.dex" ]; then
    rsync -a --delete "$JRT/" "$APP/java-runtime/"
    if ! cmp -s "$JRT/husk-framework.dex" "$APP/java-runtime/husk-framework.dex"; then
        echo "the app's Java framework is not build/java-runtime's; refusing to package" >&2
        exit 1
    fi
    echo "==> java runtime: $(stat -f '%z bytes, %Sm' "$JRT/husk-framework.dex")"
fi
[ -d "$APP" ] || { echo "no app bundle at $APP" >&2; exit 1; }
# Do not copy build/aot/*.dylib into the IPA. Those are converted Android game
# libraries from local testing; shipping them is distributing the game.

# Stamp the build's identity into the bundle so its logs can name themselves.
# A log from a stale install is otherwise indistinguishable from a log proving a
# fix did not work.
APP_PLIST="$DD/Build/Products/Release-iphoneos/Husk.app/Info.plist"
if [ -f "$APP_PLIST" ]; then
    COMMIT="$(git -C "$HUSK_ROOT" rev-parse --short HEAD 2>/dev/null || echo unknown)"
    git -C "$HUSK_ROOT" diff --quiet 2>/dev/null || COMMIT="$COMMIT-dirty"
    plutil -replace HuskBuildCommit -string "$COMMIT" "$APP_PLIST"
    plutil -replace HuskBuildDate -string "$(date -u '+%Y-%m-%d %H:%M UTC')" "$APP_PLIST"
    echo "==> stamped build $COMMIT"
fi

echo "==> validating bundle"
PLIST="$APP/Info.plist"
rc=0
for key in CFBundleIdentifier CFBundleExecutable CFBundleName \
           CFBundlePackageType CFBundleVersion CFBundleShortVersionString \
           MinimumOSVersion UIDeviceFamily; do
    val="$(/usr/libexec/PlistBuddy -c "Print :$key" "$PLIST" 2>/dev/null || true)"
    if [ -z "$val" ]; then
        echo "  MISSING  $key   <-- the app will not install" >&2
        rc=1
    else
        printf "  ok       %-28s %s\n" "$key" "$(echo "$val" | head -1)"
    fi
done

# The executable named in the plist must actually exist.
EXE="$(/usr/libexec/PlistBuddy -c "Print :CFBundleExecutable" "$PLIST" 2>/dev/null || true)"
if [ -n "$EXE" ] && [ ! -f "$APP/$EXE" ]; then
    echo "  MISSING  executable '$EXE' named by CFBundleExecutable" >&2
    rc=1
elif [ -n "$EXE" ]; then
    printf "  ok       %-28s %s\n" "executable present" "$EXE"
fi

# Both dylibs must be embedded, or the app dies at launch with a dyld error.
#
# ANGLE is checked here because it was not, and an IPA shipped without it: the
# app reached qemu_egl_init_dpy_cocoa and aborted with "Couldn't open
# @rpath/libANGLE-shared.dylib". Everything else in this validation passed. A
# check that covers one of two required libraries is a check that reports
# success on a bundle that cannot launch.
# libqemu-aarch64-softmmu.dylib removed: no longer embedded.
for lib in libANGLE-shared.dylib; do
    if [ ! -f "$APP/Frameworks/$lib" ]; then
        echo "  MISSING  Frameworks/$lib" >&2
        rc=1
    else
        printf "  ok       %-28s %s\n" "${lib%%-*} dylib embedded" \
            "$(du -h "$APP/Frameworks/$lib" | cut -f1)"
    fi
done

# libhuskps4.dylib: checked only when it was built.
#
# Upstream lists it beside ANGLE as unconditionally required. It cannot be: it
# is produced by scripts/build_ps4_ios.sh from two private trees, so a build
# that has not been given them legitimately has no PS4 layer, and PS4Store.
# available is false without it. Treating its absence as a failure would fail
# every build that cannot have produced it -- which is all of CI, and any
# contributor's clone.
#
# So the check is conditional on the dylib having been built, and it is strict
# when it has: having built it and then failed to embed it is a real bug and
# still fails. Checking a file that was never built tells you nothing either way.
if [ -f "$HUSK_ROOT/build/ios-arm64/lib/libhuskps4.dylib" ]; then
    if [ ! -f "$APP/Frameworks/libhuskps4.dylib" ]; then
        echo "  MISSING  Frameworks/libhuskps4.dylib (it was built, so it should have been embedded)" >&2
        rc=1
    else
        printf "  ok       %-28s %s\n" "ps4 dylib embedded" \
            "$(du -h "$APP/Frameworks/libhuskps4.dylib" | cut -f1)"
    fi
else
    echo "  --       ps4 layer not built (PS4Store.available will be false)"
fi

# REMOVED (VM removal): the guest image / firmware / disk-seed check. Those five
# files were staged by the "Stage guest image" preBuildScript, which is gone.
# Leaving the loop in place would make every IPA fail this validation.
#
# husk-jit.js also went: it was the JIT payload staged for the VM's guest.
#
# The loop itself went with them. Removing the entries from its file list left
# `for f in ; do`, which is valid shell and iterates zero times -- so it never
# failed a build, and never looked like the bug it was.

# The widget that draws the download Live Activity.
#
# EXPERIMENTAL (iOS 14): Built-in StikJIT's helper (HuskJITHelper.appex) and
# StikJIT.framework are no longer built, so they are no longer validated here --
# checking for them rejected a correct bundle. The target had a 26.0 deployment
# target, which no Xcode shipping an iOS 17.5 SDK can build at all, and the
# "Embed StikJIT" phase went with it. JIT is carried by StikDebug or a
# jailbreak instead. See IOS14-EXPERIMENT.md.
for f in "$APP/PlugIns/HuskDownloadsWidget.appex/HuskDownloadsWidget"; do
    if [ ! -f "$f" ]; then
        echo "  MISSING  ${f#$APP/}" >&2
        rc=1
    else
        printf "  ok       %-28s %s\n" "$(basename "$f")" "${f#$APP/}"
    fi
done

# Translation-layer resources. Optional for the app and only the Java runtime
# and android-system are built from a 1.1 GB image, so their absence does not
# fail packaging -- but it is reported explicitly, because the pre-build phase
# stages them only if present and says nothing when they are not. That silence
# is how the Java runtime went missing unnoticed.
#
#   android-system/  CA certificates and system fonts. Flutter needs both.
#   java-runtime/    libcore, ICU, tzdata, conscrypt and Husk's Java framework.
#                    Java apps (libGDX and the like) cannot start without it.
missing_resources=0
for d in android-system java-runtime; do
    if [ -d "$APP/$d" ]; then
        printf "  ok       %-28s %s\n" "$d/" "$(du -sh "$APP/$d" | cut -f1)"
    else
        echo "  MISSING  $d/" >&2
        case "$d" in
            android-system) echo "            Flutter apps will have no CA certs or system fonts" >&2 ;;
            java-runtime)   echo "            Java apps (libGDX and the like) will not start" >&2 ;;
        esac
        missing_resources=1
    fi
done

# Its own message, and its own exit: `rc` below means installability, and a
# bundle missing the Java runtime installs fine.
[ "${HUSK_REQUIRE_TRANSLATION_RESOURCES:-0}" = "1" ] && [ "$missing_resources" = 1 ] && {
    echo "error: HUSK_REQUIRE_TRANSLATION_RESOURCES=1 and android-system/ or java-runtime/ is absent" >&2
    exit 1
}

[ $rc -eq 0 ] || { echo "==> bundle is not installable; refusing to package" >&2; exit 1; }

echo "==> packaging"
# staged next to the build (DD), not in the system temp folder: a full startup disk made codesign fail with "internal error"
STAGE="$(mktemp -d "$DD/stage.XXXXXX")"
trap 'rm -rf "$STAGE"' EXIT
mkdir -p "$STAGE/Payload"
cp -R "$APP" "$STAGE/Payload/"

# Ad hoc, inside out: loose dylibs and frameworks, then app extensions, then the
# app with its entitlements (see the top of this file for why).
ENT_BASE="$HUSK_ROOT/src/app/Husk/Husk.entitlements"
ENT="$STAGE/entitlements.plist"
cp "$ENT_BASE" "$ENT"
# Entitlements that cause launch crashes on TrollStore under PPL/TXM
# (see https://github.com/opa334/TrollStore#banned-entitlements).
BANNED_KEYS=(
    "com.apple.private.cs.debugger"
    "dynamic-codesigning"
    "com.apple.private.skip-library-validation"
)
if [ "$TROLLSTORE" = true ]; then
    # Only remove keys that are actually there.
    #
    # plutil reports "No value to remove at key path ..." on stdout, not stderr,
    # so the `2>/dev/null` that used to be here suppressed nothing and every
    # build logged a line of noise per absent key. Two of the three are absent:
    # the VM removal took com.apple.private.cs.debugger and
    # com.apple.private.skip-library-validation out of Husk.entitlements with it.
    #
    # Checking first is also what makes this idempotent -- a second run over an
    # already-clean plist now does nothing and says nothing, instead of failing
    # three times into a log where a real failure could hide.
    for key in "${BANNED_KEYS[@]}"; do
        if /usr/libexec/PlistBuddy -c "Print :$key" "$ENT" >/dev/null 2>&1; then
            plutil -remove "$key" "$ENT"
            echo "==> removed $key"
        fi
    done
fi
SAPP="$STAGE/Payload/$(basename "$APP")"
sign() { codesign --force --sign - --timestamp=none "$@"; }
find "$SAPP" -name "*.dylib" -not -path "*/Frameworks/*.framework/*" | while read -r f; do sign "$f"; done
for fw in "$SAPP"/Frameworks/*.framework; do [ -d "$fw" ] && sign "$fw"; done
for ex in "$SAPP"/PlugIns/*.appex; do [ -d "$ex" ] && sign "$ex"; done
sign --entitlements "$ENT" "$SAPP"
echo "==> entitlements in the signed app:"
EMBEDDED_ENTS=$(codesign -d --entitlements - "$SAPP" 2>&1 || true)
REQUIRED_PATTERN="get-task-allow|increased-memory|extended-virtual"
[ "$TROLLSTORE" != true ] && REQUIRED_PATTERN+="|dynamic-codesigning"
if ! grep -qE "$REQUIRED_PATTERN" <<< "$EMBEDDED_ENTS"; then
    echo "==> entitlements did not embed; refusing to package" >&2
    rm -rf "$STAGE"
    exit 1
fi
if [ "$TROLLSTORE" = true ]; then
    BANNED_PATTERN=$(IFS='|'; echo "${BANNED_KEYS[*]}")
    if matched=$(grep -oE "$BANNED_PATTERN" <<< "$EMBEDDED_ENTS" | head -n 1) && [ -n "$matched" ]; then
        echo "==> banned entitlement '$matched' found in trollstore package; refusing to package" >&2
        rm -rf "$STAGE"
        exit 1
    fi
fi
TMP_OUT="$STAGE/package.tmp"
( cd "$STAGE" && zip -qry "$TMP_OUT" Payload )

# Atomic replace so a half-written IPA never sits where the good one was.
mv -f "$TMP_OUT" "$OUT"
rm -rf "$STAGE"
echo "==> $OUT  ($(du -h "$OUT" | cut -f1))"
