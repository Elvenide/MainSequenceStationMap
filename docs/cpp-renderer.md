# Hybrid C++ Native Renderer (`dlls/main.dll`) — Developer Notes

This document records the architecture, build steps, and UE4SS `v3.0.1` (`cdbc0b66`, `Game__Shipping__Win64`) C++ ABI findings discovered while implementing the native C++ acceleration layer for **Elvenide's Station Map**.

---

## Architecture Overview

- **Zero-dependency C++20 DLL** ([cpp/src/dllmain.cpp](file:///c:/Users/elvenide/OneDrive/Documents/Projects/Active%20Projects/Games/MainSequence/MainSequenceStationMap/cpp/src/dllmain.cpp)) compiled with MSVC `/O2 /MD /EHa /std:c++20` into `dlls/main.dll`.
- **100% Automatic Pure-Lua Fallback** ([Scripts/station_map_native.lua](file:///c:/Users/elvenide/OneDrive/Documents/Projects/Active%20Projects/Games/MainSequence/MainSequenceStationMap/Scripts/station_map_native.lua)): if `dlls/main.dll` is absent or fails to load, the mod transparently falls back to the pure-Lua renderer.
- **Off-Thread Async Rasterization**:
  - `SMNative_ReadWallColliders`: SEH-protected (`__try`/`__except`) direct memory reader for `TArray<FCharacterCollider>` (28-byte stride: `+0x00 Min`, `+0x0C Max`, `+0x18 ColliderID`) + box merging (`~1ms` vs `1,591ms` in Lua, zero `RegisterCustomProperty` pollution).
  - `SMNative_BuildFloorGeometry`: 25cm per-platform BFS flood-fill + 2D greedy meshing + wall smoothing (`~1–2ms` vs `17–126ms` in Lua).
  - `SMNative_StartRenderFloor`: parallel tiled 48 px/cell (`1536×1536px`) floor, grid, and wall rasterizer writing fast uncompressed 32-bit RGBA PNGs atomically (`.tmp` → rename) for `UKismetRenderingLibrary::ImportFileAsTexture2D`.
  - `SMNative_StartRenderBelts`: off-thread conveyor belt + chevron + underground link rasterizer.
  - `SMNative_StartRenderOverlay`: off-thread selection, delete-mark, ghost-preview, and stamped-ghost rasterizer.
  - `SMNative_PollJob`: polls job completion (`"pending"`, `"done:<ms>"`, `"error:<msg>"`) and erases completed jobs on first harvest.

---

## Critical UE4SS `v3.0.1` C++ ABI Findings

1. **Minimal Import Library via `.def` (`cpp/ue4ss_exports.def`)**:
   - `UE4SS.dll` does **not** export raw `lua_*` C API symbols; it exports `RC::CppUserModBase` and `RC::LuaMadeSimple::Lua` C++ methods.
   - Generating `UE4SS.lib` directly from `cpp/ue4ss_exports.def` via `lib.exe /DEF:... /MACHINE:X64` avoids needing the full 3 GB UE4SS source tree or submodule builds.
2. **CRITICAL — Never Subclass `RC::CppUserModBase` with a Partial Header**:
   - Subclassing a minimal declaration of `RC::CppUserModBase` overwrites `UE4SS.dll`'s 14-slot vtable with a 1-slot vtable, causing an immediate startup crash (`UE4SS` calls virtual hooks such as `on_unreal_init`, `on_update`, etc.).
   - **Rule**: Allocate `new RC::CppUserModBase()` directly in `start_mod()` so `UE4SS.dll`'s own constructor installs its full real vtable, and register Lua callbacks via `mod->register_on_lua_start(&OnLuaStartSelf)`.
3. **CRITICAL — `RC::LuaMadeSimple::Lua::get_*` Pops Arguments from the Stack**:
   - Every `get_string(idx)`, `get_integer(idx)`, `get_number(idx)`, and `get_bool(idx)` calls `lua_remove(L, idx)`, shifting all remaining arguments down!
   - **Rule**: Always pop arguments sequentially from stack index **`1`** (`get_string(1)`, `get_integer(1)`, ...), never `1, 2, 3, ...`.
4. **CRITICAL — `get_string()` is Null-Terminated (`lua_tostring`), `set_string()` is Length-Prefixed (`lua_pushlstring`)**:
   - Passing binary `string.pack` payloads from Lua → C++ truncates at the first `0x00` byte.
   - **Rule**: Use ASCII CSV/semicolon payloads for Lua → C++ (parsed via `TextReader`), while C++ → Lua returns can safely use packed binary blobs via `lua.set_string(ptr, len)` + Lua `string.unpack`.
5. **1:1 Pixel-to-World Alignment**:
   - Never clamp `pxPerCm` upward above `maxDim / maxSpan`. Always derive the canvas slot's world dimensions from the exact integer pixel size: `worldW = widthPx / pxPerCm`, `worldH = heightPx / pxPerCm`.
6. **Single-Poll Job Harvesting**:
   - Because `SMNative_PollJob` erases completed/errored jobs upon returning `"done:..."`, Lua callers that throttle `ImportFileAsTexture2D` per frame must immediately move finished jobs out of `inFlight` into a `readyQueue` so no completed job ID is ever polled twice.

---

## Building `dlls/main.dll`

Requires **CMake 3.20+** and **Visual Studio 2022 Build Tools** (C++ x64 workload):

```powershell
.\cpp\build.ps1
```

Outputs `dlls/main.dll` directly in the mod root.
