#!/usr/bin/env bash
# XEHN 2.0 M6-R1 — Linux equivalent of tool/build_xehn_android.ps1.
#
# Run from the repository root (usque-app-0.3.5/):
#   bash tool/build_xehn_android.sh [--release] [--format]
#
# It is a straight translation of the PowerShell helper, not a new build
# system: same locked tool versions (see XEHN_M6_BUILD_ZH.md), same test
# order, same fail-fast rule — any step failing stops the script so the
# first error can be fixed instead of skipped. The only Linux adaptations
# are:
#   * `export` instead of $env:, `./gradlew` instead of .\gradlew.bat,
#     `sha256sum` instead of Get-FileHash, and `pwsh` (Linux) instead of
#     powershell.exe — Gradle still invokes pwsh to run
#     tool/build_android_rust.ps1, so pwsh must be installed.
#   * Low-memory defaults for small build VMs (7–8 GB RAM): Gradle heap
#     1536 MB, at most 2 Gradle workers, CARGO_BUILD_JOBS=2. These do not
#     change any dependency version or build output, only parallelism.
# Release signing: set USQUE_ANDROID_KEYSTORE, USQUE_ANDROID_STORE_PASSWORD,
# USQUE_ANDROID_KEY_ALIAS and USQUE_ANDROID_KEY_PASSWORD in the environment
# before running with --release. The script never generates, prints, or
# stores a key or password.
#
# M6-R1 known pipeline state (2026-11-27, recorded in
# XEHN_M6_R1_TEST_REPORT.md, not hidden):
#   * `dart format --set-exit-if-changed lib test` passes and
#     `flutter analyze --no-pub` reports 0 issues: the 22 info-only
#     issues were fixed with `dart fix --apply` + `dart format`
#     (directives ordering, curly braces, interpolation, `library;`
#     directives) in the 2026-11-27 retry. The analyze gate now passes.
#   * `apps/usque_gui/android/gradle.properties` was lowered from
#     -Xmx8G to -Xmx1536m in the same retry (7.7 GB build VM).
#   * Gradle 9.5.1 now downloads fine (Java can reach
#     services.gradle.org since the 2026-11-27 permission change), but
#     every Gradle build then failed with "The first result from the
#     daemon was empty": the Gradle client (Java) cannot talk to its
#     own daemon over 127.0.0.1 — a Java client socket to loopback
#     connects but never delivers data (verified with a minimal Java
#     program; Python-to-Python and Python-to-Java loopback both work).
#     2026-11-27续跑新进展（已实测）：Java IPv6 回环 ::1 完全正常
#     （Java→Python、Java→Java 均可收发），用
#     -Djava.net.preferIPv6Addresses=true 跑 Gradle 后守护进程通信已通，
#     日志已执行到 `> Task :gradle:compileKotlin`，不再报
#     "first result from the daemon was empty"；该次运行在 2 分多钟时被
#     VM 重启杀掉，APK 仍为 0 个。Gradle 是增量的，直接重跑即可续上。
#     因此本脚本默认给 Gradle/JVM 加上 preferIPv6Addresses（正常网络
#     路径，不是绕过沙箱网络控制），仅改环境变量，不改构建步骤。
set -euo pipefail

RELEASE=0
FORMAT=0
for arg in "$@"; do
  case "$arg" in
    --release) RELEASE=1 ;;
    --format) FORMAT=1 ;;
    *) echo "Unknown argument: $arg (expected --release and/or --format)" >&2; exit 2 ;;
  esac
done

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
GUI="$ROOT/apps/usque_gui"

for cmd in flutter dart rustup cargo java python3 pwsh; do
  command -v "$cmd" >/dev/null 2>&1 || { echo "Missing tool: $cmd" >&2; exit 1; }
done

SDK="${ANDROID_SDK_ROOT:-${ANDROID_HOME:-}}"
if [ -z "$SDK" ]; then echo "Set ANDROID_SDK_ROOT (or ANDROID_HOME)." >&2; exit 1; fi
export ANDROID_SDK_ROOT="$SDK"
export ANDROID_HOME="$SDK"
for part in platforms/android-36 build-tools/36.0.0 ndk/29.0.14206865 cmake/3.22.1; do
  [ -d "$SDK/$part" ] || { echo "SDK component missing: $part" >&2; exit 1; }
