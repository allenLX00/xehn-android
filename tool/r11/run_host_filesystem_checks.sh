#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
kotlinc \
  "$root/apps/usque_gui/android/app/src/main/kotlin/io/github/georgexie2333/usque/PsiphonStartup.kt" \
  "$root/tool/r11/PsiphonStartupFilesystemCheck.kt" \
  -include-runtime -d "$work/r11-filesystem.jar"
java -jar "$work/r11-filesystem.jar"
