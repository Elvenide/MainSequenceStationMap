#define NOMINMAX
#include <Windows.h>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <string>
#include <string_view>
#include <thread>
#include <unordered_map>
#include <unordered_set>
#include <vector>

#include "ue4ss_minimal.hpp"
#include "png_writer.hpp"
#include "rasterizer.hpp"
#include "wall_scanner.hpp"

namespace SMNative
{
    // Fast zero-allocation ASCII number reader for Lua -> C++ payloads
    // (LuaMadeSimple::Lua::get_string uses null-terminated lua_tostring, so ASCII payloads
    // avoid any embedded '\0' truncation while parsing 10,000+ floats in <0.2ms).
    struct TextReader
    {
        const char* p = nullptr;
        const char* end = nullptr;

        TextReader(std::string_view sv) : p(sv.data()), end(sv.data() + sv.size()) {}

        inline void SkipSep()
        {
            while (p < end && (*p == ' ' || *p == ',' || *p == ';' || *p == '\n' || *p == '\r' || *p == '\t'))
                ++p;
        }

        bool ReadInt(int32_t& out)
        {
            SkipSep();
            if (p >= end) return false;
            char* next = nullptr;
            long v = std::strtol(p, &next, 10);
            if (next == p) return false;
            p = next;
            out = static_cast<int32_t>(v);
            return true;
        }

        bool ReadUInt(uint32_t& out)
        {
            int32_t v = 0;
            if (!ReadInt(v) || v < 0) return false;
            out = static_cast<uint32_t>(v);
            return true;
        }

        bool ReadFloat(float& out)
        {
            SkipSep();
            if (p >= end) return false;
            char* next = nullptr;
            float v = std::strtof(p, &next);
            if (next == p) return false;
            p = next;
            out = v;
            return true;
        }
    };

    // Binary writer for C++ -> Lua returns (LuaMadeSimple::Lua::set_string(ptr, len) uses lua_pushlstring!)
    struct BinWriter
    {
        std::string buf;

        template <typename T>
        void Write(const T& v)
        {
            const char* p = reinterpret_cast<const char*>(&v);
            buf.append(p, sizeof(T));
        }
    };

    struct AsyncJob
    {
        std::atomic<int> state{ 0 }; // 0 = pending, 1 = done, 2 = error
        double elapsedMs = 0.0;
        std::string errorMsg;
    };

    static std::mutex g_jobMutex;
    static std::unordered_map<int64_t, std::shared_ptr<AsyncJob>> g_jobs;
    static std::atomic<int64_t> g_nextJobId{ 1 };

    static int64_t RegisterJob(std::shared_ptr<AsyncJob>& outJob)
    {
        int64_t id = g_nextJobId.fetch_add(1);
        outJob = std::make_shared<AsyncJob>();
        std::lock_guard<std::mutex> lk(g_jobMutex);
        // Only prune very old jobs (>1024 behind) so active/unpolled tiles are NEVER dropped!
        if (g_jobs.size() > 1024)
        {
            for (auto it = g_jobs.begin(); it != g_jobs.end();)
            {
                if (it->second->state.load() != 0 && it->first < id - 512)
                    it = g_jobs.erase(it);
                else
                    ++it;
            }
        }
        g_jobs[id] = outJob;
        return id;
    }

    // -------------------------------------------------------------------------
    // Lua-Callable Native Functions
    // NOTE: LuaMadeSimple::Lua::get_* removes the read item from the Lua stack!
    // Always pop arguments sequentially from stack index 1.
    // -------------------------------------------------------------------------

    static int Lua_Version(const RC::LuaMadeSimple::Lua& lua)
    {
        static const char* VER = "0.1.0-cpp";
        lua.set_string(VER, std::strlen(VER));
        return 1;
    }

