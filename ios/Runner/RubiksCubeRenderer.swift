//
//  RubiksCubeRenderer.swift
//
//  Metal でルービックキューブを CVPixelBuffer にオフスクリーン描画するレンダラ。
//
//  描画先の流れ:
//    CVPixelBufferPool ──(空きバッファ取得)──▶ CVPixelBuffer (BGRA, IOSurface)
//      └─ CVMetalTextureCache で MTLTexture としてラップ
//           └─ 4x MSAA で描画 → この MTLTexture に resolve
//    GPU 完了後に CVPixelBuffer をコールバックで返す（→ FlutterTexture.copyPixelBuffer で Flutter へ）
//
//  CVPixelBufferPool は Flutter（ラスタスレッド）が保持中のバッファを再利用しないため、
//  表示中のフレームに上書きしてしまうティアリングを防げる。
//

import CoreVideo
import Metal
import simd

// MARK: - Shaders.metal と共有するデータ構造

/// 単位立方体の頂点（Metal: CubeVertex, stride 48）
struct CubeVertex {
    var position: SIMD3<Float>
    var normal: SIMD3<Float>
    var uv: SIMD2<Float>
    var face: UInt32
}

/// キューブレット 1 個分のインスタンスデータ（Metal: CubeletInstance, stride 112）
struct CubeletInstance {
    var offset: SIMD3<Float>
    var faceColors: (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>)
}

/// フレーム毎の定数（Metal: Uniforms, stride 160）
struct Uniforms {
    var viewProjection: simd_float4x4
    var model: simd_float4x4
    var lightDirection: SIMD3<Float>
    var cubeletScale: Float
}

// MARK: - Renderer

final class RubiksCubeRenderer {

    enum RendererError: Error {
        case noMetalDevice
        case resourceCreationFailed(String)
    }

    let width: Int
    let height: Int

    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let pipelineState: MTLRenderPipelineState
    private let depthState: MTLDepthStencilState

    private let vertexBuffer: MTLBuffer
    private let indexBuffer: MTLBuffer
    private let indexCount: Int
    private let instanceBuffer: MTLBuffer
    private let instanceCount: Int

    private let msaaColorTexture: MTLTexture
    private let msaaDepthTexture: MTLTexture

    private let pixelBufferPool: CVPixelBufferPool
    private let textureCache: CVMetalTextureCache

    /// GPU で同時に処理中のフレーム数の上限（メインスレッドをブロックしないよう try-wait で使う）
    private let inFlightSemaphore = DispatchSemaphore(value: 2)

    private static let pixelFormat: MTLPixelFormat = .bgra8Unorm
    private static let depthFormat: MTLPixelFormat = .depth32Float
    private static let sampleCount = 4

    /// 背景色（Flutter 側の背景 0xFF101418 と一致させる）
    static let clearColor = MTLClearColor(red: 0x10 / 255.0, green: 0x14 / 255.0, blue: 0x18 / 255.0, alpha: 1.0)

    // MARK: Init

