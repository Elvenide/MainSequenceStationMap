-- Elvenide's Station Map - Native C++ Bridge (with 100% graceful pure-Lua fallback)
-- Connects Lua to dlls/main.dll (SMNative_* functions) when loaded by UE4SS.

local Core = require("core")

local Native = {}

local cachedAvail = nil
local cachedKrl = nil
local cachedTempDir = nil
local nextFileSeq = 0

function Native.IsAvailable()
    if cachedAvail ~= nil then return cachedAvail end
    cachedAvail = (type(SMNative_Version) == "function")
    if cachedAvail then
        local ok, ver = pcall(SMNative_Version)
        Core.Log("[StationMapNative] C++ acceleration ACTIVE (" .. tostring(ok and ver or "?") .. ")")
    end
    return cachedAvail
end

local function GetKRL()
    if not Core.IsValidObj(cachedKrl) then
        cachedKrl = StaticFindObject("/Script/Engine.Default__KismetRenderingLibrary")
    end
    return cachedKrl
end

function Native.GetTempDir()
    if cachedTempDir then return cachedTempDir end
    local tmp = os.getenv("TEMP") or os.getenv("TMP") or "."
    cachedTempDir = tmp:gsub("/", "\\")
    return cachedTempDir
end

function Native.MakeTempPngPath(tag)
    nextFileSeq = (nextFileSeq % 4) + 1
    return string.format("%s\\elvenide_smap_%s_%d.png", Native.GetTempDir(), tostring(tag or "layer"), nextFileSeq)
end

-- Loads an RGBA PNG written by the C++ worker thread into a UE UTexture2D in 1 native call (~2-4ms).
function Native.ImportPngTexture(worldCtx, filePath)
    local krl = GetKRL()
    if not (Core.IsValidObj(krl) and Core.IsValidObj(worldCtx) and krl.ImportFileAsTexture2D) then
        return nil
    end
    local ok, tex = pcall(function()
        return krl:ImportFileAsTexture2D(worldCtx, filePath)
    end)
    if ok and Core.IsValidObj(tex) then
        return tex
    end
    return nil
end

