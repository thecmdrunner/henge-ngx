#ifndef HENGE_WAYLAND_METAL_H
#define HENGE_WAYLAND_METAL_H

#include <stdint.h>
#include <stddef.h>

typedef struct HvWayland HvWayland;

/* Independent of the virtual Mac GPU. The shared transfer area belongs to
   the guest, and is only accessed synchronously by the MMIO callbacks. */
HvWayland *hv_wayland_create(uint8_t *upload);
void hv_wayland_destroy(HvWayland *display);
uint64_t hv_wayland_read(void *opaque, uint64_t off, unsigned size);
void hv_wayland_write(void *opaque, uint64_t off, uint64_t value, unsigned size);
int hv_wayland_active(HvWayland *display);
int hv_wayland_painted(HvWayland *display); /* more than a black screen */
void hv_wayland_set_layer(HvWayland *display, void *layer);
/* Call under the same device lock as the MMIO callbacks. */
void hv_wayland_set_resize_irq(HvWayland *display, void (*irq)(void *, int), void *context);
/* Before the guest runs: called on each refresh at 120 Hz that a frame waits for. */
void hv_wayland_set_hurry(HvWayland *display, void (*hurry)(void *), void *context);
/* Never faster than 60 Hz, which also lets the guest rest on slow CPUs. Any thread, any time. */
void hv_wayland_save_battery(HvWayland *display, int saving);
void hv_wayland_resize(HvWayland *display, uint32_t width, uint32_t height, uint32_t scale);
int hv_wayland_snapshot(HvWayland *display, uint8_t *bgra, size_t bytes, uint32_t *width, uint32_t *height);
/* A finger, pointer or key moved: the screen may refresh faster for a moment. */
void hv_wayland_input(HvWayland *display);
/* The pointer is there, from 0 to 1. It shows at once, and Linux corrects it. On UIKit's thread. */
void hv_wayland_pointer(HvWayland *display, double x, double y);
void hv_wayland_drain(HvWayland *display);
/* Frame timing for tests: NULL starts recording, a path stops and writes CSV. */
void hv_wayland_trace(HvWayland *display, const char *path);
uint32_t hv_wayland_share_texture(HvWayland *display, void *texture);
void hv_wayland_unshare_texture(HvWayland *display, uint32_t token);

#endif
