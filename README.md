# LocalScribe — Mac 内で録音・文字起こし

Google Meet や YouTube などのシステム音声を録音し、停止後にローカルの Whisper で日本語に文字起こしする、開発者向け macOS アプリです。自分のマイクも別トラックとして録音できます。

**この配布物はソースコードです。** 同梱スクリプトが、実行した Mac 上でテスト、Release ビルド、ad-hoc 署名、ユーザーの Applications フォルダへのインストールを行います。App Store 公開、Developer ID 署名、公証は行いません。収録権限や実際の入力機器を使った録音・文字起こしは、[実機の確認手順](docs/ACCEPTANCE.md) で確認してください。

## 録音とMP3保存だけを使う場合・既存版の更新

macOS 14.2 以降で Xcode または Command Line Tools（Swift 5.9 以降）を用意し、起動中の LocalScribe を終了します。Homebrew を使う場合は、リポジトリのルートで次を実行してください。Whisper のモデルは不要です。

```bash
([ -x /opt/homebrew/bin/ffmpeg ] || [ -x /usr/local/bin/ffmpeg ] || [ -x /opt/local/bin/ffmpeg ] || brew install ffmpeg) &&
bash Launch.command
```

## ローカル文字起こしも使う場合の初回セットアップ

必要なものは macOS 14.2 以降、Swift 5.9 以降を含む Xcode または Xcode Command Line Tools、CMake、初回セットアップ時のインターネット接続です。Apple Silicon の Mac を推奨します。Intel / Rosetta の動作・速度は未確認です。

1. ZIP を展開し、ターミナルで展開先の `LocalScribe` フォルダに移動します。
2. 次を実行します。

   ```bash
   bash Setup.command
   ```

3. アプリ起動後、macOS から求められた画面・システム音声の収録権限を許可します。マイクを有効にする場合はマイク権限も許可します。権限を変更したあとに再起動を求められた場合は、LocalScribe をいったん終了して開き直してください。

Xcode Command Line Tools がない場合は、先に次を実行し、インストール完了を待ってからセットアップを再実行します。

```bash
xcode-select --install
```

