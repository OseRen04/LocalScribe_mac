#!/bin/bash
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck source=common.sh
source "$SCRIPT_DIR/common.sh"
localscribe_check_mac

OPEN_AFTER_BUILD=0
case "${1:-}" in
    "") ;;
    --open) OPEN_AFTER_BUILD=1 ;;
    *) localscribe_fail "使い方: bash scripts/build-local.sh [--open]" ;;
esac
[ "$#" -le 1 ] || localscribe_fail "引数が多すぎます。"
if [ ! -x "$LOCALSCRIBE_CLI_PATH" ] || [ ! -f "$LOCALSCRIBE_MODEL_PATH" ]; then
    printf '録音とMP3保存はWhisperなしでも使えます。ローカル文字起こしには bash Setup.command を実行してください。\n'
fi
if [ ! -x /opt/homebrew/bin/ffmpeg ] && [ ! -x /usr/local/bin/ffmpeg ] && [ ! -x /opt/local/bin/ffmpeg ]; then
    printf 'MP3保存にはFFmpegが必要です。Homebrewをお使いの場合は brew install ffmpeg を実行してください。\n'
fi
[ ! -d "$LOCALSCRIBE_SUPPORT_DIR/.setup.lock" ] || localscribe_fail "文字起こしエンジンのセットアップが実行中です。完了してから再実行してください。"

INSTALL_PARENT="$HOME/Applications"
INSTALL_APP="$INSTALL_PARENT/LocalScribe.app"
DIST_DIR="$PROJECT_DIR/dist"
DIST_APP="$DIST_DIR/LocalScribe.app"
localscribe_check_owned_bundle "$INSTALL_APP"
localscribe_check_owned_bundle "$DIST_APP"
if pgrep -u "$(id -u)" -x LocalScribe >/dev/null 2>&1; then
    localscribe_fail "LocalScribe が起動中です。録音・文字起こしを終えてアプリを終了してから再実行してください。"
