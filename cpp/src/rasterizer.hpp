#pragma once

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <vector>

namespace SMNative
{
    struct ColorRGBA
    {
        uint8_t r, g, b, a;
    };

    inline ColorRGBA MakeColor(float r, float g, float b, float a)
    {
        auto clampU8 = [](float v) -> uint8_t {
            if (v <= 0.0f) return 0;
            if (v >= 1.0f) return 255;
            return static_cast<uint8_t>(v * 255.0f + 0.5f);
        };
        // Note: UE LinearColor -> sRGB approximation for crisp visual match
        auto linToSrgb = [](float c) -> float {
            if (c <= 0.0f) return 0.0f;
            if (c >= 1.0f) return 1.0f;
            return (c <= 0.0031308f) ? (c * 12.92f) : (1.055f * std::pow(c, 1.0f / 2.4f) - 0.055f);
        };
        return { clampU8(linToSrgb(r)), clampU8(linToSrgb(g)), clampU8(linToSrgb(b)), clampU8(a) };
    }

    // High-speed 2D anti-aliased RGBA software canvas (runs on worker thread, 0ms Game Thread cost).
    class Canvas2D
    {
      public:
        int width = 0;
        int height = 0;
        std::vector<uint8_t> pixels;

        Canvas2D(int w, int h) : width(w), height(h), pixels(static_cast<size_t>(w) * static_cast<size_t>(h) * 4, 0) {}

        inline void BlendPixel(int x, int y, uint8_t sr, uint8_t sg, uint8_t sb, uint8_t sa)
        {
            if (x < 0 || x >= width || y < 0 || y >= height || sa == 0) return;
            uint8_t* dst = pixels.data() + (static_cast<size_t>(y) * static_cast<size_t>(width) + static_cast<size_t>(x)) * 4;
            if (sa == 255)
            {
                dst[0] = sr;
                dst[1] = sg;
                dst[2] = sb;
                dst[3] = 255;
                return;
            }
            const uint32_t invA = 255u - sa;
            const uint32_t da = dst[3];
            const uint32_t outA = sa + ((da * invA + 127u) / 255u);
            if (outA == 0) return;
            dst[0] = static_cast<uint8_t>((sr * sa + dst[0] * invA + 127u) / 255u);
            dst[1] = static_cast<uint8_t>((sg * sa + dst[1] * invA + 127u) / 255u);
            dst[2] = static_cast<uint8_t>((sb * sa + dst[2] * invA + 127u) / 255u);
            dst[3] = static_cast<uint8_t>(outA > 255u ? 255u : outA);
        }

        // Fast axis-aligned filled rectangle
        void FillRectAA(float cx, float cy, float w, float h, ColorRGBA col)
        {
            if (w <= 0.0f || h <= 0.0f || col.a == 0) return;
            int x0 = std::max(0, static_cast<int>(std::floor(cx - w * 0.5f)));
            int x1 = std::min(width - 1, static_cast<int>(std::ceil(cx + w * 0.5f)) - 1);
            int y0 = std::max(0, static_cast<int>(std::floor(cy - h * 0.5f)));
            int y1 = std::min(height - 1, static_cast<int>(std::ceil(cy + h * 0.5f)) - 1);
            if (x0 > x1 || y0 > y1) return;

            if (col.a == 255)
            {
                uint32_t packed;
                uint8_t c[4] = { col.r, col.g, col.b, 255 };
                std::memcpy(&packed, c, 4);
                for (int y = y0; y <= y1; ++y)
                {
                    uint32_t* row = reinterpret_cast<uint32_t*>(pixels.data() + static_cast<size_t>(y) * static_cast<size_t>(width) * 4);
                    for (int x = x0; x <= x1; ++x)
                    {
                        row[x] = packed;
                    }
                }
            }
            else
            {
                for (int y = y0; y <= y1; ++y)
                {
                    for (int x = x0; x <= x1; ++x)
                    {
                        BlendPixel(x, y, col.r, col.g, col.b, col.a);
                    }
                }
            }
        }