    init(width: Int, height: Int) throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw RendererError.noMetalDevice }
        guard let queue = device.makeCommandQueue() else {
            throw RendererError.resourceCreationFailed("command queue")
        }
        self.width = max(width, 1)
        self.height = max(height, 1)
        self.device = device
        self.commandQueue = queue

        // --- パイプライン（Shaders.metal は Runner ターゲットの default.metallib に含まれる）
        guard let library = device.makeDefaultLibrary(),
              let vertexFunction = library.makeFunction(name: "cube_vertex"),
              let fragmentFunction = library.makeFunction(name: "cube_fragment") else {
            throw RendererError.resourceCreationFailed("shader library")
        }
        let pipelineDescriptor = MTLRenderPipelineDescriptor()
        pipelineDescriptor.label = "RubiksCube Pipeline"
        pipelineDescriptor.vertexFunction = vertexFunction
        pipelineDescriptor.fragmentFunction = fragmentFunction
        pipelineDescriptor.colorAttachments[0].pixelFormat = Self.pixelFormat
        pipelineDescriptor.depthAttachmentPixelFormat = Self.depthFormat
        pipelineDescriptor.rasterSampleCount = Self.sampleCount
        pipelineState = try device.makeRenderPipelineState(descriptor: pipelineDescriptor)

        let depthDescriptor = MTLDepthStencilDescriptor()
        depthDescriptor.depthCompareFunction = .less
        depthDescriptor.isDepthWriteEnabled = true
        guard let depthState = device.makeDepthStencilState(descriptor: depthDescriptor) else {
            throw RendererError.resourceCreationFailed("depth state")
        }
        self.depthState = depthState

        // --- ジオメトリ
        let (vertices, indices) = Self.makeUnitCube()
        let instances = Self.makeCubelets()
        guard let vb = device.makeBuffer(bytes: vertices, length: MemoryLayout<CubeVertex>.stride * vertices.count),
              let ib = device.makeBuffer(bytes: indices, length: MemoryLayout<UInt16>.stride * indices.count),
              let inst = device.makeBuffer(bytes: instances, length: MemoryLayout<CubeletInstance>.stride * instances.count) else {
            throw RendererError.resourceCreationFailed("buffers")
        }
        vertexBuffer = vb
        indexBuffer = ib
        indexCount = indices.count
        instanceBuffer = inst
        instanceCount = instances.count

        // --- MSAA 用のカラー / デプスターゲット（GPU 専用メモリ）
        let (w, h) = (self.width, self.height)
        func makeMSAATexture(_ format: MTLPixelFormat) throws -> MTLTexture {
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: w, height: h, mipmapped: false)
            desc.textureType = .type2DMultisample
            desc.sampleCount = Self.sampleCount
            desc.usage = .renderTarget
            desc.storageMode = .private
            guard let texture = device.makeTexture(descriptor: desc) else {
                throw RendererError.resourceCreationFailed("MSAA texture \(format)")
            }
            return texture
        }
        msaaColorTexture = try makeMSAATexture(Self.pixelFormat)
        msaaDepthTexture = try makeMSAATexture(Self.depthFormat)

        // --- CVPixelBufferPool（Metal 互換 + IOSurface バックの BGRA バッファ）
        let pixelBufferAttributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: self.width,
            kCVPixelBufferHeightKey: self.height,
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any](),
        ]
        let poolAttributes: [CFString: Any] = [kCVPixelBufferPoolMinimumBufferCountKey: 3]
        var pool: CVPixelBufferPool?
        guard CVPixelBufferPoolCreate(kCFAllocatorDefault, poolAttributes as CFDictionary,
                                      pixelBufferAttributes as CFDictionary, &pool) == kCVReturnSuccess,
              let pool else {
            throw RendererError.resourceCreationFailed("pixel buffer pool")
        }
        pixelBufferPool = pool

        // --- CVMetalTextureCache（CVPixelBuffer → MTLTexture のゼロコピー変換）
        var cache: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache) == kCVReturnSuccess,
              let cache else {
            throw RendererError.resourceCreationFailed("texture cache")
        }
        textureCache = cache
    }

    // MARK: Rendering

    /// 指定角度のキューブを描画する。GPU 完了時に（任意スレッドで）`completion` が呼ばれる。
    /// GPU が詰まっている場合はフレームをスキップして `false` を返す（呼び出し元をブロックしない）。
    @discardableResult
    func render(angleX: Float, angleY: Float, completion: @escaping (CVPixelBuffer) -> Void) -> Bool {
        guard inFlightSemaphore.wait(timeout: .now()) == .success else { return false }

        // 1) プールから空いている CVPixelBuffer を取得
        var pixelBufferOut: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pixelBufferPool, &pixelBufferOut) == kCVReturnSuccess,
              let pixelBuffer = pixelBufferOut else {
            inFlightSemaphore.signal()
            return false
        }

        // 2) CVMetalTextureCache で CVPixelBuffer を MTLTexture としてラップ
        var cvTextureOut: CVMetalTexture?
        guard CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, textureCache, pixelBuffer, nil,
                                                        Self.pixelFormat, width, height, 0, &cvTextureOut) == kCVReturnSuccess,
              let cvTexture = cvTextureOut,
              let targetTexture = CVMetalTextureGetTexture(cvTexture),
              let commandBuffer = commandQueue.makeCommandBuffer() else {
            inFlightSemaphore.signal()
            return false
        }
        commandBuffer.label = "RubiksCube Frame"

        // 3) レンダーパス: MSAA に描画 → CVPixelBuffer の MTLTexture に resolve
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = msaaColorTexture
        pass.colorAttachments[0].resolveTexture = targetTexture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .multisampleResolve
        pass.colorAttachments[0].clearColor = Self.clearColor
        pass.depthAttachment.texture = msaaDepthTexture
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.storeAction = .dontCare
        pass.depthAttachment.clearDepth = 1.0

        var uniforms = makeUniforms(angleX: angleX, angleY: angleY)

        if let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) {
            encoder.label = "RubiksCube Encoder"
            encoder.setRenderPipelineState(pipelineState)
            encoder.setDepthStencilState(depthState)
            encoder.setFrontFacing(.counterClockwise)
            encoder.setCullMode(.back)
            encoder.setVertexBuffer(vertexBuffer, offset: 0, index: 0)
            encoder.setVertexBuffer(instanceBuffer, offset: 0, index: 1)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 2)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 2)
            encoder.drawIndexedPrimitives(type: .triangle,
                                          indexCount: indexCount,
                                          indexType: .uint16,
                                          indexBuffer: indexBuffer,
                                          indexBufferOffset: 0,
                                          instanceCount: instanceCount)
            encoder.endEncoding()
        }

        // 4) GPU 完了後に Flutter へ渡す。cvTexture は GPU が使い終わるまで保持しておく必要がある。
        let semaphore = inFlightSemaphore
        commandBuffer.addCompletedHandler { _ in
            withExtendedLifetime(cvTexture) {}
            semaphore.signal()
            completion(pixelBuffer)
        }
        commandBuffer.commit()
        return true
    }

    /// 解放前に呼ぶ: GPU 処理の完了を待ち、テクスチャキャッシュを掃除する。
    func shutdown() {
        // 空のコマンドバッファを流して、それまでのフレームの完了を待つ（キューは FIFO）
        if let commandBuffer = commandQueue.makeCommandBuffer() {
            commandBuffer.commit()
            commandBuffer.waitUntilCompleted()
        }
        CVMetalTextureCacheFlush(textureCache, 0)
    }

    // MARK: Matrices

    private func makeUniforms(angleX: Float, angleY: Float) -> Uniforms {
        let aspect = Float(width) / Float(height)
        let projection = float4x4.perspective(fovyRadians: 40 * .pi / 180, aspect: aspect, near: 0.1, far: 100)
        let view = float4x4.translation(0, 0, -9)
        // Y 軸回転 × X 軸回転（少し傾けた初期姿勢を加えて 3 面が見えるようにする）
        let model = float4x4.rotationY(angleY) * float4x4.rotationX(angleX + 0.45)
        return Uniforms(viewProjection: projection * view,
                        model: model,
                        lightDirection: simd_normalize(SIMD3<Float>(-0.45, 0.75, 0.65)),
                        cubeletScale: 0.94)
    }

    // MARK: Geometry

    /// 面インデックス 0:+X 1:-X 2:+Y 3:-Y 4:+Z 5:-Z の単位立方体（24 頂点 / 36 インデックス）
    private static func makeUnitCube() -> ([CubeVertex], [UInt16]) {
        // (法線, 面内 u 軸, 面内 v 軸) — cross(u, v) == normal となるように取り、外から見て反時計回りにする
        let faces: [(n: SIMD3<Float>, u: SIMD3<Float>, v: SIMD3<Float>)] = [
            (SIMD3( 1, 0, 0), SIMD3( 0, 0, -1), SIMD3(0, 1,  0)),
            (SIMD3(-1, 0, 0), SIMD3( 0, 0,  1), SIMD3(0, 1,  0)),
            (SIMD3( 0, 1, 0), SIMD3( 1, 0,  0), SIMD3(0, 0, -1)),
            (SIMD3( 0,-1, 0), SIMD3( 1, 0,  0), SIMD3(0, 0,  1)),
            (SIMD3( 0, 0, 1), SIMD3( 1, 0,  0), SIMD3(0, 1,  0)),
            (SIMD3( 0, 0,-1), SIMD3(-1, 0,  0), SIMD3(0, 1,  0)),
        ]
        let corners: [SIMD2<Float>] = [SIMD2(-1, -1), SIMD2(1, -1), SIMD2(1, 1), SIMD2(-1, 1)]

        var vertices: [CubeVertex] = []
        var indices: [UInt16] = []
        for (faceIndex, face) in faces.enumerated() {
            let base = UInt16(vertices.count)
            for c in corners {
                let position = 0.5 * (face.n + c.x * face.u + c.y * face.v)
                vertices.append(CubeVertex(position: position, normal: face.n, uv: c, face: UInt32(faceIndex)))
            }
            indices += [base, base + 1, base + 2, base, base + 2, base + 3]
        }
        return (vertices, indices)
    }

    /// 3×3×3 = 27 個のキューブレット。外側に面している面だけ標準配色のステッカーを持つ。
    private static func makeCubelets() -> [CubeletInstance] {
        // 標準配色: 右=赤, 左=オレンジ, 上=白, 下=黄, 前=緑, 後=青
        let red    = SIMD4<Float>(0.80, 0.06, 0.10, 1)
        let orange = SIMD4<Float>(1.00, 0.45, 0.00, 1)
        let white  = SIMD4<Float>(0.95, 0.95, 0.95, 1)
        let yellow = SIMD4<Float>(1.00, 0.85, 0.00, 1)
        let green  = SIMD4<Float>(0.00, 0.62, 0.30, 1)
        let blue   = SIMD4<Float>(0.00, 0.30, 0.75, 1)
        let inner  = SIMD4<Float>(0.07, 0.07, 0.08, 0)  // a = 0: ステッカーなし（内側の面）

        let spacing: Float = 1.0  // キューブレット中心間の距離（cubeletScale 0.94 との差が隙間になる）
        var cubelets: [CubeletInstance] = []
        cubelets.reserveCapacity(27)
        for x in -1...1 {
            for y in -1...1 {
                for z in -1...1 {
                    let offset = SIMD3<Float>(Float(x), Float(y), Float(z)) * spacing
                    cubelets.append(CubeletInstance(
                        offset: offset,
                        faceColors: (
                            x ==  1 ? red    : inner,  // +X
                            x == -1 ? orange : inner,  // -X
                            y ==  1 ? white  : inner,  // +Y
                            y == -1 ? yellow : inner,  // -Y
                            z ==  1 ? green  : inner,  // +Z
                            z == -1 ? blue   : inner   // -Z
                        )
                    ))
                }
            }
        }
        return cubelets
    }
}

