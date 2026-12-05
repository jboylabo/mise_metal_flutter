# mise_metal_flutter

Flutter 3.50.0 の画面に、Swift + Metal で描いた 3×3×3 ルービックキューブを表示するサンプルです（iOS 専用）。
Dart からネイティブへの呼び出しには MethodChannel を使わず、FFIgen が生成した Objective-C バインディングで Swift クラスを**同期的に直接**呼び出します。

- 回転スピードはスライダーで変更（×0.0〜×5.0）
- 回転はボタンで一時停止 / 再開

## 1. 動かし方

前提: Flutter 3.50.0（Dart 3.14）、Xcode、iOS シミュレータまたは実機。

```sh
flutter pub get
flutter run            # iOS シミュレータ / 実機を選択
```

Swift 側の公開 API（`ios/Runner/RubiksCubeBridgeFFI.h`）を変更したら、Dart バインディングを作り直します。

```sh
dart run ffigen        # → lib/src/rubiks_cube_bindings.g.dart
```

### デバッグ実行中にスライダーとボタンが反応しないとき

デバッガを付けて起動すると、アプリが一時停止したままになることがあります。キューブは表示されていても、スライダーとボタンは反応しません。
その場合は IDE（Xcode など）の **Run（▶ 続行）ボタン**を押して実行を再開してください。操作できるようになります。

## 2. Flutter 3.50.0 でシェーダーを表示する仕組み

### 全体の流れ

```
┌─────────────── Dart (lib/main.dart) ───────────────┐
│ RubiksCubeBridge()  ← FFIgen 生成ラッパー             │
│   .createTextureWithWidth(...) → textureId           │
│   .setRotationSpeed(x) / .pause() / .resume()        │
│ Texture(textureId: id)  ← 外部テクスチャを表示          │
└───────────│ objc_msgSend（同期・同じメインスレッド）─────┘
            ▼
┌──────── Swift (ios/Runner/RubiksCubeBridge.swift) ───┐
│ CADisplayLink（最大 120Hz）で毎フレーム角度を更新         │
│   → RubiksCubeRenderer.render(angleX:angleY:)         │
│ FlutterTexture.copyPixelBuffer() で最新フレームを返す    │
└───────────│───────────────────────────────────────────┘
            ▼
┌──── Metal (RubiksCubeRenderer.swift + Shaders.metal) ─┐
│ CVPixelBufferPool → CVMetalTextureCache で MTLTexture 化│
│ 4x MSAA で描画 → CVPixelBuffer に resolve               │
│ GPU 完了 → textureFrameAvailable(textureId) を通知       │
└──────────────────────────────────────────────────────┘
            ▼
  Flutter（Impeller / Metal バックエンド）が CVPixelBuffer を
  そのまま合成し、ウィジェットツリーの中にキューブが表示される
```

### 各段階の役割

1. **Dart → Swift の呼び出し（FFIgen）**
   - `ios/Runner/RubiksCubeBridgeFFI.h` は、Swift クラス `@objc(RubiksCubeBridge)` の Objective-C 向け宣言です。FFIgen はこれを読み、`lib/src/rubiks_cube_bindings.g.dart` を生成します（設定は `pubspec.yaml` の `ffigen:`）。
   - Xcode のビルドではこのヘッダを使いません。`Runner-Bridging-Header.h` が、FFIgen 実行時（`-DFFIGEN_PARSE=1`）にだけ読み込みます。
   - 生成コードは `objc_getClass("RubiksCubeBridge")` でクラスを見つけ、`objc_msgSend` でメソッドを直接呼びます。MethodChannel のようなシリアライズや非同期の往復がないので、`bridge.isPaused` のような値もその場で読み戻せます。
   - Flutter 3.29 以降の iOS では、Dart の UI スレッドとプラットフォーム（メイン）スレッドが統合されています。そのため FFI 呼び出しはメインスレッドで実行され、CADisplayLink やテクスチャ登録と同じスレッドで安全に扱えます。