    // SMNative_ReadWallColliders(dataPtr, count, elemSize, minOff, maxOff, idOff, inverted, excludeCsv)
    static int Lua_ReadWallColliders(const RC::LuaMadeSimple::Lua& lua)
    {
        if (lua.get_stack_size() < 7)
        {
            lua.set_nil();
            return 1;
        }
        uintptr_t dataPtr = static_cast<uintptr_t>(lua.get_integer(1));
        int32_t count     = static_cast<int32_t>(lua.get_integer(1));
        int32_t elemSize  = static_cast<int32_t>(lua.get_integer(1));
        int32_t minOff    = static_cast<int32_t>(lua.get_integer(1));
        int32_t maxOff    = static_cast<int32_t>(lua.get_integer(1));
        int32_t idOff     = static_cast<int32_t>(lua.get_integer(1));
        bool inverted     = lua.get_bool(1);

        std::unordered_set<int32_t> excludeIds;
        if (lua.get_stack_size() >= 1 && lua.is_string(1))
        {
            std::string exStr(lua.get_string(1));
            TextReader rd(exStr);
            int32_t idVal = 0;
            while (rd.ReadInt(idVal)) excludeIds.insert(idVal);
        }

        std::vector<WallBox> walls;
        if (!ReadRawCollidersSEH(dataPtr, count, elemSize, minOff, maxOff, idOff, inverted, excludeIds, walls))
        {
            lua.set_nil();
            return 1;
        }

        MergeWallList(walls);

        BinWriter wr;
        wr.buf.reserve(4 + walls.size() * 24);
        uint32_t n = static_cast<uint32_t>(walls.size());
        wr.Write(n);
        for (const auto& w : walls)
        {
            wr.Write(w.minX);
            wr.Write(w.maxX);
            wr.Write(w.minY);
            wr.Write(w.maxY);
            wr.Write(w.minZ);
            wr.Write(w.maxZ);
        }
        lua.set_string(wr.buf.data(), wr.buf.size());
        return 1;
    }

    // SMNative_BuildFloorGeometry(platsCsv, wallsCsv)
    static int Lua_BuildFloorGeometry(const RC::LuaMadeSimple::Lua& lua)
    {
        if (lua.get_stack_size() < 2 || !lua.is_string(1) || !lua.is_string(2))
        {
            lua.set_nil();
            return 1;
        }

        std::string pStr(lua.get_string(1));
        std::string wStr(lua.get_string(1));

        std::vector<PlatformRect> plats;
        {
            TextReader rd(pStr);
            uint32_t pCount = 0;
            if (rd.ReadUInt(pCount) && pCount < 100000)
            {
                plats.reserve(pCount);
                for (uint32_t i = 0; i < pCount; ++i)
                {
                    PlatformRect pr{};
                    if (!rd.ReadFloat(pr.cx) || !rd.ReadFloat(pr.cy) || !rd.ReadFloat(pr.ex) || !rd.ReadFloat(pr.ey))
                        break;
                    plats.push_back(pr);
                }
            }
        }

        std::vector<WallBox> walls;
        {
            TextReader rd(wStr);
            uint32_t wCount = 0;
            if (rd.ReadUInt(wCount) && wCount < 200000)
            {
                walls.reserve(wCount);
                for (uint32_t i = 0; i < wCount; ++i)
                {
                    WallBox w{};
                    if (!rd.ReadFloat(w.minX) || !rd.ReadFloat(w.maxX) || !rd.ReadFloat(w.minY) || !rd.ReadFloat(w.maxY) || !rd.ReadFloat(w.minZ) || !rd.ReadFloat(w.maxZ))
                        break;
                    w.cx = (w.minX + w.maxX) * 0.5f;
                    w.cy = (w.minY + w.maxY) * 0.5f;
                    w.ex = (w.maxX - w.minX) * 0.5f;
                    w.ey = (w.maxY - w.minY) * 0.5f;
                    walls.push_back(w);
                }
            }
        }

        FloorGeomResult res = BuildFloorGeometryNative(plats, walls);

        BinWriter wr;
        wr.buf.reserve(12 + res.floorRects.size() * 16 + res.openPads.size() * 16 + res.walls.size() * 20);
        uint32_t nF = static_cast<uint32_t>(res.floorRects.size());
        wr.Write(nF);
        for (const auto& r : res.floorRects)
        {
            wr.Write(r.cx); wr.Write(r.cy); wr.Write(r.w); wr.Write(r.h);
        }
        uint32_t nP = static_cast<uint32_t>(res.openPads.size());
        wr.Write(nP);
        for (const auto& p : res.openPads)
        {
            wr.Write(p.cx); wr.Write(p.cy); wr.Write(p.w); wr.Write(p.h);
        }
        uint32_t nW = static_cast<uint32_t>(res.walls.size());
        wr.Write(nW);
        for (const auto& w : res.walls)
        {
            wr.Write(w.cx); wr.Write(w.cy); wr.Write(w.w); wr.Write(w.h); wr.Write(w.angleDeg);
        }

        lua.set_string(wr.buf.data(), wr.buf.size());
        return 1;
    }

