# Wine 11.23 `ntoskrnl.exe` Compatibility Fixes

These notes summarize the Wine `ntoskrnl.exe` (x86_64) changes required to load and service an unmodified Windows WDM/KMDF kernel driver inside Wine 11.23 on macOS. Every fix below modifies only Wine's own `ntoskrnl.exe` runtime behavior; no proprietary driver binary is altered or stripped.

## Summary of Fixes (Progression Order)

1. **`PspCidTable` / `MmGetSystemRoutineAddress` (`pspcid`)**
   - Intercepts `MmGetSystemRoutineAddress` lookups for `PsLookupProcessByProcessId` and returns a small stub matching common x64 RIP-relative `PspCidTable` reference forms backed by a zeroed dummy handle table (with a `DIR64` base relocation).
   - Prevents early driver initialization failures when inspecting `ntoskrnl.exe` for process-table symbols that Wine does not maintain identically to NT.

2. **SSDT (`KeServiceDescriptorTable`) descriptor & dispatch signature**
   - Places a valid `KeServiceDescriptorTable` entry in raw-backed `.data` pointing (via a `DIR64` base relocation) to a zeroed dummy service table of `0x1D0` entries.
   - Emits the x64 `KiSystemCall64`-style `lea r10/r11, [rip+disp32]` reference sequence in `.text` so kernel-mode descriptor discovery resolves to a valid, safely zeroed structure instead of faulting or failing initialization.

3. **Rundown protection exports (`Ex*RundownProtection*`)**
   - Redirects PE export table entries to minimal x64 stubs:
     - `ExInitializeRundownProtection`: zeroes the `EX_RUNDOWN_REF` field and returns.
     - `ExAcquireRundownProtection`: returns `TRUE` (`mov al, 1; ret`).
     - `ExReleaseRundownProtection`: no-op `ret`.
     - `ExWaitForRundownProtectionRelease`: no-op `ret`.

4. **`CR8` privileged-instruction write emulation (`0F 22`)**
   - Extends Wine `ntoskrnl.exe`'s vectored exception handler for privileged instructions (which already handled `0F 20` `mov reg, cr8`) to also accept `0F 22` (`mov cr8, reg`) for IRQL updates.

5. **`L"Section"` object type in `known_types`**
   - Appends a 9th `OBJECT_TYPE` entry (`L"Section"`) to `ntoskrnl.exe`'s internal `known_types` array, updates the lookup loop bound from `8` to `9`, and records `DIR64` base relocations so `ObReferenceObjectByHandle` accepts section handles.

6. **Cross-process `UserMode` `ObReferenceObjectByHandle`**
   - Wine executes kernel drivers inside `winedevice.exe`, which has a separate handle table and virtual address space from the client process issuing `DeviceIoControl`.
   - On `UserMode` handle lookups, the handler compares `PsGetCurrentProcessId()` (set to the requesting client PID on an IOCTL worker thread) against `TEB->ClientId.UniqueProcess` (`gs:[0x40]`).
   - When the PIDs differ, it opens the client process with `PROCESS_DUP_HANDLE` (`0x40`), duplicates the handle into `winedevice.exe` via `NtDuplicateObject`, resolves the object through Wine's internal object helper, increments the object's reference count via `ObReferenceObject`, and closes the temporary handles.

7. **`.shdw` dirty-checked cross-process MDL shadow mapper (`shadow.s` + `patch_ntoskrnl.py`)**
   - Appends an executable `.shdw` PE section to `ntoskrnl.exe` and redirects four tail sites:
     - `MmMapLockedPages` -> `shadow_tail_map`
     - `MmMapLockedPagesSpecifyCache` -> `shadow_tail_specify`
     - `MmUnmapLockedPages` -> `shadow_tail_unmap`
     - `IoFreeMdl` -> `shadow_tail_free`
   - **On map:** If the MDL's `client_pid` (`PsGetCurrentProcessId()`) differs from `winedevice.exe`'s real PID (`gs:[0x30]+0x40`), `shadow_map` opens the client with `PROCESS_VM_READ | PROCESS_VM_WRITE | PROCESS_VM_OPERATION` (falling back to `PROCESS_VM_READ`), allocates `32 + 2 * ByteCount` bytes on `winedevice.exe`'s process heap (32-byte `SHADOW18` header + working buffer + clean snapshot), reads the client VA using `NtReadVirtualMemory`, flags `MDL_INTERNAL | MDL_MAPPED_TO_SYSTEM_VA` (`0x8001`), and returns the local working buffer.
   - **On unmap / free:** `shadow_unmap` checks the `MDL_INTERNAL` bit and `SHADOW18` magic header, compares the working buffer against the clean snapshot byte-for-byte, and if modified dynamically resolves `NtWriteVirtualMemory` from `ntdll.dll` to write the updated bytes back to the client process before clearing flags and freeing the heap allocation.

8. **Deterministic boolean stubs (`PsIsThreadTerminating`, `MmIsDriverVerifying`)**
   - Replaces the stub prologues with `xor eax, eax; ret` (`return FALSE`) so driver state queries receive deterministic `FALSE`.

## Building and Applying `shadow.s` (PoC Reference)

Requirements: `clang` (with x86_64 ELF target support) and Python 3 with `pyelftools`.

```bash
# Assemble into an ELF64 relocatable object consumed by patch_ntoskrnl.py
clang --target=x86_64-pc-linux-elf -c patches/ntoskrnl/shadow.s -o /tmp/shadow.o

# Patch a local copy of Wine 11.23 x86_64 ntoskrnl.exe
python3 patches/ntoskrnl/patch_ntoskrnl.py \
    /path/to/ntoskrnl.before.exe \
    /path/to/ntoskrnl.patched.exe \
    /tmp/shadow.o
```

> **Note:** The RVAs, IAT offsets, and section layout in `shadow.s` and `patch_ntoskrnl.py` target the specific Wine 11.23 x86_64 `ntoskrnl.exe` build used in this experiment (with fixes 1–6 already present). For upstreaming or use across Wine versions, port the logic directly into Wine's `dlls/ntoskrnl.exe/` C sources rather than binary-patching `ntoskrnl.exe`.
