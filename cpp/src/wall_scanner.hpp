#pragma once

#define NOMINMAX
#include <Windows.h>
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <queue>
#include <unordered_map>
#include <unordered_set>
#include <vector>

namespace SMNative
{
    struct WallBox
    {
        float minX, maxX, minY, maxY, minZ, maxZ;
        float cx, cy, ex, ey;
    };

    struct PlatformRect
    {
        float cx, cy, ex, ey;
    };

    struct FloorRect
    {
        float cx, cy, w, h;
    };

    struct SmoothWall
    {
        float cx, cy, w, h, angleDeg;
        float minX, maxX, minY, maxY;
        float x1, y1, x2, y2; // valid when angleDeg != 0
    };

    struct FloorGeomResult
    {
        std::vector<FloorRect> floorRects;
        std::vector<FloorRect> openPads;
        std::vector<SmoothWall> walls;
    };

    // SEH-protected native reader for UE TArray<FCharacterCollider> memory.
    // Replaces 496ms of Lua reflection with <0.3ms of direct C++ memory reads!
    static bool ReadRawCollidersSEH(uintptr_t dataPtr,
                                    int32_t count,
                                    int32_t elemSize,
                                    int32_t minOff,
                                    int32_t maxOff,
                                    int32_t idOff,
                                    bool inverted,
                                    const std::unordered_set<int32_t>& excludeIds,
                                    std::vector<WallBox>& outWalls)
    {
        if (dataPtr == 0 || count <= 0 || elemSize <= 0 || count > 250000) return false;
        constexpr float Q16_TO_CM = 100.0f / 65536.0f;

        __try
        {
            const uint8_t* base = reinterpret_cast<const uint8_t*>(dataPtr);
            outWalls.reserve(static_cast<size_t>(count));
            for (int32_t i = 0; i < count; ++i)
            {
                const uint8_t* elem = base + static_cast<size_t>(i) * static_cast<size_t>(elemSize);
                if (idOff >= 0)
                {
                    int32_t cid = *reinterpret_cast<const int32_t*>(elem + idOff);
                    if (excludeIds.find(cid) != excludeIds.end()) continue;
                }
                const int32_t* pMin = reinterpret_cast<const int32_t*>(elem + minOff);
                const int32_t* pMax = reinterpret_cast<const int32_t*>(elem + maxOff);
                int32_t x1 = pMin[0], y1 = pMin[1], z1 = pMin[2];
                int32_t x2 = pMax[0], y2 = pMax[1], z2 = pMax[2];

                if (x1 >= 999000000 || x2 <= -999000000 || x2 <= x1 || y2 <= y1) continue;

                float minX = static_cast<float>(x1) * Q16_TO_CM;
                float maxX = static_cast<float>(x2) * Q16_TO_CM;
                float minY = static_cast<float>(y1) * Q16_TO_CM;
                float maxY = static_cast<float>(y2) * Q16_TO_CM;
                float minZ = static_cast<float>(z1) * Q16_TO_CM;
                float maxZ = static_cast<float>(z2) * Q16_TO_CM;

                if (inverted)
                {
                    float ny0 = -maxY, ny1 = -minY;
                    float nz0 = -maxZ, nz1 = -minZ;
                    minY = ny0; maxY = ny1;
                    minZ = nz0; maxZ = nz1;
                }

                float dx = maxX - minX;
                float dy = maxY - minY;
                float dz = maxZ - minZ;
                if (dz >= 70.0f && std::max(dx, dy) >= 20.0f && !(dx >= 1200.0f && dy >= 1200.0f))
                {
                    outWalls.push_back({ minX, maxX, minY, maxY, minZ, maxZ, (minX + maxX) * 0.5f, (minY + maxY) * 0.5f, dx * 0.5f, dy * 0.5f });
                }
            }
            return true;
        }
        __except (EXCEPTION_EXECUTE_HANDLER)
        {
            outWalls.clear();
            return false;
        }
    }

