//
//  RubiksCubeBridgeFFI.h
//
//  FFIgen が解析するための Objective-C インターフェース宣言。
//  実体は RubiksCubeBridge.swift の `@objc(RubiksCubeBridge)` クラス。
//
//  このヘッダは Xcode のビルドには含めない（Swift 側の同名クラスと衝突するため）。
//  Runner-Bridging-Header.h から FFIGEN_PARSE マクロが定義された時だけ読み込まれる。
//  Swift 側の公開 API を変更したら、ここも合わせて更新して `dart run ffigen` を再実行すること。
//

#import <Foundation/Foundation.h>
#include <stdint.h>

NS_ASSUME_NONNULL_BEGIN

@interface RubiksCubeBridge : NSObject

- (instancetype)init;

/// Metal レンダラと CVPixelBuffer を生成し、FlutterTextureRegistry に登録して
/// 描画ループ（CADisplayLink）を開始する。戻り値は Texture ウィジェット用の textureId。
/// 失敗時は -1。
- (int64_t)createTextureWithWidth:(int32_t)width height:(int32_t)height;

/// 回転速度（1.0 = 標準速度）。0 以上の値を指定する。
- (void)setRotationSpeed:(double)speed;

/// 現在の回転速度。
@property(nonatomic, readonly) double rotationSpeed;

/// 回転を一時停止する（描画ループも止めて GPU を休ませる）。
- (void)pause;

/// 回転を再開する。
- (void)resume;

/// 一時停止中かどうか。
@property(nonatomic, readonly) BOOL isPaused;

/// 描画ループを停止し、テクスチャ登録を解除して Metal リソースを解放する。
- (void)dispose;

@end

NS_ASSUME_NONNULL_END
