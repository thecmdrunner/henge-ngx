/* Included in the private headless backend. The UIO file descriptor is
   readable on a host window change and at the refresh after a frame, so a
   static desktop stays idle. */
#include <fcntl.h>
#include <sys/mman.h>
#include <unistd.h>
#include "metal-wire.h"
#include "render/pixman.h"

/* labwc creates a temporary fallback output during startup. Destroying
   that output must leave the real desktop's interrupt armed. */
static unsigned hm_listeners;
/* What programs hear about the screen, in mHz. Frames also come at 60 Hz,
   which is an even two of these. */
#define HM_RATE 120000

static void hm_detach(struct wlr_headless_output *output) {
    if (!output->viewport) return;
    if (--hm_listeners == 0) output->viewport[HM_VIEWPORT / 4] = 0;
    if (output->resize) wl_event_source_remove(output->resize);
    munmap((void *)output->viewport, sysconf(_SC_PAGESIZE));
    close(output->display_fd);
    output->viewport = NULL;
}

/* A frame that ended waits for the screen's next refresh. The timer only
   runs out when the screen isn't refreshing, as when the iPad is locked. */
static bool hm_wait(struct wlr_headless_output *output) {
    if (!output->viewport || !(output->viewport[HM_FEATURES / 4] & HM_HAS_REFRESH)) return false;
    /* A resize can end a second frame before the first one's refresh. */
    if (output->waiting) {
        struct wlr_output_event_present skipped = { .commit_seq = output->waiting_seq };
        wlr_output_send_present(&output->wlr_output, &skipped);
    }
    output->viewport[HM_REFRESH / 4] = henge_frame_time();
    output->waiting = true;
    output->waiting_seq = output->wlr_output.commit_seq + 1;
    wl_event_source_timer_update(output->frame_timer, 100);
    return true;
}

/* The GPU dropped a frame, as iPadOS does to an app in the background. */
static void hm_redraw(struct wlr_output *output) {
    henge_send_again();
    pixman_region32_t all;
    pixman_region32_init_rect(&all, 0, 0, output->width, output->height);
    struct wlr_output_event_damage event = { .output = output, .damage = &all };
    wl_signal_emit_mutable(&output->events.damage, &event);
    pixman_region32_fini(&all);
}

static void hm_refreshed(struct wlr_headless_output *output) {
    if (output->viewport && output->viewport[HM_LOST / 4]) hm_redraw(&output->wlr_output);
    if (!output->waiting) return;
    output->waiting = false;
    wl_event_source_timer_update(output->frame_timer, 0);
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    int64_t at = now.tv_sec * INT64_C(1000000000) + now.tv_nsec -
        (output->viewport ? output->viewport[HM_REFRESH_AGE / 4] : 0);
    struct wlr_output_event_present event = {
        .commit_seq = output->waiting_seq,
        .when = { .tv_sec = at / 1000000000, .tv_nsec = at % 1000000000 },
        .presented = true,
        .seq = ++output->refreshes,
        .refresh = output->viewport ? (int)output->viewport[HM_REFRESH_PERIOD / 4] : 0,
        .flags = WLR_OUTPUT_PRESENT_VSYNC,
    };
    wlr_output_send_present(&output->wlr_output, &event);
    wlr_output_send_frame(&output->wlr_output);
}

static uint32_t hm_requested(struct wlr_headless_output *output) {
    /* A host predating HiDPI returns zero for the new register. */
    uint32_t reg = HM_SCALED_VIEWPORT / 4;
    uint32_t mode = output->viewport[reg];
    if (!mode) {
        reg = HM_VIEWPORT / 4;
        mode = output->viewport[reg];
    }
    if (!hm_valid_viewport(hm_view_width(mode), hm_view_height(mode))) return 0;
    /* Ack exactly what we read. A newer size or scale keeps the IRQ high. */
    output->viewport[reg] = mode;
    const uint32_t enable = 1;
    if (write(output->display_fd, &enable, sizeof enable) != sizeof enable) return 0;
    return mode;
}

static int hm_resize(int fd, uint32_t mask, void *data) {
    struct wlr_headless_output *output = data;
    uint32_t events;
    if (!(mask & WL_EVENT_READABLE) || read(fd, &events, sizeof events) != sizeof events) {
        hm_detach(output);
        return 0;
    }
    const bool refreshed = output->viewport[HM_REFRESH / 4];
    if (refreshed) output->viewport[HM_REFRESH / 4] = 0;
    const uint32_t mode = hm_requested(output);
    if (refreshed) hm_refreshed(output);
    if (!mode) {
        hm_detach(output);
        return 0;
    }
    struct wlr_output *screen = &output->wlr_output;
    int scale = hm_scale(mode);
    int width = hm_view_width(mode) * scale, height = hm_view_height(mode) * scale;
    if (screen->width != width || screen->height != height || screen->scale != scale) {
        struct wlr_output_state state;
        wlr_output_state_init(&state);
        wlr_output_state_set_custom_mode(&state, width, height, HM_RATE);
        if (screen->scale != scale) wlr_output_state_set_scale(&state, scale);
        wlr_output_send_request_state(screen, &state);
        wlr_output_state_finish(&state);
    }
    return 0;
}

static void hm_attach(struct wlr_headless_output *output, struct wlr_output_state *state,
        unsigned *width, unsigned *height) {
    int fd = open("/dev/henge-metal", O_RDWR | O_CLOEXEC | O_NONBLOCK);
    if (fd < 0) return;
    long page = sysconf(_SC_PAGESIZE);
    void *reg = mmap(NULL, page, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (reg == MAP_FAILED || *(volatile uint32_t *)reg != HM_MAGIC) {
        if (reg != MAP_FAILED) munmap(reg, page);
        close(fd);
        return;
    }
    output->display_fd = fd;
    output->viewport = reg;
    ++hm_listeners;
    output->resize = wl_event_loop_add_fd(output->backend->event_loop, fd, WL_EVENT_READABLE, hm_resize, output);
    uint32_t mode = output->resize ? hm_requested(output) : 0;
    if (!mode) {
        hm_detach(output);
        return;
    }
    *width = hm_view_width(mode) * hm_scale(mode);
    *height = hm_view_height(mode) * hm_scale(mode);
    wlr_output_state_set_scale(state, hm_scale(mode));
}

/* Sessions made for software cursors turn hardware ones off. */
static void hm_use_cursor(struct wlr_headless_output *output) {
    if (output->viewport && output->viewport[HM_FEATURES / 4] & HM_HAS_CURSOR) output->wlr_output.software_cursor_locks = 0;
}

static bool hm_set_cursor(struct wlr_headless_output *output, struct wlr_buffer *buffer, int hotspot_x, int hotspot_y) {
    if (!output->viewport || !(output->viewport[HM_FEATURES / 4] & HM_HAS_CURSOR)) return false;
    return henge_cursor(buffer, hotspot_x, hotspot_y);
}

static void hm_move_cursor(struct wlr_headless_output *output, int x, int y) {
    if (output->viewport) output->viewport[HM_CURSOR_AT / 4] = hm_mode((uint16_t)x, (uint16_t)y);
}
