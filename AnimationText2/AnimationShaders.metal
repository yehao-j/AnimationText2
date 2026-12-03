#include <metal_stdlib>
using namespace metal;

struct AnimationInstance {
    float2 origin;
    float2 size;
    float2 uvOrigin;
    float2 uvSize;
    float2 blurUVOrigin;
    float2 blurUVSize;
    float delay;
    float endTime;
    float hidesAfterAnimation;
    int viewSegmentIndex;
};

struct AnimationUniforms {
    float time;
    float duration;
    float travelDistance;
    float maxBlurInPixels;
    float renderOffsetX;
    float renderOffsetY;
    float2 viewportSize;
    float2 atlasTexelSize;
    float2 visibleYRangeInPixels;
    int segmentIndex;
};

struct VertexOut {
    float4 position [[position]];
    float2 uv;
    float2 uvMin;
    float2 uvMax;
    float opacity;
    float blurRadiusInPixels;
    float2 visibleYRange [[flat]];
};

VertexOut animatedInstanceVertex(
    const AnimationInstance instance,
    const float2 corner,
    constant AnimationUniforms &uniforms,
    const bool horizontal
) {
    VertexOut out = {};
    out.position = float4(2, 2, 0, 1);
    const bool finished = uniforms.time >= instance.endTime;
    if (finished ? instance.hidesAfterAnimation > 0.5 : uniforms.time <= instance.delay) {
        return out;
    }

    const float progress = finished ? 1.0 : saturate((uniforms.time - instance.delay) / uniforms.duration);
    out.opacity = smoothstep(0.0, 0.16, progress);
    out.blurRadiusInPixels = uniforms.maxBlurInPixels * (1.0 - smoothstep(0.12, 1.0, progress));
    const float2 uvCorner = float2(corner.x, 1.0 - corner.y);
    if (horizontal) {
        out.uv = instance.uvOrigin + uvCorner * instance.uvSize;
        out.uvMin = instance.uvOrigin;
        out.uvMax = instance.uvOrigin + instance.uvSize;
        const float2 blurUV = instance.blurUVOrigin + uvCorner * instance.blurUVSize;
        out.position = float4(blurUV.x * 2.0 - 1.0, 1.0 - blurUV.y * 2.0, 0, 1);
    } else {
        const bool isViewSnapshot = instance.viewSegmentIndex >= 0;
        if (isViewSnapshot && instance.viewSegmentIndex != uniforms.segmentIndex) {
            return out;
        }
        // View 快照由所属段完整绘制，文字和行背景仍按分段边界裁切。
        out.visibleYRange = isViewSnapshot ? float2(-INFINITY, INFINITY) : uniforms.visibleYRangeInPixels;
        out.uv = instance.blurUVOrigin + uvCorner * instance.blurUVSize;
        out.uvMin = instance.blurUVOrigin;
        out.uvMax = instance.blurUVOrigin + instance.blurUVSize;
        const float easedProgress = 1.0 - pow(1.0 - progress, 3.0);
        float2 position = instance.origin + corner * instance.size;
        position.x += uniforms.renderOffsetX;
        position.y += uniforms.renderOffsetY;
        position.y -= (1.0 - easedProgress) * uniforms.travelDistance;
        out.position = float4(position / uniforms.viewportSize * 2.0 - 1.0, 0, 1);
    }
    return out;
}

vertex VertexOut horizontalAnimationVertex(
    uint vertexID [[vertex_id]],
    uint instanceID [[instance_id]],
    const device AnimationInstance *instances [[buffer(0)]],
    constant AnimationUniforms &uniforms [[buffer(1)]]
) {
    const float2 corners[6] = {
        float2(0, 0), float2(1, 0), float2(0, 1),
        float2(0, 1), float2(1, 0), float2(1, 1)
    };
    return animatedInstanceVertex(instances[instanceID], corners[vertexID], uniforms, true);
}