        // Rotated filled rectangle with smooth 1px anti-aliased edges (for smooth diagonal & curved walls!)
        void FillRotatedRect(float cx, float cy, float w, float h, float angleDeg, ColorRGBA col)
        {
            if (std::fabs(angleDeg) < 0.05f)
            {
                FillRectAA(cx, cy, w, h, col);
                return;
            }
            if (w <= 0.0f || h <= 0.0f || col.a == 0) return;

            const float rad = angleDeg * 0.017453292519943295f;
            const float ca = std::cos(rad);
            const float sa = std::sin(rad);
            const float hw = w * 0.5f;
            const float hh = h * 0.5f;
            const float extX = std::fabs(hw * ca) + std::fabs(hh * sa) + 1.5f;
            const float extY = std::fabs(hw * sa) + std::fabs(hh * ca) + 1.5f;

            int x0 = std::max(0, static_cast<int>(std::floor(cx - extX)));
            int x1 = std::min(width - 1, static_cast<int>(std::ceil(cx + extX)));
            int y0 = std::max(0, static_cast<int>(std::floor(cy - extY)));
            int y1 = std::min(height - 1, static_cast<int>(std::ceil(cy + extY)));
            if (x0 > x1 || y0 > y1) return;

            for (int y = y0; y <= y1; ++y)
            {
                const float dy = (static_cast<float>(y) + 0.5f) - cy;
                for (int x = x0; x <= x1; ++x)
                {
                    const float dx = (static_cast<float>(x) + 0.5f) - cx;
                    // Rotate into local OBB frame
                    const float lx = std::fabs(dx * ca + dy * sa);
                    const float ly = std::fabs(-dx * sa + dy * ca);
                    const float distX = lx - hw;
                    const float distY = ly - hh;
                    const float d = std::max(distX, distY);
                    if (d <= -0.5f)
                    {
                        BlendPixel(x, y, col.r, col.g, col.b, col.a);
                    }
                    else if (d < 0.5f)
                    {
                        const float cov = 0.5f - d;
                        const uint8_t aa = static_cast<uint8_t>(static_cast<float>(col.a) * cov + 0.5f);
                        BlendPixel(x, y, col.r, col.g, col.b, aa);
                    }
                }
            }
        }

        void DrawRectOutline(float cx, float cy, float w, float h, float thick, ColorRGBA col)
        {
            const float t = std::max(1.0f, thick);
            const float hw = w * 0.5f;
            const float hh = h * 0.5f;
            FillRectAA(cx, cy - hh + t * 0.5f, w, t, col);
            FillRectAA(cx, cy + hh - t * 0.5f, w, t, col);
            FillRectAA(cx - hw + t * 0.5f, cy, t, h, col);
            FillRectAA(cx + hw - t * 0.5f, cy, t, h, col);
        }

        void DrawChevron(float cx, float cy, float armLen, float armThick, float yawDeg, ColorRGBA col)
        {
            const float halfArm = armLen * 0.35355339f;
            const float rad = yawDeg * 0.017453292519943295f;
            const float ca = std::cos(rad);
            const float sa = std::sin(rad);
            for (float sign : { -1.0f, 1.0f })
            {
                const float lx = -halfArm * 0.2f;
                const float ly = sign * halfArm;
                const float rx = lx * ca - ly * sa;
                const float ry = lx * sa + ly * ca;
                FillRotatedRect(cx + rx, cy + ry, armLen, armThick, yawDeg - sign * 45.0f, col);
            }
        }

        void DrawDashedLine(float x1, float y1, float x2, float y2, ColorRGBA col, float thick, float dashLen, float gapLen)
        {
            const float dx = x2 - x1;
            const float dy = y2 - y1;
            const float dist = std::sqrt(dx * dx + dy * dy);
            if (dist < 2.0f) return;
            const float ang = std::atan2(dy, dx) * 57.295779513f;
            const float ux = dx / dist;
            const float uy = dy / dist;
            const float step = dashLen + gapLen;
            float t = 2.0f;
            while (t < dist - 2.0f)
            {
                const float seg = std::min(dashLen, (dist - 2.0f) - t);
                if (seg >= 1.5f)
                {
                    const float mid = t + seg * 0.5f;
                    FillRotatedRect(x1 + ux * mid, y1 + uy * mid, seg, thick, ang, col);
                }
                t += step;
            }
        }

        void DrawXMark(float cx, float cy, float w, float h, ColorRGBA col)
        {
            const float len = std::max(6.0f, std::min(w, h) * 0.72f);
            const float thick = std::max(1.8f, std::min(4.0f, len * 0.14f));
            FillRotatedRect(cx, cy, len, thick, 45.0f, col);
            FillRotatedRect(cx, cy, len, thick, -45.0f, col);
        }
    };
} // namespace SMNative
