![DXMT 60 FPS](assets/gameplay-dxmt-60fps.png)

# Wine 11.23 macOS WDM/KMDF + DXMT Compatibility PoC

An engineering postmortem and reusable toolkit demonstrating that unmodified Windows WDM/KMDF kernel driver initialization and cross-process IOCTL servicing can run inside **Wine 11.23 on macOS** alongside **DXMT v0.81** (`D3D11 FL_11_1`, ~60 FPS Metal rendering; includes an arm64 Mach-O launcher template for Apple Silicon). No game binaries are patched, no kernel drivers are stripped or disabled, and zero proprietary files or binaries are shipped here. Every change targets open-source Wine components (`ntdll`, `ntoskrnl`, `winemac.drv`) plus macOS launcher/sandbox glue.

## Gameplay Showcase

All screenshots below are unedited live-render captures from a single Wine 11.23 + DXMT v0.81 session on Apple Silicon (`M4 Pro`, `1728×1117` Metal output), with only the top edge trimmed and the bottom-right player-identifier corner covered by an opaque black rectangle (EXIF/metadata stripped).

- **Hero shot above (`assets/gameplay-dxmt-60fps.png`):** Combat arena — `DXMT D3D11 FL_11_1 v0.81`, **60.00 FPS**, GPU **7.38 ms**, Frame Interval **16.67 ms**, Metal **2.01 GB**, App **8.32 GB**.

| Active Combat Encounter | Sustained Daylight World Rendering |
| --- | --- |
| ![Active combat encounter under DXMT](assets/gameplay-combat.png) | ![Daylight Lumina Square scene under DXMT](assets/gameplay-scene2.png) |
| Arena encounter with spawned enemies and full HUD — **47.84 FPS**, GPU **7.37 ms**, Frame Interval **20.90 ms**, Metal **1.92 GB**, `DXMT D3D11 FL_11_1 v0.81`. | Outdoor Lumina Square scene ~11 minutes into the session — **56.03 FPS**, GPU **8.03 ms**, Frame Interval **17.85 ms**, Metal **3.49 GB**, `DXMT D3D11 FL_11_1 v0.81`. |

**10-second 60 FPS live capture (muted, bottom-right player identifier redacted):** combat arena, HIA Club, and daylight Lumina Square under Wine 11.23 + DXMT v0.81.

https://github.com/user-attachments/assets/96c585f4-d501-4293-8b5a-861e3b7f7309

## Engineering Methodology

- **Disposable APFS clones (`cp -cR`):** Each compatibility hypothesis runs against an isolated copy-on-write clone of the Wine stage and prefix, keeping the baseline untouched and making regressions immediately reproducible.
- **Fail-closed sandbox isolation:** Every run executes under `/usr/bin/sandbox-exec` using a `(deny default)` Seatbelt profile ([`templates/restrict.sb`](templates/restrict.sb)) that allows writes only to the clone directory, Wine IPC temp directory, and Darwin cache directories (`org.winehq.wine` and `dxmt`).
- **Incremental root-cause verification:** Changes are isolated one layer at a time (`ntdll` -> `ntoskrnl` kernel APIs -> cross-process MDL shadow mapping -> DXMT Metal export -> macOS TCC launcher) and validated with targeted Wine trace excerpts and renderer logs.

## Architecture Overview