    // Coalesce collinear adjacent wall segments (matches station_data.lua MergeWallList)
    static void MergeWallList(std::vector<WallBox>& walls)
    {
        if (walls.size() < 2) return;
        for (int pass = 0; pass < 2; ++pass)
        {
            const bool mergeAlongX = (pass == 0);
            std::sort(walls.begin(), walls.end(), [mergeAlongX](const WallBox& a, const WallBox& b) {
                if (mergeAlongX)
                {
                    if (std::fabs(a.minY - b.minY) > 12.0f) return a.minY < b.minY;
                    if (std::fabs(a.maxY - b.maxY) > 12.0f) return a.maxY < b.maxY;
                    return a.minX < b.minX;
                }
                else
                {
                    if (std::fabs(a.minX - b.minX) > 12.0f) return a.minX < b.minX;
                    if (std::fabs(a.maxX - b.maxX) > 12.0f) return a.maxX < b.maxX;
                    return a.minY < b.minY;
                }
            });

            std::vector<WallBox> merged;
            merged.reserve(walls.size());
            for (const auto& w : walls)
            {
                bool didMerge = false;
                if (!merged.empty())
                {
                    auto& prev = merged.back();
                    if (std::fabs(prev.minZ - w.minZ) <= 40.0f && std::fabs(prev.maxZ - w.maxZ) <= 40.0f)
                    {
                        if (mergeAlongX)
                        {
                            if (std::fabs(prev.minY - w.minY) <= 12.0f && std::fabs(prev.maxY - w.maxY) <= 12.0f && w.minX <= prev.maxX + 12.0f)
                            {
                                prev.maxX = std::max(prev.maxX, w.maxX);
                                prev.cx = (prev.minX + prev.maxX) * 0.5f;
                                prev.ex = (prev.maxX - prev.minX) * 0.5f;
                                didMerge = true;
                            }
                        }
                        else
                        {
                            if (std::fabs(prev.minX - w.minX) <= 12.0f && std::fabs(prev.maxX - w.maxX) <= 12.0f && w.minY <= prev.maxY + 12.0f)
                            {
                                prev.maxY = std::max(prev.maxY, w.maxY);
                                prev.cy = (prev.minY + prev.maxY) * 0.5f;
                                prev.ey = (prev.maxY - prev.minY) * 0.5f;
                                didMerge = true;
                            }
                        }
                    }
                }
                if (!didMerge) merged.push_back(w);
            }
            walls.swap(merged);
        }
    }

    struct Pt2 { float x, y; };

    static float PointSegDistSq(float px, float py, float ax, float ay, float bx, float by)
    {
        float vx = bx - ax, vy = by - ay;
        float len2 = vx * vx + vy * vy;
        if (len2 <= 1e-4f)
        {
            float dx = px - ax, dy = py - ay;
            return dx * dx + dy * dy;
        }
        float t = ((px - ax) * vx + (py - ay) * vy) / len2;
        t = std::max(0.0f, std::min(1.0f, t));
        float dx = px - (ax + t * vx);
        float dy = py - (ay + t * vy);
        return dx * dx + dy * dy;
    }

    static std::vector<Pt2> ChaikinSmooth(const std::vector<Pt2>& pts, bool closed, int iterations)
    {
        std::vector<Pt2> cur = pts;
        for (int it = 0; it < iterations; ++it)
        {
            size_t n = cur.size();
            if (n < 3) break;
            std::vector<Pt2> nxt;
            nxt.reserve(n * 2);
            if (closed)
            {
                for (size_t i = 0; i < n; ++i)
                {
                    const Pt2& a = cur[i];
                    const Pt2& b = cur[(i + 1) % n];
                    nxt.push_back({ a.x * 0.75f + b.x * 0.25f, a.y * 0.75f + b.y * 0.25f });
                    nxt.push_back({ a.x * 0.25f + b.x * 0.75f, a.y * 0.25f + b.y * 0.75f });
                }
            }
            else
            {
                nxt.push_back(cur[0]);
                for (size_t i = 0; i + 1 < n; ++i)
                {
                    const Pt2& a = cur[i];
                    const Pt2& b = cur[i + 1];
                    if (i > 0) nxt.push_back({ a.x * 0.75f + b.x * 0.25f, a.y * 0.75f + b.y * 0.25f });
                    if (i + 1 < n - 1) nxt.push_back({ a.x * 0.25f + b.x * 0.75f, a.y * 0.25f + b.y * 0.75f });
                }
                nxt.push_back(cur[n - 1]);
            }
            cur.swap(nxt);
        }
        return cur;
    }