    // SMNative_StartRenderFloor(outPngPath, widthPx, heightPx, minX, minY, pxPerCm, payloadCsv)
    static int Lua_StartRenderFloor(const RC::LuaMadeSimple::Lua& lua)
    {
        if (lua.get_stack_size() < 7 || !lua.is_string(1) || !lua.is_string(7))
        {
            lua.set_integer(0);
            return 1;
        }
        std::string outPath(lua.get_string(1));
        int widthPx   = static_cast<int>(lua.get_integer(1));
        int heightPx  = static_cast<int>(lua.get_integer(1));
        float minX    = static_cast<float>(lua.get_number(1));
        float minY    = static_cast<float>(lua.get_number(1));
        float pxPerCm = static_cast<float>(lua.get_number(1));
        std::string payload(lua.get_string(1));

        if (widthPx <= 0 || heightPx <= 0 || widthPx > 8192 || heightPx > 8192 || pxPerCm <= 0.0f)
        {
            lua.set_integer(0);
            return 1;
        }

        std::shared_ptr<AsyncJob> job;
        int64_t jobId = RegisterJob(job);

        std::thread([job, outPath = std::move(outPath), widthPx, heightPx, minX, minY, pxPerCm, payload = std::move(payload)]() {
            auto t0 = std::chrono::steady_clock::now();
            try
            {
                Canvas2D cv(widthPx, heightPx);
                TextReader rd(payload);

                auto toPxX = [&](float wx) { return (wx - minX) * pxPerCm; };
                auto toPxY = [&](float wy) { return (wy - minY) * pxPerCm; };

                float gridOriginX = 0.0f, gridOriginY = 0.0f, cellCm = 100.0f;
                int32_t drawGrid = 0;
                rd.ReadFloat(gridOriginX);
                rd.ReadFloat(gridOriginY);
                rd.ReadFloat(cellCm);
                rd.ReadInt(drawGrid);

                const ColorRGBA colModFill = MakeColor(0.030f, 0.042f, 0.058f, 0.96f);
                const ColorRGBA colModBdr  = MakeColor(0.760f, 0.840f, 0.940f, 0.98f);
                const ColorRGBA colWallBdr = MakeColor(0.880f, 0.930f, 0.985f, 1.00f);
                const ColorRGBA colWallFil = MakeColor(0.013f, 0.017f, 0.023f, 1.00f);
                const ColorRGBA colGridMin = MakeColor(0.260f, 0.330f, 0.420f, 0.14f);
                const ColorRGBA colGridMaj = MakeColor(0.380f, 0.480f, 0.610f, 0.44f);

                // 1. Floor backgrounds
                uint32_t nFR = 0;
                if (rd.ReadUInt(nFR))
                {
                    for (uint32_t i = 0; i < nFR; ++i)
                    {
                        float cx, cy, w, h;
                        if (!rd.ReadFloat(cx) || !rd.ReadFloat(cy) || !rd.ReadFloat(w) || !rd.ReadFloat(h)) break;
                        cv.FillRectAA(toPxX(cx), toPxY(cy), w * pxPerCm + 1.0f, h * pxPerCm + 1.0f, colModFill);
                    }
                }

                // 2. Open pads
                uint32_t nOP = 0;
                if (rd.ReadUInt(nOP))
                {
                    for (uint32_t i = 0; i < nOP; ++i)
                    {
                        float cx, cy, w, h;
                        if (!rd.ReadFloat(cx) || !rd.ReadFloat(cy) || !rd.ReadFloat(w) || !rd.ReadFloat(h)) break;
                        float pxW = w * pxPerCm, pxH = h * pxPerCm;
                        cv.FillRectAA(toPxX(cx), toPxY(cy), pxW, pxH, colModFill);
                        cv.DrawRectOutline(toPxX(cx), toPxY(cy), pxW, pxH, std::max(3.0f, 5.5f * (pxPerCm / 0.48f)), colModBdr);
                    }
                }

                // 3. Soft minor (1-cell) + crisp major (4-cell) grid lines to avoid zoomed-out moire aliasing
                if (drawGrid && cellCm > 1.0f)
                {
                    float maxX = minX + static_cast<float>(widthPx) / pxPerCm;
                    float maxY = minY + static_cast<float>(heightPx) / pxPerCm;
                    int c0 = static_cast<int>(std::floor((minX - gridOriginX) / cellCm));
                    int c1 = static_cast<int>(std::ceil((maxX - gridOriginX) / cellCm));
                    int r0 = static_cast<int>(std::floor((minY - gridOriginY) / cellCm));
                    int r1 = static_cast<int>(std::ceil((maxY - gridOriginY) / cellCm));
                    float cellPx = cellCm * pxPerCm;
                    int step = (cellPx >= 4.0f) ? 1 : 4;
                    float minTh = (cellPx >= 36.0f) ? 2.0f : 1.5f;
                    float majTh = (cellPx >= 36.0f) ? 3.5f : 2.5f;
                    for (int c = c0; c <= c1; ++c)
                    {
                        if ((c % step) != 0) continue;
                        bool maj = ((c % 4) == 0);
                        float x = toPxX(gridOriginX + static_cast<float>(c) * cellCm);
                        cv.FillRectAA(x, static_cast<float>(heightPx) * 0.5f, maj ? majTh : minTh, static_cast<float>(heightPx), maj ? colGridMaj : colGridMin);
                    }
                    for (int r = r0; r <= r1; ++r)
                    {
                        if ((r % step) != 0) continue;
                        bool maj = ((r % 4) == 0);
                        float y = toPxY(gridOriginY + static_cast<float>(r) * cellCm);
                        cv.FillRectAA(static_cast<float>(widthPx) * 0.5f, y, static_cast<float>(widthPx), maj ? majTh : minTh, maj ? colGridMaj : colGridMin);
                    }
                }

                // 4. Walls (two-pass: bright white border first, then dark fill so joints fuse seamlessly!)
                struct WRec { float cx, cy, w, h, ang; };
                std::vector<WRec> walls;
                uint32_t nW = 0;
                if (rd.ReadUInt(nW))
                {
                    walls.reserve(nW);
                    for (uint32_t i = 0; i < nW; ++i)
                    {
                        WRec wr{};
                        if (!rd.ReadFloat(wr.cx) || !rd.ReadFloat(wr.cy) || !rd.ReadFloat(wr.w) || !rd.ReadFloat(wr.h) || !rd.ReadFloat(wr.ang)) break;
                        walls.push_back(wr);
                    }
                }
                const float bdrPad = std::max(4.5f, 11.0f * (pxPerCm / 0.48f));
                for (const auto& w : walls)
                {
                    bool rot = std::fabs(w.ang) > 0.05f;
                    float ww = std::max(3.0f, w.w * pxPerCm) + (rot ? bdrPad * 0.85f : bdrPad);
                    float wh = std::max(3.0f, w.h * pxPerCm) + bdrPad;
                    cv.FillRotatedRect(toPxX(w.cx), toPxY(w.cy), ww, wh, w.ang, colWallBdr);
                }
                for (const auto& w : walls)
                {
                    bool rot = std::fabs(w.ang) > 0.05f;
                    float ww = std::max(2.0f, w.w * pxPerCm) + (rot ? bdrPad * 0.70f : 0.6f);
                    float wh = std::max(2.0f, w.h * pxPerCm) + 0.6f;
                    cv.FillRotatedRect(toPxX(w.cx), toPxY(w.cy), ww, wh, w.ang, colWallFil);
                }

                bool ok = FastPngWriter::WriteRGBA(outPath, widthPx, heightPx, cv.pixels.data());
                auto t1 = std::chrono::steady_clock::now();
                job->elapsedMs = std::chrono::duration<double, std::milli>(t1 - t0).count();
                if (ok) job->state.store(1);
                else { job->errorMsg = "WriteRGBA failed"; job->state.store(2); }
            }
            catch (const std::exception& e)
            {
                job->errorMsg = e.what();
                job->state.store(2);
            }
            catch (...)
            {
                job->errorMsg = "unknown exception";
                job->state.store(2);
            }
        }).detach();

        lua.set_integer(jobId);
        return 1;
    }