```mermaid
flowchart TB
    subgraph Launch["macOS Launch and Isolation"]
        APP["macOS .app (arm64 Mach-O TCC trampoline)"]
        SB["sandbox-exec (restrict.sb)"]
        WINE["Wine 11.23 (APFS clone)"]
        APP --> SB --> WINE
    end

    subgraph WDM["WDM / Cross-Process MDL Path"]
        CLIENT["Game Client Process"]
        DEV["winedevice.exe / ntoskrnl.exe"]
        SHDW[".shdw MDL Shadow Mapper (NtReadVirtualMemory on map / diff-checked NtWriteVirtualMemory on unmap)"]
        CLIENT -->|"IOCTL + user VA"| DEV --> SHDW
    end

    subgraph Render["D3D11 Metal Rendering Path"]
        D3D["D3D11 FL_11_1"]
        DXMT["DXMT v0.81 (offset 0x40 native marker)"]
        WINEMAC["winemac.so (dxmt_export.c)"]
        METAL["Apple Silicon Metal (~60 FPS)"]
        D3D --> DXMT --> WINEMAC --> METAL
    end

    WINE --> CLIENT
    CLIENT --> D3D
```

## Debugging Chain (Symptom -> Root Cause -> Fix)

| Layer | Symptom | Root Cause | Fix |
| --- | --- | --- | --- |
| `ntdll.so` | `NtMapViewOfSection` fails with `STATUS_INVALID_PAGE_PROTECTION` | `virtual_map_section` switches on raw `protect` without masking cache-attribute modifier bits | Mask `PAGE_NOCACHE \| PAGE_WRITECOMBINE` in `switch(protect & ~(PAGE_NOCACHE \| PAGE_WRITECOMBINE))` |
| `ntoskrnl.exe` | Early driver init aborts; section handle lookups fail; IRQL writes fault | Missing `PspCidTable` / SSDT layout, unimplemented rundown exports, missing `0F 22` (`CR8` write) handler, missing `L"Section"` in `known_types`, single-process `UserMode` `ObReferenceObjectByHandle`, non-deterministic stub returns | Add `pspcid`, SSDT, rundown exports, `CR8` write emulation, 9th `known_types` entry (`L"Section"`), cross-process `NtDuplicateObject` in `UserMode` `ObReferenceObjectByHandle`, and `xor eax, eax; ret` stubs for `PsIsThreadTerminating` / `MmIsDriverVerifying` |
| `ntoskrnl.exe` | Cross-process MDL operations target wrong address space | Wine runs kernel drivers in `winedevice.exe`, separate from the client process owning the MDL's `StartVa` | Append `.shdw` PE section (`shadow.s` + `patch_ntoskrnl.py`) implementing dirty-checked shadow mapping via `NtReadVirtualMemory` on map and `NtWriteVirtualMemory` writeback on unmap/free |
| Wine 11.23 + DXMT v0.81 | DXMT aborts with missing Wine functionality, or `load_builtin()` reports `STATUS_DLL_NOT_FOUND` (`80004005` / ~0.14 FPS fallback) | Wine 11.23 `winemac.drv` lacks `ExtEscape(0x1a86)` and `macdrv_functions`; upstream DXMT PE files keep the `Wine builtin DLL` DOS-stub marker at offset `0x40` | Add `dlls/winemac.drv/dxmt_export.c` and rebuild `winemac.so`; update offset `0x40` in local DXMT `d3d11.dll` / `dxgi.dll` copies to `DXMT native DLL\0` |
| macOS Launcher | Finder launch hits `Operation not permitted` on `~/Documents`; `wineserver -w` hangs on exit | `CFBundleExecutable` pointing to a shell script gets TCC-attributed to `com.apple.bash`; `winedevice.exe` stays resident after client exit | Use native arm64 Mach-O trampoline (`launch-zzz.c`), duplicate-launch `lsof`/`pgrep` guard, `wait` on game PID, 3s DXMT shader-cache flush, then `wineserver -k` |

### Key Takeaways