-- Native C++ Floor Geometry (smooth diagonal/curved walls + 25cm local per-platform flood-fill + greedy meshing)
-- Runs in <0.5ms (35-250x faster than Lua!). Returns { floorRects, openPads, walls } or nil on fallback.
function Native.BuildFloorGeometry(floor)
    if not Native.IsAvailable() or type(SMNative_BuildFloorGeometry) ~= "function" then return nil end
    if not floor then return nil end

    local plats = floor.platforms or {}
    local walls = floor.walls or {}

    local pParts = { tostring(#plats) }
    for i = 1, #plats do
        local b = plats[i].bounds
        pParts[#pParts + 1] = string.format("%.2f,%.2f,%.2f,%.2f", b.cx or 0.0, b.cy or 0.0, b.ex or 600.0, b.ey or 600.0)
    end
    local pBlob = table.concat(pParts, ";")

    local wParts = { tostring(#walls) }
    for i = 1, #walls do
        local w = walls[i]
        wParts[#wParts + 1] = string.format("%.2f,%.2f,%.2f,%.2f,%.2f,%.2f", w.minX or 0.0, w.maxX or 0.0, w.minY or 0.0, w.maxY or 0.0, w.minZ or 0.0, w.maxZ or 0.0)
    end
    local wBlob = table.concat(wParts, ";")

    local t0 = os.clock()
    local ok, resBlob = pcall(SMNative_BuildFloorGeometry, pBlob, wBlob)
    if not ok or type(resBlob) ~= "string" or #resBlob < 12 then
        return nil
    end

    local pos = 1
    local nF
    nF, pos = string.unpack("<I4", resBlob, pos)
    local floorRects = {}
    for i = 1, nF do
        local cx, cy, w, h
        cx, cy, w, h, pos = string.unpack("<ffff", resBlob, pos)
        floorRects[i] = { cx = cx, cy = cy, w = w, h = h }
    end

    local nP
    nP, pos = string.unpack("<I4", resBlob, pos)
    local openPads = {}
    for i = 1, nP do
        local cx, cy, w, h
        cx, cy, w, h, pos = string.unpack("<ffff", resBlob, pos)
        openPads[i] = { cx = cx, cy = cy, w = w, h = h }
    end

    local nW
    nW, pos = string.unpack("<I4", resBlob, pos)
    local smoothWalls = {}
    for i = 1, nW do
        local cx, cy, w, h, ang
        cx, cy, w, h, ang, pos = string.unpack("<fffff", resBlob, pos)
        smoothWalls[i] = { cx = cx, cy = cy, w = w, h = h, angleDeg = ang }
    end

    Core.Log(string.format("[StationMapNative] BuildFloorGeometry C++ took=%.2fms rects=%d pads=%d walls=%d",
        (os.clock() - t0) * 1000.0, nF, nP, nW))

    return {
        floorRects = floorRects,
        openPads = openPads,
        walls = smoothWalls,
    }
end

-- Spawns off-thread C++ rasterizer for the ENTIRE overlay layer (deletes + stamped ghosts + links + selection highlights).
-- Calls onComplete(tex, minX, minY, spanW, spanH, cppMs, importMs) when ready; 0 UMG widgets created!
function Native.RenderOverlayAsync(worldCtx, deletes, ghosts, selected, cellCm, isCancelled, onComplete)
    if not Native.IsAvailable() or type(SMNative_StartRenderOverlay) ~= "function" then return false end

    local minX, maxX = math.huge, -math.huge
    local minY, maxY = math.huge, -math.huge
    local function expand(cx, cy, hw, hh)
        if cx - hw < minX then minX = cx - hw end
        if cx + hw > maxX then maxX = cx + hw end
        if cy - hh < minY then minY = cy - hh end
        if cy + hh > maxY then maxY = cy + hh end
    end

    local delParts = {}
    local nD = 0
    if deletes then
        for i = 1, #deletes do
            local d = deletes[i]
            nD = nD + 1
            delParts[#delParts + 1] = string.format("%.1f,%.1f,%.1f,%.1f", d.x, d.y, d.w, d.h)
            expand(d.x, d.y, d.w * 0.5, d.h * 0.5)
            if d.pairX and d.pairY then
                nD = nD + 1
                delParts[#delParts + 1] = string.format("%.1f,%.1f,%.1f,%.1f", d.pairX, d.pairY, d.w, d.h)
                expand(d.pairX, d.pairY, d.w * 0.5, d.h * 0.5)
            end
        end
    end

    local ghParts = {}
    local linkParts = {}
    local nG, nGL = 0, 0
    if ghosts then
        for i = 1, #ghosts do
            local g = ghosts[i]
            local flags = (g.isReplace and 1 or 0) + (g.isConveyor and 2 or 0)
            nG = nG + 1
            ghParts[#ghParts + 1] = string.format("%.1f,%.1f,%.1f,%.1f,%.1f,%d", g.x, g.y, g.w, g.h, g.yaw or 0.0, flags)
            expand(g.x, g.y, g.w * 0.5, g.h * 0.5)
            if g.pairX and g.pairY then
                nG = nG + 1
                ghParts[#ghParts + 1] = string.format("%.1f,%.1f,%.1f,%.1f,%.1f,%d", g.pairX, g.pairY, g.w, g.h, g.yaw or 0.0, flags)
                expand(g.pairX, g.pairY, g.w * 0.5, g.h * 0.5)
                nGL = nGL + 1
                linkParts[#linkParts + 1] = string.format("%.1f,%.1f,%.1f,%.1f,%d", g.x, g.y, g.pairX, g.pairY, g.isReplace and 1 or 0)
            end
        end
    end

    local selParts = {}
    local nS = 0
    if selected then
        for i = 1, #selected do
            local s = selected[i]
            nS = nS + 1
            selParts[#selParts + 1] = string.format("%.1f,%.1f,%.1f,%.1f", s.x, s.y, s.w, s.h)
            expand(s.x, s.y, s.w * 0.5, s.h * 0.5)
            if s.pairX and s.pairY then
                nS = nS + 1
                selParts[#selParts + 1] = string.format("%.1f,%.1f,%.1f,%.1f", s.pairX, s.pairY, s.w, s.h)
                expand(s.pairX, s.pairY, s.w * 0.5, s.h * 0.5)
            end
        end
    end

    if (nD + nG + nS) == 0 then
        if type(onComplete) == "function" then onComplete(nil, 0, 0, 0, 0, 0, 0) end
        return true
    end

    local pad = (cellCm or 100.0) * 0.6
    minX, maxX = minX - pad, maxX + pad
    minY, maxY = minY - pad, maxY + pad
    local spanW = math.max(100.0, maxX - minX)
    local spanH = math.max(100.0, maxY - minY)

    -- Choose crisp pixel scale capped at 2048px per axis so PNG encode+import stays <5ms
    local pxPerCm = math.min(0.48, 2048.0 / math.max(spanW, spanH))
    pxPerCm = math.max(0.06, pxPerCm)
    local widthPx = math.max(32, math.min(2048, math.ceil(spanW * pxPerCm)))
    local heightPx = math.max(32, math.min(2048, math.ceil(spanH * pxPerCm)))

    local blob = table.concat({
        tostring(nD), table.concat(delParts, ";"),
        tostring(nG), table.concat(ghParts, ";"),
        tostring(nGL), table.concat(linkParts, ";"),
        tostring(nS), table.concat(selParts, ";"),
    }, ";")

    local outPath = Native.MakeTempPngPath("overlay")
    local okStart, jobId = pcall(SMNative_StartRenderOverlay, outPath, widthPx, heightPx, minX, minY, pxPerCm, blob)
    if not okStart or not jobId or jobId <= 0 then
        return false
    end

    local function poll()
        if type(isCancelled) == "function" and isCancelled() then return end
        local okP, st = pcall(SMNative_PollJob, jobId)
        if not okP or type(st) ~= "string" then return end
        if st == "pending" then
            ExecuteInGameThreadAfterFrames(1, poll)
            return
        end
        local cppMsStr = st:match("^done:(.+)$")
        if cppMsStr then
            local tImp0 = os.clock()
            local tex = Native.ImportPngTexture(worldCtx, outPath)
            local impMs = (os.clock() - tImp0) * 1000.0
            if type(onComplete) == "function" then
                onComplete(tex, minX, minY, spanW, spanH, tonumber(cppMsStr) or 0.0, impMs)
            end
        else
            Core.Log("[StationMapNative] RenderOverlay error: " .. tostring(st))
            if type(onComplete) == "function" then
                onComplete(nil, minX, minY, spanW, spanH, 0.0, 0.0)
            end
        end
    end
    ExecuteInGameThreadAfterFrames(1, poll)
    return true
end

-- Spawns off-thread C++ rasterizer for the ENTIRE floor static layer (backgrounds + open pads + grid + smooth anti-aliased walls).
-- Calls onComplete(tex, minX, minY, spanW, spanH, cppMs, importMs) when ready; replaces 360+ UBorder widgets + 140 wall-tile passes with 1 single UImage!
function Native.RenderFloorBaseAsync(worldCtx, floorGeom, gridOriginX, gridOriginY, cellCm, isCancelled, onComplete)
    if not Native.IsAvailable() or type(SMNative_StartRenderFloor) ~= "function" then return false end
    if not floorGeom then return false end

    local minX, maxX = math.huge, -math.huge
    local minY, maxY = math.huge, -math.huge
    local function expand(cx, cy, hw, hh)
        if cx - hw < minX then minX = cx - hw end
        if cx + hw > maxX then maxX = cx + hw end
        if cy - hh < minY then minY = cy - hh end
        if cy + hh > maxY then maxY = cy + hh end
    end

    local frList = floorGeom.floorRects or {}
    local opList = floorGeom.openPads or {}
    local wList = floorGeom.walls or {}
    if #frList == 0 and #opList == 0 and #wList == 0 then return false end

    local frParts = { tostring(#frList) }
    for i = 1, #frList do
        local r = frList[i]
        frParts[#frParts + 1] = string.format("%.1f,%.1f,%.1f,%.1f", r.cx, r.cy, r.w, r.h)
        expand(r.cx, r.cy, r.w * 0.5, r.h * 0.5)
    end

    local opParts = { tostring(#opList) }
    for i = 1, #opList do
        local p = opList[i]
        opParts[#opParts + 1] = string.format("%.1f,%.1f,%.1f,%.1f", p.cx, p.cy, p.w, p.h)
        expand(p.cx, p.cy, p.w * 0.5, p.h * 0.5)
    end

    local wParts = { tostring(#wList) }
    for i = 1, #wList do
        local w = wList[i]
        wParts[#wParts + 1] = string.format("%.1f,%.1f,%.1f,%.1f,%.2f", w.cx, w.cy, w.w, w.h, w.angleDeg or 0.0)
        local rad = math.rad(w.angleDeg or 0.0)
        local ca, sa = math.abs(math.cos(rad)), math.abs(math.sin(rad))
        expand(w.cx, w.cy, (w.w * ca + w.h * sa) * 0.5 + 30.0, (w.w * sa + w.h * ca) * 0.5 + 30.0)
    end

    local pad = 400.0
    minX, maxX = minX - pad, maxX + pad
    minY, maxY = minY - pad, maxY + pad
    local spanW = math.max(400.0, maxX - minX)
    local spanH = math.max(400.0, maxY - minY)

    -- Up to 2560px: ~3x faster PNG write+import (~40ms total) while keeping walls & grid razor-sharp
    local pxPerCm = math.min(0.48, 2560.0 / math.max(spanW, spanH))
    pxPerCm = math.max(0.08, pxPerCm)
    local widthPx = math.max(64, math.min(2560, math.ceil(spanW * pxPerCm)))
    local heightPx = math.max(64, math.min(2560, math.ceil(spanH * pxPerCm)))

    local blob = table.concat({
        string.format("%.1f,%.1f,%.1f,1", gridOriginX or 0.0, gridOriginY or 0.0, cellCm or 100.0),
        table.concat(frParts, ";"),
        table.concat(opParts, ";"),
        table.concat(wParts, ";"),
    }, ";")

    local outPath = Native.MakeTempPngPath("floor")
    local okStart, jobId = pcall(SMNative_StartRenderFloor, outPath, widthPx, heightPx, minX, minY, pxPerCm, blob)
    if not okStart or not jobId or jobId <= 0 then
        return false
    end

    local function poll()
        if type(isCancelled) == "function" and isCancelled() then return end
        local okP, st = pcall(SMNative_PollJob, jobId)
        if not okP or type(st) ~= "string" then return end
        if st == "pending" then
            ExecuteInGameThreadAfterFrames(1, poll)
            return
        end
        local cppMsStr = st:match("^done:(.+)$")
        if cppMsStr then
            local tImp0 = os.clock()
            local tex = Native.ImportPngTexture(worldCtx, outPath)
            local impMs = (os.clock() - tImp0) * 1000.0
            if type(onComplete) == "function" then
                onComplete(tex, minX, minY, spanW, spanH, tonumber(cppMsStr) or 0.0, impMs)
            end
        else
            Core.Log("[StationMapNative] RenderFloorBase error: " .. tostring(st))
            if type(onComplete) == "function" then
                onComplete(nil, minX, minY, spanW, spanH, 0.0, 0.0)
            end
        end
    end
    ExecuteInGameThreadAfterFrames(1, poll)
    return true
end

-- Native C++ Wall Collider Reader: reads TArray<FCharacterCollider> directly from UE memory (<0.5ms vs 1,591ms!)
function Native.ReadWallColliders(dataAddr, num, inverted, excludeIdSet)
    if not Native.IsAvailable() or type(SMNative_ReadWallColliders) ~= "function" then return nil end
    if type(dataAddr) ~= "number" or dataAddr == 0 or not num or num <= 0 then return nil end

    local exParts = {}
    if excludeIdSet then
        for id, _ in pairs(excludeIdSet) do
            exParts[#exParts + 1] = tostring(id)
        end
    end
    local exCsv = table.concat(exParts, ",")

    local t0 = os.clock()
    local ok, resBlob = pcall(SMNative_ReadWallColliders, dataAddr, num, 28, 0, 12, 24, inverted == true, exCsv)
    if not ok or type(resBlob) ~= "string" or #resBlob < 4 then
        return nil
    end

    local pos = 1
    local nW
    nW, pos = string.unpack("<I4", resBlob, pos)
    local out = {}
    for i = 1, nW do
        local minX, maxX, minY, maxY, minZ, maxZ
        minX, maxX, minY, maxY, minZ, maxZ, pos = string.unpack("<ffffff", resBlob, pos)
        out[i] = {
            minX = minX, maxX = maxX, minY = minY, maxY = maxY, minZ = minZ, maxZ = maxZ,
            cx = (minX + maxX) * 0.5, cy = (minY + maxY) * 0.5,
            ex = (maxX - minX) * 0.5, ey = (maxY - minY) * 0.5,
        }
    end
    Core.Log(string.format("[StationMapNative] ReadWallColliders C++ %d->%d took=%.2fms",
        num, nW, (os.clock() - t0) * 1000.0))
    return out
end

-- Spawns off-thread C++ rasterizer for ALL conveyor belts (+ chevrons), underground links, and item ports.
function Native.RenderBeltsAsync(worldCtx, belts, links, ports, cellCm, isCancelled, onComplete)
    if not Native.IsAvailable() or type(SMNative_StartRenderBelts) ~= "function" then return false end

    local minX, maxX = math.huge, -math.huge
    local minY, maxY = math.huge, -math.huge
    local function expand(cx, cy, hw, hh)
        if cx - hw < minX then minX = cx - hw end
        if cx + hw > maxX then maxX = cx + hw end
        if cy - hh < minY then minY = cy - hh end
        if cy + hh > maxY then maxY = cy + hh end
    end

    local bParts = {}
    local nB = 0
    if belts then
        for i = 1, #belts do
            local b = belts[i]
            nB = nB + 1
            bParts[#bParts + 1] = string.format("%.1f,%.1f,%.1f,%.1f,%.1f,%d", b.x, b.y, b.w, b.h, b.yaw or 0.0, b.tier or 1)
            expand(b.x, b.y, b.w * 0.5, b.h * 0.5)
        end
    end

    local lParts = {}
    local nL = 0
    if links then
        for i = 1, #links do
            local lk = links[i]
            nL = nL + 1
            lParts[#lParts + 1] = string.format("%.1f,%.1f,%.1f,%.1f,%d", lk.x1, lk.y1, lk.x2, lk.y2, lk.tier or 1)
            expand(lk.x1, lk.y1, 40.0, 40.0)
            expand(lk.x2, lk.y2, 40.0, 40.0)
        end
    end

    local pParts = {}
    local nP = 0
    if ports then
        for i = 1, #ports do
            local p = ports[i]
            nP = nP + 1
            pParts[#pParts + 1] = string.format("%.1f,%.1f", p.x, p.y)
            expand(p.x, p.y, 40.0, 40.0)
        end
    end

    if (nB + nL + nP) == 0 then
        if type(onComplete) == "function" then onComplete(nil, 0, 0, 0, 0, 0, 0) end
        return true
    end

    local pad = (cellCm or 100.0) * 0.8
    minX, maxX = minX - pad, maxX + pad
    minY, maxY = minY - pad, maxY + pad
    local spanW = math.max(100.0, maxX - minX)
    local spanH = math.max(100.0, maxY - minY)

    local pxPerCm = math.min(0.48, 2560.0 / math.max(spanW, spanH))
    pxPerCm = math.max(0.08, pxPerCm)
    local widthPx = math.max(32, math.min(2560, math.ceil(spanW * pxPerCm)))
    local heightPx = math.max(32, math.min(2560, math.ceil(spanH * pxPerCm)))

    local blob = table.concat({
        tostring(nB), table.concat(bParts, ";"),
        tostring(nL), table.concat(lParts, ";"),
        tostring(nP), table.concat(pParts, ";"),
    }, ";")

    local outPath = Native.MakeTempPngPath("belts")
    local okStart, jobId = pcall(SMNative_StartRenderBelts, outPath, widthPx, heightPx, minX, minY, pxPerCm, blob)
    if not okStart or not jobId or jobId <= 0 then
        return false
    end

    local function poll()
        if type(isCancelled) == "function" and isCancelled() then return end
        local okP, st = pcall(SMNative_PollJob, jobId)
        if not okP or type(st) ~= "string" then return end
        if st == "pending" then
            ExecuteInGameThreadAfterFrames(1, poll)
            return
        end
        local cppMsStr = st:match("^done:(.+)$")
        if cppMsStr then
            local tImp0 = os.clock()
            local tex = Native.ImportPngTexture(worldCtx, outPath)
            local impMs = (os.clock() - tImp0) * 1000.0
            if type(onComplete) == "function" then
                onComplete(tex, minX, minY, spanW, spanH, tonumber(cppMsStr) or 0.0, impMs)
            end
        else
            Core.Log("[StationMapNative] RenderBelts error: " .. tostring(st))
            if type(onComplete) == "function" then
                onComplete(nil, minX, minY, spanW, spanH, 0.0, 0.0)
            end
        end
    end
    ExecuteInGameThreadAfterFrames(1, poll)
    return true
end

return Native
