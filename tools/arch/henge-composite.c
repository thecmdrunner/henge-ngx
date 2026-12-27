/* Compiled into wlroots' Pixman backend for Henge only. The host keeps each
   window's pixels, and a frame says what changed and where to draw it. Other
   render targets and rotated surfaces still use upstream Pixman. */
#include <drm_fourcc.h>
#include <stdatomic.h>
#include <string.h>
#include <time.h>
#include <wlr/util/log.h>
#include <wlr/util/region.h>
#include "metal-device.h"

static volatile uint32_t *hm_registers;
static struct hm_packet *hm_batch;
static uint32_t hm_used;
static uint32_t hm_width, hm_height;
static struct wlr_render_pass *hm_output;
static bool hm_capture;
static pixman_image_t *hm_scratch;
/* The windows whose pixels the host keeps. Least recently shown go first. */
static struct { struct wlr_pixman_texture *texture; uint32_t bytes; uint64_t shown; } hm_images[HM_IMAGES];
static uint32_t hm_image_bytes;
static uint64_t hm_frame = 1;
static struct timespec hm_began;

static void hm_connect(void) {
    if (hm_registers) return;
    hm_registers = hm_open(&hm_batch);
    if (!hm_registers) {
        wlr_log(WLR_ERROR, "Henge Metal device unavailable");
        exit(EXIT_FAILURE);
    }
    hm_used = sizeof(*hm_batch);
    hm_batch->count = 0;
    if (!(hm_registers[HM_FEATURES / 4] & HM_HAS_IMAGES)) {
        wlr_log(WLR_ERROR, "Henge Metal device too old for this compositor");
        exit(EXIT_FAILURE);
    }
    hm_registers[HM_SURFACE_ENABLE / 4] = HM_ANY_SIZE;
}

void henge_begin_output(struct wlr_render_pass *pass, bool capture, uint32_t width, uint32_t height) {
    if (!hm_valid_size(width, height)) return;
    hm_connect();
    if (hm_width != width || hm_height != height) {
        uint32_t mode = hm_mode(width, height);
        hm_registers[HM_OUTPUT / 4] = mode;
        if (hm_registers[HM_OUTPUT / 4] != mode &&
                (width != HM_WIDTH || height != HM_HEIGHT)) {
            wlr_log(WLR_ERROR, "Henge Metal mode rejected: %ux%u", width, height);
            exit(EXIT_FAILURE);
        }
        hm_width = width;
        hm_height = height;
        if (hm_scratch) pixman_image_unref(hm_scratch);
        hm_scratch = NULL;
        wlr_log(WLR_INFO, "Henge Metal compositor, %ux%u", width, height);
    }
    hm_output = pass;
    hm_capture = capture;
    clock_gettime(CLOCK_MONOTONIC, &hm_began);
}

/* Microseconds since the frame began, at least 1. */
uint32_t henge_frame_time(void) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    int64_t us = (now.tv_sec - hm_began.tv_sec) * INT64_C(1000000) + (now.tv_nsec - hm_began.tv_nsec) / 1000;
    bool drew = hm_began.tv_sec;
    hm_began = (struct timespec){0};
    return !drew || us < 1 ? 1 : us > 1000000 ? 1000000 : us;
}

static void hm_send(bool present) {
    atomic_thread_fence(memory_order_release);
    hm_registers[0] = hm_used | (present ? HM_PRESENT : 0);
    atomic_thread_fence(memory_order_seq_cst);
    if (hm_registers[0] != HM_MAGIC) exit(EXIT_FAILURE);
    hm_used = sizeof(*hm_batch);
    hm_batch->count = 0;
}

static void hm_finish(pixman_image_t *image) {
    hm_send(true);
    hm_output = NULL;
    ++hm_frame;
    if (!hm_capture) return;
    const uint32_t limit = hm_packet_rows(hm_width);
    for (uint32_t y = 0; y < hm_height;) {
        uint32_t rows = hm_height - y;
        if (hm_height <= limit) {
            if (!hm_registers[1]) return; /* Compatible with the original host. */
        } else {
            if (rows > limit) rows = limit;
            hm_registers[HM_CAPTURE_ROW / 4] = y;
            atomic_thread_fence(memory_order_seq_cst);
            if (hm_registers[HM_CAPTURE_ROW / 4] != rows) return;
        }
        atomic_thread_fence(memory_order_acquire);
        pixman_image_t *strip = pixman_image_create_bits_no_clear(PIXMAN_x8r8g8b8, hm_width, rows,
            (uint32_t *)hm_batch->pixels, hm_width * 4);
        if (!strip) return;
        pixman_image_composite32(PIXMAN_OP_SRC, strip, NULL, image, 0, 0, 0, 0, 0, y, hm_width, rows);
        pixman_image_unref(strip);
        y += rows;
    }
}