    static void RdpRec(const std::vector<Pt2>& pts, size_t i1, size_t i2, float eps2, std::vector<Pt2>& out)
    {
        float maxD2 = -1.0f;
        size_t maxIdx = i1;
        const Pt2& p1 = pts[i1];
        const Pt2& p2 = pts[i2];
        for (size_t i = i1 + 1; i < i2; ++i)
        {
            float d2 = PointSegDistSq(pts[i].x, pts[i].y, p1.x, p1.y, p2.x, p2.y);
            if (d2 > maxD2) { maxD2 = d2; maxIdx = i; }
        }
        if (maxD2 > eps2 && maxIdx > i1)
        {
            RdpRec(pts, i1, maxIdx, eps2, out);
            RdpRec(pts, maxIdx, i2, eps2, out);
        }
        else
        {
            if (out.empty()) out.push_back(p1);
            out.push_back(p2);
        }
    }

    static std::vector<Pt2> SimplifyRDP(const std::vector<Pt2>& pts, float eps)
    {
        if (pts.size() <= 2) return pts;
        std::vector<Pt2> out;
        RdpRec(pts, 0, pts.size() - 1, eps * eps, out);
        return out;
    }

    static inline int64_t PackCellKey(int32_t gx, int32_t gy)
    {
        return (static_cast<int64_t>(gx) << 32) | static_cast<uint32_t>(gy);
    }