    // SMNative_StartRenderOverlay(outPngPath, widthPx, heightPx, minX, minY, pxPerCm, payloadCsv)
    static int Lua_StartRenderOverlay(const RC::LuaMadeSimple::Lua& lua)
    {
        if (lua.get_stack_size() < 7 || !lua.is_string(1) || !lua.is_string(7))
        {
            lua.set_integer(0);
            return 1;
        }
        std::string outPath(lua.get_string(1));
        int widthPx   = static_cast<int>(lua.get_integer(1));
        int heightPx  = static_cast<int>(lua.get_integer(1));
        float minX    = static_cast<float>(lua.get_number(1));
        float minY    = static_cast<float>(lua.get_number(1));
        float pxPerCm = static_cast<float>(lua.get_number(1));
        std::string payload(lua.get_string(1));

        if (widthPx <= 0 || heightPx <= 0 || widthPx > 8192 || heightPx > 8192 || pxPerCm <= 0.0f)
        {
            lua.set_integer(0);
            return 1;
        }

        std::shared_ptr<AsyncJob> job;
        int64_t jobId = RegisterJob(job);

        std::thread([job, outPath = std::move(outPath), widthPx, heightPx, minX, minY, pxPerCm, payload = std::move(payload)]() {
            auto t0 = std::chrono::steady_clock::now();
            try
            {
                Canvas2D cv(widthPx, heightPx);
                TextReader rd(payload);

                auto toPxX = [&](float wx) { return (wx - minX) * pxPerCm; };
                auto toPxY = [&](float wy) { return (wy - minY) * pxPerCm; };

                const ColorRGBA delFill  = MakeColor(0.88f, 0.10f, 0.10f, 0.48f);
                const ColorRGBA delBdr   = MakeColor(1.00f, 0.22f, 0.22f, 0.96f);
                const ColorRGBA delX     = MakeColor(1.00f, 0.18f, 0.18f, 0.98f);
                const ColorRGBA ghFill   = MakeColor(0.32f, 0.86f, 0.95f, 0.52f);
                const ColorRGBA ghBdr    = MakeColor(0.35f, 0.94f, 0.65f, 0.95f);
                const ColorRGBA repFill  = MakeColor(0.12f, 0.48f, 0.98f, 0.56f);
                const ColorRGBA repBdr   = MakeColor(0.28f, 0.76f, 1.00f, 0.98f);
                const ColorRGBA selFill  = MakeColor(0.98f, 0.65f, 0.10f, 0.42f);
                const ColorRGBA selBdr   = MakeColor(1.00f, 0.78f, 0.20f, 0.95f);

                // 1. Delete marks
                uint32_t nD = 0;
                if (rd.ReadUInt(nD))
                {
                    for (uint32_t i = 0; i < nD; ++i)
                    {
                        float cx, cy, w, h;
                        if (!rd.ReadFloat(cx) || !rd.ReadFloat(cy) || !rd.ReadFloat(w) || !rd.ReadFloat(h)) break;
                        float px = toPxX(cx), py = toPxY(cy);
                        float pw = std::max(4.0f, w * pxPerCm), ph = std::max(4.0f, h * pxPerCm);
                        cv.FillRectAA(px, py, pw, ph, delFill);
                        cv.DrawRectOutline(px, py, pw, ph, std::max(1.2f, 2.0f * (pxPerCm / 0.48f)), delBdr);
                        cv.DrawXMark(px, py, pw, ph, delX);
                    }
                }

                // 2. Stamped ghosts
                uint32_t nG = 0;
                if (rd.ReadUInt(nG))
                {
                    for (uint32_t i = 0; i < nG; ++i)
                    {
                        float cx, cy, w, h, yaw;
                        int32_t flags = 0;
                        if (!rd.ReadFloat(cx) || !rd.ReadFloat(cy) || !rd.ReadFloat(w) || !rd.ReadFloat(h) || !rd.ReadFloat(yaw) || !rd.ReadInt(flags)) break;
                        bool isRep = (flags & 1) != 0;
                        bool isConv = (flags & 2) != 0;
                        float px = toPxX(cx), py = toPxY(cy);
                        float pw = std::max(4.0f, w * pxPerCm), ph = std::max(4.0f, h * pxPerCm);
                        cv.FillRectAA(px, py, pw, ph, isRep ? repFill : ghFill);
                        cv.DrawRectOutline(px, py, pw, ph, std::max(1.2f, 2.0f * (pxPerCm / 0.48f)), isRep ? repBdr : ghBdr);
                        if (isConv)
                        {
                            float arm = std::max(3.0f, std::min(pw, ph) * 0.30f);
                            cv.DrawChevron(px, py, arm, std::max(1.2f, arm * 0.22f), yaw, isRep ? repBdr : ghBdr);
                        }
                    }
                }

                // 3. Underground ghost links
                uint32_t nGL = 0;
                if (rd.ReadUInt(nGL))
                {
                    for (uint32_t i = 0; i < nGL; ++i)
                    {
                        float x1, y1, x2, y2;
                        int32_t isRep = 0;
                        if (!rd.ReadFloat(x1) || !rd.ReadFloat(y1) || !rd.ReadFloat(x2) || !rd.ReadFloat(y2) || !rd.ReadInt(isRep)) break;
                        ColorRGBA lc = isRep ? repBdr : ghBdr;
                        float px1 = toPxX(x1), py1 = toPxY(y1), px2 = toPxX(x2), py2 = toPxY(y2);
                        cv.DrawDashedLine(px1, py1, px2, py2, lc, 2.0f, 8.0f, 5.0f);
                        float ang = std::atan2(py2 - py1, px2 - px1) * 57.295779513f;
                        cv.DrawChevron((px1 + px2) * 0.5f, (py1 + py2) * 0.5f, 7.0f, 1.8f, ang, lc);
                    }
                }

                // 4. Selection highlights
                uint32_t nS = 0;
                if (rd.ReadUInt(nS))
                {
                    for (uint32_t i = 0; i < nS; ++i)
                    {
                        float cx, cy, w, h;
                        if (!rd.ReadFloat(cx) || !rd.ReadFloat(cy) || !rd.ReadFloat(w) || !rd.ReadFloat(h)) break;
                        float px = toPxX(cx), py = toPxY(cy);
                        float pw = std::max(4.0f, w * pxPerCm), ph = std::max(4.0f, h * pxPerCm);
                        cv.FillRectAA(px, py, pw, ph, selFill);
                        cv.DrawRectOutline(px, py, pw, ph, std::max(1.2f, 2.0f * (pxPerCm / 0.48f)), selBdr);
                    }
                }

                bool ok = FastPngWriter::WriteRGBA(outPath, widthPx, heightPx, cv.pixels.data());
                auto t1 = std::chrono::steady_clock::now();
                job->elapsedMs = std::chrono::duration<double, std::milli>(t1 - t0).count();
                if (ok) job->state.store(1);
                else { job->errorMsg = "WriteRGBA failed"; job->state.store(2); }
            }
            catch (const std::exception& e)
            {
                job->errorMsg = e.what();
                job->state.store(2);
            }
            catch (...)
            {
                job->errorMsg = "unknown exception";
                job->state.store(2);
            }
        }).detach();

        lua.set_integer(jobId);
        return 1;
    }