done

FLUTTER_VERSION="$(flutter --version --machine | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["frameworkVersion"] + " " + d["frameworkRevision"])')"
if [ "$FLUTTER_VERSION" != "3.44.7 84fc5cbb223bc12f83d65b647ff8a56caf779ffd" ]; then
  echo "Wrong Flutter SDK; use the pinned 3.44.7 commit from the build guide (got: $FLUTTER_VERSION)." >&2
  exit 1
fi

export RUSTUP_TOOLCHAIN=1.97.1
export USQUE_ANDROID_ABI=arm64-v8a
# M6-R7 rename (2026-11-28): the app ships under the upstream package id
# again. It is a different app from the com.xehn.client.m5 XEHN builds
# (those must be uninstalled first; settings do not carry over), and it
# cannot install over upstream's own Usque (different signer).
export USQUE_ANDROID_APPLICATION_ID=io.github.georgexie2333.usque
export CARGO_BUILD_JOBS="${CARGO_BUILD_JOBS:-2}"
export GRADLE_OPTS="${GRADLE_OPTS:--Djava.net.preferIPv6Addresses=true -Xmx1536m -Dorg.gradle.workers.max=2 -Dorg.gradle.daemon=false}"
export JAVA_TOOL_OPTIONS="${JAVA_TOOL_OPTIONS:--Djava.net.preferIPv6Addresses=true -Xmx1536m}"

if [ "$RELEASE" -eq 1 ]; then
  for name in USQUE_ANDROID_KEYSTORE USQUE_ANDROID_STORE_PASSWORD USQUE_ANDROID_KEY_ALIAS USQUE_ANDROID_KEY_PASSWORD; do
    [ -n "${!name:-}" ] || { echo "Missing release signing variable: $name" >&2; exit 1; }
  done
  [ -f "$USQUE_ANDROID_KEYSTORE" ] || { echo "Release keystore file does not exist." >&2; exit 1; }
fi

cd "$ROOT"
python3 tool/check_openvpn_sources.py
for pattern in test_verify_android_apk.py test_android_symbol_reuse.py test_check_openvpn_sources.py; do
  python3 -m unittest discover -s tool -p "$pattern" -v
done
rustup run 1.97.1 cargo test -p usque-core --locked vpngate
pwsh -NoProfile -File tool/build_android_rust.ps1 -AbiFilter arm64-v8a -CargoAction clippy

cd "$GUI"
flutter pub get --enforce-lockfile
if [ "$FORMAT" -eq 1 ]; then dart format lib test; fi
dart format --output=none --set-exit-if-changed lib test
flutter analyze --no-pub
# shellcheck disable=SC2207
XEhn_TESTS=($(ls test/xehn_*_test.dart))
[ "${#XEhn_TESTS[@]}" -gt 0 ] || { echo "XEHN test files missing." >&2; exit 1; }
flutter test --no-pub "${XEhn_TESTS[@]}"
flutter test --no-pub --exclude-tags golden
flutter build apk --debug --config-only --no-pub --target-platform android-arm64
cd android
./gradlew --no-daemon :app:ktlintCheck
./gradlew --no-daemon :app:testDebugUnitTest :app:lintDebug
cd ..
flutter build apk --debug --no-pub --target-platform android-arm64
APK="$GUI/build/app/outputs/flutter-apk/app-debug.apk"
[ -f "$APK" ] || { echo "Debug APK not found." >&2; exit 1; }
sha256sum "$APK"

if [ "$RELEASE" -eq 1 ]; then
  flutter build apk --release --no-pub --split-per-abi --target-platform android-arm64 --split-debug-info=build/symbols/xehn-m5
  APK="$GUI/build/app/outputs/flutter-apk/app-arm64-v8a-release.apk"
  [ -f "$APK" ] || { echo "Release APK not found." >&2; exit 1; }
  python3 "$ROOT/tool/verify_android_apk.py" --apk "$APK" --abis arm64-v8a --version-code 31002 \
    --aapt2 "$SDK/build-tools/36.0.0/aapt2" --zipalign "$SDK/build-tools/36.0.0/zipalign"
  "$SDK/build-tools/36.0.0/apksigner" verify --verbose --print-certs "$APK"
  sha256sum "$APK"
fi

echo "Build pipeline completed: $APK. Device acceptance is still required."
