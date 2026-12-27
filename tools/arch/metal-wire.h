#ifndef HENGE_METAL_WIRE_H
#define HENGE_METAL_WIRE_H

#include <stdint.h>

/* Little-endian, shared between wlroots and Henge. No guest addresses or
   shader programs cross the interface. One MMIO write publishes a packet.
   Pixels are tightly packed, premultiplied BGRA, one rectangle at a time. */
#define HM_MAGIC 0x484d0001u
#define HM_WIDTH 1280u
#define HM_HEIGHT 864u
#define HM_CAPACITY (8u << 20)
#define HM_MAX_DRAWS 256u
#define HM_PRESENT (1u << 31)
#define HM_SOLID 1u
#define HM_OPAQUE 2u
#define HM_COPY 4u
#define HM_SWAP_RB 8u
#define HM_CACHED 16u
/* A cached surface is immutable for the lifetime of a wlroots texture.
   Slots are populated by register writes at 8, 12 and 16. The cache uses
   less than 13 MiB regardless of window count or guest contents. */
#define HM_SLOTS 3u
#define HM_SLOT_BYTES (HM_WIDTH * HM_HEIGHT * 4u)
#define HM_SLOT_REG 8u

/* A native Wayland swapchain can pass an opaque reference instead of
   pixels. The first row's padding carries this tag. Slot imports and
   readback only accept live IDs registered by the native Vulkan device. */
#define HM_SURFACE_ENABLE 20u
#define HM_ANY_SIZE 0x484d0002u /* HM_MAGIC limits tags to HM_WIDTH x HM_HEIGHT. */
#define HM_SURFACE_REG 32u
#define HM_SURFACE_READ 44u
/* Images keep a window's pixels on the host, so only what a program changed
   is sent and moving a window sends nothing. The guest picks the numbers and
   stays within the budget. HM_SURFACE draws a client's own texture without a
   copy. The guest holds a texture from its first commit, and before the
   client may reuse it writes HM_SURFACE_DONE until that reads 1. */
#define HM_IMAGE 32u
#define HM_SURFACE 64u
#define HM_NEAREST 128u
#define HM_DEFINE 256u /* width by height pixels for image bgra, or none to free it */
#define HM_UPLOAD 512u /* pixels at offset into image bgra */
#define HM_IMAGES 96u
#define HM_IMAGE_AXIS 4096u
#define HM_IMAGE_BYTES (256u << 20)
#define HM_FEATURES 64u
#define HM_HAS_IMAGES 1u
#define HM_HAS_REFRESH 2u
#define HM_HAS_CURSOR 4u
#define HM_SURFACE_DONE 68u
/* Frames follow the screen. Write the microseconds a frame took, at least 1,
   to ask for an interrupt at the next refresh, and 0 to acknowledge it.
   Reads 1 while one is waiting. */
#define HM_REFRESH 72u
#define HM_REFRESH_PERIOD 76u /* nanoseconds */
#define HM_REFRESH_AGE 88u /* nanoseconds since the refresh */
#define HM_LOST 92u /* Reads 1 once when the GPU dropped work. Draw and send everything again. */
/* The pointer has its own layer on the screen, so moving it redraws nothing.
   All in output pixels. HM_CURSOR takes its width and height, packed like a
   mode, with the pixels where a packet has them, or 0 to hide it. */
#define HM_CURSOR_AT 96u /* the hotspot's position */
#define HM_CURSOR_HOTSPOT 100u /* within the next HM_CURSOR image */
#define HM_CURSOR 104u
#define HM_CURSOR_AXIS 512u
#define HM_SURFACE_HOLD 84u
#define HM_SURFACE_ROW 80u /* First row of the next HM_SURFACE_READ. */
/* Viewports are in logical pixels. Both registers acknowledge the value
   read to arm the next resize interrupt. Old compositors see a normal
   1x viewport. HM_OUTPUT always describes the physical render target. */
#define HM_VIEWPORT 48u
#define HM_OUTPUT 52u
#define HM_SCALED_VIEWPORT 56u
#define HM_CAPTURE_ROW 60u /* Write the first row, read rows copied. */
#define HM_RETINA (1u << 31)
#define HM_MAX_LOGICAL_PIXELS (1920u * 1080u)
#define HM_MAX_PIXELS (4u * HM_MAX_LOGICAL_PIXELS)
static inline int hm_valid_viewport(uint32_t w, uint32_t h) {
    return w >= 320 && h >= 320 && w <= 2048 && h <= 2048 && w * h <= HM_MAX_LOGICAL_PIXELS;
}
static inline int hm_valid_size(uint32_t w, uint32_t h) {
    return w >= 320 && h >= 320 && w <= 4096 && h <= 4096 && w * h <= HM_MAX_PIXELS;
}
static inline uint32_t hm_mode(uint32_t w, uint32_t h) { return (w << 16) | h; }
static inline uint32_t hm_scale(uint32_t viewport) { return viewport & HM_RETINA ? 2 : 1; }
static inline uint32_t hm_view_width(uint32_t viewport) { return (viewport & ~HM_RETINA) >> 16; }
static inline uint32_t hm_view_height(uint32_t viewport) { return viewport & 0xffff; }
#define HM_SURFACE_MAGIC UINT64_C(0x484d535552460001)
struct hm_surface {
    uint64_t magic;
    uint32_t token, serial;
};
_Static_assert(sizeof(struct hm_surface) == 16, "Wayland surface tag");

struct hm_draw {
    uint32_t x, y, width, height;
    uint32_t offset, flags, bgra, alpha;
};

/* Where an image draw takes its pixels: the position in the image of the
   output's corner, and how it moves with each output column and row. The
   draw's offset points here. */
struct hm_source {
    float x, y;
    float column[2], row[2];
};

struct hm_packet {
    uint32_t count, reserved[3];
    struct hm_draw draws[HM_MAX_DRAWS];
    uint8_t pixels[];
};
_Static_assert(sizeof(struct hm_draw) == 32, "Metal instance layout");
_Static_assert(sizeof(struct hm_packet) + HM_SLOT_BYTES <= HM_CAPACITY, "One cache slot fits");

/* Preserve the 8 MiB mapping in published device trees. Large uploads and
   explicit screenshots travel in complete rows, with one final present. */
static inline uint32_t hm_packet_rows(uint32_t width) {
    return width && width <= 4096 ? (HM_CAPACITY - sizeof(struct hm_packet)) / (4u * width) : 0;
}

#endif
