import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)

    // FFIgen 経由で Dart から直接生成される RubiksCubeBridge が
    // Metal の描画結果を外部テクスチャとして登録できるよう、テクスチャレジストリを渡しておく。
    // （MethodChannel は使わないので、プラグイン登録ではなくレジストリの受け渡しだけを行う）
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "RubiksCubeBridge") {
      RubiksCubeBridge.textureRegistry = registrar.textures()
    }
  }
}
