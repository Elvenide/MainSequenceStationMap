-- Eqol Station Map Progressive Mega-Tile RenderTarget2D (UCanvas) Renderer
-- Replaces thousands of UMG widgets with a small grid of GPU UTextureRenderTarget2D mega-tiles
-- (1 UImage per 24x24 cell tile = ~4-16 tiles for an entire floor), drawn progressively with a
-- strict per-frame time budget checked INSIDE each draw loop and merged straight conveyor runs.
-- 100% save-safe, zero cooked assets, automatic fallback to UMG if BeginDrawCanvasToRenderTarget is unavailable.

local Core = require("core")
local Native = require("station_map_native")
local StationData = require("station_data")

local RT = {}

RT.TILE_WORLD_CM = 2400.0 -- 24x24 station cells per mega-tile (~4-16 tiles per floor)
RT.TILE_PX       = 1024   -- ~42.67 px/cell (~4 MB VRAM per active mega-tile, crisp sharpness)
RT.PX_PER_CM     = RT.TILE_PX / RT.TILE_WORLD_CM

local UV0          = { X = 0.0, Y = 0.0 }
local UV1          = { X = 1.0, Y = 1.0 }
local PIVOT_CENTER = { X = 0.5, Y = 0.5 }
local TMP_POS      = { X = 0.0, Y = 0.0 }
local TMP_SIZE     = { X = 0.0, Y = 0.0 }
local TMP_P1       = { X = 0.0, Y = 0.0 }
local TMP_P2       = { X = 0.0, Y = 0.0 }
local TMP_SCALE    = { X = 0.62, Y = 0.62 }
local TMP_SHAD_OFF = { X = 1.0, Y = 1.0 }
local COL_WHITE    = { R = 1.0, G = 1.0, B = 1.0, A = 1.0 }
local COL_CLEAR    = { R = 0.0, G = 0.0, B = 0.0, A = 0.0 }
local COL_SHADOW   = { R = 0.0, G = 0.0, B = 0.0, A = 0.85 }
local COL_CHIP_BG  = { R = 0.03, G = 0.04, B = 0.06, A = 0.78 }
local COL_PORT_EN_BDR  = { R = 0.04, G = 0.28, B = 0.10, A = 0.98 }
local COL_PORT_EN_FILL = { R = 0.14, G = 0.86, B = 0.34, A = 0.98 }
local COL_PORT_DIS_BDR = { R = 0.36, G = 0.04, B = 0.04, A = 0.98 }
local COL_PORT_DIS_FILL= { R = 0.92, G = 0.18, B = 0.18, A = 0.98 }
local COL_CHEVRON  = { R = 1.0, G = 0.86, B = 0.14, A = 0.98 }
local COL_RAIL     = { R = 0.05, G = 0.06, B = 0.08, A = 0.98 }
local COL_DEF_BDR  = { R = 0.08, G = 0.10, B = 0.14, A = 1.0 }
local BLEND_TRANSLUCENT = 2 -- EBlendMode::BLEND_Translucent
local RTF_RGBA8 = 6         -- ETextureRenderTargetFormat::RTF_RGBA8

local BELT_BG_BY_TIER = {
    [1] = { R = 0.22,        G = 0.24,        B = 0.27,        A = 0.96 },
    [2] = { R = 0.22 * 0.78, G = 0.24 * 0.78, B = 0.27 * 0.78, A = 0.96 },
    [3] = { R = 0.22 * 0.62, G = 0.24 * 0.62, B = 0.27 * 0.62, A = 0.96 },
}

local CachedKRL = nil
local CachedWhiteTex = nil
local WhiteTexSearched = false
local CachedFont = nil
local FontSearched = false
local CachedImageCls = nil
local ItemTexCache = {} -- itemAddr -> UTexture2D or false
local GridTileRTCache = {} -- tier (1..3) -> UTextureRenderTarget2D
local ProbeDone = false
local ProbeSucceeded = false

local function GetKRL()
    if not Core.IsValidObj(CachedKRL) then
        CachedKRL = Core.GetCDO("/Script/Engine.Default__KismetRenderingLibrary")
    end
    return Core.IsValidObj(CachedKRL) and CachedKRL or nil
end

local function GetWhiteTex()
    if Core.IsValidObj(CachedWhiteTex) then return CachedWhiteTex end
    if WhiteTexSearched then return nil end
    WhiteTexSearched = true
    for _, path in ipairs({
        "/Engine/EngineResources/WhiteSquareTexture.WhiteSquareTexture",
        "/Engine/ArtTools/RenderToTexture/Textures/127grey.127grey",
    }) do
        local t = Core.FindOrLoadClass(path)
        if Core.IsValidObj(t) then
            CachedWhiteTex = t
            return t
        end
    end
    return nil
end

local function GetDrawFont()
    if Core.IsValidObj(CachedFont) then return CachedFont end
    if FontSearched then return nil end
    FontSearched = true
    for _, path in ipairs({
        "/Engine/EngineFonts/Roboto.Roboto",
        "/Engine/EngineFonts/RobotoTiny.RobotoTiny",
    }) do
        local f = Core.FindOrLoadClass(path)
        if Core.IsValidObj(f) then
            CachedFont = f
            return f
        end
    end
    pcall(function()
        local f = FindFirstOf("Font")
        if Core.IsValidObj(f) then CachedFont = f end
    end)
    return Core.IsValidObj(CachedFont) and CachedFont or nil
end

local function GetItemTexture(item)
    if not Core.IsValidObj(item) then return nil end
    local addr = item:GetAddress()
    local cached = ItemTexCache[addr]
    if cached ~= nil then
        return (cached ~= false and Core.IsValidObj(cached)) and cached or nil
    end
    local tex = StationData.GetBuildableIconTexture(nil, item)
    if Core.IsValidObj(tex) then
        ItemTexCache[addr] = tex
        return tex
    end
    ItemTexCache[addr] = false
    return nil
end

-- Resolves UCanvas and FDrawToRenderTargetContext regardless of UE4SS out-param convention
local function BeginDrawRT(krl, worldCtx, rt)
    local outCanvas = {}
    local outSize = {}
    local outCtx = {}
    local ok, r1, r2, r3 = pcall(function()
        return krl:BeginDrawCanvasToRenderTarget(worldCtx, rt, outCanvas, outSize, outCtx)
    end)
    if not ok then
        return nil, nil, tostring(r1)
    end

    local canvas = nil
    if Core.IsValidObj(outCanvas) then
        canvas = outCanvas
    elseif type(outCanvas) == "table" then
        if Core.IsValidObj(outCanvas.Canvas) then canvas = outCanvas.Canvas
        elseif Core.IsValidObj(outCanvas[1]) then canvas = outCanvas[1] end
    end
    if not Core.IsValidObj(canvas) and Core.IsValidObj(r1) then
        canvas = r1
    end

    local ctx = outCtx
    if type(outCtx) == "table" and outCtx.Context ~= nil then
        ctx = outCtx.Context
    elseif r3 ~= nil and (type(outCtx) ~= "table" or next(outCtx) == nil) then
        ctx = r3
    end

    if not Core.IsValidObj(canvas) then
        return nil, nil, "BeginDrawCanvasToRenderTarget returned nil Canvas"
    end
    return canvas, ctx, nil
end

local function EndDrawRT(krl, worldCtx, ctx)
    pcall(function()
        krl:EndDrawCanvasToRenderTarget(worldCtx, ctx)
    end)
end

local function CreateRT2D(krl, worldCtx, w, h)
    -- UE 5.7 CreateRenderTarget2D takes 7 params (added bSupportUAVs=false); fallback to 6 params for older UE
    local ok, rt = pcall(function()
        return krl:CreateRenderTarget2D(worldCtx, w, h, RTF_RGBA8, COL_CLEAR, false, false)
    end)
    if ok and Core.IsValidObj(rt) then return true, rt end
    local ok6, rt6 = pcall(function()
        return krl:CreateRenderTarget2D(worldCtx, w, h, RTF_RGBA8, COL_CLEAR, false)
    end)
    if ok6 and Core.IsValidObj(rt6) then return true, rt6 end
    return false, rt or rt6
end

-- Probes once whether UE 5.7 BeginDrawCanvasToRenderTarget works cleanly in UE4SS
function RT.IsSupported(worldCtx)
    if ProbeDone then return ProbeSucceeded end
    ProbeDone = true
    ProbeSucceeded = false

    local krl = GetKRL()
    if not Core.IsValidObj(krl) or not Core.IsValidObj(worldCtx)
        or not krl.CreateRenderTarget2D or not krl.BeginDrawCanvasToRenderTarget or not krl.EndDrawCanvasToRenderTarget
    then
        Core.Log("[StationMapRT] Probe failed: KismetRenderingLibrary functions unavailable")
        return false
    end

    local okRT, testRT = CreateRT2D(krl, worldCtx, 64, 64)
    if not okRT or not Core.IsValidObj(testRT) then
        Core.Log("[StationMapRT] Probe failed: CreateRenderTarget2D err=" .. tostring(testRT))
        return false
    end

    local canvas, ctx, err = BeginDrawRT(krl, worldCtx, testRT)
    if not Core.IsValidObj(canvas) then
        Core.Log("[StationMapRT] Probe failed: " .. tostring(err))
        return false
    end

    local okDraw, drawErr = pcall(function()
        TMP_P1.X = 0.0; TMP_P1.Y = 0.0
        TMP_P2.X = 10.0; TMP_P2.Y = 10.0
        canvas:K2_DrawLine(TMP_P1, TMP_P2, 1.0, COL_WHITE)
    end)
    EndDrawRT(krl, worldCtx, ctx)

    if not okDraw then
        Core.Log("[StationMapRT] Probe failed: K2_DrawLine err=" .. tostring(drawErr))
        return false
    end

    ProbeSucceeded = true
    local wt = GetWhiteTex()
    local ft = GetDrawFont()
    Core.Log(string.format("[StationMapRT] Probe succeeded! whiteTex=%s font=%s",
        tostring(Core.IsValidObj(wt)), tostring(Core.IsValidObj(ft))))
    return true
end

function RT.ResetCaches()
    ItemTexCache = {}
    GridTileRTCache = {}
    CachedImageCls = nil
end

