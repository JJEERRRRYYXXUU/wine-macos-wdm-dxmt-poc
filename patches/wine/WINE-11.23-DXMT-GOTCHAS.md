# Wine 11.23 + DXMT v0.81 Integration Notes

This document summarizes the two Wine 11.23 compatibility issues encountered when wiring upstream **DXMT** (tested with v0.81) into a stock Wine 11.23 macOS build. Zero DXMT binaries are bundled in this repository.

## (a) Rebuilding `winemac.so` with `dxmt_export.c`

Upstream Wine 11.23 `dlls/winemac.drv` does not implement `ExtEscape(0x1a86)` (`MACDRV_ESCAPE_GET_SURFACE`) and does not export the `macdrv_functions` symbol table that DXMT resolves via `dlsym(RTLD_DEFAULT, "macdrv_functions")`. Without it, DXMT aborts during swapchain/surface initialization with a missing Wine functionality error.

Apply `0002-winemac.drv-export-macdrv_functions-for-dxmt.patch` to your Wine 11.23 source tree and rebuild `winemac.so`:

```bash
git apply patches/wine/0002-winemac.drv-export-macdrv_functions-for-dxmt.patch
# Rebuild only dlls/winemac.drv in your Wine build directory:
make -C "$WINE_BUILD_DIR/dlls/winemac.drv" -j"$(sysctl -n hw.ncpu)"
```

`dxmt_export.c` (adapted from the community [`atulpatildbz/macos-wine-dxmt-kit`](https://github.com/atulpatildbz/macos-wine-dxmt-kit) shim) exposes the five Metal view hooks DXMT requires:

- `dxmt_get_win_data` (creates a client surface lazily via `macdrv_CreateClientSurface` when `real->client_view` is `NULL`)
- `dxmt_release_win_data`
- `dxmt_create_metal_view`
- `dxmt_get_metal_layer`
- `dxmt_release_metal_view`

When loaded, DXMT still logs one non-fatal line (`Failed to get metal layer via MACDRV_ESCAPE_GET_SURFACE.`) and then succeeds via the `macdrv_functions` fallback. Set `DXMT_ADAPTER_TRACE=1` if you want stderr tracing from the shim.

## (b) Resolving Wine 11.23's `load_builtin()` PE offset `0x40` conflict

With `WINEDLLOVERRIDES="d3d11,dxgi=n;winemetal=b"`, Wine 11.23 may fail to load DXMT's `d3d11.dll` / `dxgi.dll` with:

```text
err:module:import_dll Library dxgi.dll ... not found
```

**Root cause:** Some upstream DXMT PE builds keep the 16-byte `Wine builtin DLL` marker in the DOS stub at file offset `0x40`. `wineserver` inspects that signature and flags the module as `wine_builtin`; when the override forces native (`=n`), `load_builtin()` rejects it and returns `STATUS_DLL_NOT_FOUND`.

**Workaround:** In your local staged copies of DXMT's `d3d11.dll` and `dxgi.dll`, replace the 16-byte signature at file offset `0x40` with `DXMT native DLL\0`:

```python
import sys

OLD = b"Wine builtin DLL"
NEW = b"DXMT native DLL\0"
assert len(OLD) == len(NEW) == 16

for path in sys.argv[1:]:
    data = bytearray(open(path, "rb").read())
    if data[0x40:0x50] == OLD:
        data[0x40:0x50] = NEW
        open(path, "wb").write(data)
        print(f"updated DOS-stub marker in {path}")
    else:
        print(f"skipped {path} (offset 0x40 is {bytes(data[0x40:0x50])!r})")
```

## (c) Supplying upstream DXMT binaries yourself

Obtain DXMT directly from upstream:

- **Repository:** <https://github.com/3Shain/dxmt> (tested with release **v0.81**)

Stage the matching files from a consistent DXMT build into your local Wine stage/prefix:

| Upstream file | Destination inside `$CLONE_DIR` |
| --- | --- |
| `winemetal.so` | `stage/lib/wine/x86_64-unix/winemetal.so` |
| `winemetal.dll` | `stage/lib/wine/x86_64-windows/winemetal.dll` and `prefix/drive_c/windows/system32/winemetal.dll` |
| `d3d11.dll` | `prefix/drive_c/windows/system32/d3d11.dll` (update offset `0x40` marker if needed) |
| `dxgi.dll` | `prefix/drive_c/windows/system32/dxgi.dll` (update offset `0x40` marker if needed) |
| `d3d10core.dll` | `prefix/drive_c/windows/system32/d3d10core.dll` |

On macOS, ensure locally copied `.so` libraries have valid ad-hoc signatures before running:

```bash
codesign -f -s - "$CLONE_DIR/stage/lib/wine/x86_64-unix/winemetal.so"
codesign -f -s - "$CLONE_DIR/stage/lib/wine/x86_64-unix/winemac.so"
```

Run with:

```text
WINEDLLOVERRIDES="d3d11,dxgi=n;winemetal=b"
```

Ensure your Seatbelt sandbox profile allows writes to your local DXMT shader cache directory (`$DARWIN_USER_CACHE_DIR/dxmt`). See `templates/restrict.sb`.