fi
mkdir -p "$INSTALL_PARENT" "$DIST_DIR"
BUILD_LOCK="$DIST_DIR/.build.lock"
mkdir "$BUILD_LOCK" 2>/dev/null || localscribe_fail "別のローカルビルドが実行中です。実行中でなければ dist/.build.lock を確認してください。"
STAGE=""
INSTALL_STAGE=""
cleanup() {
    if [ -n "$STAGE" ] && [ -d "$STAGE" ]; then rm -rf "$STAGE"; fi
    if [ -n "$INSTALL_STAGE" ] && [ -d "$INSTALL_STAGE" ]; then rm -rf "$INSTALL_STAGE"; fi
    rmdir "$BUILD_LOCK" 2>/dev/null || true
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

cd "$PROJECT_DIR"
# Re-signing a local build can invalidate macOS privacy grants. Reuse only
# the verified installed bundle whose signed resources match these inputs.
SIGN_IDENTITY="${LOCALSCRIBE_SIGN_IDENTITY:--}"
BUILD_INPUTS=(Package.swift Launch.command scripts/build-local.sh scripts/common.sh Sources Resources Tests)
if [ -f Package.resolved ]; then BUILD_INPUTS+=(Package.resolved); fi
build_fingerprint() {
    {
        printf '%s\0' "$SIGN_IDENTITY"
        find -L "${BUILD_INPUTS[@]}" -type f ! -name .DS_Store -exec shasum -a 256 {} + | LC_ALL=C sort
    } | shasum -a 256 | awk '{print $1}'
}
FINGERPRINT="$(build_fingerprint)"
STAMP="Contents/Resources/LocalScribe-build.sha256"
if [ "$OPEN_AFTER_BUILD" -eq 1 ] && [ -x "$INSTALL_APP/Contents/MacOS/LocalScribe" ] &&
    [ -f "$INSTALL_APP/$STAMP" ] && [ ! -L "$INSTALL_APP/$STAMP" ] &&
    [ "$(cat "$INSTALL_APP/$STAMP")" = "$FINGERPRINT" ] &&
    codesign --verify --strict "$INSTALL_APP"; then
    printf '変更がないため、インストール済みの LocalScribe を開きます。\n'
    open "$INSTALL_APP"
    exit 0
fi

printf '録音・MP3保存・文字起こしのテストを実行します。\n'
xcrun swift test
printf 'Mac 用アプリを Release ビルドします。\n'
xcrun swift build --configuration release --product LocalScribe
BIN_DIR="$(xcrun swift build --configuration release --show-bin-path)"
[ -x "$BIN_DIR/LocalScribe" ] || localscribe_fail "アプリの実行ファイルを確認できません。"

STAGE="$(mktemp -d "$DIST_DIR/.app-stage.XXXXXX")"
STAGED_APP="$STAGE/LocalScribe.app"
mkdir -p "$STAGED_APP/Contents/MacOS" "$STAGED_APP/Contents/Resources"
cp "$BIN_DIR/LocalScribe" "$STAGED_APP/Contents/MacOS/LocalScribe"
cp "$PROJECT_DIR/Resources/Info.plist" "$STAGED_APP/Contents/Info.plist"
chmod 755 "$STAGED_APP/Contents/MacOS/LocalScribe"
if [ -f "$PROJECT_DIR/Resources/AppIcon.icns" ]; then
    cp "$PROJECT_DIR/Resources/AppIcon.icns" "$STAGED_APP/Contents/Resources/AppIcon.icns"
    /usr/libexec/PlistBuddy -c 'Add :CFBundleIconFile string AppIcon' "$STAGED_APP/Contents/Info.plist"
fi
plutil -lint "$STAGED_APP/Contents/Info.plist"
CURRENT_FINGERPRINT="$(build_fingerprint)"
[ "$CURRENT_FINGERPRINT" = "$FINGERPRINT" ] || localscribe_fail "ビルド中にファイルが変わりました。再実行してください。"
printf '%s\n' "$FINGERPRINT" > "$STAGED_APP/$STAMP"
codesign --force --sign "$SIGN_IDENTITY" --timestamp=none --identifier "$LOCALSCRIBE_BUNDLE_ID" "$STAGED_APP"
codesign --verify --strict --verbose=2 "$STAGED_APP"

if [ -e "$DIST_APP" ]; then
    DIST_BACKUP="$(mktemp -d "$DIST_DIR/.previous.XXXXXX")"
    mv "$DIST_APP" "$DIST_BACKUP/LocalScribe.app"
fi
mv "$STAGED_APP" "$DIST_APP"

# Copy the complete signed bundle before replacing the installed app.
INSTALL_STAGE="$(mktemp -d "$INSTALL_PARENT/.LocalScribe.install.XXXXXX")"
ditto "$DIST_APP" "$INSTALL_STAGE/LocalScribe.app"
codesign --verify --strict --verbose=2 "$INSTALL_STAGE/LocalScribe.app"
INSTALL_BACKUP=""
if [ -e "$INSTALL_APP" ]; then
    INSTALL_BACKUP="$(mktemp -d "$INSTALL_PARENT/.LocalScribe.previous.XXXXXX")"
    mv "$INSTALL_APP" "$INSTALL_BACKUP/LocalScribe.app"
fi
if ! mv "$INSTALL_STAGE/LocalScribe.app" "$INSTALL_APP"; then
    if [ -n "$INSTALL_BACKUP" ]; then mv "$INSTALL_BACKUP/LocalScribe.app" "$INSTALL_APP"; fi
    localscribe_fail "インストールに失敗しました。旧版があれば元の場所に戻しました。"
fi

printf '\nローカル版を生成しました: %s\n' "$INSTALL_APP"
printf 'バージョン: %s / 配布用の公証・App Store 公開は行っていません。\n' "$LOCALSCRIBE_VERSION"
if [ -n "$INSTALL_BACKUP" ]; then printf '旧版の退避先: %s\n' "$INSTALL_BACKUP/LocalScribe.app"; fi
if [ "$OPEN_AFTER_BUILD" -eq 1 ]; then open "$INSTALL_APP"; fi