    // SMNative_StartRenderBelts(outPngPath, widthPx, heightPx, minX, minY, pxPerCm, payloadCsv)
    // Off-thread rasterizer for ALL conveyor belts (+ chevrons), underground links, and item ports!
    static int Lua_StartRenderBelts(const RC::LuaMadeSimple::Lua& lua)
    {
        if (lua.get_stack_size() < 7 || !lua.is_string(1) || !lua.is_string(7))
        {
            lua.set_integer(0);
            return 1;
        }
        std::string outPath(lua.get_string(1));
        int widthPx   = static_cast<int>(lua.get_integer(1));
        int heightPx  = static_cast<int>(lua.get_integer(1));
        float minX    = static_cast<float>(lua.get_number(1));
        float minY    = static_cast<float>(lua.get_number(1));
        float pxPerCm = static_cast<float>(lua.get_number(1));
        std::string payload(lua.get_string(1));

        if (widthPx <= 0 || heightPx <= 0 || widthPx > 4096 || heightPx > 4096 || pxPerCm <= 0.0f)
        {
            lua.set_integer(0);
            return 1;
        }

        std::shared_ptr<AsyncJob> job;
        int64_t jobId = RegisterJob(job);

        std::thread([job, outPath = std::move(outPath), widthPx, heightPx, minX, minY, pxPerCm, payload = std::move(payload)]() {
            auto t0 = std::chrono::steady_clock::now();
            try
            {
                Canvas2D cv(widthPx, heightPx);
                TextReader rd(payload);

                auto toPxX = [&](float wx) { return (wx - minX) * pxPerCm; };
                auto toPxY = [&](float wy) { return (wy - minY) * pxPerCm; };

                const ColorRGBA railCol    = MakeColor(0.05f, 0.06f, 0.08f, 0.98f);
                const ColorRGBA colPortOut = MakeColor(0.000f, 0.000f, 0.000f, 0.98f);
                const ColorRGBA colPortRim = MakeColor(0.460f, 0.550f, 0.660f, 0.94f);
                const ColorRGBA colPortIn  = MakeColor(0.110f, 0.145f, 0.200f, 0.96f);

                auto getTierArrow = [](int32_t tier) -> ColorRGBA {
                    if (tier == 2) return MakeColor(0.18f, 0.78f, 1.00f, 0.98f);
                    if (tier >= 3) return MakeColor(0.78f, 0.36f, 1.00f, 0.98f);
                    return MakeColor(1.00f, 0.84f, 0.14f, 0.98f);
                };

                // 1. Conveyor belts
                uint32_t nB = 0;
                if (rd.ReadUInt(nB))
                {
                    for (uint32_t i = 0; i < nB; ++i)
                    {
                        float cx, cy, w, h, yaw;
                        int32_t tier = 1;
                        if (!rd.ReadFloat(cx) || !rd.ReadFloat(cy) || !rd.ReadFloat(w) || !rd.ReadFloat(h) || !rd.ReadFloat(yaw) || !rd.ReadInt(tier)) break;
                        float dark = (tier == 1) ? 1.0f : ((tier == 2) ? 0.78f : 0.62f);
                        ColorRGBA bedCol = MakeColor(0.22f * dark, 0.24f * dark, 0.27f * dark, 0.96f);
                        ColorRGBA arrCol = getTierArrow(tier);
                        float pxW = std::max(3.0f, w * pxPerCm);
                        float pxH = std::max(3.0f, h * pxPerCm);
                        float mx = toPxX(cx), my = toPxY(cy);
                        cv.FillRectAA(mx, my, pxW, pxH, railCol);
                        int norm = (static_cast<int>(std::floor(yaw / 90.0f + 0.5f)) % 4 + 4) % 4;
                        bool isVert = (norm == 1 || norm == 3);
                        float rTh = std::max(1.0f, std::min(pxW, pxH) * 0.14f);
                        cv.FillRectAA(mx, my, isVert ? std::max(2.0f, pxW - rTh * 2.0f) : pxW, isVert ? pxH : std::max(2.0f, pxH - rTh * 2.0f), bedCol);
                        float armLen = std::max(3.0f, std::min(pxW, pxH) * 0.34f);
                        cv.DrawChevron(mx, my, armLen, std::max(1.2f, armLen * 0.22f), yaw, arrCol);
                    }
                }

                // 2. Underground links
                uint32_t nL = 0;
                if (rd.ReadUInt(nL))
                {
                    for (uint32_t i = 0; i < nL; ++i)
                    {
                        float x1, y1, x2, y2;
                        int32_t tier = 1;
                        if (!rd.ReadFloat(x1) || !rd.ReadFloat(y1) || !rd.ReadFloat(x2) || !rd.ReadFloat(y2) || !rd.ReadInt(tier)) break;
                        ColorRGBA ac = getTierArrow(tier);
                        float px1 = toPxX(x1), py1 = toPxY(y1), px2 = toPxX(x2), py2 = toPxY(y2);
                        cv.DrawDashedLine(px1, py1, px2, py2, ac, std::max(1.5f, 2.2f * (pxPerCm / 0.48f)), 7.0f, 4.5f);
                        float ang = std::atan2(py2 - py1, px2 - px1) * 57.295779513f;
                        cv.DrawChevron((px1 + px2) * 0.5f, (py1 + py2) * 0.5f, std::max(4.5f, 8.5f * (pxPerCm / 0.48f)), 1.8f, ang, ac);
                    }
                }

                // 3. Item ports
                uint32_t nPt = 0;
                if (rd.ReadUInt(nPt))
                {
                    float portPx = std::max(5.0f, 100.0f * pxPerCm * 0.54f);
                    float rimPx  = std::max(3.0f, portPx * 0.84f);
                    float inPx   = std::max(1.8f, portPx * 0.64f);
                    for (uint32_t i = 0; i < nPt; ++i)
                    {
                        float x, y;
                        if (!rd.ReadFloat(x) || !rd.ReadFloat(y)) break;
                        float px = toPxX(x), py = toPxY(y);
                        cv.FillRectAA(px, py, portPx, portPx, colPortOut);
                        cv.FillRectAA(px, py, rimPx, rimPx, colPortRim);
                        cv.FillRectAA(px, py, inPx, inPx, colPortIn);
                    }
                }

                bool ok = FastPngWriter::WriteRGBA(outPath, widthPx, heightPx, cv.pixels.data());
                auto t1 = std::chrono::steady_clock::now();
                job->elapsedMs = std::chrono::duration<double, std::milli>(t1 - t0).count();
                if (ok) job->state.store(1);
                else { job->errorMsg = "WriteRGBA failed"; job->state.store(2); }
            }
            catch (const std::exception& e)
            {
                job->errorMsg = e.what();
                job->state.store(2);
            }
            catch (...)
            {
                job->errorMsg = "unknown exception";
                job->state.store(2);
            }
        }).detach();

        lua.set_integer(jobId);
        return 1;
    }

