# 構成と検証範囲

## 実装の境界

SwiftUI の GUI、Core Audio または ScreenCaptureKit によるシステム音声取得、AVAudioEngine のマイク取得、ファイル保存、ローカル subprocess による whisper.cpp 呼び出しで構成します。

システム音声とマイクは 16 kHz / モノラルの WAV に別々に保存し、各トラックを別々に文字起こしして時刻順に結合します。音量差やスピーカーの回り込みを、取得元ラベルだけで解決できるわけではありません。人物ごとの話者識別も行いません。

GUI は Swift Package の `LocalScribe` 実行ターゲットです。通常は `~/Applications/LocalScribe.app` から起動してください。

「Mac全体」は macOS 14.2 以降の Core Audio プロセスタップを使います。`NSAudioCaptureUsageDescription` を宣言し、非公開の集約デバイスでシステム音声を受け取ります。録音開始時の許可待ちはバックグラウンドで行い、保存準備ができるまで入力を破棄します。アプリ一覧は NSWorkspace で取得します。アプリ指定と「Mac全体（従来方式）」だけが ScreenCaptureKit を呼びます。選択した方式が失敗したとき、別の方式に自動で切り替えません。

新規録音は連続 WAV だけを書き込みます。旧版の `backupPath` と `BackupRecovery` は既存ファイルの取り込みに使います。

## 録音の削除と MP3 保存

削除時には確認画面に表示した録音の UUID を使い、フォルダと `session.json` の ID を確認します。`FileManager.trashItem` が成功した後にだけ一覧から除外します。失敗時に完全削除へ切り替える処理はありません。録音・文字起こし・MP3 保存は同時に実行できず、処理中の削除も無効です。

`SessionStore` は選択した音源に対応する WAV を検証します。`MP3Exporter` はローカルの FFmpeg をバックグラウンドで実行します。アプリが保存する WAV は無音区間を含む共通の時間軸を持つので、追加の補正には記録済みのオフセットだけを使います。2 音源の合成には `amix`、MP3 の生成には `libmp3lame` を使います。保存先と同じディレクトリに一時領域を作成し、変換成功後に `rename` で置き換えます。

## 依存関係の固定

| 対象 | 固定値 |
| --- | --- |
| whisper.cpp | `v1.8.3` |
| コミット | `2eeeba56e9edd762b4b38467bab96c2517163158` |
| 初期モデル | `ggml-small.bin`（多言語） |
| モデル SHA-256 | `1be3a9b2063867b937e64e2ec7483364a79917e157fa98c5d94b5c1fffea987b` |
| モデル取得元のリビジョン | `fb5ed9369c26eaf08392504d8446da431e0fffb9` |

固定コミットは upstream のリリースページと Git のタグ参照で照合しています。モデルの SHA-256 は upstream の Hugging Face ファイル情報に基づきます。セットアップは一致しないデータを使わず停止します。CMake と Swift は利用者の環境にあるものを使うため、ビルド全体がビット単位で再現可能であるとは主張しません。

whisper.cpp は静的ライブラリと埋め込み Metal ソースでビルドし、`WHISPER_CURL=OFF`、`WHISPER_BUILD_SERVER=OFF` に設定しています。アプリはローカルの CLI を直接起動し、シェルへ会話内容を渡しません。

## ローカルリリース

`Launch.command` は `scripts/build-local.sh --open` を呼びます。入力ファイルと署名指定のハッシュが保存済みの値と一致し、インストール済みアプリの署名が有効なら、そのまま開きます。`bash scripts/build-local.sh` では毎回テストとビルドを行います。

ビルド時は次を順に行います。

1. OS・Swift を確認する。Whisper や FFmpeg がない場合は案内を表示してビルドを続ける。
2. `swift test` を実行する。失敗した場合は先へ進まない。
3. `swift build --configuration release --product LocalScribe` を実行する。
4. `.app` を組み立て、指定された署名（標準は ad-hoc）を施して検証する。
5. 同じ bundle identifier の旧版だけを退避してインストールする。
6. `--open` 指定時はアプリを起動する。

開発者向けのローカル利用を想定しています。ad-hoc 署名は Developer ID の代わりになる配布資格ではなく、他者に配布する際の Gatekeeper の扱いを保証しません。署名と権限の関係は OS のバージョンに依存するため、更新後も受け入れ確認が必要です。

## テスト

macOS で `swift test` と `swift build -c release --product LocalScribe` を実行します。FFmpeg が見つからない場合、MP3 を生成して再度デコードするテストはスキップされます。全項目の確認には `brew install ffmpeg` などで FFmpeg を導入してください。

MP3 のテストでは合成音を使い、長さ、音の間隔、無音区間、変換失敗時の既存ファイルの保護を確認します。削除テストは一時フォルダ内で移動先を差し替え、利用者の録音やゴミ箱に触れません。権限ダイアログや実際の録音を含む確認は [ACCEPTANCE.md](ACCEPTANCE.md) に従います。

## 依存ライセンス

whisper.cpp と Whisper モデルの一次配布元は MIT ライセンスを掲示しています。セットアップで取得する whisper.cpp のソースには upstream の LICENSE が含まれます。別のモデルを指定する場合は、そのモデルの利用条件を確認してください。

- [whisper.cpp ライセンス](https://github.com/ggml-org/whisper.cpp/blob/v1.8.3/LICENSE)
- [Whisper ライセンス](https://github.com/openai/whisper/blob/main/LICENSE)
- [固定モデルの配布ページ](https://huggingface.co/ggerganov/whisper.cpp/blob/fb5ed9369c26eaf08392504d8446da431e0fffb9/ggml-small.bin)
