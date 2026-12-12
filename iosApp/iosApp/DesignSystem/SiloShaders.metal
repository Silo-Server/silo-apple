#include <metal_stdlib>
using namespace metal;

/// Interleaved Gradient Noise (Jimenez 2014) mapped to a triangular PDF in [-1, 1]
/// on integer device-pixel coordinates so 8-bit OLED panels stay free of contour
/// banding on dark tonal ramps.
static inline float siloTriangularIGN(float2 position, float displayScale) {
    float2 pixel = floor(position * max(displayScale, 1.0f));
    float n1 = fract(52.9829189f * fract(dot(pixel, float2(0.06711056f, 0.00583715f))));
    // Rotate the sample axes. A fixed translation alone leaves the two
    // gradients phase-locked and quantizes their difference.
    float n2 = fract(52.9829189f * fract(dot(pixel, float2(-0.00583715f, 0.06711056f))));
    return n1 - n2;
}

/// Signed-in iOS charcoal canvas wash: computes the subtle radial lift,
/// vertical tonal ramp, and ±1-level triangular dithering directly on the GPU
/// without allocating main-thread CPU bitmaps.
[[ stitchable ]] half4 siloPageWash(float2 position, half4 color, float2 size, float displayScale) {
    float safeHeight = max(size.y, 1.0f);
    float t = clamp(position.y / safeHeight, 0.0f, 1.0f);
    float topWhite = t < 0.45f ? 0.012f * (1.0f - t / 0.45f) : 0.0f;
    float bottomBlack = t > 0.45f ? 0.045f * (t - 0.45f) / 0.55f : 0.0f;

    float2 center = float2(size.x * 0.46f, size.y * 0.42f);
    float r = min(length(position - center) / 520.0f, 1.0f);
    float glow = r < 0.36f
        ? mix(0.035f, 0.018f, r / 0.36f)
        : 0.018f * (1.0f - (r - 0.36f) / 0.64f);

    float alpha = float(color.a);
    float base = alpha > 0.0f
        ? ((float(color.r) + float(color.g) + float(color.b)) / 3.0f) / alpha
        : 0.0f;
    float value = base + (1.0f - base) * glow;
    value += (1.0f - value) * topWhite;
    value *= (1.0f - bottomBlack);

    float dithered = clamp(value + siloTriangularIGN(position, displayScale) / 255.0f, 0.0f, 1.0f) * alpha;
    return half4(half(dithered), half(dithered), half(dithered), color.a);
}

/// GPU dither pass for dark ambient gradient layers (such as tvOS
/// `TVHeroAmbientWash`), preventing 8-bit banding across wide near-black
/// corner washes and blurred artwork glows.
[[ stitchable ]] half4 siloDither(float2 position, half4 color, float displayScale) {
    float alpha = float(color.a);
    float dither = (siloTriangularIGN(position, displayScale) / 255.0f) * alpha;
    float3 rgb = clamp(float3(color.rgb) + dither, 0.0f, alpha);
    return half4(half3(rgb), color.a);
}