-- Renders and caches a 384x384 (8x8 cells at 48px/cell) seamless repeating grid RenderTarget2D
-- for zoom tier 1 (1-cell + 4-cell + 8-cell), tier 2 (4-cell + 8-cell), or tier 3 (8-cell only).
function RT.GetOrCreateGridTileRT(worldCtx, tier, baseCellPx, colors)
    local tIdx = tonumber(tier) or 1
    local existing = GridTileRTCache[tIdx]
    if Core.IsValidObj(existing) then
        return existing
    end
    local krl = GetKRL()
    local whiteTex = GetWhiteTex()
    if not Core.IsValidObj(krl) or not Core.IsValidObj(worldCtx) or not Core.IsValidObj(whiteTex) then
        return nil
    end
    local cellPx = math.floor((tonumber(baseCellPx) or 48.0) + 0.5)
    local tilePx = cellPx * 8
    local okRT, rt = CreateRT2D(krl, worldCtx, tilePx, tilePx)
    if not okRT or not Core.IsValidObj(rt) then
        return nil
    end

    local canvas, ctx = BeginDrawRT(krl, worldCtx, rt)
    if not Core.IsValidObj(canvas) then
        return nil
    end

    local minorCol = (colors and colors.GridLine)  or { R = 0.22, G = 0.26, B = 0.32, A = 0.28 }
    local majorCol = (colors and colors.GridMajor) or { R = 0.34, G = 0.40, B = 0.48, A = 0.52 }

    pcall(function()
        local fTile = tilePx * 1.0
        local mid = fTile * 0.5
        for i = 0, 7 do
            local isMajor8 = (i == 0)
            local isMajor4 = (i == 0 or i == 4)
            local drawLine = (tIdx == 1) or (tIdx == 2 and isMajor4) or (tIdx >= 3 and isMajor8)
            if drawLine then
                local isEmph = (tIdx == 1 and isMajor4) or (tIdx >= 2 and isMajor8)
                local col = isEmph and majorCol or minorCol
                local thick = isEmph and ((tIdx >= 3) and 3.4 or 2.2) or 1.35
                local pos = i * cellPx
                if i == 0 then
                    -- Split seam line across left/top (0) and right/bottom (tilePx) edges so tiling wraps seamlessly
                    local halfT = thick * 0.5
                    TMP_POS.X = 0.0;            TMP_POS.Y = 0.0
                    TMP_SIZE.X = halfT;         TMP_SIZE.Y = fTile
                    canvas:K2_DrawTexture(whiteTex, TMP_POS, TMP_SIZE, UV0, UV1, col, BLEND_TRANSLUCENT, 0.0, PIVOT_CENTER)
                    TMP_POS.X = fTile - halfT;  TMP_POS.Y = 0.0
                    canvas:K2_DrawTexture(whiteTex, TMP_POS, TMP_SIZE, UV0, UV1, col, BLEND_TRANSLUCENT, 0.0, PIVOT_CENTER)

                    TMP_POS.X = 0.0;            TMP_POS.Y = 0.0
                    TMP_SIZE.X = fTile;         TMP_SIZE.Y = halfT
                    canvas:K2_DrawTexture(whiteTex, TMP_POS, TMP_SIZE, UV0, UV1, col, BLEND_TRANSLUCENT, 0.0, PIVOT_CENTER)
                    TMP_POS.X = 0.0;            TMP_POS.Y = fTile - halfT
                    canvas:K2_DrawTexture(whiteTex, TMP_POS, TMP_SIZE, UV0, UV1, col, BLEND_TRANSLUCENT, 0.0, PIVOT_CENTER)
                else
                    TMP_POS.X = pos - thick * 0.5; TMP_POS.Y = 0.0
                    TMP_SIZE.X = thick;            TMP_SIZE.Y = fTile
                    canvas:K2_DrawTexture(whiteTex, TMP_POS, TMP_SIZE, UV0, UV1, col, BLEND_TRANSLUCENT, 0.0, PIVOT_CENTER)

                    TMP_POS.X = 0.0;               TMP_POS.Y = pos - thick * 0.5
                    TMP_SIZE.X = fTile;            TMP_SIZE.Y = thick
                    canvas:K2_DrawTexture(whiteTex, TMP_POS, TMP_SIZE, UV0, UV1, col, BLEND_TRANSLUCENT, 0.0, PIVOT_CENTER)
                end
            end
        end
    end)
    EndDrawRT(krl, worldCtx, ctx)

    GridTileRTCache[tIdx] = rt
    return rt
end

--------------------------------------------------------------------------------
-- Canvas Drawing Primitives (Tile Pixel Space, Zero Per-Call Table Allocations)
--------------------------------------------------------------------------------

local function DrawFilledRect(canvas, whiteTex, cx, cy, w, h, col, angleDeg)
    if w <= 0.1 or h <= 0.1 then return end
    TMP_POS.X = cx - w * 0.5
    TMP_POS.Y = cy - h * 0.5
    TMP_SIZE.X = w
    TMP_SIZE.Y = h
    canvas:K2_DrawTexture(
        whiteTex,
        TMP_POS,
        TMP_SIZE,
        UV0, UV1,
        col,
        BLEND_TRANSLUCENT,
        angleDeg or 0.0,
        PIVOT_CENTER
    )
end

local function DrawSprite(canvas, tex, cx, cy, w, h, col, angleDeg)
    if not Core.IsValidObj(tex) or w <= 0.1 or h <= 0.1 then return end
    TMP_POS.X = cx - w * 0.5
    TMP_POS.Y = cy - h * 0.5
    TMP_SIZE.X = w
    TMP_SIZE.Y = h
    canvas:K2_DrawTexture(
        tex,
        TMP_POS,
        TMP_SIZE,
        UV0, UV1,
        col or COL_WHITE,
        BLEND_TRANSLUCENT,
        angleDeg or 0.0,
        PIVOT_CENTER
    )
end

local function DrawLine(canvas, x1, y1, x2, y2, thickness, col)
    TMP_P1.X = x1; TMP_P1.Y = y1
    TMP_P2.X = x2; TMP_P2.Y = y2
    canvas:K2_DrawLine(TMP_P1, TMP_P2, thickness, col)
end

local function DrawChevron(canvas, cx, cy, armLen, armThick, yawDeg, col)
    local rad = math.rad(yawDeg or 0.0)
    local cosA, sinA = math.cos(rad), math.sin(rad)
    local tipX = cx + armLen * 0.35 * cosA
    local tipY = cy + armLen * 0.35 * sinA
    local back = armLen * 0.35
    local wing = armLen * 0.48
    local b1x = cx - back * cosA - wing * sinA
    local b1y = cy - back * sinA + wing * cosA
    local b2x = cx - back * cosA + wing * sinA
    local b2y = cy - back * sinA - wing * cosA
    DrawLine(canvas, b1x, b1y, tipX, tipY, armThick, col)
    DrawLine(canvas, b2x, b2y, tipX, tipY, armThick, col)
end

local function DrawDashedLine(canvas, x1, y1, x2, y2, col, thickness, dashLen, gapLen)
    local dx, dy = x2 - x1, y2 - y1
    local dist = math.sqrt(dx * dx + dy * dy)
    if dist < 4.0 then return end
    local dLen = dashLen or 10.0
    local gLen = gapLen or 6.0
    local step = dLen + gLen
    local ux, uy = dx / dist, dy / dist
    local t = 4.0
    while t < dist - 4.0 do
        local segLen = math.min(dLen, (dist - 4.0) - t)
        if segLen >= 2.0 then
            DrawLine(canvas, x1 + ux * t, y1 + uy * t, x1 + ux * (t + segLen), y1 + uy * (t + segLen), thickness, col)
        end
        t = t + step
    end
end

local function DrawSplitterOrBalancerChevrons(canvas, mx, my, pxW, pxH, yawDeg, clsLow)
    local isSplitter = clsLow:find("splitter", 1, true) ~= nil
    local isBalancer = clsLow:find("balancer", 1, true) ~= nil
    if not isSplitter and not isBalancer then return end

    local rad = math.rad(yawDeg or 0.0)
    local cosA, sinA = math.cos(rad), math.sin(rad)
    local function toTile(lx, ly)
        return mx + (lx * cosA - ly * sinA), my + (lx * sinA + ly * cosA)
    end

    local norm = (math.floor((yawDeg or 0.0) / 90.0 + 0.5) % 4 + 4) % 4
    local unrotW = (norm == 1 or norm == 3) and pxH or pxW
    local unrotH = (norm == 1 or norm == 3) and pxW or pxH
    local armLen = math.max(5.0, math.min(unrotW, unrotH) * 0.20)
    local armThick = math.max(1.6, math.min(2.4, armLen * 0.26))

    if isSplitter then
        local edgeX = unrotW * 0.38
        local edgeY = unrotH * 0.38
        local bx, by = toTile(-edgeX, 0.0)
        DrawChevron(canvas, bx, by, armLen, armThick, yawDeg or 0.0, COL_CHEVRON)
        local fx, fy = toTile(edgeX, 0.0)
        DrawChevron(canvas, fx, fy, armLen, armThick, yawDeg or 0.0, COL_CHEVRON)
        local lx, ly = toTile(0.0, -edgeY)
        DrawChevron(canvas, lx, ly, armLen, armThick, (yawDeg or 0.0) - 90.0, COL_CHEVRON)
        local rx, ry = toTile(0.0, edgeY)
        DrawChevron(canvas, rx, ry, armLen, armThick, (yawDeg or 0.0) + 90.0, COL_CHEVRON)
    elseif isBalancer then
        local edgeX = unrotW * 0.36
        local laneY = unrotH * 0.25
        for _, sideSign in ipairs({ -1.0, 1.0 }) do
            local ix, iy = toTile(-edgeX, sideSign * laneY)
            DrawChevron(canvas, ix, iy, armLen, armThick, yawDeg or 0.0, COL_CHEVRON)
            local ox, oy = toTile(edgeX, sideSign * laneY)
            DrawChevron(canvas, ox, oy, armLen, armThick, yawDeg or 0.0, COL_CHEVRON)
        end
    end
end

