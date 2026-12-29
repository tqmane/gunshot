# Google フォト互換性アーキテクチャ（バージョン非固定・更新耐性設計）

[ドキュメントポータル](../README.md) · [内部解析インデックス](index.md)

Gunshot は、Google フォトのバージョン番号（`CFBundleShortVersionString`）によるハードコード判定・上限／下限ゲートを一切持たず、**実行時のクラス構造・セレクタ・正規化 ABI シグネチャ・`Info.plist` メタデータから動的にフックを構成する設計**になっています。これにより、日常的なアプリアップデートに対して再ビルドなしで追従し、万一内部構造が大きく変化した箇所があってもクラッシュせず安全にフォールバックします。

---

## 🛡️ アップデート耐性を支える 5 つのランタイム機構

1. **バージョン固定の完全撤廃 (`Shared/GSPhotosCompatibility.h`, `UI/GSPhotosGlass.m`)**
   - `CFBundleShortVersionString` の文字列比較や許可リストは一切行わず、ホスト実行バイナリ識別（`CFBundleExecutable == "GooglePhotos"`）と各機能の実行時 ABI 契約のみで有効可否を判定します。
   - Liquid Glass UI (`GSPhotosGlass` / `GSPhotosGlassVisibilityGuard`) は **iOS 26 以降限定** とし、上限なしの最小フロア（`< 7.92` の旧 iOS 17 SDK 世代 `7.20.2` 等のみ `UIApplicationMain` 前に除外、`7.92+` / `8.4+` / 将来版はすべて通過）と実行時 ABI 契約（`PHSTabBarController` / `PHSSegmentedControl` / `M3CButton` / `UITab`）の両方で安全に保護します。

2. **正規化 ABI トークン照合 (`GSPhotosEncodingMatches`)**
   - Objective-C メソッドの型エンコーディング比較において、フレームサイズ・引数スタックオフセット（`v36@0:8...` 等）、型修飾子（`r`, `n`, `o` 等）、埋め込みクラス名注釈（`@"GMUUploadAsset"` → `@"GMUAssetPayload"` 等）、拡張ブロック型ペイロード（`@?<v@?...>`）の差異を吸収しつつ、レジスタ境界に関わるスカラ／オブジェクト／構造体／ブロック区分（`q` vs `@`、`C` vs `B`、`{CGSize=dd}` 等）は厳密に検証します。

3. **Swift マングル名デマングル解決 (`GSPhotosResolveClass`)**
   - Google 内部の Bazel ターゲット移動やディレクトリ再編によって `_TtC<modLen><Module>[P<privLen><Priv>]<clsLen><ClassName>` のモジュール接頭辞が変化しても、末尾の Swift クラス名長と識別子を厳密パースして対象クラスを自動解決します。

4. **アップロード経路・詳細パネルの動的セレクタ探索 (`GSBackupRequests`, `GSPhotosIntegration`)**
   - `GMUBackgroundAssetUploadRequest` 上の `beginUpload*` / `scottyServiceUpload*` 系ペイロード送信メソッドを動的に列挙して遮断するため、`beginUploadEditedBytesWithFingerprint:data:` → `beginUploadEditedBytesWithFingerprint:fetchResult:` のような接尾辞変更や新規バックグラウンド分岐にも自動対応します。
   - 既知の `GMUAssetUploadRequest` / `GMULivePhotoSingleUploadRequest` に加え、実行時に `GMU*UploadRequest` 契約を満たす新規リクエストクラスも自動検出して Go バックエンドへルーティングします。
   - 詳細パネルのバックアップ行ファクトリ（`createBackupViewModel:*`）の引数数変化や `surtitle` プロパティ追加、`updateUploadStatusWithEvent:` などの新イベント経路にも動的に追従します。

5. **OAuth クライアント動的抽出と多層 `ARIUploader` 保護 (`SideloadIdentity`, `SideloadAppGroups`)**
   - `Info.plist` の `CFBundleURLTypes`（`com.google.sso.<prefix>` / `com.googleusercontent.apps.<prefix>`）から有効な OAuth クライアント ID を実行時に自動抽出するため、将来クライアント ID がローテーションされても SSO パッケージ名補正が継続機能します。
   - `ARIUploader` は `initWithService:fileUtility:queue:` の初期化ガードに加え、将来イニシャライザ署名が変更された場合でも `_fileUtility` インスタンス変数を検査して `uploadNext` / `uploadWithMinimumIntervalSeconds:` 実行前に `fd 0` (`EXC_GUARD`) クラッシュを防止します。

---

## 📊 参考バイナリ監査実績（7.20.2 / 7.92.0 / 7.96.0 / 8.4.0）

| 項目 / クラス・セレクタ | 7.20.2 (旧世代) | 7.92.0 / 7.96.0 | 8.4.0 (`8.4.1037701259`) | 動的追従の挙動 |
| :--- | :--- | :--- | :--- | :--- |
| **主要フレームワーク** | `ModuleFramework` | `GooglePhotos_GeneratedFramework` | `GooglePhotos_GeneratedFramework` | フレームワーク名非依存（ランタイム解決） |
| `PHSAccountManagerImpl` SSO 取得 | `ssoService` (`@@:`) | `photosSSOService` / `ssoService` (`@@:`) | `photosSSOService` / `ssoService` (`@@:`) | 利用可能なサービスと authorizer を順次に試行 |
| `GMUAssetUploadRequest` 完了通知 | `...errorCode:` (`v@:B@q`) | `...error:` (`v@:B@@`) | `...error:` (`v@:B@@`) | クラスごとに `NSError` 版 / 整数コード版を自動選択 |
| `GMUBackgroundAssetUploadRequest` ペイロード送信 | `beginUploadMediaRequest...` / `...data:` | `beginUploadMediaRequest...` / `...data:` / `scottyServiceUpload...` | `beginUploadMediaRequest...` / `...fetchResult:` | `beginUpload*` / `scottyServiceUpload*` を動的列挙して全遮断 |
| `PHSOneUpInfoPanelDetailsViewController` | `modelForBackedupStatus` (`@@:`) | `getBackupStatusModelData` + Stack (`@@:`) | `getBackupStatusModelData` + Stack + `updateUploadStatusWithEvent:` | 世代・ファクトリ引数数に応じて自動選択 |
| `PHSUserItemsSynchronizer` | `fetchData` (`v@:`) | `fetchData` / `fetchDataSoft` (`v@:`) | `fetchData` / `fetchDataSoft` (`v@:`) | 全版共通の正規化 ABI で捕捉 |

---

## 🔍 新規 IPA からのメタデータ抽出手順

手元の IPA から Objective-C メタデータを抽出し、クラス・セレクタ構造を確認する手順です。

```sh
# メインバイナリの抽出
python3 scripts/extract-objc-metadata.py /path/to/GooglePhotos.app/GooglePhotos /tmp/main-methods.json

# フレームワークバイナリの抽出
python3 scripts/extract-objc-metadata.py /path/to/GooglePhotos.app/Frameworks/GooglePhotos_GeneratedFramework.framework/GooglePhotos_GeneratedFramework /tmp/framework-methods.json
```