/* Only matching swapchain buffers have a tag in the first row's padding.
   Never assume padding exists after the last row of a client allocation. */
static uint32_t hm_surface_token(pixman_image_t *image) {
    int w = pixman_image_get_width(image), h = pixman_image_get_height(image);
    if (w > 0 && w <= (int)HM_IMAGE_AXIS && h >= 2 && h <= (int)HM_IMAGE_AXIS &&
        pixman_image_get_stride(image) == w * 4 + (int)sizeof(struct hm_surface) &&
        (pixman_image_get_format(image) == PIXMAN_x8r8g8b8 || pixman_image_get_format(image) == PIXMAN_a8r8g8b8)) {
        struct hm_surface tag;
        memcpy(&tag, pixman_image_get_data(image) + w, sizeof tag);
        if (tag.magic == HM_SURFACE_MAGIC && tag.token && !(tag.token >> 31)) return tag.token;
    }
    return 0;
}

/* Transformed surfaces and offscreen Pixman passes need actual pixels. */
static pixman_image_t *hm_materialize(pixman_image_t *image) {
    uint32_t token = hm_registers ? hm_surface_token(image) : 0;
    if (!token) return image;
    if (hm_batch->count) hm_send(false);
    int w = pixman_image_get_width(image), h = pixman_image_get_height(image);
    pixman_image_t *copy = pixman_image_create_bits(pixman_image_get_format(image), w, h, NULL, 0);
    if (!copy) return image;
    int stride = pixman_image_get_stride(copy);
    for (int y = 0; y < h;) {
        hm_registers[HM_SURFACE_ROW / 4] = y;
        hm_registers[HM_SURFACE_READ / 4] = token;
        atomic_thread_fence(memory_order_seq_cst);
        int rows = hm_registers[HM_SURFACE_READ / 4] / (4 * w);
        if (rows <= 0 || rows > h - y) break;
        atomic_thread_fence(memory_order_acquire);
        for (int i = 0; i < rows; i++, y++)
            memcpy((uint8_t *)pixman_image_get_data(copy) + (size_t)y * stride, hm_batch->pixels + (size_t)i * w * 4, w * 4);
    }
    return copy;
}

static struct hm_draw *hm_add(uint32_t payload) {
    if (hm_batch->count == HM_MAX_DRAWS || hm_used + payload > HM_CAPACITY) hm_send(false);
    struct hm_draw *d = &hm_batch->draws[hm_batch->count++];
    *d = (struct hm_draw){ .offset = hm_used };
    hm_used += payload;
    return d;
}

static void hm_copy(uint32_t offset, pixman_image_t *src, int x, int y, int w, int h) {
    size_t pitch = pixman_image_get_stride(src);
    const uint8_t *from = (uint8_t *)pixman_image_get_data(src) + (size_t)y * pitch + (size_t)x * 4;
    uint8_t *to = (uint8_t *)hm_batch + offset;
    if (pitch == (size_t)w * 4) memcpy(to, from, pitch * h);
    else for (int row = 0; row < h; row++) memcpy(to + (size_t)row * w * 4, from + row * pitch, w * 4);
}

static void hm_forget(struct wlr_pixman_texture *texture) {
    if (!texture->henge_image) return;
    unsigned i = texture->henge_image - 1;
    *hm_add(0) = (struct hm_draw){ .flags = HM_DEFINE, .bgra = i };
    texture->henge_image = 0;
    pixman_region32_fini(&texture->henge_damage);
    hm_image_bytes -= hm_images[i].bytes;
    hm_images[i].texture = NULL;
    hm_images[i].bytes = 0;
}

/* Finds room for one more window without touching those in this frame. */
static bool hm_keep(struct wlr_pixman_texture *texture, uint32_t bytes) {
    for (;;) {
        unsigned slot = HM_IMAGES, oldest = HM_IMAGES;
        for (unsigned i = 0; i < HM_IMAGES; i++) {
            if (!hm_images[i].texture) {
                if (hm_images[i].shown != hm_frame) slot = i;
            } else if (hm_images[i].shown != hm_frame &&
                    (oldest == HM_IMAGES || hm_images[i].shown < hm_images[oldest].shown)) {
                oldest = i;
            }
        }
        if (slot < HM_IMAGES && hm_image_bytes + bytes <= HM_IMAGE_BYTES) {
            hm_images[slot].texture = texture;
            hm_images[slot].bytes = bytes;
            hm_image_bytes += bytes;
            texture->henge_image = slot + 1;
            return true;
        }
        if (oldest == HM_IMAGES) return false;
        hm_forget(hm_images[oldest].texture);
    }
}