CMake が見つからず Homebrew が導入済みの場合、セットアップは `brew install cmake` を実行します。Homebrew 自体は自動導入しません。両方ない場合は [CMake 公式サイト](https://cmake.org/download/) から CMake を導入して PATH を設定するか、導入済みの Homebrew で `brew install cmake` を実行してください。CMake.app を利用する場合の例は次のとおりです。

```bash
export PATH="/Applications/CMake.app/Contents/bin:$PATH"
bash Setup.command
```

初回は whisper.cpp のソースと日本語対応 `small` モデル（約 488 MB）を取得します。ソースのコミットとモデルの SHA-256 を固定値と照合します。ビルドにかかる時間は Mac と回線に依存します。

## 使い方

1. 音声の取得元を、すべてのアプリまたは特定のアプリから選びます。
2. 自分の声も必要ならマイク録音を有効にします。
3. 録音を開始し、Meet や YouTube の音声を流します。
4. 「録音を停止して保存」を押します。「停止後にMP3を保存」がオンなら、MP3 の作成後にファイル名が表示されます。クリックすると Finder で確認できます。
5. ローカル文字起こしは任意です。自動処理の変更は「設定」→「文字起こしと権限」で行えます。

ブラウザを指定すると、そのブラウザの別タブの音声も対象になります。タブ単位の指定はできません。すべてのアプリを選んだ場合は、他のアプリの通知音なども入ります。画面の収録権限を利用しますが、画面映像をファイルに保存する実装はありません。

マイク録音中にスピーカーから会議音声を流すと、同じ発言をマイクが拾い、二重に文字起こしする場合があります。自分と相手の両方を記録するときはヘッドホンを利用してください。

文字起こしの「システム音声」「マイク」は取得元の区別です。会議参加者ごとの話者識別ではありません。初版にリアルタイム文字起こし、人物の声紋識別、LLM による要約・議事録生成は含まれません。誤認識は発生するため、固有名詞や数値は音声を聞いて確認してください。

## MP3で保存する

MP3 の書き出しには [FFmpeg](https://formulae.brew.sh/formula/ffmpeg) が必要です。Homebrew を使う場合は初回に次を実行します。

```bash
brew install ffmpeg
```

**新しい録音**では、初期設定で停止後に MP3 を自動保存します。録音タイトルがファイル名になります。空欄なら日時を使い、同名のファイルがある場合は ` (2)` などの番号を付けます。「設定」→「録音と保存先」で保存先を選べます。標準では各録音のフォルダに保存します。変換に失敗した場合も、元の WAV から再度書き出せます。

**既存の録音**はライブラリから選び、「MP3で保存…」で好きな名前と保存先を指定します。「書き出す」からシステム音声だけ、またはマイクだけを指定することもできます。文字起こしは不要です。録音・文字起こしなどの処理中は、処理が終わるまで待ってください。

システム音声とマイクの両方を録音した場合は、2つを時刻に合わせて1本にまとめるか、片方だけを保存できます。MP3 はモノラル、16 kHz、64 kbps です。変換はこの Mac で行い、元の WAV は残します。

アプリは `/opt/homebrew/bin/ffmpeg`、`/usr/local/bin/ffmpeg`、`/opt/local/bin/ffmpeg` の順に探します。FFmpeg を導入しなくても録音、文字起こし、削除は使えます。

## 3分ごとの予備保存とMP3への復元

「3分ごとにWAVを予備保存」は初期設定でオンです。録音を止めず、音源ごとに3分ずつ WAV を確定します。通常の停止時には、3分に満たない最後の区間も保存します。標準の保存先は各録音の `Backup` フォルダです。「設定」→「録音と保存先」で別のフォルダを選ぶと、その中に録音ごとの UUID フォルダを作成します。外付けドライブへの書き込みに失敗した場合は画面に警告が出ます。

復元には、左下の「予備録音からMP3を復元…」を押し、`system_001.wav` や `microphone_001.wav` のあるフォルダを選びます。復元する MP3 の名前と保存先を指定してください。各音源の先頭から連続して読み込める区間を使い、復元できた時間を表示します。元の予備ファイルは残ります。

録音中にアプリが落ちた場合、確定前の区間は復元できないことがあります。最初の3分間は確定済みファイルがありません。音声入力は本録音と共通です。入力の途絶や同じドライブの故障には備えられません。予備保存だけで音声データの完全な復旧は保証されません。

## 録音を削除する

録音ライブラリの項目を右クリックして「録音を削除…」を選ぶか、録音タイトルの横のゴミ箱ボタンを押します。タイトル・日時・長さを確認し、「ゴミ箱に移す」を押します。

**標準の MP3、予備録音、音声、文字起こしなど、その録音フォルダの中身がすべて Mac のゴミ箱に移ります。** 別の場所に保存した MP3 や予備録音は残ります。戻す場合はアプリを終了し、Finder のゴミ箱から録音フォルダを元の場所に戻してから、アプリを起動してください。

## ローカルに保存されるもの

| 内容 | 保存先 |
| --- | --- |
| インストールされたアプリ | `~/Applications/LocalScribe.app` |
| ソースから生成したアプリ | `LocalScribe/dist/LocalScribe.app` |
| whisper.cpp と実行ファイル | `~/Library/Application Support/LocalScribe/runtime/whisper.cpp/` |
| 初期モデル | `~/Library/Application Support/LocalScribe/models/ggml-small.bin` |
| 各録音と文字起こし | `~/Library/Application Support/LocalScribe/Recordings/<UUID>/` |

各録音フォルダには `session.json`、`system.wav`、マイク有効時の `microphone.wav`、文字起こし成功時の `transcript.txt` / `transcript.srt` / `transcript.json` が入ります。`transcription-runs` には処理ごとの中間出力・診断情報を残します。

セットアップ完了後、録音と文字起こしの処理にネット接続は不要です。アプリは音声や文字起こしを外部 API へ送信せず、サーバーも起動しません。モデルと実行エンジンのパスはアプリ内の設定で変更できます。別のモデルを使う場合は whisper.cpp 対応の多言語モデルを指定してください。`.en` 付きの英語専用モデルは日本語向けではありません。

## 開発・再ビルド

ソース修正後は、起動中の LocalScribe を終了してから次を実行します。

```bash
bash Launch.command
```

このスクリプトは既存のエンジンとモデルを使い、`swift test`、Release ビルド、署名、インストール、起動を順に実行します。通常利用では Finder のユーザー用 Applications フォルダからアプリを起動すれば十分です。

アプリはローカル開発用の ad-hoc 署名です。ビルドし直すと macOS が別のコードとして扱い、収録権限の再許可を求めることがあります。「システム設定 → プライバシーとセキュリティ」の画面収録・システム音声とマイクの項目を確認し、必要なら対象アプリを登録し直して再起動してください。OS 全体のセキュリティ設定を無効にする必要はありません。

インストール先に同名の別アプリがある場合は停止します。既存の LocalScribe は退避してから入れ替え、退避場所をターミナルに表示します。録音データとモデルはアプリ更新で削除しません。生成された `.app` 単体はエンジンとモデルを内包していないため、別の Mac にコピーするだけでは文字起こしできません。

## うまく動かない場合

| 症状 | 確認すること |
| --- | --- |
| システム音声を取得できない | 収録権限、実際に音が再生されていること、選択したアプリが正しいことを確認。アプリ再起動後に再試行。 |
| マイクを取得できない | マイク権限、macOS の入力デバイス設定を確認。 |
| 文字起こしエンジン・モデルが見つからない | `bash Setup.command` を完了させる。独自パスを使っている場合は設定で実在するファイルを指定。 |
| Metal の初期化で失敗する | アプリ設定で GPU 利用を無効にし、CPU で再試行。 |
| 入力音声が二重になる | ヘッドホンを使うか、マイク録音を無効にする。 |
| セットアップの固定ハッシュと一致しない | 既存モデル・runtime を退避して再取得。照合処理を削除して続行しない。 |
| セットアップ／ビルドのロックが残った | 別の処理が動いていないことを確認してから、エラーに表示された空のロックディレクトリを削除。 |

実機で確認すべき項目は [docs/ACCEPTANCE.md](docs/ACCEPTANCE.md)、構成と検証範囲は [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md) に記載しています。

## 一次資料

- [Apple: ScreenCaptureKit](https://developer.apple.com/documentation/screencapturekit)
- [Apple: Capturing screen content in macOS](https://developer.apple.com/documentation/screencapturekit/capturing-screen-content-in-macos)
- [Apple: Take ScreenCaptureKit to the next level — 音声のフィルターはアプリ単位](https://developer.apple.com/videos/play/wwdc2022/10155/)
- [whisper.cpp v1.8.3 リリース](https://github.com/ggml-org/whisper.cpp/releases/tag/v1.8.3)
- [固定コミット](https://github.com/ggml-org/whisper.cpp/commit/2eeeba56e9edd762b4b38467bab96c2517163158)
- [small モデルと SHA-256](https://huggingface.co/ggerganov/whisper.cpp/blob/fb5ed9369c26eaf08392504d8446da431e0fffb9/ggml-small.bin)
- [Whisper: モデルの性質と制約](https://github.com/openai/whisper/blob/main/model-card.md)