// MARK: - 行列ユーティリティ（右手系, Metal の NDC z ∈ [0, 1]）

extension float4x4 {
    static func translation(_ x: Float, _ y: Float, _ z: Float) -> float4x4 {
        float4x4(columns: (SIMD4(1, 0, 0, 0), SIMD4(0, 1, 0, 0), SIMD4(0, 0, 1, 0), SIMD4(x, y, z, 1)))
    }

    static func rotationX(_ angle: Float) -> float4x4 {
        let c = cos(angle), s = sin(angle)
        return float4x4(columns: (SIMD4(1, 0, 0, 0), SIMD4(0, c, s, 0), SIMD4(0, -s, c, 0), SIMD4(0, 0, 0, 1)))
    }

    static func rotationY(_ angle: Float) -> float4x4 {
        let c = cos(angle), s = sin(angle)
        return float4x4(columns: (SIMD4(c, 0, -s, 0), SIMD4(0, 1, 0, 0), SIMD4(s, 0, c, 0), SIMD4(0, 0, 0, 1)))
    }

    static func perspective(fovyRadians fovy: Float, aspect: Float, near: Float, far: Float) -> float4x4 {
        let ys = 1 / tan(fovy * 0.5)
        let xs = ys / aspect
        let zs = far / (near - far)
        return float4x4(columns: (SIMD4(xs, 0, 0, 0), SIMD4(0, ys, 0, 0), SIMD4(0, 0, zs, -1), SIMD4(0, 0, zs * near, 0)))
    }
}