/* Brings the part of the host's copy that is about to be shown up to date.
   Returns its number, or -1 when the pixels have to travel with the draw. */
static int hm_image(struct wlr_pixman_texture *texture, const struct wlr_box *part) {
    pixman_image_t *image = texture->image;
    int w = pixman_image_get_width(image), h = pixman_image_get_height(image);
    if (!texture->henge_image) {
        if (w <= 0 || h <= 0 || w > (int)HM_IMAGE_AXIS || h > (int)HM_IMAGE_AXIS ||
            !hm_keep(texture, 4 * w * h)) return -1;
        *hm_add(0) = (struct hm_draw){ .width = w, .height = h, .flags = HM_DEFINE, .bgra = texture->henge_image - 1 };
        pixman_region32_init_rect(&texture->henge_damage, 0, 0, w, h);
    }
    unsigned slot = texture->henge_image - 1;
    hm_images[slot].shown = hm_frame;
    int count;
    pixman_region32_t stale;
    pixman_region32_init(&stale);
    pixman_region32_intersect_rect(&stale, &texture->henge_damage, part->x, part->y, part->width, part->height);
    if (pixman_region32_n_rects(&stale) > 32) {
        pixman_box32_t all = *pixman_region32_extents(&stale);
        pixman_region32_fini(&stale);
        pixman_region32_init_rect(&stale, all.x1, all.y1, all.x2 - all.x1, all.y2 - all.y1);
    }
    const pixman_box32_t *boxes = pixman_region32_rectangles(&stale, &count);
    for (int i = 0; i < count; i++) {
        int x = boxes[i].x1, width = boxes[i].x2 - x;
        for (int y = boxes[i].y1; y < boxes[i].y2;) {
            int rows = boxes[i].y2 - y, room = (HM_CAPACITY - hm_used) / (4 * width);
            if (hm_batch->count == HM_MAX_DRAWS || (rows > room && room < 64)) {
                hm_send(false);
                room = hm_packet_rows(width);
            }
            if (rows > room) rows = room;
            struct hm_draw *d = hm_add(4 * width * rows);
            hm_copy(d->offset, image, x, y, width, rows);
            *d = (struct hm_draw){x, y, width, rows, d->offset, HM_UPLOAD, slot, 0};
            y += rows;
        }
    }
    pixman_region32_subtract(&texture->henge_damage, &texture->henge_damage, &stale);
    pixman_region32_fini(&stale);
    return slot;
}

/* From here the host keeps a client's own texture, even if the client exits.
   The client may write to the previous one again once this returns. */
void henge_texture_attach(struct wlr_pixman_texture *texture, pixman_image_t *image) {
    uint32_t last = texture->henge_surface;
    texture->henge_surface = hm_registers && image ? hm_surface_token(image) : 0;
    if (texture->henge_surface) hm_registers[HM_SURFACE_HOLD / 4] = texture->henge_surface;
    if (!last) return;
    hm_registers[HM_SURFACE_DONE / 4] = last;
    for (int i = 0; i < 1000 && !hm_registers[HM_SURFACE_DONE / 4]; i++)
        nanosleep(&(struct timespec){ .tv_nsec = 100000 }, NULL);
}

void henge_texture_destroy(struct wlr_pixman_texture *texture) {
    henge_texture_attach(texture, NULL);
    hm_forget(texture);
}

/* Gives the host the pointer's picture, or takes it away. */
bool henge_cursor(struct wlr_buffer *buffer, int hotspot_x, int hotspot_y) {
    hm_connect();
    if (!buffer) {
        hm_registers[HM_CURSOR / 4] = 0;
        return true;
    }
    void *data;
    uint32_t format;
    size_t stride;
    const uint32_t w = buffer->width, h = buffer->height;
    if (!w || !h || w > HM_CURSOR_AXIS || h > HM_CURSOR_AXIS ||
        !wlr_buffer_begin_data_ptr_access(buffer, WLR_BUFFER_DATA_PTR_ACCESS_READ, &data, &format, &stride)) return false;
    const bool fits = format == DRM_FORMAT_ARGB8888;
    if (fits) {
        if (hm_batch->count) hm_send(false);
        for (uint32_t y = 0; y < h; y++) memcpy(hm_batch->pixels + (size_t)y * w * 4, (uint8_t *)data + y * stride, w * 4);
        hm_registers[HM_CURSOR_HOTSPOT / 4] = hm_mode((uint16_t)hotspot_x, (uint16_t)hotspot_y);
        atomic_thread_fence(memory_order_release);
        hm_registers[HM_CURSOR / 4] = hm_mode(w, h);
    }
    wlr_buffer_end_data_ptr_access(buffer);
    return fits;
}

