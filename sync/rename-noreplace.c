/* Atomic no-replace rename for endpoints without Python or LuaJIT. */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <sys/syscall.h>
#include <unistd.h>
#ifndef RENAME_NOREPLACE
#define RENAME_NOREPLACE 1
#endif
int main(int argc, char **argv) {
    if (argc != 3) return 2;
    if (syscall(SYS_renameat2, AT_FDCWD, argv[1], AT_FDCWD, argv[2], RENAME_NOREPLACE) == -1) {
        perror("renameat2");
        return 1;
    }
    return 0;
}
