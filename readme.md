# Windows 11 ProでUWFを使用する
WindowsのProエディションではコマンドによってUWFをインストールすることは可能ですが、uwfmgrを実行しても無応答で終了します。しかしWMI経由では操作が可能なため、WMIから操作するスクリプトを作成しました。

## インストール

```cmd
DISM /Online /Enable-Feature /FeatureName:Client-DeviceLockdown /FeatureName:Client-UnifiedWriteFilter /NoRestart
```

その後このリポジトリのクローンのディレクトリをPathに登録する。

## 使い方

```cmd
uwfmgr-pro get-config
uwfmgr-pro volume get-config all
uwfmgr-pro overlay get-config
uwfmgr-pro servicing get-config
```

設定変更は管理者権限（「管理者として実行」したコマンド プロンプト / PowerShell）で行います。

```cmd
:: UWF を無効化（次回起動から）
uwfmgr-pro volume unprotect C:
uwfmgr-pro filter disable

:: 再度有効化（次回起動から）
uwfmgr-pro filter enable
uwfmgr-pro volume protect C:

:: オーバーレイ設定（UWF が現在のセッションで無効なときに変更可能）
uwfmgr-pro overlay set-size 1024
uwfmgr-pro overlay set-type RAM

:: ファイル / レジストリ除外（次回起動から）
uwfmgr-pro file add-exclusion C:\Users\Public\Documents
uwfmgr-pro file get-exclusions C:
uwfmgr-pro registry add-exclusion HKLM\SOFTWARE\MyApp
uwfmgr-pro registry get-exclusions

:: 保護中の変更を物理ディスクへ確定
uwfmgr-pro file commit C:\path\to\file.txt
uwfmgr-pro file commit-delete C:\path\to\file.txt

:: サービス モード（Windows Update 実行用）
uwfmgr-pro servicing enable
```

`uwfmgr-pro help` で全コマンドを表示します。

## 再起動後の確認手順

1. Windows を再起動する。
2. 新しいコマンド プロンプト / PowerShell で以下を実行する。

```cmd
uwfmgr-pro get-config
```

期待される表示:

- `Filter` の `Current session : Enabled`、`Next session : Enabled`
- `Volumes` の `Current session :` に `C:  Protected=True ...`

3. 動作確認する場合は、保護中の C: にテスト ファイルを作成します。

```cmd
echo test > C:\uwf-test.txt
uwfmgr-pro overlay get-consumption
```

`Overlay` の `Consumption` が増えていれば UWF が書き込みをオーバーレイにリダイレクトしています。
もう一度再起動すると `C:\uwf-test.txt` は消え、C: が元の状態に戻ります。

## 注意事項

- これは Microsoft の公式サポート外の方法です（Pro は UWF 非対応エディション）。自己責任で使用してください。
- Homeエディションは未検証です。
- UWF を有効にすると、再起動のたびに C: への変更（インストールしたソフト、設定、ダウンロード、ブラウザの履歴など）が破棄されます。残したいデータは除外設定を入れるか、別ドライブ / ネットワークに保存してください。
- 初回有効化時に、ページング ファイル無効化、システムの復元無効化、SysMain / Windows Search / 最適化サービスの停止、高速スタートアップ無効化、BCD の `bootstatuspolicy` を `ignoreallfailures` に変更、などの調整が自動で入ります（UWF の仕様）。
- 解除したい場合は、管理者権限で `uwfmgr-pro volume unprotect C:` と `uwfmgr-pro filter disable` を実行してから再起動してください。
- 本家 `uwfmgr.exe` は Pro では引き続き無言のままです（`uwfmgr-pro` を使ってください）。
- 将来の Windows 更新で UWF の WMI プロバイダーの仕様が変わる可能性があります。
