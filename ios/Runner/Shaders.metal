//
//  Shaders.metal
//
//  3×3×3 ルービックキューブ描画用シェーダー。
//  - 1 個の単位立方体メッシュを 27 インスタンス描画（インスタンシング）
//  - 頂点シェーダーで「キューブレット配置 → モデル回転 → ビュー・射影」変換
//  - フラグメントシェーダーで角丸ステッカー + 平行光源（ディフューズ + スペキュラ + 環境光）
//
//  ※ 構造体のメモリレイアウトは RubiksCubeRenderer.swift の同名構造体と一致させること。
//

#include <metal_stdlib>
using namespace metal;

// MARK: - 共有構造体（Swift 側とレイアウトを一致させる）

/// 単位立方体の頂点（Swift: CubeVertex, stride 48）
struct CubeVertex {
    float3 position;   // [-0.5, 0.5] の単位立方体座標
    float3 normal;     // 面法線（ローカル）
    float2 uv;         // 面内座標 [-1, 1]（ステッカー形状の判定に使用）
    uint   face;       // 面インデックス 0:+X 1:-X 2:+Y 3:-Y 4:+Z 5:-Z
};

/// キューブレット 1 個分のインスタンスデータ（Swift: CubeletInstance, stride 112）
struct CubeletInstance {
    float3 offset;          // キューブ中心からの位置（間隔込み）
    float4 faceColors[6];   // rgb = ステッカー色, a = 1: 外側の面（ステッカーあり）/ 0: 内側の面
};

/// フレーム毎の定数（Swift: Uniforms, stride 160）
struct Uniforms {
    float4x4 viewProjection;  // 射影 × ビュー
    float4x4 model;           // キューブ全体の回転（X/Y 軸）
    float3   lightDirection;  // ワールド空間、表面 → 光源 方向（正規化済み）
    float    cubeletScale;    // キューブレットの大きさ（1.0 未満で隙間ができる）
};

struct RasterizerData {
    float4 position [[position]];
    float3 worldNormal;
    float3 worldPosition;
    float2 uv;
    float4 faceColor;
};

// MARK: - Vertex

vertex RasterizerData cube_vertex(uint vertexID                       [[vertex_id]],
                                  uint instanceID                     [[instance_id]],
                                  const device CubeVertex *vertices   [[buffer(0)]],
                                  const device CubeletInstance *cubes [[buffer(1)]],
                                  constant Uniforms &uniforms         [[buffer(2)]])
{
    const CubeVertex v = vertices[vertexID];
    const CubeletInstance cube = cubes[instanceID];

    // 1) キューブレットのローカル座標 → キューブ全体のローカル座標
    const float3 local = v.position * uniforms.cubeletScale + cube.offset;

    // 2) 回転（モデル行列）→ ワールド座標
    const float4 world = uniforms.model * float4(local, 1.0);

    RasterizerData out;
    out.position      = uniforms.viewProjection * world;  // 3) ビュー・射影変換
    out.worldPosition = world.xyz;
    // 回転のみ（一様スケール）なので法線はモデル行列の上 3×3 でそのまま変換できる
    out.worldNormal   = (uniforms.model * float4(v.normal, 0.0)).xyz;
    out.uv            = v.uv;
    out.faceColor     = cube.faceColors[v.face];
    return out;
}

// MARK: - Fragment

/// 角丸矩形の符号付き距離（内側が負）
static float roundedBoxSDF(float2 p, float2 halfSize, float radius) {
    const float2 q = abs(p) - (halfSize - radius);
    return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - radius;
}

fragment float4 cube_fragment(RasterizerData in [[stage_in]],
                              constant Uniforms &uniforms [[buffer(2)]])
{
    // キューブレット本体（プラスチック部分 / 内側の面）はダークグレー
    const float3 bodyColor = float3(0.07, 0.07, 0.08);

    // 外側の面には角丸のステッカーを貼る（a == 1 の面のみ）
    const float d = roundedBoxSDF(in.uv, float2(0.84), 0.18);
    const float aa = fwidth(d);
    const float stickerMask = (1.0 - smoothstep(-aa, aa, d)) * step(0.5, in.faceColor.a);
    const float3 albedo = mix(bodyColor, in.faceColor.rgb, stickerMask);

    // 平行光源（ディレクショナルライト）
    const float3 N = normalize(in.worldNormal);
    const float3 L = normalize(uniforms.lightDirection);
    const float3 V = normalize(float3(0.0, 0.0, 9.0) - in.worldPosition);  // カメラ位置
    const float3 H = normalize(L + V);

    const float ambient  = 0.36;
    const float diffuse  = max(dot(N, L), 0.0) * 0.85;
    // ステッカーは艶あり、本体は控えめなハイライト
    const float shininess = mix(24.0, 64.0, stickerMask);
    const float specular = pow(max(dot(N, H), 0.0), shininess) * mix(0.15, 0.45, stickerMask);
    // 背面からの弱い補助光で暗部が潰れないようにする
    const float fill = max(dot(N, normalize(float3(0.7, -0.2, 0.4))), 0.0) * 0.22;

    const float3 color = albedo * (ambient + diffuse + fill) + specular;
    return float4(color, 1.0);
}