    // SMNative_PollJob(jobId) -> "pending" | "done:<ms>" | "error:<msg>"
    static int Lua_PollJob(const RC::LuaMadeSimple::Lua& lua)
    {
        if (lua.get_stack_size() < 1)
        {
            static const char* ERR = "error:missing_id";
            lua.set_string(ERR, std::strlen(ERR));
            return 1;
        }
        int64_t id = lua.get_integer(1);
        std::shared_ptr<AsyncJob> job;
        {
            std::lock_guard<std::mutex> lk(g_jobMutex);
            auto it = g_jobs.find(id);
            if (it != g_jobs.end()) job = it->second;
        }
        if (!job)
        {
            static const char* NF = "error:not_found";
            lua.set_string(NF, std::strlen(NF));
            return 1;
        }
        int st = job->state.load();
        if (st == 0)
        {
            static const char* PEND = "pending";
            lua.set_string(PEND, std::strlen(PEND));
        }
        else if (st == 1)
        {
            char buf[64];
            int n = std::snprintf(buf, sizeof(buf), "done:%.2f", job->elapsedMs);
            lua.set_string(buf, static_cast<size_t>(n > 0 ? n : 0));
            std::lock_guard<std::mutex> lk(g_jobMutex);
            g_jobs.erase(id);
        }
        else
        {
            std::string s = "error:" + job->errorMsg;
            lua.set_string(s.data(), s.size());
            std::lock_guard<std::mutex> lk(g_jobMutex);
            g_jobs.erase(id);
        }
        return 1;
    }