1. **`ntdll.so` cache-attribute masking:** Masking `PAGE_NOCACHE | PAGE_WRITECOMBINE` in `virtual_map_section` prevents valid Win32 section mappings from being rejected solely because cache modifiers are set.
2. **`ntoskrnl.exe` WDM/KMDF API parity:** Small, well-scoped additions (`PspCidTable` reference stub, `KeServiceDescriptorTable`, rundown protection, `CR8` writes, `L"Section"`, `UserMode` handle duplication across `winedevice.exe` and client PIDs, deterministic `FALSE` stubs) allow driver initialization to complete unmodified.
3. **Dirty-checked cross-process MDL shadow mapping:** Because `winedevice.exe` cannot directly dereference a client process's virtual addresses, `shadow_map` allocates a `32 + 2 * ByteCount` heap buffer (`SHADOW18` header + working buffer + clean snapshot) populated with `NtReadVirtualMemory`. On `MmUnmapLockedPages` or `IoFreeMdl`, `shadow_unmap` diffs working bytes against the snapshot and writes modified pages back with `NtWriteVirtualMemory` before freeing.
4. **Wine 11.23 + DXMT v0.81 wiring:** Exporting `macdrv_functions` from `winemac.so` and fixing the offset `0x40` DOS-stub marker resolves the `80004005` / ~0.14 FPS fallback, bringing up native Metal `D3D11 FL_11_1` rendering at ~60 FPS (`err:module` = 0, `err:seh` = 0, no `driverError.log`).
5. **macOS launcher hygiene:** An arm64 Mach-O wrapper preserves TCC attribution for `~/Documents`, while waiting on the game PID plus a 3-second grace period before `wineserver -k` avoids hangs and preserves DXMT's shader cache.

## Reusable Components Index

| Path | Description |
| --- | --- |
| [`patches/wine/0001-ntdll-mask-page-nocache-in-virtual_map_section.patch`](patches/wine/0001-ntdll-mask-page-nocache-in-virtual_map_section.patch) | Clean `git diff` masking `PAGE_NOCACHE \| PAGE_WRITECOMBINE` in `dlls/ntdll/unix/virtual.c` |
| [`patches/wine/0002-winemac.drv-export-macdrv_functions-for-dxmt.patch`](patches/wine/0002-winemac.drv-export-macdrv_functions-for-dxmt.patch) | Clean `git diff` adding `dxmt_export.c` to `dlls/winemac.drv` for DXMT Metal view hooks |
| [`patches/wine/WINE-11.23-DXMT-GOTCHAS.md`](patches/wine/WINE-11.23-DXMT-GOTCHAS.md) | Guide for rebuilding `winemac.so`, fixing the offset `0x40` `load_builtin()` conflict, and staging upstream `3Shain/dxmt` |
| [`patches/ntoskrnl/shadow.s`](patches/ntoskrnl/shadow.s) | x86_64 assembly for the `.shdw` dirty-checked cross-process MDL shadow mapper |
| [`patches/ntoskrnl/patch_ntoskrnl.py`](patches/ntoskrnl/patch_ntoskrnl.py) | CLI script appending `.shdw` and hooking the four `ntoskrnl.exe` MDL tail sites |
| [`patches/ntoskrnl/NOTES.md`](patches/ntoskrnl/NOTES.md) | Technical breakdown of all eight Wine 11.23 `ntoskrnl.exe` fixes |
| [`templates/launch-zzz.sh`](templates/launch-zzz.sh) | Sanitized launcher with duplicate-launch guard, clean `env -i`, `wait`, 3s flush, and `wineserver -k` |
| [`templates/restrict.sb`](templates/restrict.sb) | Fail-closed `(deny default)` macOS Seatbelt profile with `$CLONE_DIR` and `C/dxmt` cache allowances |
| [`templates/launch-zzz.c`](templates/launch-zzz.c) | Minimal arm64 Mach-O TCC trampoline for `.app` bundles |
| [`templates/TCC-NOTE.md`](templates/TCC-NOTE.md) | Why shell-script `CFBundleExecutable` entries fail under macOS TCC and how the trampoline fixes it |

## Verification & Evidence