2. **テクスチャレジストリの受け渡し（UIScene 対応）**
   - Flutter 3.50.0 のテンプレートは UIScene ライフサイクル（`SceneDelegate: FlutterSceneDelegate`）を使います。エンジンは暗黙的に生成されます。
   - `AppDelegate.didInitializeImplicitFlutterEngine` で `FlutterTextureRegistry` を取得し、`RubiksCubeBridge.textureRegistry` に渡しています。プラグイン登録はしません。

3. **Metal でのオフスクリーン描画（`RubiksCubeRenderer.swift`）**
   - `CVPixelBufferPool` から、IOSurface バックの BGRA バッファを取り出します。
   - `CVMetalTextureCache` でそのバッファを `MTLTexture` としてラップします（ゼロコピー）。
   - 4x MSAA のターゲットに描画し、そのテクスチャへ resolve します。
   - 同時に処理中のフレームは最大 2 です（`DispatchSemaphore` の try-wait）。GPU が詰まったらそのフレームはスキップし、メインスレッドはブロックしません。

4. **シェーダー（`ios/Runner/Shaders.metal`）**
   - `cube_vertex`: 単位立方体 1 個を 27 インスタンス描画します。キューブレット配置 → モデル回転 → ビュー・射影の順に変換します。
   - `cube_fragment`: 角丸ステッカーを SDF で描き、平行光源（ディフューズ + スペキュラ + 環境光）で照らします。
   - `CubeVertex` / `CubeletInstance` / `Uniforms` のメモリレイアウトは、Swift 側の同名構造体と一致させる必要があります。
   - `.metal` ファイルは Runner ターゲットの `default.metallib` にコンパイルされ、`device.makeDefaultLibrary()` で読み込まれます。

5. **Flutter での表示**
   - GPU の完了ハンドラで最新の `CVPixelBuffer` を保持し、メインスレッドから `textureFrameAvailable(textureId)` を呼びます。
   - Flutter のラスタスレッドは `copyPixelBuffer()` で最新フレームを受け取り、`Texture` ウィジェットとして合成します。
   - バックグラウンドに入ると `AppLifecycleListener` が描画ループを止め、復帰すると再開します。

### 表示できているかを確かめる方法

| 確認したいこと | 方法 |
| --- | --- |
| Impeller（Metal）で動いているか | 起動ログに `Using the Impeller rendering backend (Metal).` が出る |
| Swift クラスが見つかったか | 見つからないと、画面に「ネイティブクラスの読み込みに失敗しました」と表示される |
| テクスチャを作れたか | 失敗すると `[RubiksCubeBridge] textureRegistry is not set` / `renderer init failed` がログに出て、画面にエラーが表示される |
| 毎フレーム描画されているか | スクリーンショットを 2 枚撮ると、キューブの角度が違う（`xcrun simctl io booted screenshot a.png`） |
| シェーダーの中身 | Xcode の Debug › Capture GPU Workload で、`RubiksCube Frame` コマンドバッファの描画を確認できる |
| スライダーとボタンが効くか | 下の e2e テスト |

## 3. テスト

```sh
flutter analyze
flutter test           # 非 iOS 環境ではネイティブを呼ばずにメッセージを出すことを確認

# e2e（iOS シミュレータ）: 先にビルドしてインストールする
npm install
flutter build ios --simulator --debug
xcrun simctl install booted build/ios/iphonesimulator/Runner.app
npx e2e run            # tests/controls.e2e.ts
```

e2e テストは、`Semantics(identifier:)` で付けた `speed-slider` / `speed-value` / `pause-button` を使って、次の 4 つを確認します。

- 一時停止ボタンをタップすると「再開」に切り替わる
- 一時停止中に「再開」をタップすると「一時停止」に戻る
- スライダーの右端をタップすると回転スピードが上がる
- スライダーのつまみをドラッグすると回転スピードが上がる