    static void RegisterAllFunctions(const RC::LuaMadeSimple::Lua& lua)
    {
        RC::LuaMadeSimple::Lua::LuaFunction fVer = &Lua_Version;
        RC::LuaMadeSimple::Lua::LuaFunction fWall = &Lua_ReadWallColliders;
        RC::LuaMadeSimple::Lua::LuaFunction fGeom = &Lua_BuildFloorGeometry;
        RC::LuaMadeSimple::Lua::LuaFunction fFloor = &Lua_StartRenderFloor;
        RC::LuaMadeSimple::Lua::LuaFunction fBelts = &Lua_StartRenderBelts;
        RC::LuaMadeSimple::Lua::LuaFunction fOvl = &Lua_StartRenderOverlay;
        RC::LuaMadeSimple::Lua::LuaFunction fPoll = &Lua_PollJob;

        lua.register_function("SMNative_Version", fVer);
        lua.register_function("SMNative_ReadWallColliders", fWall);
        lua.register_function("SMNative_BuildFloorGeometry", fGeom);
        lua.register_function("SMNative_StartRenderFloor", fFloor);
        lua.register_function("SMNative_StartRenderBelts", fBelts);
        lua.register_function("SMNative_StartRenderOverlay", fOvl);
        lua.register_function("SMNative_PollJob", fPoll);
    }
} // namespace SMNative

