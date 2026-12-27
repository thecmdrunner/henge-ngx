/* A buffer Chromium draws with the GPU and hands to the compositor, shared by
   the Vulkan driver (which also makes them, as a GBM backend) and labwc.

   To Linux it is a dmabuf with a modifier of our own. In fact it is a sealed
   memfd nobody writes pixels to: the padding of its first row names the Metal
   texture they are in, as in the shared memory buffers of vulkan/present.h. */
#ifndef HENGE_PIXMAP_H
#define HENGE_PIXMAP_H
#include <fcntl.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

#define PIXMAP_MODIFIER (UINT64_C(0x48) << 56 | 0x656e6765) /* an unused DRM vendor */
#define PIXMAP_SEALS (F_SEAL_SHRINK | F_SEAL_GROW | F_SEAL_SEAL)
static inline uint32_t pixmap_stride(uint32_t width) { return width * 4 + 16; }

static inline bool process_has(int pid, const char *flag) {
    char path[32], line[16384];
    snprintf(path, sizeof path, "/proc/%d/cmdline", pid);
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    ssize_t n = fd < 0 ? 0 : read(fd, line, sizeof line), size = strlen(flag);
    if (fd >= 0) close(fd);
    for (ssize_t i = 0; i + size <= n; i++)
        if (!memcmp(line + i, flag, size)) return true;
    return false;
}

/* Only programs told to draw with ANGLE on Vulkan get these buffers. Others
   would find a DRM device that cannot do what they expect of one. */
static inline bool pixmap_client(int pid) { return process_has(pid, "--use-angle=vulkan"); }
#endif
