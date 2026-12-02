# 構成と検証範囲

## 実装の境界

SwiftUI の GUI、ScreenCaptureKit のシステム音声取得、AVAudioEngine のマイク取得、ファイル保存、ローカル subprocess による whisper.cpp 呼び出しで構成します。文字起こしエンジンは音声認識モデルです。汎用 LLM の要約機能は初版の対象にしていません。

システム音声とマイクは 16 kHz / モノラルの WAV に別々に保存し、各トラックを別々に文字起こしして時刻順に結合します。音量差やスピーカーの回り込みを、取得元ラベルだけで解決できるわけではありません。人物ごとの話者識別も行いません。

GUI は Swift Package の `LocalScribe` 実行ターゲットです。macOS の権限要求をアプリとして扱わせるため、通常利用では裸の `swift run` ではなく `.app` バンドルから起動してください。`Info.plist` に画面・システム音声とマイクの利用目的を含めています。システム音声の取得には ScreenCaptureKit に対する macOS の収録許可が必要です。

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

`scripts/build-local.sh` は次を順に行います。

1. OS・Swift・エンジン・モデルを確認する。
2. `swift test` を実行する。失敗した場合は先へ進まない。
3. `swift build --configuration release --product LocalScribe` を実行する。
4. `.app` を組み立て、ad-hoc 署名し、署名を検証する。
5. 同じ bundle identifier の旧版だけを退避してインストールする。
6. `--open` 指定時はアプリを起動する。

開発者向けのローカル利用を想定しています。ad-hoc 署名は Developer ID の代わりになる配布資格ではなく、他者に配布する際の Gatekeeper の扱いを保証しません。署名と権限の関係は OS のバージョンに依存するため、更新後も受け入れ確認が必要です。

## この作成環境での検証限界

作成環境は Linux です。macOS SDK、Xcode、Mac の音声入出力デバイスを使ったビルド・実行確認は行えていません。

Linux で実行済みの確認は、Swift全11ファイルのTree-sitterによる構文解析、シェル全5ファイルの `bash -n`、ShellCheck、plist の解析、両起動スクリプトの対象外OS拒否です。XCTestの8件はソースに含めていますが、Swiftコンパイラがないため未実行です。Swiftの型検査・リンク・実機起動も未実施です。これらの静的確認だけでは、ScreenCaptureKit、AVAudioEngine、SwiftUI、TCC 権限、Metal、ad-hoc 署名が実機で機能する証明になりません。実機の確認手順は [ACCEPTANCE.md](ACCEPTANCE.md) を使用してください。

## 依存ライセンス

whisper.cpp と Whisper モデルの一次配布元は MIT ライセンスを掲示しています。セットアップで取得する whisper.cpp のソースには upstream の LICENSE が含まれます。別のモデルを指定する場合は、そのモデルの利用条件を確認してください。

- [whisper.cpp ライセンス](https://github.com/ggml-org/whisper.cpp/blob/v1.8.3/LICENSE)
- [Whisper ライセンス](https://github.com/openai/whisper/blob/main/LICENSE)
- [固定モデルの配布ページ](https://huggingface.co/ggerganov/whisper.cpp/blob/fb5ed9369c26eaf08392504d8446da431e0fffb9/ggml-small.bin)