vertex VertexOut verticalAnimationVertex(
    uint vertexID [[vertex_id]],
    uint instanceID [[instance_id]],
    const device AnimationInstance *instances [[buffer(0)]],
    constant AnimationUniforms &uniforms [[buffer(1)]]
) {
    const float2 corners[6] = {
        float2(0, 0), float2(1, 0), float2(0, 1),
        float2(0, 1), float2(1, 0), float2(1, 1)
    };
    return animatedInstanceVertex(instances[instanceID], corners[vertexID], uniforms, false);
}

float2 clampToInstance(
    float2 uv,
    float2 uvMin,
    float2 uvMax,
    float2 texelSize
) {
    const float2 halfTexel = texelSize * 0.5;
    return clamp(uv, uvMin + halfTexel, uvMax - halfTexel);
}

// Twenty-five linearly filtered taps represent a continuous 49-tap Gaussian.
// Dense one-pixel-scale spacing avoids both sample grids and directional stripes.
float4 gaussianSample(
    texture2d<float> source,
    sampler sourceSampler,
    float2 uv,
    float2 sampleStep,
    float2 uvMin,
    float2 uvMax
) {
    const float offsets[12] = {
        1.4941408932, 3.4863315314, 5.4785288375, 7.4707366066,
        9.4629586132, 11.4551986043, 13.4474602919, 15.4397473464,
        17.4320633892, 19.4244119867, 21.4167966432, 23.4092207951
    };
    const float weights[12] = {
        0.0980269620, 0.0906877868, 0.0788341890, 0.0643936182,
        0.0494234786, 0.0356439502, 0.0241546147, 0.0153806911,
        0.0092026449, 0.0051738061, 0.0027331774, 0.0013567042
    };
    const float2 texelSize = 1.0 / float2(source.get_width(), source.get_height());

    float4 result = source.sample(
        sourceSampler,
        clampToInstance(uv, uvMin, uvMax, texelSize)
    ) * 0.0499767536;
    for (int index = 0; index < 12; index++) {
        const float2 offset = sampleStep * offsets[index];
        result += source.sample(
            sourceSampler,
            clampToInstance(uv + offset, uvMin, uvMax, texelSize)
        ) * weights[index];
        result += source.sample(
            sourceSampler,
            clampToInstance(uv - offset, uvMin, uvMax, texelSize)
        ) * weights[index];
    }
    return result;
}

fragment float4 animationHorizontalFragment(
    VertexOut in [[stage_in]],
    texture2d<float> animationAtlas [[texture(0)]],
    constant AnimationUniforms &uniforms [[buffer(1)]]
) {
    constexpr sampler atlasSampler(filter::linear, address::clamp_to_edge);

    float4 color;
    if (in.blurRadiusInPixels < 0.02) {
        const float2 uv = clampToInstance(in.uv, in.uvMin, in.uvMax, uniforms.atlasTexelSize);
        color = animationAtlas.sample(atlasSampler, uv);
    } else {
        const float2 sampleStep = float2(
            in.blurRadiusInPixels / 24.0 * uniforms.atlasTexelSize.x,
            0.0
        );
        color = gaussianSample(
            animationAtlas,
            atlasSampler,
            in.uv,
            sampleStep,
            in.uvMin,
            in.uvMax
        );
    }
    return color * in.opacity;
}

fragment float4 animationVerticalFragment(
    VertexOut in [[stage_in]],
    texture2d<float> horizontalAtlas [[texture(0)]]
) {
    if (in.position.y < in.visibleYRange.x || in.position.y >= in.visibleYRange.y) {
        discard_fragment();
    }
    constexpr sampler blurSampler(filter::linear, address::clamp_to_edge);
    const float2 texelSize = 1.0 / float2(
        horizontalAtlas.get_width(),
        horizontalAtlas.get_height()
    );

    if (in.blurRadiusInPixels < 0.02) {
        const float2 uv = clampToInstance(in.uv, in.uvMin, in.uvMax, texelSize);
        return horizontalAtlas.sample(blurSampler, uv);
    }

    const float2 sampleStep = float2(
        0.0,
        in.blurRadiusInPixels / 24.0 * texelSize.y
    );
    return gaussianSample(
        horizontalAtlas,
        blurSampler,
        in.uv,
        sampleStep,
        in.uvMin,
        in.uvMax
    );
}