- [`evidence/ioctl-mdl-trace.txt`](evidence/ioctl-mdl-trace.txt): Sanitized Wine `ntoskrnl` trace of the 5th `0x22c404` IOCTL completing `IoAllocateMdl` -> `MmProbeAndLockPages` -> `MmMapLockedPagesSpecifyCache` -> `MmMapLockedPages` -> `MmUnmapLockedPages` -> `MmUnlockPages` -> `IoFreeMdl` -> `IofCompleteRequest` -> `IoCompleteRequest` -> `IoFreeIrp`. Client VA `000000B815075700` (896 bytes) is shadow-mapped to `winedevice.exe` heap VA `00000081EA4D2A10`. **20** total device IOCTLs serviced (`1x 0x22c400`, `15x 0x22c404`, `2x 0x81004000`, `1x 0x81014000`, `1x 0x83034000`); `driverError.log` absent.
- [`evidence/dxmt-player-header.txt`](evidence/dxmt-player-header.txt): Top 35 lines of `Player.log` showing `Version: Direct3D 11.0 [level 11.1]`, `Renderer: AMD Radeon Pro 5300M (ID=0x7340)` (DXMT's default spoofed D3D11 adapter name on Apple Silicon Metal), `VRAM: 9093 MB`, Media Foundation D3D11 device creation, clean input initialization, and no `80004005` error.

## Known Limitations (Honest Scope)

- **Raw cross-process user-pointer write fault in `winedevice.exe`:** On a later `0x22c404` dispatch (16th call), a non-fatal write page fault occurs inside `winedevice.exe` when code writes directly to an embedded client user-mode pointer rather than passing through an MDL. Because Wine separates `winedevice.exe` from the client process's virtual address space, raw pointer dereferences across that boundary remain unmapped until handled at the request-marshalling or shared-address-space layer.
- **No `msync`/`esync` in this Wine 11.23 build:** `ntsync` is Linux-only, and this Darwin build has no `WINEMSYNC`/`WINEESYNC` runtime support; `WINEMSYNC=1` in the launcher template is therefore a no-op, and synchronization uses standard `wineserver` IPC.
- **Build-specific `ntoskrnl.exe` RVAs:** `shadow.s` and `patch_ntoskrnl.py` target the exact section layout and IAT offsets of the Wine 11.23 x86_64 `ntoskrnl.exe` build used during experimentation. They serve as a concrete PoC reference rather than a universal binary patcher.
- **Secondary cross-process swapchain warning in DXMT:** DXMT logs one non-fatal `CreateSwapChain: cross-process swapchain not supported yet` message for a secondary swapchain; the primary `D3D11 FL_11_1` swapchain continues rendering at ~60 FPS.

## Upstream Potential & Scope Disclaimer

Several fixes documented here are general Wine compatibility improvements suitable for clean C implementations upstream at WineHQ:

- Masking `PAGE_NOCACHE | PAGE_WRITECOMBINE` in `dlls/ntdll/unix/virtual.c` (`virtual_map_section`).
- Cross-process handle duplication for `UserMode` callers in `ObReferenceObjectByHandle`.
- Adding `L"Section"` to `ntoskrnl.exe`'s `known_types` table.
- Handling `CR8` writes (`0F 22`) and implementing rundown protection exports (`Ex*RundownProtection*`).
- Exporting the Metal view hooks required by DXMT in `dlls/winemac.drv`.

## Credits

- [`atulpatildbz/macos-wine-dxmt-kit`](https://github.com/atulpatildbz/macos-wine-dxmt-kit) for the `winemac.drv` `dxmt_export.c` shim exporting `macdrv_functions` on Wine 11.23.
- [`3Shain/dxmt`](https://github.com/3Shain/dxmt) for DXMT (D3D11-over-Metal, tested with v0.81).

This repository is strictly **open-source Wine macOS WDM/KMDF + DXMT compatibility research** distributed under **LGPL-2.1** (see [`LICENSE`](LICENSE)) to match Wine. It does not modify game binaries, does not strip or disable kernel drivers, and contains no proprietary binaries, game assets, or driver disassemblies.
