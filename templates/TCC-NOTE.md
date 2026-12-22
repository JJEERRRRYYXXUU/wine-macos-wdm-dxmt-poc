# macOS TCC Attribution Note for `.app` Launchers

When packaging a Wine launch script as a double-clickable macOS `.app` bundle, setting `Info.plist`'s `CFBundleExecutable` directly to a `#!` shell script (for example, `#!/bin/bash`) causes macOS **Transparency, Consent, and Control (TCC)** to attribute protected-folder access (such as `~/Documents`) to `/bin/bash` (`com.apple.bash`) instead of the `.app` bundle's own `CFBundleIdentifier`.

When launched from Finder or LaunchServices, that mismatch typically results in silent `Operation not permitted` failures even if the bundle defines `NSDocumentsFolderUsageDescription` and appears configured properly.

## Solution: Tiny Mach-O Trampoline

1. Compile `launch-zzz.c` into a native arm64 Mach-O executable placed at `YourApp.app/Contents/MacOS/launch-zzz`:

   ```bash
   clang -arch arm64 -O2 -Wall -Wextra \
       -DLAUNCH_SCRIPT="\"$CLONE_DIR/launch-zzz.sh\"" \
       -o "YourApp.app/Contents/MacOS/launch-zzz" \
       templates/launch-zzz.c
   ```

2. Point `CFBundleExecutable` in `YourApp.app/Contents/Info.plist` to `launch-zzz`, set a unique `CFBundleIdentifier` (for example, `local.wine-dxmt.launcher`), and include `NSDocumentsFolderUsageDescription`.

3. Ad-hoc sign the bundle after building locally:

   ```bash
   codesign --force --deep --sign - "YourApp.app"
   ```

Because the primary executable is a Mach-O binary inside the bundle, LaunchServices attributes the responsible process—and any `~/Documents` TCC prompt or grant—to the bundle's `CFBundleIdentifier` before `execv("/bin/bash", ...)` invokes `$CLONE_DIR/launch-zzz.sh`.