-- Merges contiguous straight same-tier, same-direction conveyor belts inside a tile into runs
-- so a 10-cell belt line draws 2 rects instead of 20.
local function BuildMergedBeltRuns(rawBelts, cellCm)
    local runs = {}
    if #rawBelts == 0 then return runs end

    local groups = {} -- key -> { belt1, belt2, ... }
    for i = 1, #rawBelts do
        local m = rawBelts[i]
        local tier = (m.sprite and m.sprite.tier) or 1
        local norm = (math.floor((m.yaw or 0.0) / 90.0 + 0.5) % 4 + 4) % 4
        local isVert = (norm == 1 or norm == 3)
        -- Only merge standard 1x1 belts
        if (m.rx or 1) == 1 and (m.ry or 1) == 1 then
            local laneKey = math.floor((isVert and m.x or m.y) / 25.0 + 0.5)
            local gKey = tier .. ":" .. norm .. ":" .. laneKey
            local g = groups[gKey]
            if not g then
                g = { tier = tier, norm = norm, isVert = isVert, yaw = m.yaw or 0.0, items = {} }
                groups[gKey] = g
            end
            g.items[#g.items + 1] = m
        else
            runs[#runs + 1] = {
                tier = tier, norm = norm, isVert = isVert, yaw = m.yaw or 0.0,
                cx = m.x, cy = m.y, spanX = (m.rx or 1) * cellCm, spanY = (m.ry or 1) * cellCm,
                cells = { { x = m.x, y = m.y } },
            }
        end
    end

    local maxGap = cellCm + 12.0
    for _, g in pairs(groups) do
        local items = g.items
        if g.isVert then
            table.sort(items, function(a, b) return a.y < b.y end)
        else
            table.sort(items, function(a, b) return a.x < b.x end)
        end

        local curStart = items[1]
        local curEnd = items[1]
        local curCells = { { x = curStart.x, y = curStart.y } }
        local function flushRun()
            if g.isVert then
                local minY = curStart.y - cellCm * 0.5
                local maxY = curEnd.y + cellCm * 0.5
                runs[#runs + 1] = {
                    tier = g.tier, norm = g.norm, isVert = true, yaw = g.yaw,
                    cx = curStart.x, cy = (minY + maxY) * 0.5,
                    spanX = cellCm, spanY = math.max(cellCm, maxY - minY),
                    cells = curCells,
                }
            else
                local minX = curStart.x - cellCm * 0.5
                local maxX = curEnd.x + cellCm * 0.5
                runs[#runs + 1] = {
                    tier = g.tier, norm = g.norm, isVert = false, yaw = g.yaw,
                    cx = (minX + maxX) * 0.5, cy = curStart.y,
                    spanX = math.max(cellCm, maxX - minX), spanY = cellCm,
                    cells = curCells,
                }
            end
        end

        for i = 2, #items do
            local m = items[i]
            local gap = g.isVert and (m.y - curEnd.y) or (m.x - curEnd.x)
            if gap <= maxGap and gap >= 1.0 then
                curEnd = m
                curCells[#curCells + 1] = { x = m.x, y = m.y }
            else
                flushRun()
                curStart = m
                curEnd = m
                curCells = { { x = m.x, y = m.y } }
            end
        end
        flushRun()
    end

    return runs
end

--------------------------------------------------------------------------------
-- Progressive Mega-Tile Floor Renderer Instance
--------------------------------------------------------------------------------

function RT.CreateFloorRenderer(opts)
    local worldCtx       = opts.worldCtx
    local outer          = opts.outer
    local parentCanvas   = opts.parentCanvas
    local basePxPerCm    = opts.basePxPerCm
    local cellCm         = opts.cellCm or 100.0
    local colors         = opts.colors
    local getTierArrow   = opts.getTierArrowColor
    local getMachineCol  = opts.getMachineColor

    local krl = GetKRL()
    if not (Core.IsValidObj(krl) and Core.IsValidObj(worldCtx) and Core.IsValidObj(outer) and Core.IsValidObj(parentCanvas)) then
        return nil
    end

    local TILE_CM      = RT.TILE_WORLD_CM
    local TILE_PX      = RT.TILE_PX
    local PX_PER_CM    = RT.PX_PER_CM
    local TILE_BASE_PX = TILE_CM * basePxPerCm
    local CELL_PX      = cellCm * PX_PER_CM
    local PORT_PX      = math.max(14.0, CELL_PX * 0.56)

    local tiles = {}        -- "tx,ty" -> tile
    local machineTiles = {} -- mAddr -> { tile1, ... }
    local dirtyList = {}
    local dirtySet = {}
    local floorVisible = true
    local destroyed = false
    local scratchRT = nil        -- shared offscreen 1024x1024 RT for flicker-free double-buffered redraws
    local scratchOwnerKey = nil  -- tile.key currently rendering into scratchRT

    -- Sub-phase timing stats for diagnostics
    local stats = {
        allocMs = 0.0,
        wallsMs = 0.0,
        beltsMs = 0.0,
        machinesMs = 0.0,
        endMs = 0.0,
        slices = 0,
        maxSliceMs = 0.0,
        rawBelts = 0,
        beltRuns = 0,
    }

    local function tileKey(tx, ty) return tx .. "," .. ty end

    local function getOrCreateTile(tx, ty)
        local key = tileKey(tx, ty)
        local t = tiles[key]
        if t then return t end

        t = {
            tx = tx,
            ty = ty,
            key = key,
            minX = tx * TILE_CM,
            maxX = (tx + 1) * TILE_CM,
            minY = ty * TILE_CM,
            maxY = (ty + 1) * TILE_CM,
            rt = nil,
            img = nil,
            visible = true,
            dirty = false,
            needsClear = true,
            hasRenderedOnce = false,
            drawState = nil, -- progressive draw cursor for multi-frame non-clearing slicing
            addMachines = {}, -- additive queue for brand-new machines on already-rendered tiles
            addLinks = {},
            addPorts = {},
            walls = {},
            machines = {},   -- mAddr -> drawEntry
            links = {},      -- pKey -> linkEntry
            ports = {},      -- mAddr -> { { x, y }, ... }
        }
        tiles[key] = t
        return t
    end

    local function enqueueTileDirty(t)
        if not t then return end
        if not t.dirty then
            t.dirty = true
            if not dirtySet[t.key] then
                dirtySet[t.key] = true
                dirtyList[#dirtyList + 1] = t
            end
        end
    end

    local function markTileDirty(t)
        if not t then return end
        t.needsClear = true
        t.drawState = nil
        t.addMachines = {}
        t.addLinks = {}
        t.addPorts = {}
        enqueueTileDirty(t)
    end

    local function ensureTileWidget(t)
        if Core.IsValidObj(t.rt) and Core.IsValidObj(t.img) then return true, 0.0 end
        local t0 = os.clock()
        local okRT, rt = CreateRT2D(krl, worldCtx, TILE_PX, TILE_PX)
        if not okRT or not Core.IsValidObj(rt) then return false, 0.0 end

        if not Core.IsValidObj(CachedImageCls) then
            CachedImageCls = Core.FindOrLoadClass("/Script/UMG.Image")
        end
        if not Core.IsValidObj(CachedImageCls) then return false, 0.0 end

        local okI, img = pcall(StaticConstructObject, CachedImageCls, outer)
        if not okI or not Core.IsValidObj(img) then return false, 0.0 end

        pcall(function()
            img:SetVisibility((floorVisible and t.visible) and 3 or 1)
            if img.SetBrushResourceObject then
                img:SetBrushResourceObject(rt)
            end
            if img.SetColorAndOpacity then
                img:SetColorAndOpacity(COL_WHITE)
            end
            local slot = parentCanvas:AddChildToCanvas(img)
            if Core.IsValidObj(slot) then
                slot:SetAnchors({ Minimum = { X = 0.0, Y = 0.0 }, Maximum = { X = 0.0, Y = 0.0 } })
                slot:SetAlignment({ X = 0.0, Y = 0.0 })
                slot:SetPosition({ X = t.tx * TILE_BASE_PX, Y = t.ty * TILE_BASE_PX })
                slot:SetSize({ X = TILE_BASE_PX + 0.5, Y = TILE_BASE_PX + 0.5 })
                slot:SetZOrder(2)
            end
        end)

        t.rt = rt
        t.img = img
        t.needsClear = true
        local dtMs = (os.clock() - t0) * 1000.0
        stats.allocMs = stats.allocMs + dtMs
        return true, dtMs
    end

    local function forEachOverlappingTile(minX, maxX, minY, maxY, createIfMissing, fn)
        local tMinX = math.floor(minX / TILE_CM)
        local tMaxX = math.floor(maxX / TILE_CM)
        local tMinY = math.floor(minY / TILE_CM)
        local tMaxY = math.floor(maxY / TILE_CM)
        for tx = tMinX, tMaxX do
            for ty = tMinY, tMaxY do
                local t = createIfMissing and getOrCreateTile(tx, ty) or tiles[tileKey(tx, ty)]
                if t then fn(t) end
            end
        end
    end

    local function buildTileDrawState(t)
        local rawBelts = {}
        local otherMachines = {}
        for _, m in pairs(t.machines) do
            if m.cat == "Conveyor" then
                rawBelts[#rawBelts + 1] = m
            else
                otherMachines[#otherMachines + 1] = m
            end
        end
        local beltRuns = BuildMergedBeltRuns(rawBelts, cellCm)
        stats.rawBelts = stats.rawBelts + #rawBelts
        stats.beltRuns = stats.beltRuns + #beltRuns

        local linkList = {}
        for _, lk in pairs(t.links) do linkList[#linkList + 1] = lk end

        local portFlat = {}
        for _, plist in pairs(t.ports) do
            for i = 1, #plist do portFlat[#portFlat + 1] = plist[i] end
        end

        return {
            phase = 1, -- 1=wallBdr, 2=wallFill, 3=belts, 4=machines, 5=links, 6=ports, 7=done
            idx = 1,
            walls = t.walls,
            beltRuns = beltRuns,
            machines = otherMachines,
            links = linkList,
            ports = portFlat,
        }
    end

    -- Progressively draws a strict time-budgeted slice of tile `t` without clearing between slices.
    -- Returns: finished (bool), elapsedMs (number)
    local function drawTileSlice(t, budgetSec)
        if destroyed or not t then return true, 0.0 end
        local sliceStart = os.clock()
        local budgetEnd = sliceStart + (budgetSec or 0.0025)

        local okW, allocMs = ensureTileWidget(t)
        if not okW then return true, (os.clock() - sliceStart) * 1000.0 end
        -- If we just created a brand-new 1024x1024 RT and it took >1.5ms, yield until next frame
        -- so GPU texture allocation and canvas drawing never stack on the same frame.
        if allocMs > 1.5 then
            stats.slices = stats.slices + 1
            if allocMs > stats.maxSliceMs then stats.maxSliceMs = allocMs end
            return false, allocMs
        end

        if t.needsClear then
            -- If this tile is already visible on screen, double-buffer the full redraw into scratchRT
            -- and swap atomically on completion so unrelated machines never disappear or visibly rerender!
            if t.hasRenderedOnce and Core.IsValidObj(t.rt) and Core.IsValidObj(t.img) then
                if not Core.IsValidObj(scratchRT) then
                    local okS, srt = CreateRT2D(krl, worldCtx, TILE_PX, TILE_PX)
                    if okS and Core.IsValidObj(srt) then scratchRT = srt end
                end
                if Core.IsValidObj(scratchRT) and (scratchOwnerKey == nil or scratchOwnerKey == t.key) then
                    scratchOwnerKey = t.key
                    t.useScratch = true
                else
                    t.useScratch = false
                end
            else
                t.useScratch = false
            end
            local clearTarget = (t.useScratch and Core.IsValidObj(scratchRT)) and scratchRT or t.rt
            pcall(function() krl:ClearRenderTarget2D(worldCtx, clearTarget, COL_CLEAR) end)
            t.needsClear = false
            t.addMachines = {}
            t.addLinks = {}
            t.addPorts = {}
            t.drawState = buildTileDrawState(t)
        elseif not t.drawState then
            if #t.addMachines > 0 or #t.addLinks > 0 or #t.addPorts > 0 then
                -- Additive fast path: draw ONLY newly added machines/links/ports on top of the
                -- already-rendered mega-tile without clearing or re-rendering existing machines!
                local rawBelts = {}
                local otherMachines = {}
                for i = 1, #t.addMachines do
                    local m = t.addMachines[i]
                    if m.cat == "Conveyor" then
                        rawBelts[#rawBelts + 1] = m
                    else
                        otherMachines[#otherMachines + 1] = m
                    end
                end
                local beltRuns = BuildMergedBeltRuns(rawBelts, cellCm)
                t.drawState = {
                    phase = 3, -- skip walls (already rendered!)
                    idx = 1,
                    walls = {},
                    beltRuns = beltRuns,
                    machines = otherMachines,
                    links = t.addLinks,
                    ports = t.addPorts,
                }
                t.addMachines = {}
                t.addLinks = {}
                t.addPorts = {}
            else
                t.drawState = buildTileDrawState(t)
            end
        end

        local ds = t.drawState
        if ds.phase >= 7 then
            t.dirty = false
            return true, (os.clock() - sliceStart) * 1000.0
        end

        local drawTarget = (t.useScratch and Core.IsValidObj(scratchRT)) and scratchRT or t.rt
        local canvas, ctx = BeginDrawRT(krl, worldCtx, drawTarget)
        if not Core.IsValidObj(canvas) then
            return true, (os.clock() - sliceStart) * 1000.0
        end

        local whiteTex = GetWhiteTex()
        local fontObj = GetDrawFont()
        local ox, oy = t.minX, t.minY
        local wallPad = 11.0 * (PX_PER_CM / basePxPerCm)
        local rimPortSz = math.max(8.0, PORT_PX - 2.6)
        local innerPortSz = math.max(5.0, PORT_PX - 5.4)

        pcall(function()
            local ops = 0

            -- Phase 1: Wall borders (supports both axis-aligned and smooth rotated diagonal/curved segments)
            if ds.phase == 1 then
                local tw0 = os.clock()
                local walls = ds.walls
                while ds.idx <= #walls do
                    local w = walls[ds.idx]
                    ds.idx = ds.idx + 1
                    ops = ops + 1
                    local wx = (w.cx - ox) * PX_PER_CM
                    local wy = (w.cy - oy) * PX_PER_CM
                    local ww = math.max(2.0, w.w * PX_PER_CM)
                    local wh = math.max(2.0, w.h * PX_PER_CM)
                    local ang = w.angleDeg or 0.0
                    local bdrLenPad = (ang ~= 0.0) and (wallPad * 0.30) or wallPad
                    DrawFilledRect(canvas, whiteTex, wx, wy, ww + bdrLenPad, wh + wallPad, colors.WallBorder, ang)
                    if ops >= 24 and os.clock() >= budgetEnd then break end
                end
                stats.wallsMs = stats.wallsMs + (os.clock() - tw0) * 1000.0
                if ds.idx > #walls then ds.phase = 2; ds.idx = 1 end
            end

            -- Phase 2: Wall fills
            if ds.phase == 2 and (ops == 0 or os.clock() < budgetEnd) then
                local tw0 = os.clock()
                local walls = ds.walls
                while ds.idx <= #walls do
                    local w = walls[ds.idx]
                    ds.idx = ds.idx + 1
                    ops = ops + 1
                    local wx = (w.cx - ox) * PX_PER_CM
                    local wy = (w.cy - oy) * PX_PER_CM
                    local ww = math.max(2.0, w.w * PX_PER_CM)
                    local wh = math.max(2.0, w.h * PX_PER_CM)
                    local ang = w.angleDeg or 0.0
                    local lenPad = (ang ~= 0.0) and (wallPad * 0.70) or 1.0
                    DrawFilledRect(canvas, whiteTex, wx, wy, ww + lenPad, wh + 1.0, colors.WallFill, ang)
                    if ops >= 24 and os.clock() >= budgetEnd then break end
                end
                stats.wallsMs = stats.wallsMs + (os.clock() - tw0) * 1000.0
                if ds.idx > #walls then ds.phase = 3; ds.idx = 1 end
            end

            -- Phase 3: Merged straight conveyor belt runs
            if ds.phase == 3 and (ops == 0 or os.clock() < budgetEnd) then
                local tb0 = os.clock()
                local runs = ds.beltRuns
                local armLen = math.max(6.0, CELL_PX * 0.30)
                local armThick = math.max(1.8, math.min(2.6, CELL_PX * 0.065))
                local railThick = math.max(2.0, CELL_PX * 0.12)
                while ds.idx <= #runs do
                    local r = runs[ds.idx]
                    ds.idx = ds.idx + 1
                    ops = ops + 1
                    local rx = (r.cx - ox) * PX_PER_CM
                    local ry = (r.cy - oy) * PX_PER_CM
                    local rw = math.max(6.0, r.spanX * PX_PER_CM - 2.0)
                    local rh = math.max(6.0, r.spanY * PX_PER_CM - 2.0)
                    local bgCol = BELT_BG_BY_TIER[r.tier] or BELT_BG_BY_TIER[1]
                    local arrowCol = getTierArrow(r.tier)
                    local bedW = r.isVert and math.max(4.0, rw - railThick * 2.0) or rw
                    local bedH = r.isVert and rh or math.max(4.0, rh - railThick * 2.0)
                    DrawFilledRect(canvas, whiteTex, rx, ry, rw, rh, COL_RAIL, 0.0)
                    DrawFilledRect(canvas, whiteTex, rx, ry, bedW, bedH, bgCol, 0.0)
                    local cells = r.cells
                    for ci = 1, #cells do
                        local c = cells[ci]
                        DrawChevron(canvas, (c.x - ox) * PX_PER_CM, (c.y - oy) * PX_PER_CM, armLen, armThick, r.yaw, arrowCol)
                    end
                    if ops >= 8 and os.clock() >= budgetEnd then break end
                end
                stats.beltsMs = stats.beltsMs + (os.clock() - tb0) * 1000.0
                if ds.idx > #runs then ds.phase = 4; ds.idx = 1 end
            end

            -- Phase 4: Non-conveyor machines, sprites, and item/rate chips
            if ds.phase == 4 and (ops == 0 or os.clock() < budgetEnd) then
                local tm0 = os.clock()
                local machines = ds.machines
                while ds.idx <= #machines do
                    local m = machines[ds.idx]
                    ds.idx = ds.idx + 1
                    ops = ops + 1
                    local mx = (m.x - ox) * PX_PER_CM
                    local my = (m.y - oy) * PX_PER_CM
                    local pxW = math.max(8.0, m.rx * CELL_PX)
                    local pxH = math.max(8.0, m.ry * CELL_PX)
                    local fillW = math.max(6.0, pxW - 2.0)
                    local fillH = math.max(6.0, pxH - 2.0)
                    local sp = m.sprite
                    local bgCol = (sp and sp.bgCol) or getMachineCol(m.cat)
                    local bdrCol = (sp and sp.borderCol) or COL_DEF_BDR

                    DrawFilledRect(canvas, whiteTex, mx, my, pxW, pxH, bdrCol, 0.0)
                    DrawFilledRect(canvas, whiteTex, mx, my, fillW, fillH, bgCol, 0.0)

                    local hasChips = m.overlayChips and #m.overlayChips > 0
                    if sp and Core.IsValidObj(sp.tex) then
                        local shiftUp = (hasChips and pxH >= 52.0)
                        local iconDim
                        if sp.fullTileTex then
                            iconDim = math.max(6.0, math.min(fillW, fillH))
                        else
                            local availH = shiftUp and (fillH * 0.56) or (fillH * 0.82)
                            iconDim = math.max(6.0, math.min(fillW * 0.82, availH))
                        end
                        local iconY = shiftUp and (my - fillH * 0.17) or my
                        local rot = (sp.directional and math.abs(m.yaw or 0.0) > 0.1) and m.yaw or 0.0
                        DrawSprite(canvas, sp.tex, mx, iconY, iconDim, iconDim, COL_WHITE, rot)
                    end

                    if m.clsLow and (m.clsLow:find("splitter", 1, true) or m.clsLow:find("balancer", 1, true)) then
                        DrawSplitterOrBalancerChevrons(canvas, mx, my, pxW, pxH, m.yaw or 0.0, m.clsLow)
                    elseif m.isUnderground then
                        local arrowCol = getTierArrow(sp and sp.tier or 1)
                        local armLen = math.max(6.0, math.min(pxW, pxH) * 0.34)
                        DrawChevron(canvas, mx, my, armLen, 2.4, m.yaw or 0.0, arrowCol)
                        if m.drawExitPair and m.pairX and m.pairY then
                            local omx = (m.pairX - ox) * PX_PER_CM
                            local omy = (m.pairY - oy) * PX_PER_CM
                            DrawFilledRect(canvas, whiteTex, omx, omy, pxW, pxH, bdrCol, 0.0)
                            DrawFilledRect(canvas, whiteTex, omx, omy, fillW, fillH, bgCol, 0.0)
                            if sp and Core.IsValidObj(sp.tex) then
                                local rot = (sp.directional and math.abs(m.yaw or 0.0) > 0.1) and m.yaw or 0.0
                                DrawSprite(canvas, sp.tex, omx, omy, math.min(fillW, fillH) * 0.82, math.min(fillW, fillH) * 0.82, COL_WHITE, rot)
                            end
                            DrawChevron(canvas, omx, omy, armLen, 2.4, m.yaw or 0.0, arrowCol)
                        end
                    end

                    if hasChips then
                        local chips = m.overlayChips
                        local nChips = #chips
                        local iconSz = Core.Clamp(math.min(pxW * (nChips > 1 and 0.34 or 0.46), pxH * 0.32), 14.0, 32.0)
                        local txtScale = (pxW >= 110.0) and 1.20 or ((pxW >= 75.0) and 1.00 or 0.85)
                        if nChips > 1 then txtScale = txtScale * 0.85 end
                        local textBandH = math.floor(17.0 * txtScale + 0.5)
                        local colW = m.isProducer and math.max(math.floor(48.0 * txtScale), iconSz + 22.0) or (iconSz + 8.0)
                        local badgeW = math.min(fillW - 4.0, nChips * colW + (nChips > 1 and 4.0 or 0.0))
                        local badgeH = m.isProducer and (iconSz + textBandH + 6.0) or (iconSz + 6.0)
                        local badgeY = (pxH >= 52.0) and (my + pxH * 0.25) or my
                        DrawFilledRect(canvas, whiteTex, mx, badgeY, badgeW, badgeH, COL_CHIP_BG, 0.0)

                        local effColW = (badgeW - (nChips > 1 and 4.0 or 0.0)) / nChips
                        local startX = mx - badgeW * 0.5 + effColW * 0.5
                        TMP_SCALE.X = txtScale
                        TMP_SCALE.Y = txtScale
                        for ci = 1, nChips do
                            local chip = chips[ci]
                            local cx = startX + (ci - 1) * (effColW + 4.0)
                            local itemTex = GetItemTexture(chip.item)
                            local iconCY = (chip.rate ~= nil) and (badgeY - textBandH * 0.45) or badgeY
                            if Core.IsValidObj(itemTex) then
                                DrawSprite(canvas, itemTex, cx, iconCY, iconSz, iconSz, COL_WHITE, 0.0)
                            end
                            if chip.rate ~= nil and Core.IsValidObj(fontObj) then
                                local rateStr = (chip.rate >= 10.0) and string.format("%.0f/m", chip.rate) or string.format("%.1f/m", chip.rate)
                                TMP_POS.X = cx
                                TMP_POS.Y = badgeY + badgeH * 0.5 - textBandH * 0.52
                                -- bOutlined=false avoids expensive UE Canvas font outline baking spikes
                                canvas:K2_DrawText(
                                    fontObj, rateStr,
                                    TMP_POS, TMP_SCALE,
                                    COL_WHITE, 0.0, COL_SHADOW, TMP_SHAD_OFF,
                                    true, true, false, COL_CLEAR
                                )
                            end
                        end
                    end
                    if ops >= 1 and os.clock() >= budgetEnd then break end
                end
                stats.machinesMs = stats.machinesMs + (os.clock() - tm0) * 1000.0
                if ds.idx > #machines then ds.phase = 5; ds.idx = 1 end
            end

            -- Phase 5: Underground belt dashed link lines
            if ds.phase == 5 and (ops == 0 or os.clock() < budgetEnd) then
                local links = ds.links
                while ds.idx <= #links do
                    local lk = links[ds.idx]
                    ds.idx = ds.idx + 1
                    ops = ops + 1
                    local x1 = (lk.x1 - ox) * PX_PER_CM
                    local y1 = (lk.y1 - oy) * PX_PER_CM
                    local x2 = (lk.x2 - ox) * PX_PER_CM
                    local y2 = (lk.y2 - oy) * PX_PER_CM
                    DrawDashedLine(canvas, x1, y1, x2, y2, lk.lineCol, 2.6, 10.0, 6.0)
                    local linkAng = math.deg(math.atan(y2 - y1, x2 - x1))
                    DrawChevron(canvas, (x1 + x2) * 0.5, (y1 + y2) * 0.5, 11.0, 2.4, linkAng, lk.arrowCol)
                    if ops >= 2 and os.clock() >= budgetEnd then break end
                end
                if ds.idx > #links then ds.phase = 6; ds.idx = 1 end
            end

            -- Phase 6: Crisp thin green/red border-bar item ports (enabled=green, disabled=red)
            if ds.phase == 6 and (ops == 0 or os.clock() < budgetEnd) then
                local ports = ds.ports
                local barLong = math.max(12.0, 48.0 * PX_PER_CM)
                local barThick = math.max(5.0, 14.0 * PX_PER_CM)
                local bdrPad = 2.6
                while ds.idx <= #ports do
                    local p = ports[ds.idx]
                    ds.idx = ds.idx + 1
                    ops = ops + 1
                    local px = (p.x - ox) * PX_PER_CM
                    local py = (p.y - oy) * PX_PER_CM
                    local bw = p.isVert and barThick or barLong
                    local bh = p.isVert and barLong or barThick
                    local isEnabled = (p.enabled ~= false)
                    local bdrC = isEnabled and COL_PORT_EN_BDR or COL_PORT_DIS_BDR
                    local filC = isEnabled and COL_PORT_EN_FILL or COL_PORT_DIS_FILL
                    DrawFilledRect(canvas, whiteTex, px, py, bw, bh, bdrC, 0.0)
                    DrawFilledRect(canvas, whiteTex, px, py, math.max(2.0, bw - bdrPad), math.max(2.0, bh - bdrPad), filC, 0.0)
                    if ops >= 8 and os.clock() >= budgetEnd then break end
                end
                if ds.idx > #ports then ds.phase = 7 end
            end
        end)

        local te0 = os.clock()
        EndDrawRT(krl, worldCtx, ctx)
        local te1 = os.clock()
        stats.endMs = stats.endMs + (te1 - te0) * 1000.0

        local elapsedMs = (te1 - sliceStart) * 1000.0
        stats.slices = stats.slices + 1
        if elapsedMs > stats.maxSliceMs then stats.maxSliceMs = elapsedMs end
        if elapsedMs >= 6.0 then
            if Core.DEBUG_DIAG then
                Core.Log(string.format("[StationMapProf] RT_TILE_SLOW tile=%s elapsed=%.1fms end=%.1fms phase=%d dirtyQ=%d renderedBefore=%s",
                    tostring(t.key), elapsedMs, (te1 - te0) * 1000.0, ds.phase, #dirtyList, tostring(t.hasRenderedOnce)))
            end
        end

        if ds.phase >= 7 then
            if t.useScratch and Core.IsValidObj(scratchRT) then
                local oldRT = t.rt
                t.rt = scratchRT
                scratchRT = oldRT
                t.useScratch = false
                if scratchOwnerKey == t.key then scratchOwnerKey = nil end
                if Core.IsValidObj(t.img) and t.img.SetBrushResourceObject then
                    pcall(function() t.img:SetBrushResourceObject(t.rt) end)
                end
            end
            t.hasRenderedOnce = true
            t.drawState = nil
            if #t.addMachines > 0 or #t.addLinks > 0 or #t.addPorts > 0 then
                -- More additive items arrived while slicing; keep tile dirty for next frame
                return false, elapsedMs
            end
            t.dirty = false
            return true, elapsedMs
        end
        return false, elapsedMs
    end

    local inst = {}

    function inst.AddPlatform()
        -- Platforms & dynamic zoom-adaptive grid lines render on MapCanvas beneath RT tiles.
    end

    function inst.AddWall(cx, cy, w, h, deferDirty, angleDeg)
        local ang = angleDeg or 0.0
        local wObj = { cx = cx, cy = cy, w = w, h = h, angleDeg = ang }
        local hw, hh
        if ang ~= 0.0 then
            local rad = math.rad(ang)
            local ca, sa = math.abs(math.cos(rad)), math.abs(math.sin(rad))
            hw = (w * ca + h * sa) * 0.5 + 35.0
            hh = (w * sa + h * ca) * 0.5 + 35.0
        else
            hw = w * 0.5 + 30.0
            hh = h * 0.5 + 30.0
        end
        forEachOverlappingTile(cx - hw, cx + hw, cy - hh, cy + hh, true, function(t)
            t.walls[#t.walls + 1] = wObj
            if not deferDirty then
                markTileDirty(t)
            end
        end)
    end

    function inst.MarkTileCoordsDirty(tx, ty)
        local t = tiles[tileKey(tx, ty)]
        if t and t.needsClear and not t.dirty then
            markTileDirty(t)
        end
    end

    function inst.MarkAllTilesDirtySorted(vcx, vcy)
        local cx = vcx or 0.0
        local cy = vcy or 0.0
        local list = {}
        for _, t in pairs(tiles) do
            if t.needsClear and not t.dirty then
                local hasMach = (next(t.machines) ~= nil) or (next(t.ports) ~= nil)
                local tcx = (t.minX + t.maxX) * 0.5 - cx
                local tcy = (t.minY + t.maxY) * 0.5 - cy
                list[#list + 1] = { t = t, hasMach = hasMach, dist = tcx * tcx + tcy * tcy }
            end
        end
        table.sort(list, function(a, b)
            if a.hasMach ~= b.hasMach then return a.hasMach end
            return a.dist < b.dist
        end)
        for i = 1, #list do
            markTileDirty(list[i].t)
        end
    end

    function inst.UpsertMachine(mAddr, drawEntry, portList, deferDirty, inPlaceAdditive)
        if not inPlaceAdditive then
            inst.RemoveMachine(mAddr, deferDirty)
        end
        local hw = drawEntry.rx * cellCm * 0.5 + 40.0
        local hh = drawEntry.ry * cellCm * 0.5 + 40.0
        local minX, maxX = drawEntry.x - hw, drawEntry.x + hw
        local minY, maxY = drawEntry.y - hh, drawEntry.y + hh
        if drawEntry.drawExitPair and drawEntry.pairX and drawEntry.pairY then
            minX = math.min(minX, drawEntry.pairX - hw)
            maxX = math.max(maxX, drawEntry.pairX + hw)
            minY = math.min(minY, drawEntry.pairY - hh)
            maxY = math.max(maxY, drawEntry.pairY + hh)
        end
        local touched = {}
        local touchedSet = {}
        local function recordTouched(t)
            if not touchedSet[t.key] then
                touchedSet[t.key] = true
                touched[#touched + 1] = t
            end
        end

        forEachOverlappingTile(minX, maxX, minY, maxY, true, function(t)
            t.machines[mAddr] = drawEntry
            recordTouched(t)
            if (not deferDirty) or t.hasRenderedOnce or (t.drawState ~= nil) then
                if t.hasRenderedOnce and not t.needsClear and Core.IsValidObj(t.rt) then
                    t.addMachines[#t.addMachines + 1] = drawEntry
                    enqueueTileDirty(t)
                else
                    markTileDirty(t)
                end
            end
        end)

        -- Bin each port directly into the Mega-Tile(s) overlapping (p.x, p.y) rather than only the
        -- machine center's tile so exterior structures (e.g. Industrial Docks) render their interior
        -- wall ports even when the dock origin sits in an adjacent Mega-Tile!
        if portList and #portList > 0 then
            local pPad = 45.0
            for i = 1, #portList do
                local p = portList[i]
                forEachOverlappingTile(p.x - pPad, p.x + pPad, p.y - pPad, p.y + pPad, true, function(t)
                    local list = t.ports[mAddr]
                    if not list then
                        list = {}
                        t.ports[mAddr] = list
                    end
                    list[#list + 1] = p
                    recordTouched(t)
                    if (not deferDirty) or t.hasRenderedOnce or (t.drawState ~= nil) then
                        if t.hasRenderedOnce and not t.needsClear and Core.IsValidObj(t.rt) then
                            t.addPorts[#t.addPorts + 1] = p
                            enqueueTileDirty(t)
                        else
                            markTileDirty(t)
                        end
                    end
                end)
            end
        end

        drawEntry._rtTiles = touched
        machineTiles[mAddr] = touched
    end

    function inst.AddUndergroundLink(pKey, linkEntry, deferDirty)
        local minX = math.min(linkEntry.x1, linkEntry.x2) - 40.0
        local maxX = math.max(linkEntry.x1, linkEntry.x2) + 40.0
        local minY = math.min(linkEntry.y1, linkEntry.y2) - 40.0
        local maxY = math.max(linkEntry.y1, linkEntry.y2) + 40.0
        local touched = {}
        forEachOverlappingTile(minX, maxX, minY, maxY, true, function(t)
            t.links[pKey] = linkEntry
            touched[#touched + 1] = t
            if (not deferDirty) or t.hasRenderedOnce or (t.drawState ~= nil) then
                if t.hasRenderedOnce and not t.needsClear and Core.IsValidObj(t.rt) then
                    t.addLinks[#t.addLinks + 1] = linkEntry
                    enqueueTileDirty(t)
                else
                    markTileDirty(t)
                end
            end
        end)
        linkEntry._rtTiles = touched
    end

    function inst.RemoveUndergroundLink(pKey, linkEntry)
        if not linkEntry or not linkEntry._rtTiles then return end
        for i = 1, #linkEntry._rtTiles do
            local t = linkEntry._rtTiles[i]
            if t.links[pKey] then
                t.links[pKey] = nil
                markTileDirty(t)
            end
        end
    end

    function inst.RemoveMachine(mAddr, deferDirty)
        local list = machineTiles[mAddr]
        if not list then return end
        for i = 1, #list do
            local t = list[i]
            local changed = false
            if t.machines[mAddr] then t.machines[mAddr] = nil; changed = true end
            if t.ports[mAddr] then t.ports[mAddr] = nil; changed = true end
            if changed and not deferDirty then markTileDirty(t) end
        end
        machineTiles[mAddr] = nil
    end

    function inst.SetFloorVisible(vis)
        floorVisible = (vis == true)
        for _, t in pairs(tiles) do
            if Core.IsValidObj(t.img) then
                pcall(function() t.img:SetVisibility((floorVisible and t.visible) and 3 or 1) end)
            end
        end
    end

    function inst.UpdateViewport(vMinX, vMaxX, vMinY, vMaxY)
        for _, t in pairs(tiles) do
            local inView = (t.maxX >= vMinX and t.minX <= vMaxX and t.maxY >= vMinY and t.minY <= vMaxY)
            if t.visible ~= inView then
                t.visible = inView
                if Core.IsValidObj(t.img) then
                    pcall(function() t.img:SetVisibility((floorVisible and inView) and 3 or 1) end)
                end
            end
        end
    end

    -- Draws ONE time-budgeted slice of the highest-priority dirty mega-tile (visible tiles first).
    -- If a tile is currently double-buffering into scratchRT, finish it first before starting another.
    -- Returns: moreDirty (bool), elapsedMs (number)
    function inst.PumpDirtyTiles(maxSlices, budgetSec)
        if destroyed or #dirtyList == 0 then return false, 0.0 end
        local pickIdx = nil
        if scratchOwnerKey then
            for i = 1, #dirtyList do
                if dirtyList[i].key == scratchOwnerKey and dirtyList[i].dirty then
                    pickIdx = i
                    break
                end
            end
            if not pickIdx then scratchOwnerKey = nil end
        end
        if not pickIdx then
            for i = 1, #dirtyList do
                local t = dirtyList[i]
                if t.dirty and t.visible then
                    pickIdx = i
                    break
                end
            end
        end
        if not pickIdx then
            -- Leave off-screen dirty tiles queued without allocating off-screen VRAM RTs until panned into view
            return false, 0.0
        end

        local target = dirtyList[pickIdx]
        local finished, elapsedMs = drawTileSlice(target, budgetSec or 0.0025)
        if finished then
            dirtySet[target.key] = nil
            table.remove(dirtyList, pickIdx)
        end
        return inst.HasVisibleDirtyTiles(), elapsedMs
    end

    function inst.HasDirtyTiles()
        return #dirtyList > 0
    end

    function inst.HasVisibleDirtyTiles()
        if scratchOwnerKey then return true end
        for i = 1, #dirtyList do
            if dirtyList[i].dirty and dirtyList[i].visible then
                return true
            end
        end
        return false
    end

    function inst.GetTileCount()
        local n = 0
        for _ in pairs(tiles) do n = n + 1 end
        return n
    end

    function inst.GetStats()
        return stats
    end

    function inst.AreRenderTargetsValid()
        if destroyed then return false end
        for _, t in pairs(tiles) do
            if t.hasRenderedOnce and (not Core.IsValidObj(t.rt) or not Core.IsValidObj(t.img)) then
                return false
            end
        end
        return true
    end

    function inst.Destroy()
        destroyed = true
        for _, t in pairs(tiles) do
            if Core.IsValidObj(t.img) then
                pcall(function()
                    if t.img.SetBrushResourceObject then
                        t.img:SetBrushResourceObject(nil)
                    end
                    t.img:RemoveFromParent()
                end)
            end
            t.rt = nil
            t.img = nil
            t.drawState = nil
        end
        tiles = {}
        machineTiles = {}
        dirtyList = {}
        dirtySet = {}
        scratchRT = nil
        scratchOwnerKey = nil
    end

    return inst
end

--------------------------------------------------------------------------------
-- Floor Shape Exterior Flood-Fill & Smooth Diagonal/Curved Wall Geometry
--------------------------------------------------------------------------------

local function PointSegDistSq(px, py, ax, ay, bx, by)
    local vx, vy = bx - ax, by - ay
    local len2 = vx * vx + vy * vy
    if len2 <= 0.0001 then
        local dx, dy = px - ax, py - ay
        return dx * dx + dy * dy
    end
    local t = ((px - ax) * vx + (py - ay) * vy) / len2
    if t < 0.0 then t = 0.0 elseif t > 1.0 then t = 1.0 end
    local cx, cy = ax + t * vx, ay + t * vy
    local dx, dy = px - cx, py - cy
    return dx * dx + dy * dy
end

local function SimplifyRDP(pts, eps)
    if #pts <= 2 then return pts end
    local eps2 = eps * eps
    local out = {}
    local function rdp(i1, i2)
        local maxD2 = -1.0
        local maxIdx = -1
        local p1, p2 = pts[i1], pts[i2]
        for i = i1 + 1, i2 - 1 do
            local d2 = PointSegDistSq(pts[i].x, pts[i].y, p1.x, p1.y, p2.x, p2.y)
            if d2 > maxD2 then
                maxD2 = d2
                maxIdx = i
            end
        end
        if maxD2 > eps2 and maxIdx > 0 then
            rdp(i1, maxIdx)
            rdp(maxIdx, i2)
        else
            if #out == 0 then out[1] = p1 end
            out[#out + 1] = p2
        end
    end
    rdp(1, #pts)
    return out
end

local function ChaikinSmooth(pts, closed, iterations)
    local cur = pts
    for _ = 1, (iterations or 2) do
        local n = #cur
        if n < 3 then break end
        local nxt = {}
        if closed then
            for i = 1, n do
                local a = cur[i]
                local b = cur[(i % n) + 1]
                nxt[#nxt + 1] = { x = a.x * 0.75 + b.x * 0.25, y = a.y * 0.75 + b.y * 0.25 }
                nxt[#nxt + 1] = { x = a.x * 0.25 + b.x * 0.75, y = a.y * 0.25 + b.y * 0.75 }
            end
        else
            nxt[1] = cur[1]
            for i = 1, n - 1 do
                local a = cur[i]
                local b = cur[i + 1]
                if i > 1 then
                    nxt[#nxt + 1] = { x = a.x * 0.75 + b.x * 0.25, y = a.y * 0.75 + b.y * 0.25 }
                end
                if i < n - 1 then
                    nxt[#nxt + 1] = { x = a.x * 0.25 + b.x * 0.75, y = a.y * 0.25 + b.y * 0.75 }
                end
            end
            nxt[#nxt + 1] = cur[n]
        end
        cur = nxt
    end
    return cur
end

local function SmoothWallColliders(rawWalls)
    local straightWalls = {}
    local smoothSegs = {}
    if not rawWalls or #rawWalls == 0 then
        return straightWalls, smoothSegs
    end

    local n = #rawWalls
    local kind = {} -- 0 = always straight, 1 = short step (<=220x165), 2 = medium arc cap (<=440x165)
    local dims = {}
    for i = 1, n do
        local w = rawWalls[i]
        local bw = math.max(12.0, w.maxX - w.minX)
        local bh = math.max(12.0, w.maxY - w.minY)
        dims[i] = { bw = bw, bh = bh, ex = bw * 0.5, ey = bh * 0.5 }
        local minD, maxD = math.min(bw, bh), math.max(bw, bh)
        if maxD <= 220.0 and minD <= 175.0 then
            kind[i] = 1
        elseif minD <= 165.0 and maxD <= 560.0 then
            kind[i] = 2
        else
            kind[i] = 0
        end
    end

    -- Build adjacency between short wall boxes (kind=1,2) via 600cm spatial hash (O(N) instead of O(N^2))
    local diagAdj = {}
    local hasDiagStep = {}
    local stepGrid = {}
    local STEP_CELL = 600.0
    for i = 1, n do
        if kind[i] == 1 or kind[i] == 2 then
            local wi, di = rawWalls[i], dims[i]
            local pad = 30.0
            local gx0 = math.floor((wi.cx - di.ex - pad) / STEP_CELL)
            local gx1 = math.floor((wi.cx + di.ex + pad) / STEP_CELL)
            local gy0 = math.floor((wi.cy - di.ey - pad) / STEP_CELL)
            local gy1 = math.floor((wi.cy + di.ey + pad) / STEP_CELL)
            local seenNb = {}
            for gx = gx0, gx1 do
                for gy = gy0, gy1 do
                    local bk = gx .. "," .. gy
                    local b = stepGrid[bk]
                    if b then
                        for bi = 1, #b do
                            local j = b[bi]
                            if not seenNb[j] then
                                seenNb[j] = true
                                local wj, dj = rawWalls[j], dims[j]
                                local dx = math.abs(wi.cx - wj.cx)
                                local dy = math.abs(wi.cy - wj.cy)
                                if dx <= (di.ex + dj.ex + 25.0) and dy <= (di.ey + dj.ey + 25.0) then
                                    -- True diagonal/staircase step: centers offset in BOTH X and Y
                                    if dx >= 25.0 and dy >= 25.0 then
                                        diagAdj[i] = diagAdj[i] or {}
                                        diagAdj[j] = diagAdj[j] or {}
                                        diagAdj[i][#diagAdj[i] + 1] = j
                                        diagAdj[j][#diagAdj[j] + 1] = i
                                        hasDiagStep[i] = true
                                        hasDiagStep[j] = true
                                    end
                                end
                            end
                        end
                        b[#b + 1] = i
                    else
                        stepGrid[bk] = { i }
                    end
                end
            end
        end
    end

    -- Build connected staircase components directly from diagAdj (which already includes short caps
    -- that step diagonally into adjacent squares/caps, e.g. Command Module curved rings!)
    local chainAdj = diagAdj

    -- Collect connected staircase components
    local visited = {}
    local consumed = {}
    local components = {}
    for i = 1, n do
        if chainAdj[i] and not visited[i] then
            local comp = {}
            local q = { i }
            visited[i] = true
            local qh = 1
            while qh <= #q do
                local u = q[qh]; qh = qh + 1
                comp[#comp + 1] = u
                local nb = chainAdj[u]
                if nb then
                    for k = 1, #nb do
                        local v = nb[k]
                        if not visited[v] then
                            visited[v] = true
                            q[#q + 1] = v
                        end
                    end
                end
            end
            -- Verify component has >= 3 nodes, spans both X and Y, and has at least 2 kind==1 small steps
            -- (prevents two perpendicular rectangular room walls from ever being mistaken for a staircase!)
            if #comp >= 3 then
                local smallCnt = 0
                local minX, maxX, minY, maxY = math.huge, -math.huge, math.huge, -math.huge
                for k = 1, #comp do
                    local idx = comp[k]
                    if kind[idx] == 1 then smallCnt = smallCnt + 1 end
                    local w = rawWalls[idx]
                    if w.cx < minX then minX = w.cx end
                    if w.cx > maxX then maxX = w.cx end
                    if w.cy < minY then minY = w.cy end
                    if w.cy > maxY then maxY = w.cy end
                end
                if smallCnt >= 2 and (maxX - minX) >= 160.0 and (maxY - minY) >= 160.0 then
                    components[#components + 1] = comp
                    for k = 1, #comp do consumed[comp[k]] = true end
                end
            end
        end
    end

    -- Emit all non-consumed walls as crisp straightWalls
    for i = 1, n do
        if not consumed[i] then
            local w, d = rawWalls[i], dims[i]
            straightWalls[#straightWalls + 1] = {
                cx = w.cx, cy = w.cy, w = d.bw, h = d.bh,
                minX = w.minX, maxX = w.maxX, minY = w.minY, maxY = w.maxY,
                angleDeg = 0.0,
            }
        end
    end

    -- Helper to snap an open chain endpoint flush into the nearest touching straight wall
    local function anchorEndpoint(pt, prevPt)
        local bestPt = nil
        local bestD2 = 150.0 * 150.0
        for i = 1, #straightWalls do
            local sw = straightWalls[i]
            -- Nearest point on sw AABB to pt
            local nx = math.max(sw.minX, math.min(sw.maxX, pt.x))
            local ny = math.max(sw.minY, math.min(sw.maxY, pt.y))
            local dx, dy = nx - pt.x, ny - pt.y
            local d2 = dx * dx + dy * dy
            if d2 < bestD2 then
                bestD2 = d2
                -- Pull slightly into the straight wall's centerline along its thin axis for seamless border fusion
                local ax, ay = nx, ny
                if sw.w <= 160.0 then ax = sw.cx end
                if sw.h <= 160.0 then ay = sw.cy end
                if (ax - pt.x) * (ax - pt.x) + (ay - pt.y) * (ay - pt.y) <= 170.0 * 170.0 then
                    bestPt = { x = ax, y = ay }
                else
                    bestPt = { x = nx, y = ny }
                end
            end
        end
        if bestPt then return bestPt end
        if prevPt then
            local vx, vy = pt.x - prevPt.x, pt.y - prevPt.y
            local vlen = math.sqrt(vx * vx + vy * vy)
            if vlen > 1.0 then
                return { x = pt.x + (vx / vlen) * 45.0, y = pt.y + (vy / vlen) * 45.0 }
            end
        end
        return pt
    end

    -- Trace, smooth, and emit rotated wall segments for each staircase component
    for cIdx = 1, #components do
        local comp = components[cIdx]
        -- Find a degree-1 endpoint (open chain) or arbitrary start (closed ring)
        local startNode = comp[1]
        local isClosed = true
        for k = 1, #comp do
            local u = comp[k]
            if chainAdj[u] and #chainAdj[u] == 1 then
                startNode = u
                isClosed = false
                break
            end
        end

        local ordered = {}
        local used = {}
        local cur = startNode
        while cur and not used[cur] do
            used[cur] = true
            ordered[#ordered + 1] = cur
            local nb = chainAdj[cur]
            local nextNode = nil
            if nb then
                for k = 1, #nb do
                    if not used[nb[k]] then
                        nextNode = nb[k]
                        break
                    end
                end
            end
            cur = nextNode
        end

        -- Build centerline points and compute average wall thickness
        local pts = {}
        local thickSum, thickCnt = 0.0, 0
        for k = 1, #ordered do
            local idx = ordered[k]
            local w, d = rawWalls[idx], dims[idx]
            thickSum = thickSum + math.min(d.bw, d.bh)
            thickCnt = thickCnt + 1
            if kind[idx] == 2 then
                -- Two points along a short cap so curved arcs preserve flat cap spans cleanly
                local pA, pB
                if d.bw >= d.bh then
                    local off = math.max(20.0, d.ex - 50.0)
                    pA = { x = w.cx - off, y = w.cy }
                    pB = { x = w.cx + off, y = w.cy }
                else
                    local off = math.max(20.0, d.ey - 50.0)
                    pA = { x = w.cx, y = w.cy - off }
                    pB = { x = w.cx, y = w.cy + off }
                end
                local ref = pts[#pts]
                if ref then
                    local dA = (pA.x - ref.x)^2 + (pA.y - ref.y)^2
                    local dB = (pB.x - ref.x)^2 + (pB.y - ref.y)^2
                    if dB < dA then pA, pB = pB, pA end
                elseif ordered[k + 1] then
                    local nw = rawWalls[ordered[k + 1]]
                    local dA = (pA.x - nw.cx)^2 + (pA.y - nw.cy)^2
                    local dB = (pB.x - nw.cx)^2 + (pB.y - nw.cy)^2
                    if dA < dB then pA, pB = pB, pA end
                end
                pts[#pts + 1] = pA
                pts[#pts + 1] = pB
            else
                pts[#pts + 1] = { x = w.cx, y = w.cy }
            end
        end

        local avgThick = (thickCnt > 0) and math.max(55.0, math.min(115.0, (thickSum / thickCnt) * 0.92)) or 92.0

        if #pts >= 2 then
            -- Check collinearity on the ORIGINAL interior staircase points BEFORE anchoring endpoints,
            -- so straight 45-deg diagonals (Corner Module) stay dead-straight with zero end kinks!
            local maxDev2 = 0.0
            if not isClosed then
                local p1, pn = pts[1], pts[#pts]
                for k = 2, #pts - 1 do
                    local d2 = PointSegDistSq(pts[k].x, pts[k].y, p1.x, p1.y, pn.x, pn.y)
                    if d2 > maxDev2 then maxDev2 = d2 end
                end
            end

            local finalPts
            if not isClosed and maxDev2 <= (32.0 * 32.0) then
                -- Dead-straight diagonal: intersect the exact line (pts[1] -> pts[#pts]) with the touching straight walls
                local p1, pn = pts[1], pts[#pts]
                local ldx, ldy = pn.x - p1.x, pn.y - p1.y
                local llen = math.sqrt(ldx * ldx + ldy * ldy)
                local ux, uy = (llen > 1.0) and (ldx / llen) or 1.0, (llen > 1.0) and (ldy / llen) or 0.0
                local function projectEndpointAlongLine(pt, dirX, dirY)
                    local bestT = 55.0
                    local found = false
                    local bestD2 = 160.0 * 160.0
                    for i = 1, #straightWalls do
                        local sw = straightWalls[i]
                        local nx = math.max(sw.minX, math.min(sw.maxX, pt.x))
                        local ny = math.max(sw.minY, math.min(sw.maxY, pt.y))
                        local d2 = (nx - pt.x)^2 + (ny - pt.y)^2
                        if d2 < bestD2 then
                            -- Intersect ray (pt + t * dir) with the straight wall's centerline axis
                            local tCand = nil
                            if sw.w <= 165.0 and math.abs(dirX) > 0.25 then
                                tCand = (sw.cx - pt.x) / dirX
                            elseif sw.h <= 165.0 and math.abs(dirY) > 0.25 then
                                tCand = (sw.cy - pt.y) / dirY
                            end
                            if tCand and tCand >= 0.0 and tCand <= 220.0 then
                                bestD2 = d2
                                bestT = tCand
                                found = true
                            end
                        end
                    end
                    return { x = pt.x + dirX * bestT, y = pt.y + dirY * bestT }
                end
                local eStart = projectEndpointAlongLine(p1, -ux, -uy)
                local eEnd   = projectEndpointAlongLine(pn,  ux,  uy)
                finalPts = { eStart, eEnd }
            else
                if not isClosed then
                    local pStart = anchorEndpoint(pts[1], pts[2])
                    local pEnd = anchorEndpoint(pts[#pts], pts[#pts - 1])
                    table.insert(pts, 1, pStart)
                    pts[#pts + 1] = pEnd
                end
                finalPts = SimplifyRDP(ChaikinSmooth(pts, isClosed, 2), 6.0)
            end

            local segCount = isClosed and #finalPts or (#finalPts - 1)
            for k = 1, segCount do
                local a = finalPts[k]
                local b = finalPts[(k % #finalPts) + 1]
                local dx, dy = b.x - a.x, b.y - a.y
                local len = math.sqrt(dx * dx + dy * dy)
                if len >= 4.0 then
                    smoothSegs[#smoothSegs + 1] = {
                        x1 = a.x, y1 = a.y, x2 = b.x, y2 = b.y,
                        cx = (a.x + b.x) * 0.5,
                        cy = (a.y + b.y) * 0.5,
                        w = len,
                        h = avgThick,
                        angleDeg = math.deg(math.atan(dy, dx)),
                    }
                end
            end
        end
    end

    return straightWalls, smoothSegs
end

-- Creates an incremental per-platform floor geometry state (O(N) spatial-hashed wall & neighbor queries).
local function CreateFloorGeometryState(floor)
    local straightWalls, smoothSegs = SmoothWallColliders(floor and floor.walls or nil)
    local allWalls = {}
    for i = 1, #straightWalls do allWalls[#allWalls + 1] = straightWalls[i] end
    for i = 1, #smoothSegs do allWalls[#allWalls + 1] = smoothSegs[i] end

    local platforms = floor and floor.platforms or {}
    local openPads = {}
    local floorRects = {}

    if #platforms == 0 then
        return { done = true, result = { floorRects = floorRects, openPads = openPads, walls = allWalls } }
    end

    if #allWalls == 0 then
        for i = 1, #platforms do
            local b = platforms[i].bounds
            openPads[#openPads + 1] = { cx = b.cx, cy = b.cy, w = b.ex * 2.0, h = b.ey * 2.0 }
        end
        return { done = true, result = { floorRects = floorRects, openPads = openPads, walls = allWalls } }
    end

    -- Spatial hashes (1200cm cells) for O(1) per-platform wall and neighbor-platform lookup
    local GRID_CELL = 1200.0
    local straightGrid = {}
    for i = 1, #straightWalls do
        local sw = straightWalls[i]
        local gx0 = math.floor((sw.minX - 65.0) / GRID_CELL)
        local gx1 = math.floor((sw.maxX + 65.0) / GRID_CELL)
        local gy0 = math.floor((sw.minY - 65.0) / GRID_CELL)
        local gy1 = math.floor((sw.maxY + 65.0) / GRID_CELL)
        for gx = gx0, gx1 do
            for gy = gy0, gy1 do
                local k = gx .. "," .. gy
                local b = straightGrid[k]
                if not b then b = {}; straightGrid[k] = b end
                b[#b + 1] = sw
            end
        end
    end

    local smoothGrid = {}
    for i = 1, #smoothSegs do
        local s = smoothSegs[i]
        local sMinX, sMaxX = math.min(s.x1, s.x2) - s.h - 65.0, math.max(s.x1, s.x2) + s.h + 65.0
        local sMinY, sMaxY = math.min(s.y1, s.y2) - s.h - 65.0, math.max(s.y1, s.y2) + s.h + 65.0
        local gx0 = math.floor(sMinX / GRID_CELL)
        local gx1 = math.floor(sMaxX / GRID_CELL)
        local gy0 = math.floor(sMinY / GRID_CELL)
        local gy1 = math.floor(sMaxY / GRID_CELL)
        for gx = gx0, gx1 do
            for gy = gy0, gy1 do
                local k = gx .. "," .. gy
                local b = smoothGrid[k]
                if not b then b = {}; smoothGrid[k] = b end
                b[#b + 1] = s
            end
        end
    end

    local platGrid = {}
    for j = 1, #platforms do
        local ob = platforms[j].bounds
        local gx0 = math.floor((ob.cx - ob.ex - 80.0) / GRID_CELL)
        local gx1 = math.floor((ob.cx + ob.ex + 80.0) / GRID_CELL)
        local gy0 = math.floor((ob.cy - ob.ey - 80.0) / GRID_CELL)
        local gy1 = math.floor((ob.cy + ob.ey + 80.0) / GRID_CELL)
        for gx = gx0, gx1 do
            for gy = gy0, gy1 do
                local k = gx .. "," .. gy
                local b = platGrid[k]
                if not b then b = {}; platGrid[k] = b end
                b[#b + 1] = j
            end
        end
    end

    local function processPlatform(pIdx)
        local b = platforms[pIdx].bounds
        local pMinX, pMaxX = b.cx - b.ex, b.cx + b.ex
        local pMinY, pMaxY = b.cy - b.ey, b.cy + b.ey
        local spanX = math.max(50.0, pMaxX - pMinX)
        local spanY = math.max(50.0, pMaxY - pMinY)

        local gx0 = math.floor((pMinX - 80.0) / GRID_CELL)
        local gx1 = math.floor((pMaxX + 80.0) / GRID_CELL)
        local gy0 = math.floor((pMinY - 80.0) / GRID_CELL)
        local gy1 = math.floor((pMaxY + 80.0) / GRID_CELL)

        -- Gather walls & neighbor platforms overlapping this platform in O(1) via spatial hash
        local padM = 60.0
        local locStraight = {}
        local seenSW = {}
        local locSmooth = {}
        local seenSM = {}
        local adjPlats = {}
        local seenP = {}
        for gx = gx0, gx1 do
            for gy = gy0, gy1 do
                local k = gx .. "," .. gy
                local swB = straightGrid[k]
                if swB then
                    for i = 1, #swB do
                        local sw = swB[i]
                        if not seenSW[sw] then
                            seenSW[sw] = true
                            if sw.maxX >= (pMinX - padM) and sw.minX <= (pMaxX + padM)
                                and sw.maxY >= (pMinY - padM) and sw.minY <= (pMaxY + padM)
                            then
                                locStraight[#locStraight + 1] = sw
                            end
                        end
                    end
                end
                local smB = smoothGrid[k]
                if smB then
                    for i = 1, #smB do
                        local s = smB[i]
                        if not seenSM[s] then
                            seenSM[s] = true
                            local sMinX, sMaxX = math.min(s.x1, s.x2) - s.h, math.max(s.x1, s.x2) + s.h
                            local sMinY, sMaxY = math.min(s.y1, s.y2) - s.h, math.max(s.y1, s.y2) + s.h
                            if sMaxX >= (pMinX - padM) and sMinX <= (pMaxX + padM)
                                and sMaxY >= (pMinY - padM) and sMinY <= (pMaxY + padM)
                            then
                                locSmooth[#locSmooth + 1] = s
                            end
                        end
                    end
                end
                local pB = platGrid[k]
                if pB then
                    for i = 1, #pB do
                        local j = pB[i]
                        if j ~= pIdx and not seenP[j] then
                            seenP[j] = true
                            adjPlats[#adjPlats + 1] = platforms[j].bounds
                        end
                    end
                end
            end
        end

        if #locStraight == 0 and #locSmooth == 0 then
            openPads[#openPads + 1] = { cx = b.cx, cy = b.cy, w = spanX, h = spanY }
            return
        end

        local function isCoveredByNeighbor(px, py)
            for i = 1, #adjPlats do
                local ob = adjPlats[i]
                if px >= (ob.cx - ob.ex - 15.0) and px <= (ob.cx + ob.ex + 15.0)
                    and py >= (ob.cy - ob.ey - 15.0) and py <= (ob.cy + ob.ey + 15.0)
                then
                    return true
                end
            end
            return false
        end

        local cell = (#platforms > 16) and 50.0 or 25.0
        if (math.ceil(spanX / cell) * math.ceil(spanY / cell)) > 12000 then
            cell = 50.0
        end
        local cols = math.max(2, math.ceil(spanX / cell))
        local rows = math.max(2, math.ceil(spanY / cell))
        local total = cols * rows

        -- 1 = candidate interior floor, 2 = wall barrier, 3 = exterior overhang, 4 = emitted
        local grid = {}
        for i = 1, total do grid[i] = 1 end

        local function clampX(ix) if ix < 0 then return 0 elseif ix >= cols then return cols - 1 else return ix end end
        local function clampY(iy) if iy < 0 then return 0 elseif iy >= rows then return rows - 1 else return iy end end
        local function toIdx(ix, iy) return iy * cols + ix + 1 end

        for i = 1, #locStraight do
            local sw = locStraight[i]
            local x0 = math.floor((sw.minX + 1.0 - pMinX) / cell)
            local x1 = math.floor((sw.maxX - 1.0 - pMinX) / cell)
            local y0 = math.floor((sw.minY + 1.0 - pMinY) / cell)
            local y1 = math.floor((sw.maxY - 1.0 - pMinY) / cell)
            if x1 >= 0 and x0 < cols and y1 >= 0 and y0 < rows then
                x0 = clampX(x0); x1 = clampX(x1)
                y0 = clampY(y0); y1 = clampY(y1)
                for iy = y0, y1 do
                    local rowBase = iy * cols + 1
                    for ix = x0, x1 do
                        grid[rowBase + ix] = 2
                    end
                end
            end
        end

        local stepCm = cell * 0.35
        for i = 1, #locSmooth do
            local s = locSmooth[i]
            local steps = math.max(1, math.ceil(s.w / stepCm))
            local prevIx, prevIy = nil, nil
            for k = 0, steps do
                local t = k / steps
                local px = s.x1 + (s.x2 - s.x1) * t
                local py = s.y1 + (s.y2 - s.y1) * t
                local ix = math.floor((px - pMinX) / cell)
                local iy = math.floor((py - pMinY) / cell)
                if ix >= 0 and ix < cols and iy >= 0 and iy < rows then
                    grid[toIdx(ix, iy)] = 2
                    if prevIx and prevIy and ix ~= prevIx and iy ~= prevIy then
                        if prevIy >= 0 and prevIy < rows then
                            grid[toIdx(ix, prevIy)] = 2
                        end
                    end
                end
                prevIx, prevIy = ix, iy
            end
        end

        local q = {}
        local qh, qt = 1, 0
        local function trySeed(ix, iy, outX, outY)
            local idx = toIdx(ix, iy)
            if grid[idx] == 1 and not isCoveredByNeighbor(outX, outY) then
                grid[idx] = 3
                qt = qt + 1
                q[qt] = idx
            end
        end
        for ix = 0, cols - 1 do
            local cxCell = pMinX + (ix + 0.5) * cell
            trySeed(ix, 0,        cxCell, pMinY - cell)
            trySeed(ix, rows - 1, cxCell, pMaxY + cell)
        end
        for iy = 0, rows - 1 do
            local cyCell = pMinY + (iy + 0.5) * cell
            trySeed(0,        iy, pMinX - cell, cyCell)
            trySeed(cols - 1, iy, pMaxX + cell, cyCell)
        end

        while qh <= qt do
            local idx = q[qh]; qh = qh + 1
            local ix = (idx - 1) % cols
            local iy = math.floor((idx - 1) / cols)
            if ix > 0        then local n1 = idx - 1;    if grid[n1] == 1 then grid[n1] = 3; qt = qt + 1; q[qt] = n1 end end
            if ix < cols - 1 then local n2 = idx + 1;    if grid[n2] == 1 then grid[n2] = 3; qt = qt + 1; q[qt] = n2 end end
            if iy > 0        then local n3 = idx - cols; if grid[n3] == 1 then grid[n3] = 3; qt = qt + 1; q[qt] = n3 end end
            if iy < rows - 1 then local n4 = idx + cols; if grid[n4] == 1 then grid[n4] = 3; qt = qt + 1; q[qt] = n4 end end
        end

        local enclosedCnt, extCnt = 0, 0
        for i = 1, total do
            local v = grid[i]
            if v == 1 then enclosedCnt = enclosedCnt + 1
            elseif v == 3 then extCnt = extCnt + 1 end
        end

        local nonWallCnt = enclosedCnt + extCnt
        if nonWallCnt > 0 and (enclosedCnt / nonWallCnt) < 0.15 then
            openPads[#openPads + 1] = { cx = b.cx, cy = b.cy, w = spanX, h = spanY }
        elseif extCnt == 0 then
            floorRects[#floorRects + 1] = { cx = b.cx, cy = b.cy, w = spanX, h = spanY }
        else
            for iy = 0, rows - 1 do
                local rowBase = iy * cols + 1
                local ix = 0
                while ix < cols do
                    if grid[rowBase + ix] == 1 then
                        local runW = 1
                        while (ix + runW) < cols and grid[rowBase + ix + runW] == 1 do
                            runW = runW + 1
                        end
                        local runH = 1
                        while (iy + runH) < rows do
                            local nextBase = (iy + runH) * cols + 1
                            local allOne = true
                            for k = 0, runW - 1 do
                                if grid[nextBase + ix + k] ~= 1 then
                                    allOne = false
                                    break
                                end
                            end
                            if not allOne then break end
                            runH = runH + 1
                        end
                        for dy = 0, runH - 1 do
                            local mBase = (iy + dy) * cols + 1
                            for dx = 0, runW - 1 do
                                grid[mBase + ix + dx] = 4
                            end
                        end
                        local rx0 = pMinX + ix * cell
                        local ry0 = pMinY + iy * cell
                        local rx1 = math.min(pMaxX, rx0 + runW * cell)
                        local ry1 = math.min(pMaxY, ry0 + runH * cell)
                        floorRects[#floorRects + 1] = {
                            cx = (rx0 + rx1) * 0.5,
                            cy = (ry0 + ry1) * 0.5,
                            w = rx1 - rx0,
                            h = ry1 - ry0,
                        }
                        ix = ix + runW
                    else
                        ix = ix + 1
                    end
                end
            end
        end
    end

    local pCursor = 1
    local totalP = #platforms
    return {
        done = false,
        step = function(budgetSec)
            local deadline = os.clock() + (budgetSec or 0.0025)
            local processed = 0
            while pCursor <= totalP and (processed < 4 or os.clock() < deadline) do
                processPlatform(pCursor)
                pCursor = pCursor + 1
                processed = processed + 1
            end
            if pCursor > totalP then
                return true, { floorRects = floorRects, openPads = openPads, walls = allWalls }
            end
            return false, nil
        end,
        runAll = function()
            while pCursor <= totalP do
                processPlatform(pCursor)
                pCursor = pCursor + 1
            end
            return { floorRects = floorRects, openPads = openPads, walls = allWalls }
        end,
    }
end

-- Computes exact interior floor fill rectangles via LOCAL per-platform exterior BFS flood-fill
-- (immune to cross-station dock/airlock leaks!) + greedy 2D meshing, open-air dock pads, and smoothed walls.
function RT.BuildFloorGeometry(floor)
    if Native and Native.IsAvailable and Native.IsAvailable() then
        local nRes = Native.BuildFloorGeometry(floor)
        if nRes then return nRes end
    end
    local st = CreateFloorGeometryState(floor)
    if st.done then return st.result end
    return st.runAll()
end

-- Time-sliced async version of BuildFloorGeometry so large stations never hitch before drawing starts.
function RT.BuildFloorGeometryAsync(floor, onDone, isCancelled)
    if Native and Native.IsAvailable and Native.IsAvailable() then
        local nRes = Native.BuildFloorGeometry(floor)
        if nRes then
            if type(onDone) == "function" then onDone(nRes) end
            return
        end
    end
    local tInit0 = os.clock()
    local st = CreateFloorGeometryState(floor)
    local initMs = (os.clock() - tInit0) * 1000.0
    if st.done then
        if Core.DEBUG_DIAG then
            Core.Log(string.format("[StationMapProf] GeomAsyncDone init=%.1fms slices=0 rects=%d pads=%d walls=%d",
                initMs, #(st.result.floorRects or {}), #(st.result.openPads or {}), #(st.result.walls or {})))
        end
        if type(onDone) == "function" then onDone(st.result) end
        return
    end
    local slices, totalMs, maxSliceMs = 0, 0.0, 0.0
    local function pump()
        if type(isCancelled) == "function" and isCancelled() then return end
        local ts0 = os.clock()
        local finished, res = st.step(0.0025)
        local sms = (os.clock() - ts0) * 1000.0
        slices = slices + 1
        totalMs = totalMs + sms
        if sms > maxSliceMs then maxSliceMs = sms end
        if finished then
            if Core.DEBUG_DIAG then
                Core.Log(string.format("[StationMapProf] GeomAsyncDone init=%.1fms slices=%d total=%.1fms maxSlice=%.1fms rects=%d pads=%d walls=%d",
                    initMs, slices, totalMs, maxSliceMs, #(res.floorRects or {}), #(res.openPads or {}), #(res.walls or {})))
            end
            if type(onDone) == "function" then onDone(res) end
        else
            ExecuteInGameThreadAfterFrames(1, pump)
        end
    end
    ExecuteInGameThreadAfterFrames(1, pump)
end

return RT
