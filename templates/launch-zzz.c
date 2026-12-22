/*
 * Minimal arm64 macOS Mach-O trampoline for launching a shell script inside
 * an .app bundle while preserving TCC attribution to the bundle's own
 * CFBundleIdentifier instead of com.apple.bash.
 *
 * Build example (replace $CLONE_DIR with your local clone path):
 *   clang -arch arm64 -O2 -Wall -Wextra \
 *     -DLAUNCH_SCRIPT="\"$CLONE_DIR/launch-zzz.sh\"" \
 *     -o launch-zzz launch-zzz.c
 */
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

#ifndef LAUNCH_SCRIPT
#define LAUNCH_SCRIPT "$CLONE_DIR/launch-zzz.sh"
#endif

int main(int argc, char *argv[])
{
    char **args = calloc((size_t)argc + 2, sizeof(char *));
    if (!args)
    {
        perror("calloc");
        return 127;
    }

    args[0] = "/bin/bash";
    args[1] = LAUNCH_SCRIPT;
    for (int i = 1; i < argc; i++)
        args[i + 1] = argv[i];
    args[argc + 1] = NULL;

    execv("/bin/bash", args);
    perror("execv");
    free(args);
    return 127;
}