/* The host may not have received what the last frames sent. */
void henge_send_again(void) {
    for (unsigned i = 0; i < HM_IMAGES; i++) {
        struct wlr_pixman_texture *texture = hm_images[i].texture;
        if (!texture) continue;
        pixman_region32_fini(&texture->henge_damage);
        pixman_region32_init_rect(&texture->henge_damage, 0, 0, texture->wlr_texture.width, texture->wlr_texture.height);
    }
}

void henge_texture_update(struct wlr_pixman_texture *texture, const pixman_region32_t *damage) {
    if (!texture->henge_image) return;
    /* Damage scaled from surface to buffer can come out a pixel short. */
    pixman_region32_t grown;
    pixman_region32_init(&grown);
    wlr_region_expand(&grown, damage, 1);
    pixman_region32_union(&texture->henge_damage, &texture->henge_damage, &grown);
    pixman_region32_fini(&grown);
    pixman_region32_intersect_rect(&texture->henge_damage, &texture->henge_damage, 0, 0,
        texture->wlr_texture.width, texture->wlr_texture.height);
}

static uint32_t hm_channel(float value) {
    return (uint32_t)(fminf(1, fmaxf(0, value)) * 255 + 0.5f);
}

/* Clip before copying. Moving a pointer over a large window should cost
   only the old and new cursor rectangles. All coordinates here are pixels. */
static pixman_region32_t hm_visible(struct wlr_box dst, const pixman_region32_t *clip) {
    pixman_region32_t region;
    pixman_region32_init_rect(&region, dst.x, dst.y, dst.width, dst.height);
    pixman_region32_intersect_rect(&region, &region, 0, 0, hm_width, hm_height);
    if (clip) pixman_region32_intersect(&region, &region, clip);
    return region;
}

static void hm_draw(struct wlr_box dst, const pixman_region32_t *clip, uint32_t flags,
        uint32_t color, uint32_t alpha, pixman_image_t *src, int sx, int sy) {
    pixman_region32_t region = hm_visible(dst, clip);
    int count;
    const pixman_box32_t *rects = pixman_region32_rectangles(&region, &count);
    for (int i = 0; i < count; ++i) {
        int x = rects[i].x1, y = rects[i].y1;
        int w = rects[i].x2 - x, h = rects[i].y2 - y;
        /* Only pixel data needs splitting. Preserve the order of the clipped
           rectangles and present once, after all strips have been sent. */
        int rows = src ? (int)hm_packet_rows(w) : h;
        for (int dy = 0; dy < h; dy += rows) {
            int n = h - dy < rows ? h - dy : rows;
            struct hm_draw *d = hm_add(src ? 4 * w * n : 0);
            *d = (struct hm_draw){x, y + dy, w, n, d->offset, flags, color, alpha};
            if (src) hm_copy(d->offset, src, sx + x - dst.x, sy + y + dy - dst.y, w, n);
        }
    }
    pixman_region32_fini(&region);
}

/* Where output pixels come from, the same way as Pixman's transform. */
static struct hm_source hm_map(struct wlr_box dst, const struct wlr_fbox *src, enum wl_output_transform transform) {
    static const int cosine[] = {1, 0, -1, 0}, sine[] = {0, 1, 0, -1};
    unsigned turn = transform & 3;
    bool flip = transform & 4;
    double c = cosine[turn], s = sine[turn], w = src->width, h = src->height;
    double kx = (turn & 1 ? h : w) / dst.width, ky = (turn & 1 ? w : h) / dst.height;
    double tx = turn == 2 ? w : turn == 3 ? h : 0, ty = turn == 2 ? h : turn == 1 ? w : 0;
    double xx = c * kx, xy = -s * ky, yx = s * kx, yy = c * ky;
    double x = s * ty - c * tx, y = -s * tx - c * ty;
    if (flip) { x = w - x; xx = -xx; xy = -xy; }
    return (struct hm_source){
        .x = src->x + x - xx * dst.x - xy * dst.y, .y = src->y + y - yx * dst.x - yy * dst.y,
        .column = {xx, yx}, .row = {xy, yy},
    };
}

