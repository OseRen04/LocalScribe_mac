#!/bin/bash
# Shared helpers. Compatible with the Bash 3.2 shipped with macOS.
# These constants are consumed by scripts that source this file.
# shellcheck disable=SC2034
set -euo pipefail

LOCALSCRIBE_BUNDLE_ID="local.localscribe.mac"
LOCALSCRIBE_VERSION="0.1.0"
LOCALSCRIBE_SUPPORT_DIR="$HOME/Library/Application Support/LocalScribe"
LOCALSCRIBE_RUNTIME_DIR="$LOCALSCRIBE_SUPPORT_DIR/runtime/whisper.cpp"
LOCALSCRIBE_MODEL_DIR="$LOCALSCRIBE_SUPPORT_DIR/models"
LOCALSCRIBE_MODEL_PATH="$LOCALSCRIBE_MODEL_DIR/ggml-small.bin"
LOCALSCRIBE_CLI_PATH="$LOCALSCRIBE_RUNTIME_DIR/build/bin/whisper-cli"
LOCALSCRIBE_WHISPER_TAG="v1.8.3"
LOCALSCRIBE_WHISPER_COMMIT="2eeeba56e9edd762b4b38467bab96c2517163158"
LOCALSCRIBE_MODEL_SHA256="1be3a9b2063867b937e64e2ec7483364a79917e157fa98c5d94b5c1fffea987b"
LOCALSCRIBE_MODEL_REVISION="fb5ed9369c26eaf08392504d8446da431e0fffb9"

localscribe_fail() {
    printf '\nエラー: %s\n' "$*" >&2
    exit 1
}

localscribe_check_mac() {
    [ "$(uname -s)" = "Darwin" ] || localscribe_fail "このスクリプトは macOS 14.2 以降の Mac で実行してください。"
    local system_version system_major system_minor
    system_version="$(sw_vers -productVersion)"
    system_major="${system_version%%.*}"
    system_minor="${system_version#*.}"
    system_minor="${system_minor%%.*}"
    if [ "$system_major" -lt 14 ] || { [ "$system_major" -eq 14 ] && [ "$system_minor" -lt 2 ]; }; then
        localscribe_fail "macOS 14.2 以降が必要です。現在: $system_version"
    fi
    if ! xcode-select -p >/dev/null 2>&1; then
        localscribe_fail "Xcode Command Line Tools がありません。ターミナルで xcode-select --install を実行し、インストール完了後に再実行してください。"
    fi
    if ! xcrun --find swift >/dev/null 2>&1; then
        localscribe_fail "Swift がありません。Xcode または Xcode Command Line Tools を設定してください。"
    fi
    local swift_version swift_major swift_minor
    swift_version="$(xcrun swift --version | sed -nE 's/.*Swift version ([0-9]+)\.([0-9]+).*/\1 \2/p' | head -n 1)"
    [ -n "$swift_version" ] || localscribe_fail "Swift のバージョンを確認できません。Xcode Command Line Tools を確認してください。"
    read -r swift_major swift_minor <<< "$swift_version"
    if [ "$swift_major" -lt 5 ] || { [ "$swift_major" -eq 5 ] && [ "$swift_minor" -lt 9 ]; }; then
        localscribe_fail "Swift 5.9 以降が必要です。Xcode または Command Line Tools を更新してください。"
    fi
    if [ "$(uname -m)" != "arm64" ]; then
        printf '注意: Apple Silicon のネイティブ実行を推奨します。Intel / Rosetta の実行性能は未確認です。\n'
    fi
}

localscribe_check_owned_bundle() {
    local app_path="$1"
    if [ -L "$app_path" ]; then
        localscribe_fail "シンボリックリンクのアプリは置き換えません: $app_path"
    fi
    if [ -e "$app_path" ]; then
        local bundle_id
        bundle_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app_path/Contents/Info.plist" 2>/dev/null || true)"
        [ "$bundle_id" = "$LOCALSCRIBE_BUNDLE_ID" ] || localscribe_fail "同名の別アプリがあるため停止しました: $app_path"
    fi
}