static void OnLuaStartSelf(RC::CppUserModBase*,
                           RC::LuaMadeSimple::Lua& lua,
                           RC::LuaMadeSimple::Lua& main_lua,
                           RC::LuaMadeSimple::Lua& async_lua,
                           RC::LuaMadeSimple::Lua* hook_lua)
{
    SMNative::RegisterAllFunctions(lua);
    SMNative::RegisterAllFunctions(main_lua);
    SMNative::RegisterAllFunctions(async_lua);
    if (hook_lua)
    {
        SMNative::RegisterAllFunctions(*hook_lua);
    }
}

// Allocate RC::CppUserModBase directly (no subclassing!) so UE4SS.dll's own
// constructor installs UE4SS.dll's real 14-slot vtable into the object.
SM_MOD_EXPORT RC::CppUserModBase* start_mod()
{
    auto* mod = new RC::CppUserModBase();
    mod->ModName = L"ElvenidesStationMap";
    mod->ModVersion = L"0.1.0";
    mod->ModDescription = L"Native C++ scanner & off-thread rasterizer for Elvenide's Station Map";
    mod->ModAuthors = L"Elvenide";
    mod->ModIntendedSDKVersion = L"2.6";
    mod->attach_on_lua_start(&OnLuaStartSelf);
    return mod;
}

SM_MOD_EXPORT void uninstall_mod(RC::CppUserModBase* mod)
{
    delete mod;
}
