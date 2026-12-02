#!/bin/bash
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=common.sh
source "$SCRIPT_DIR/common.sh"
localscribe_check_mac
umask 077
if pgrep -u "$(id -u)" -x LocalScribe >/dev/null 2>&1; then
    localscribe_fail "LocalScribe が起動中です。録音・文字起こしを終えてアプリを終了してからセットアップを実行してください。"
fi

mkdir -p "$LOCALSCRIBE_SUPPORT_DIR/runtime" "$LOCALSCRIBE_MODEL_DIR"
LOCK_DIR="$LOCALSCRIBE_SUPPORT_DIR/.setup.lock"
mkdir "$LOCK_DIR" 2>/dev/null || localscribe_fail "セットアップがすでに実行中です。実行中でなければ $LOCK_DIR を確認し、空のロックディレクトリだけを削除して再実行してください。"
SOURCE_STAGE=""
MODEL_TEMP=""
cleanup() {
    if [ -n "$SOURCE_STAGE" ] && [ -d "$SOURCE_STAGE" ]; then rm -rf "$SOURCE_STAGE"; fi
    if [ -n "$MODEL_TEMP" ] && [ -f "$MODEL_TEMP" ]; then rm -f "$MODEL_TEMP"; fi
    rmdir "$LOCK_DIR" 2>/dev/null || true
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

if ! command -v cmake >/dev/null 2>&1; then
    BREW="$(command -v brew || true)"
    if [ -z "$BREW" ] && [ -x /opt/homebrew/bin/brew ]; then BREW="/opt/homebrew/bin/brew"; fi
    if [ -z "$BREW" ] && [ -x /usr/local/bin/brew ]; then BREW="/usr/local/bin/brew"; fi
    if [ -z "$BREW" ]; then
        localscribe_fail "CMake が必要です。https://cmake.org/download/ から導入するか、Homebrew 導入済みなら brew install cmake を実行し、再実行してください。Homebrew 自体は自動インストールしません。"
    fi
    printf '既存の Homebrew で CMake をインストールします。\n'
    "$BREW" install cmake
    BREW_PREFIX="$("$BREW" --prefix)"
    export PATH="$BREW_PREFIX/bin:$PATH"
fi
command -v cmake >/dev/null 2>&1 || localscribe_fail "CMake が PATH に見つかりません。"

if [ -L "$LOCALSCRIBE_RUNTIME_DIR" ]; then
    localscribe_fail "runtime のシンボリックリンクは使用しません: $LOCALSCRIBE_RUNTIME_DIR"
fi
if [ -e "$LOCALSCRIBE_RUNTIME_DIR" ]; then
    [ -f "$LOCALSCRIBE_RUNTIME_DIR/.localscribe-managed" ] || localscribe_fail "既存の未管理 runtime を上書きしません: $LOCALSCRIBE_RUNTIME_DIR"
    [ -d "$LOCALSCRIBE_RUNTIME_DIR/.git" ] || localscribe_fail "runtime の Git 情報がありません。フォルダを退避して再実行してください。"
    CURRENT_COMMIT="$(git -C "$LOCALSCRIBE_RUNTIME_DIR" rev-parse HEAD)"
    [ "$CURRENT_COMMIT" = "$LOCALSCRIBE_WHISPER_COMMIT" ] || localscribe_fail "runtime のコミットが想定と異なります。既存フォルダを退避して再実行してください。"
    [ -z "$(git -C "$LOCALSCRIBE_RUNTIME_DIR" status --porcelain --untracked-files=no)" ] || localscribe_fail "runtime のソースに変更があります。変更を保存してから再実行してください。"
else
    printf 'whisper.cpp %s を取得します。\n' "$LOCALSCRIBE_WHISPER_TAG"
    SOURCE_STAGE="$(mktemp -d "$LOCALSCRIBE_SUPPORT_DIR/runtime/.source.XXXXXX")"
    git -c advice.detachedHead=false clone --depth 1 --branch "$LOCALSCRIBE_WHISPER_TAG" \
        https://github.com/ggml-org/whisper.cpp.git "$SOURCE_STAGE/whisper.cpp"
    DOWNLOADED_COMMIT="$(git -C "$SOURCE_STAGE/whisper.cpp" rev-parse HEAD)"
    [ "$DOWNLOADED_COMMIT" = "$LOCALSCRIBE_WHISPER_COMMIT" ] || localscribe_fail "取得した whisper.cpp のコミットが固定値と一致しません。"
    printf '%s\n' "$LOCALSCRIBE_WHISPER_COMMIT" > "$SOURCE_STAGE/whisper.cpp/.localscribe-managed"
    mv "$SOURCE_STAGE/whisper.cpp" "$LOCALSCRIBE_RUNTIME_DIR"
fi

printf 'ローカル文字起こしエンジンをビルドします。\n'
cmake -S "$LOCALSCRIBE_RUNTIME_DIR" -B "$LOCALSCRIBE_RUNTIME_DIR/build" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_OSX_DEPLOYMENT_TARGET=14.2 \
    -DBUILD_SHARED_LIBS=OFF \
    -DGGML_METAL=ON \
    -DGGML_METAL_EMBED_LIBRARY=ON \
    -DWHISPER_BUILD_TESTS=OFF \
    -DWHISPER_BUILD_EXAMPLES=ON \
    -DWHISPER_BUILD_SERVER=OFF \
    -DWHISPER_CURL=OFF
BUILD_JOBS="$(sysctl -n hw.logicalcpu)"
if [ "$BUILD_JOBS" -gt 8 ]; then BUILD_JOBS=8; fi
cmake --build "$LOCALSCRIBE_RUNTIME_DIR/build" --config Release --target whisper-cli --parallel "$BUILD_JOBS"
[ -x "$LOCALSCRIBE_CLI_PATH" ] || localscribe_fail "whisper-cli の生成を確認できません。"

if [ -L "$LOCALSCRIBE_MODEL_PATH" ]; then
    localscribe_fail "モデルのシンボリックリンクは置き換えません: $LOCALSCRIBE_MODEL_PATH"
fi
if [ -f "$LOCALSCRIBE_MODEL_PATH" ]; then
    printf '既存モデルの SHA-256 を検証します。\n'
    MODEL_ACTUAL="$(shasum -a 256 "$LOCALSCRIBE_MODEL_PATH" | awk '{print $1}')"
    [ "$MODEL_ACTUAL" = "$LOCALSCRIBE_MODEL_SHA256" ] || localscribe_fail "既存の ggml-small.bin の SHA-256 が一致しません。別のモデルならアプリの設定で指定してください。標準モデルを再取得する場合は既存ファイルを退避して再実行してください。"
elif [ -e "$LOCALSCRIBE_MODEL_PATH" ]; then
    localscribe_fail "モデル保存先が通常のファイルではありません: $LOCALSCRIBE_MODEL_PATH"
else
    printf '日本語対応 Whisper small モデル（約 488 MB）を取得します。\n'
    MODEL_TEMP="$(mktemp "$LOCALSCRIBE_MODEL_DIR/.ggml-small.XXXXXX")"
    curl --fail --location --show-error --retry 3 --connect-timeout 30 \
        --proto '=https' --proto-redir '=https' \
        "https://huggingface.co/ggerganov/whisper.cpp/resolve/$LOCALSCRIBE_MODEL_REVISION/ggml-small.bin" \
        --output "$MODEL_TEMP"
    MODEL_ACTUAL="$(shasum -a 256 "$MODEL_TEMP" | awk '{print $1}')"
    [ "$MODEL_ACTUAL" = "$LOCALSCRIBE_MODEL_SHA256" ] || localscribe_fail "取得したモデルの SHA-256 が一致しません。未検証ファイルは使用しません。"
    mv "$MODEL_TEMP" "$LOCALSCRIBE_MODEL_PATH"
    MODEL_TEMP=""
fi

printf 'whisper.cpp=%s\ncommit=%s\nmodel=small\nmodel_sha256=%s\n' \
    "$LOCALSCRIBE_WHISPER_TAG" "$LOCALSCRIBE_WHISPER_COMMIT" "$LOCALSCRIBE_MODEL_SHA256" \
    > "$LOCALSCRIBE_SUPPORT_DIR/runtime-version.txt"
printf '\n文字起こしエンジンとモデルを準備しました。以降の録音・文字起こしに通信は不要です。\n'
