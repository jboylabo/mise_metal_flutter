//
//  RubiksCubeBridge.swift
//
//  Dart から FFIgen バインディング経由で「同期的に直接」呼び出される Objective-C 互換クラス。
//  MethodChannel は使わない。Dart 側は objc_msgSend で以下のセレクタを直接呼ぶ:
//
//    createTextureWithWidth:height:  → Metal 初期化 + FlutterTexture 登録 + CADisplayLink 開始
//    setRotationSpeed:               → 回転速度変更（次のフレームから反映）
//    pause / resume / isPaused       → 一時停止 / 再開
//    dispose                         → 停止・登録解除・解放
//
//  ObjC 側から見た宣言は RubiksCubeBridgeFFI.h（FFIgen の入力）にある。
//  `@objc(RubiksCubeBridge)` で ObjC ランタイム上のクラス名を固定しているので、
//  Dart 側は objc_getClass("RubiksCubeBridge") でこのクラスを見つけられる。
//
//  スレッド: Flutter 3.29 以降の iOS は UI スレッド（Dart）とプラットフォームスレッドが統合されており、
//  FFI 呼び出しはメインスレッドで実行される。CADisplayLink / テクスチャ登録もメインスレッドで扱う。
//

import CoreVideo
import Flutter
import QuartzCore
import UIKit

@objc(RubiksCubeBridge)
public final class RubiksCubeBridge: NSObject, FlutterTexture {

    /// AppDelegate でエンジン初期化時にセットされるテクスチャレジストリ。
    @objc public static var textureRegistry: FlutterTextureRegistry?

    /// 基準の角速度 [rad/s]（rotationSpeed = 1.0 のとき）
    private static let baseAngularVelocityX: Float = 0.55
    private static let baseAngularVelocityY: Float = 0.90

    private var renderer: RubiksCubeRenderer?
    private var displayLink: CADisplayLink?
    private var registry: FlutterTextureRegistry?
    private var textureId: Int64 = -1

    // 回転状態（メインスレッドのみで更新）
    private var angleX: Float = 0
    private var angleY: Float = 0
    private var lastTimestamp: CFTimeInterval?
    private var speed: Double = 1.0
    /// 読み取り専用で公開（setter は ObjC セレクタが setRotationSpeed: と衝突するため明示メソッドで提供）
    @objc public var rotationSpeed: Double { speed }
    @objc public private(set) var isPaused: Bool = false

    // Flutter のラスタスレッドから copyPixelBuffer() で読まれる最新フレーム
    private let frameLock = NSLock()
    private var latestPixelBuffer: CVPixelBuffer?

    @objc public override init() {
        super.init()
    }

    deinit {
        // Dart 側で dispose() を呼ばずに GC / ホットリスタートされた場合の保険
        let link = displayLink
        let registry = registry
        let id = textureId
        let teardown = {
            link?.invalidate()
            if id >= 0 { registry?.unregisterTexture(id) }
        }
        if Thread.isMainThread { teardown() } else { DispatchQueue.main.async(execute: teardown) }
    }

    // MARK: - FFIgen 公開 API

    @objc(createTextureWithWidth:height:)
    public func createTexture(width: Int32, height: Int32) -> Int64 {
        Self.runOnMain {
            if textureId >= 0 { return textureId }  // 二重初期化防止
            guard let registry = Self.textureRegistry else {
                NSLog("[RubiksCubeBridge] textureRegistry is not set")
                return -1
            }
            do {
                renderer = try RubiksCubeRenderer(width: Int(width), height: Int(height))
            } catch {
                NSLog("[RubiksCubeBridge] renderer init failed: \(error)")
                return -1
            }
            self.registry = registry
            textureId = registry.register(self)

            // 最初のフレームを即座に描画しておく（Texture ウィジェットが空にならないように）
            renderFrame()

            let link = CADisplayLink(target: DisplayLinkProxy(owner: self), selector: #selector(DisplayLinkProxy.onFrame(_:)))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 120, preferred: 120)
            link.isPaused = isPaused
            link.add(to: .main, forMode: .common)
            displayLink = link
            return textureId
        }
    }

    @objc(setRotationSpeed:)
    public func setRotationSpeed(_ speed: Double) {
        NSLog("[DIAG] native setRotationSpeed \(speed) main=\(Thread.isMainThread)")
        Self.runOnMain { self.speed = max(0, speed) }
    }

    @objc public func pause() {
        NSLog("[DIAG] native pause main=\(Thread.isMainThread)")
        Self.runOnMain {
            isPaused = true
            displayLink?.isPaused = true  // 停止中は描画ループごと止める（最後のフレームが表示され続ける）
        }
    }

    @objc public func resume() {
        Self.runOnMain {
            isPaused = false
            lastTimestamp = nil  // 停止期間ぶん角度が飛ばないようにリセット
            displayLink?.isPaused = false
        }
    }

    @objc public func dispose() {
        Self.runOnMain {
            displayLink?.invalidate()
            displayLink = nil
            if textureId >= 0 {
                registry?.unregisterTexture(textureId)
                textureId = -1
            }
            registry = nil
            renderer?.shutdown()
            renderer = nil
            frameLock.lock()
            latestPixelBuffer = nil
            frameLock.unlock()
        }
    }

    // MARK: - FlutterTexture

    /// Flutter のラスタスレッドから呼ばれる。+1 retain した最新フレームを返す。
    public func copyPixelBuffer() -> Unmanaged<CVPixelBuffer>? {
        frameLock.lock()
        defer { frameLock.unlock() }
        guard let buffer = latestPixelBuffer else { return nil }
        return Unmanaged.passRetained(buffer)
    }

    // MARK: - Render loop

    fileprivate func onDisplayLink(_ link: CADisplayLink) {
        let now = link.timestamp
        let dt = lastTimestamp.map { Float(min(now - $0, 0.1)) } ?? 0  // 長いフレーム落ちでも飛びすぎない
        lastTimestamp = now

        let speed = Float(self.speed)
        angleX = (angleX + Self.baseAngularVelocityX * speed * dt).truncatingRemainder(dividingBy: 2 * .pi)
        angleY = (angleY + Self.baseAngularVelocityY * speed * dt).truncatingRemainder(dividingBy: 2 * .pi)
        renderFrame()
    }

    private func renderFrame() {
        guard let renderer else { return }
        renderer.render(angleX: angleX, angleY: angleY) { [weak self] pixelBuffer in
            // GPU 完了ハンドラ（Metal の内部スレッド）
            guard let self else { return }
            frameLock.lock()
            latestPixelBuffer = pixelBuffer
            frameLock.unlock()
            DispatchQueue.main.async { [weak self] in
                guard let self, textureId >= 0 else { return }
                // Flutter に新しいフレームが用意できたことを通知 → copyPixelBuffer() が呼ばれる
                registry?.textureFrameAvailable(textureId)
            }
        }
    }

    // MARK: - Helpers

    /// FFI 呼び出しは通常メインスレッドで届くが、念のため別スレッドからでも安全にする。
    private static func runOnMain<T>(_ body: () -> T) -> T {
        if Thread.isMainThread { return body() }
        return DispatchQueue.main.sync(execute: body)
    }
}

/// CADisplayLink はターゲットを強参照するため、循環参照を避ける弱参照プロキシ。
private final class DisplayLinkProxy: NSObject {
    weak var owner: RubiksCubeBridge?

    init(owner: RubiksCubeBridge) {
        self.owner = owner
    }

    @objc func onFrame(_ link: CADisplayLink) {
        guard let owner else {
            link.invalidate()
            return
        }
        owner.onDisplayLink(link)
    }
}