/* Pixels the host already has, at any size and angle. */
static void hm_draw_image(struct wlr_box dst, struct hm_source source, const pixman_region32_t *clip,
        uint32_t flags, uint32_t image, uint32_t alpha) {
    pixman_region32_t region = hm_visible(dst, clip);
    int count;
    const pixman_box32_t *rects = pixman_region32_rectangles(&region, &count);
    uint32_t offset = 0;
    for (int i = 0; i < count; ++i) {
        if (!offset || hm_batch->count == HM_MAX_DRAWS) {
            if (hm_batch->count == HM_MAX_DRAWS || hm_used + sizeof source > HM_CAPACITY) hm_send(false);
            offset = hm_used;
            hm_used += sizeof source;
            memcpy((uint8_t *)hm_batch + offset, &source, sizeof source);
        }
        *hm_add(0) = (struct hm_draw){rects[i].x1, rects[i].y1, rects[i].x2 - rects[i].x1, rects[i].y2 - rects[i].y1,
            offset, flags, image, alpha};
    }
    pixman_region32_fini(&region);
}

static bool hm_texture(const struct wlr_render_texture_options *options,
        pixman_image_t *image, struct wlr_box dst, const struct wlr_fbox *src) {
    int w = pixman_image_get_width(image), h = pixman_image_get_height(image);
    if (dst.width <= 0 || dst.height <= 0 ||
        src->width <= 0 || src->height <= 0 || src->x < 0 || src->y < 0 || src->x + src->width > w ||
        src->y + src->height > h || pixman_image_get_stride(image) <= 0)
        return false;
    uint32_t flags = options->blend_mode == WLR_RENDER_BLEND_MODE_NONE ? HM_COPY : 0;
    switch (pixman_image_get_format(image)) {
    case PIXMAN_a8r8g8b8: break;
    case PIXMAN_x8r8g8b8: flags |= HM_OPAQUE; break;
    case PIXMAN_a8b8g8r8: flags |= HM_SWAP_RB; break;
    case PIXMAN_x8b8g8r8: flags |= HM_OPAQUE | HM_SWAP_RB; break;
    default: return false;
    }
    struct wlr_pixman_texture *texture = wl_container_of(options->texture, texture, wlr_texture);
    uint32_t alpha = hm_channel(wlr_render_texture_options_get_alpha(options));
    bool exact = options->transform == WL_OUTPUT_TRANSFORM_NORMAL && src->width == dst.width && src->height == dst.height &&
        src->x == floor(src->x) && src->y == floor(src->y);
    if (options->filter_mode == WLR_SCALE_FILTER_NEAREST) flags |= HM_NEAREST;
    const struct hm_source from = hm_map(dst, src, options->transform);
    if (texture->henge_surface) {
        hm_draw_image(dst, from, options->clip, flags | HM_SURFACE, texture->henge_surface, alpha);
        return true;
    }
    pixman_region32_t region = hm_visible(dst, options->clip);
    const pixman_box32_t shown = *pixman_region32_extents(&region);
    pixman_region32_fini(&region);
    if (shown.x1 >= shown.x2 || shown.y1 >= shown.y2) return true;
    /* Scaling reads the neighbours of the pixels it shows. */
    double ax = from.x + from.column[0] * shown.x1 + from.row[0] * shown.y1, bx = from.x + from.column[0] * shown.x2 + from.row[0] * shown.y2;
    double ay = from.y + from.column[1] * shown.x1 + from.row[1] * shown.y1, by = from.y + from.column[1] * shown.x2 + from.row[1] * shown.y2;
    struct wlr_box part = { .x = floor(fmin(ax, bx)) - 1, .y = floor(fmin(ay, by)) - 1 };
    part.width = ceil(fmax(ax, bx)) + 1 - part.x;
    part.height = ceil(fmax(ay, by)) + 1 - part.y;
    /* Pointers, icons and labels are cheaper to send than to keep. */
    int kept = exact && !texture->henge_image && w * h < 16384 ? -1 : hm_image(texture, &part);
    if (kept >= 0) hm_draw_image(dst, from, options->clip, flags | HM_IMAGE, kept, alpha);
    else if (exact) hm_draw(dst, options->clip, flags & ~HM_NEAREST, 0, alpha, image, src->x, src->y);
    else return false;
    return true;
}

static void hm_solid(const struct wlr_render_rect_options *options, struct wlr_box box) {
    const struct wlr_render_color *c = &options->color;
    uint32_t color = hm_channel(c->b) | hm_channel(c->g) << 8 |
        hm_channel(c->r) << 16 | hm_channel(c->a) << 24;
    uint32_t flags = HM_SOLID | (options->blend_mode == WLR_RENDER_BLEND_MODE_NONE ? HM_COPY : 0);
    hm_draw(box, options->clip, flags, color, 255, NULL, 0, 0);
}