    // Native C++ wall smoother + per-platform 25cm local BFS flood-fill + greedy 2D meshing (<0.5ms!)
    static FloorGeomResult BuildFloorGeometryNative(const std::vector<PlatformRect>& platforms, const std::vector<WallBox>& rawWalls)
    {
        FloorGeomResult res;
        const size_t n = rawWalls.size();
        std::vector<int> kind(n, 0);
        std::vector<float> bw(n), bh(n), ex(n), ey(n);

        for (size_t i = 0; i < n; ++i)
        {
            bw[i] = std::max(12.0f, rawWalls[i].maxX - rawWalls[i].minX);
            bh[i] = std::max(12.0f, rawWalls[i].maxY - rawWalls[i].minY);
            ex[i] = bw[i] * 0.5f;
            ey[i] = bh[i] * 0.5f;
            float minD = std::min(bw[i], bh[i]);
            float maxD = std::max(bw[i], bh[i]);
            if (maxD <= 220.0f && minD <= 175.0f) kind[i] = 1;
            else if (minD <= 165.0f && maxD <= 560.0f) kind[i] = 2;
        }

        // Spatial-hashed O(N) diagonal adjacency
        std::vector<std::vector<size_t>> adj(n);
        std::unordered_map<int64_t, std::vector<size_t>> stepGrid;
        constexpr float STEP_CELL = 600.0f;
        for (size_t i = 0; i < n; ++i)
        {
            if (kind[i] != 1 && kind[i] != 2) continue;
            const auto& wi = rawWalls[i];
            int32_t gx0 = static_cast<int32_t>(std::floor((wi.cx - ex[i] - 30.0f) / STEP_CELL));
            int32_t gx1 = static_cast<int32_t>(std::floor((wi.cx + ex[i] + 30.0f) / STEP_CELL));
            int32_t gy0 = static_cast<int32_t>(std::floor((wi.cy - ey[i] - 30.0f) / STEP_CELL));
            int32_t gy1 = static_cast<int32_t>(std::floor((wi.cy + ey[i] + 30.0f) / STEP_CELL));
            std::unordered_set<size_t> seen;
            for (int32_t gx = gx0; gx <= gx1; ++gx)
            {
                for (int32_t gy = gy0; gy <= gy1; ++gy)
                {
                    auto& bucket = stepGrid[PackCellKey(gx, gy)];
                    for (size_t j : bucket)
                    {
                        if (!seen.insert(j).second) continue;
                        const auto& wj = rawWalls[j];
                        float dx = std::fabs(wi.cx - wj.cx);
                        float dy = std::fabs(wi.cy - wj.cy);
                        if (dx <= (ex[i] + ex[j] + 25.0f) && dy <= (ey[i] + ey[j] + 25.0f) && dx >= 25.0f && dy >= 25.0f)
                        {
                            adj[i].push_back(j);
                            adj[j].push_back(i);
                        }
                    }
                    bucket.push_back(i);
                }
            }
        }

        std::vector<uint8_t> visited(n, 0), consumed(n, 0);
        std::vector<std::vector<size_t>> components;
        for (size_t i = 0; i < n; ++i)
        {
            if (adj[i].empty() || visited[i]) continue;
            std::vector<size_t> comp;
            std::queue<size_t> q;
            visited[i] = 1;
            q.push(i);
            while (!q.empty())
            {
                size_t u = q.front(); q.pop();
                comp.push_back(u);
                for (size_t v : adj[u])
                {
                    if (!visited[v]) { visited[v] = 1; q.push(v); }
                }
            }
            if (comp.size() >= 3)
            {
                int smallCnt = 0;
                float minX = 1e30f, maxX = -1e30f, minY = 1e30f, maxY = -1e30f;
                for (size_t idx : comp)
                {
                    if (kind[idx] == 1) smallCnt++;
                    minX = std::min(minX, rawWalls[idx].cx);
                    maxX = std::max(maxX, rawWalls[idx].cx);
                    minY = std::min(minY, rawWalls[idx].cy);
                    maxY = std::max(maxY, rawWalls[idx].cy);
                }
                if (smallCnt >= 2 && (maxX - minX) >= 160.0f && (maxY - minY) >= 160.0f)
                {
                    for (size_t idx : comp) consumed[idx] = 1;
                    components.push_back(std::move(comp));
                }
            }
        }

        std::vector<SmoothWall> straightWalls;
        straightWalls.reserve(n);
        for (size_t i = 0; i < n; ++i)
        {
            if (!consumed[i])
            {
                const auto& w = rawWalls[i];
                straightWalls.push_back({ w.cx, w.cy, bw[i], bh[i], 0.0f, w.minX, w.maxX, w.minY, w.maxY, 0, 0, 0, 0 });
            }
        }

        auto anchorEndpoint = [&](Pt2 pt, bool hasPrev, Pt2 prevPt) -> Pt2 {
            Pt2 bestPt = pt;
            bool found = false;
            float bestD2 = 150.0f * 150.0f;
            for (const auto& sw : straightWalls)
            {
                float nx = std::max(sw.minX, std::min(sw.maxX, pt.x));
                float ny = std::max(sw.minY, std::min(sw.maxY, pt.y));
                float dx = nx - pt.x, dy = ny - pt.y;
                float d2 = dx * dx + dy * dy;
                if (d2 < bestD2)
                {
                    bestD2 = d2;
                    float ax = (sw.w <= 160.0f) ? sw.cx : nx;
                    float ay = (sw.h <= 160.0f) ? sw.cy : ny;
                    if ((ax - pt.x) * (ax - pt.x) + (ay - pt.y) * (ay - pt.y) <= 170.0f * 170.0f)
                        bestPt = { ax, ay };
                    else
                        bestPt = { nx, ny };
                    found = true;
                }
            }
            if (found) return bestPt;
            if (hasPrev)
            {
                float vx = pt.x - prevPt.x, vy = pt.y - prevPt.y;
                float vlen = std::sqrt(vx * vx + vy * vy);
                if (vlen > 1.0f) return { pt.x + (vx / vlen) * 45.0f, pt.y + (vy / vlen) * 45.0f };
            }
            return pt;
        };

        std::vector<SmoothWall> smoothSegs;
        for (const auto& comp : components)
        {
            size_t startNode = comp[0];
            bool isClosed = true;
            for (size_t u : comp)
            {
                if (adj[u].size() == 1) { startNode = u; isClosed = false; break; }
            }
            std::vector<size_t> ordered;
            std::unordered_set<size_t> used;
            size_t cur = startNode;
            bool hasCur = true;
            while (hasCur && used.find(cur) == used.end())
            {
                used.insert(cur);
                ordered.push_back(cur);
                hasCur = false;
                for (size_t nb : adj[cur])
                {
                    if (used.find(nb) == used.end()) { cur = nb; hasCur = true; break; }
                }
            }

            std::vector<Pt2> pts;
            float thickSum = 0.0f;
            for (size_t k = 0; k < ordered.size(); ++k)
            {
                size_t idx = ordered[k];
                const auto& w = rawWalls[idx];
                thickSum += std::min(bw[idx], bh[idx]);
                if (kind[idx] == 2)
                {
                    Pt2 pA, pB;
                    if (bw[idx] >= bh[idx])
                    {
                        float off = std::max(20.0f, ex[idx] - 50.0f);
                        pA = { w.cx - off, w.cy }; pB = { w.cx + off, w.cy };
                    }
                    else
                    {
                        float off = std::max(20.0f, ey[idx] - 50.0f);
                        pA = { w.cx, w.cy - off }; pB = { w.cx, w.cy + off };
                    }
                    if (!pts.empty())
                    {
                        Pt2 ref = pts.back();
                        float dA = (pA.x - ref.x) * (pA.x - ref.x) + (pA.y - ref.y) * (pA.y - ref.y);
                        float dB = (pB.x - ref.x) * (pB.x - ref.x) + (pB.y - ref.y) * (pB.y - ref.y);
                        if (dB < dA) std::swap(pA, pB);
                    }
                    else if (k + 1 < ordered.size())
                    {
                        const auto& nw = rawWalls[ordered[k + 1]];
                        float dA = (pA.x - nw.cx) * (pA.x - nw.cx) + (pA.y - nw.cy) * (pA.y - nw.cy);
                        float dB = (pB.x - nw.cx) * (pB.x - nw.cx) + (pB.y - nw.cy) * (pB.y - nw.cy);
                        if (dA < dB) std::swap(pA, pB);
                    }
                    pts.push_back(pA);
                    pts.push_back(pB);
                }
                else
                {
                    pts.push_back({ w.cx, w.cy });
                }
            }

            float avgThick = ordered.empty() ? 92.0f : std::max(55.0f, std::min(115.0f, (thickSum / static_cast<float>(ordered.size())) * 0.92f));
            if (pts.size() < 2) continue;

            float maxDev2 = 0.0f;
            if (!isClosed)
            {
                for (size_t k = 1; k + 1 < pts.size(); ++k)
                {
                    float d2 = PointSegDistSq(pts[k].x, pts[k].y, pts.front().x, pts.front().y, pts.back().x, pts.back().y);
                    if (d2 > maxDev2) maxDev2 = d2;
                }
            }

            std::vector<Pt2> finalPts;
            if (!isClosed && maxDev2 <= 32.0f * 32.0f)
            {
                Pt2 p1 = pts.front(), pn = pts.back();
                float ldx = pn.x - p1.x, ldy = pn.y - p1.y;
                float llen = std::sqrt(ldx * ldx + ldy * ldy);
                float ux = (llen > 1.0f) ? (ldx / llen) : 1.0f;
                float uy = (llen > 1.0f) ? (ldy / llen) : 0.0f;
                auto projectEnd = [&](Pt2 pt, float dirX, float dirY) -> Pt2 {
                    float bestT = 55.0f, bestD2 = 160.0f * 160.0f;
                    for (const auto& sw : straightWalls)
                    {
                        float nx = std::max(sw.minX, std::min(sw.maxX, pt.x));
                        float ny = std::max(sw.minY, std::min(sw.maxY, pt.y));
                        float d2 = (nx - pt.x) * (nx - pt.x) + (ny - pt.y) * (ny - pt.y);
                        if (d2 < bestD2)
                        {
                            float tCand = -1.0f;
                            if (sw.w <= 165.0f && std::fabs(dirX) > 0.25f) tCand = (sw.cx - pt.x) / dirX;
                            else if (sw.h <= 165.0f && std::fabs(dirY) > 0.25f) tCand = (sw.cy - pt.y) / dirY;
                            if (tCand >= 0.0f && tCand <= 220.0f) { bestD2 = d2; bestT = tCand; }
                        }
                    }
                    return { pt.x + dirX * bestT, pt.y + dirY * bestT };
                };
                finalPts = { projectEnd(p1, -ux, -uy), projectEnd(pn, ux, uy) };
            }
            else
            {
                if (!isClosed)
                {
                    Pt2 pStart = anchorEndpoint(pts.front(), pts.size() > 1, pts[1]);
                    Pt2 pEnd = anchorEndpoint(pts.back(), pts.size() > 1, pts[pts.size() - 2]);
                    pts.insert(pts.begin(), pStart);
                    pts.push_back(pEnd);
                }
                finalPts = SimplifyRDP(ChaikinSmooth(pts, isClosed, 2), 6.0f);
            }

            size_t segCount = isClosed ? finalPts.size() : (finalPts.size() - 1);
            for (size_t k = 0; k < segCount; ++k)
            {
                Pt2 a = finalPts[k];
                Pt2 b = finalPts[(k + 1) % finalPts.size()];
                float dx = b.x - a.x, dy = b.y - a.y;
                float len = std::sqrt(dx * dx + dy * dy);
                if (len >= 4.0f)
                {
                    float ang = std::atan2(dy, dx) * 57.295779513f;
                    smoothSegs.push_back({
                        (a.x + b.x) * 0.5f, (a.y + b.y) * 0.5f, len, avgThick, ang,
                        std::min(a.x, b.x) - avgThick, std::max(a.x, b.x) + avgThick,
                        std::min(a.y, b.y) - avgThick, std::max(a.y, b.y) + avgThick,
                        a.x, a.y, b.x, b.y
                    });
                }
            }
        }

        res.walls.reserve(straightWalls.size() + smoothSegs.size());
        for (const auto& w : straightWalls) res.walls.push_back(w);
        for (const auto& s : smoothSegs) res.walls.push_back(s);

        if (platforms.empty()) return res;
        if (res.walls.empty())
        {
            for (const auto& p : platforms) res.openPads.push_back({ p.cx, p.cy, p.ex * 2.0f, p.ey * 2.0f });
            return res;
        }

        // Spatial hashes (1200cm) for O(1) per-platform flood-fill
        constexpr float GCELL = 1200.0f;
        std::unordered_map<int64_t, std::vector<size_t>> swGrid, smGrid, pGrid;
        for (size_t i = 0; i < straightWalls.size(); ++i)
        {
            const auto& sw = straightWalls[i];
            for (int32_t gx = static_cast<int32_t>(std::floor((sw.minX - 65.0f) / GCELL)); gx <= static_cast<int32_t>(std::floor((sw.maxX + 65.0f) / GCELL)); ++gx)
                for (int32_t gy = static_cast<int32_t>(std::floor((sw.minY - 65.0f) / GCELL)); gy <= static_cast<int32_t>(std::floor((sw.maxY + 65.0f) / GCELL)); ++gy)
                    swGrid[PackCellKey(gx, gy)].push_back(i);
        }
        for (size_t i = 0; i < smoothSegs.size(); ++i)
        {
            const auto& s = smoothSegs[i];
            for (int32_t gx = static_cast<int32_t>(std::floor((s.minX - 65.0f) / GCELL)); gx <= static_cast<int32_t>(std::floor((s.maxX + 65.0f) / GCELL)); ++gx)
                for (int32_t gy = static_cast<int32_t>(std::floor((s.minY - 65.0f) / GCELL)); gy <= static_cast<int32_t>(std::floor((s.maxY + 65.0f) / GCELL)); ++gy)
                    smGrid[PackCellKey(gx, gy)].push_back(i);
        }
        for (size_t j = 0; j < platforms.size(); ++j)
        {
            const auto& ob = platforms[j];
            for (int32_t gx = static_cast<int32_t>(std::floor((ob.cx - ob.ex - 80.0f) / GCELL)); gx <= static_cast<int32_t>(std::floor((ob.cx + ob.ex + 80.0f) / GCELL)); ++gx)
                for (int32_t gy = static_cast<int32_t>(std::floor((ob.cy - ob.ey - 80.0f) / GCELL)); gy <= static_cast<int32_t>(std::floor((ob.cy + ob.ey + 80.0f) / GCELL)); ++gy)
                    pGrid[PackCellKey(gx, gy)].push_back(j);
        }

        std::vector<uint8_t> grid;
        std::vector<int> bfsQ;
        for (size_t pIdx = 0; pIdx < platforms.size(); ++pIdx)
        {
            const auto& b = platforms[pIdx];
            float pMinX = b.cx - b.ex, pMaxX = b.cx + b.ex;
            float pMinY = b.cy - b.ey, pMaxY = b.cy + b.ey;
            float spanX = std::max(50.0f, pMaxX - pMinX);
            float spanY = std::max(50.0f, pMaxY - pMinY);

            int32_t gx0 = static_cast<int32_t>(std::floor((pMinX - 80.0f) / GCELL));
            int32_t gx1 = static_cast<int32_t>(std::floor((pMaxX + 80.0f) / GCELL));
            int32_t gy0 = static_cast<int32_t>(std::floor((pMinY - 80.0f) / GCELL));
            int32_t gy1 = static_cast<int32_t>(std::floor((pMaxY + 80.0f) / GCELL));

            std::vector<size_t> locSW, locSM, adjP;
            std::unordered_set<size_t> seenSW, seenSM, seenP;
            for (int32_t gx = gx0; gx <= gx1; ++gx)
            {
                for (int32_t gy = gy0; gy <= gy1; ++gy)
                {
                    int64_t key = PackCellKey(gx, gy);
                    if (auto it = swGrid.find(key); it != swGrid.end())
                    {
                        for (size_t i : it->second)
                        {
                            if (!seenSW.insert(i).second) continue;
                            const auto& sw = straightWalls[i];
                            if (sw.maxX >= pMinX - 60.0f && sw.minX <= pMaxX + 60.0f && sw.maxY >= pMinY - 60.0f && sw.minY <= pMaxY + 60.0f)
                                locSW.push_back(i);
                        }
                    }
                    if (auto it = smGrid.find(key); it != smGrid.end())
                    {
                        for (size_t i : it->second)
                        {
                            if (!seenSM.insert(i).second) continue;
                            const auto& s = smoothSegs[i];
                            if (s.maxX >= pMinX - 60.0f && s.minX <= pMaxX + 60.0f && s.maxY >= pMinY - 60.0f && s.minY <= pMaxY + 60.0f)
                                locSM.push_back(i);
                        }
                    }
                    if (auto it = pGrid.find(key); it != pGrid.end())
                    {
                        for (size_t j : it->second)
                        {
                            if (j != pIdx && seenP.insert(j).second) adjP.push_back(j);
                        }
                    }
                }
            }

            if (locSW.empty() && locSM.empty())
            {
                res.openPads.push_back({ b.cx, b.cy, spanX, spanY });
                continue;
            }

            auto isCovered = [&](float px, float py) -> bool {
                for (size_t j : adjP)
                {
                    const auto& ob = platforms[j];
                    if (px >= ob.cx - ob.ex - 15.0f && px <= ob.cx + ob.ex + 15.0f && py >= ob.cy - ob.ey - 15.0f && py <= ob.cy + ob.ey + 15.0f)
                        return true;
                }
                return false;
            };

            float cell = 25.0f;
            if (static_cast<int>(std::ceil(spanX / cell)) * static_cast<int>(std::ceil(spanY / cell)) > 16000) cell = 50.0f;
            int cols = std::max(2, static_cast<int>(std::ceil(spanX / cell)));
            int rows = std::max(2, static_cast<int>(std::ceil(spanY / cell)));
            int total = cols * rows;
            grid.assign(static_cast<size_t>(total), 1);

            for (size_t i : locSW)
            {
                const auto& sw = straightWalls[i];
                int x0 = std::max(0, std::min(cols - 1, static_cast<int>(std::floor((sw.minX + 1.0f - pMinX) / cell))));
                int x1 = std::max(0, std::min(cols - 1, static_cast<int>(std::floor((sw.maxX - 1.0f - pMinX) / cell))));
                int y0 = std::max(0, std::min(rows - 1, static_cast<int>(std::floor((sw.minY + 1.0f - pMinY) / cell))));
                int y1 = std::max(0, std::min(rows - 1, static_cast<int>(std::floor((sw.maxY - 1.0f - pMinY) / cell))));
                if (sw.maxX - 1.0f < pMinX || sw.minX + 1.0f > pMaxX || sw.maxY - 1.0f < pMinY || sw.minY + 1.0f > pMaxY) continue;
                for (int iy = y0; iy <= y1; ++iy)
                    for (int ix = x0; ix <= x1; ++ix)
                        grid[static_cast<size_t>(iy * cols + ix)] = 2;
            }

            float stepCm = cell * 0.35f;
            for (size_t i : locSM)
            {
                const auto& s = smoothSegs[i];
                int steps = std::max(1, static_cast<int>(std::ceil(s.w / stepCm)));
                int prevIx = -1, prevIy = -1;
                for (int k = 0; k <= steps; ++k)
                {
                    float t = static_cast<float>(k) / static_cast<float>(steps);
                    float px = s.x1 + (s.x2 - s.x1) * t;
                    float py = s.y1 + (s.y2 - s.y1) * t;
                    int ix = static_cast<int>(std::floor((px - pMinX) / cell));
                    int iy = static_cast<int>(std::floor((py - pMinY) / cell));
                    if (ix >= 0 && ix < cols && iy >= 0 && iy < rows)
                    {
                        grid[static_cast<size_t>(iy * cols + ix)] = 2;
                        if (prevIx >= 0 && prevIy >= 0 && ix != prevIx && iy != prevIy && prevIy < rows)
                            grid[static_cast<size_t>(prevIy * cols + ix)] = 2;
                    }
                    prevIx = ix; prevIy = iy;
                }
            }

            bfsQ.clear();
            auto trySeed = [&](int ix, int iy, float outX, float outY) {
                int idx = iy * cols + ix;
                if (grid[static_cast<size_t>(idx)] == 1 && !isCovered(outX, outY))
                {
                    grid[static_cast<size_t>(idx)] = 3;
                    bfsQ.push_back(idx);
                }
            };
            for (int ix = 0; ix < cols; ++ix)
            {
                float cxCell = pMinX + (ix + 0.5f) * cell;
                trySeed(ix, 0, cxCell, pMinY - cell);
                trySeed(ix, rows - 1, cxCell, pMaxY + cell);
            }
            for (int iy = 0; iy < rows; ++iy)
            {
                float cyCell = pMinY + (iy + 0.5f) * cell;
                trySeed(0, iy, pMinX - cell, cyCell);
                trySeed(cols - 1, iy, pMaxX + cell, cyCell);
            }
            for (size_t qh = 0; qh < bfsQ.size(); ++qh)
            {
                int idx = bfsQ[qh];
                int ix = idx % cols, iy = idx / cols;
                if (ix > 0 && grid[static_cast<size_t>(idx - 1)] == 1) { grid[static_cast<size_t>(idx - 1)] = 3; bfsQ.push_back(idx - 1); }
                if (ix < cols - 1 && grid[static_cast<size_t>(idx + 1)] == 1) { grid[static_cast<size_t>(idx + 1)] = 3; bfsQ.push_back(idx + 1); }
                if (iy > 0 && grid[static_cast<size_t>(idx - cols)] == 1) { grid[static_cast<size_t>(idx - cols)] = 3; bfsQ.push_back(idx - cols); }
                if (iy < rows - 1 && grid[static_cast<size_t>(idx + cols)] == 1) { grid[static_cast<size_t>(idx + cols)] = 3; bfsQ.push_back(idx + cols); }
            }

            int enclosed = 0, ext = 0;
            for (int i = 0; i < total; ++i)
            {
                if (grid[static_cast<size_t>(i)] == 1) enclosed++;
                else if (grid[static_cast<size_t>(i)] == 3) ext++;
            }
            int nonWall = enclosed + ext;
            if (nonWall > 0 && static_cast<float>(enclosed) / static_cast<float>(nonWall) < 0.15f)
            {
                res.openPads.push_back({ b.cx, b.cy, spanX, spanY });
            }
            else if (ext == 0)
            {
                res.floorRects.push_back({ b.cx, b.cy, spanX, spanY });
            }
            else
            {
                for (int iy = 0; iy < rows; ++iy)
                {
                    int ix = 0;
                    while (ix < cols)
                    {
                        if (grid[static_cast<size_t>(iy * cols + ix)] == 1)
                        {
                            int runW = 1;
                            while (ix + runW < cols && grid[static_cast<size_t>(iy * cols + ix + runW)] == 1) runW++;
                            int runH = 1;
                            while (iy + runH < rows)
                            {
                                bool allOne = true;
                                for (int k = 0; k < runW; ++k)
                                {
                                    if (grid[static_cast<size_t>((iy + runH) * cols + ix + k)] != 1) { allOne = false; break; }
                                }
                                if (!allOne) break;
                                runH++;
                            }
                            for (int dy = 0; dy < runH; ++dy)
                                for (int dx = 0; dx < runW; ++dx)
                                    grid[static_cast<size_t>((iy + dy) * cols + ix + dx)] = 4;
                            float rx0 = pMinX + ix * cell;
                            float ry0 = pMinY + iy * cell;
                            float rx1 = std::min(pMaxX, rx0 + runW * cell);
                            float ry1 = std::min(pMaxY, ry0 + runH * cell);
                            res.floorRects.push_back({ (rx0 + rx1) * 0.5f, (ry0 + ry1) * 0.5f, rx1 - rx0, ry1 - ry0 });
                            ix += runW;
                        }
                        else ix++;
                    }
                }
            }
        }
        return res;
    }
} // namespace SMNative
