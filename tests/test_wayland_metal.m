/* A real off-screen render. The VM owns only the upload area. */
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#include "wayland_metal.h"
#include "../tools/arch/metal-wire.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static void check(uint32_t actual, uint32_t expected) {
    if (actual != expected) {
        fprintf(stderr, "Wayland pixel got %08x, expected %08x\n", actual, expected);
        abort();
    }
}

static void resize_irq(void *context, int level) {
    *(int *)context = level;
}

static void test_modes(HvWayland *gpu, struct hm_packet *packet) {
    int interrupt = 0;
    hv_wayland_set_resize_irq(gpu, resize_irq, &interrupt);
    uint32_t original = hm_mode(HM_WIDTH, HM_HEIGHT);
    assert(hv_wayland_read(gpu, HM_VIEWPORT, 4) == original);
    assert(hv_wayland_read(gpu, HM_SCALED_VIEWPORT, 4) == original);
    hv_wayland_resize(gpu, 1376, 1032, 1);
    assert(!interrupt); /* The guest hasn't armed it yet. */
    hv_wayland_write(gpu, HM_VIEWPORT, original, 4);
    assert(interrupt); /* The requested size changed before its ack. */
    hv_wayland_write(gpu, HM_VIEWPORT, hm_mode(1376, 1032), 4);
    assert(!interrupt);
    hv_wayland_resize(gpu, 1376, 1032, 1);
    hv_wayland_resize(gpu, 0, 0, 1);
    hv_wayland_resize(gpu, 2048, 2048, 2);
    hv_wayland_resize(gpu, 1210, 834, 0);
    hv_wayland_resize(gpu, 1210, 834, 3);
    assert(!interrupt);
    hv_wayland_write(gpu, HM_OUTPUT, hm_mode(4096, 4096), 4);
    hv_wayland_write(gpu, HM_OUTPUT, hm_mode(4097, 320), 4);
    hv_wayland_write(gpu, HM_OUTPUT, 0, 4);
    assert(hv_wayland_read(gpu, HM_OUTPUT, 4) == original);

    uint32_t *frame = malloc(4 * HM_MAX_PIXELS);
    assert(frame);
    const uint32_t sizes[][3] = {
        {1032, 1376, 1}, {1376, 1032, 1}, {2048, 661, 1}, {864, 1253, 1}, {1920, 1080, 1},
        {1210, 834, 1}, {1210, 834, 2}, {1376, 1032, 2}, {1032, 1376, 2}, {704, 485, 2},
        {1408, 970, 2}, {1920, 1080, 2}, {2048, 640, 2}, {2048, 640, 1}
    };
    for (size_t i = 0; i < sizeof sizes / sizeof sizes[0]; ++i) {
        uint32_t lw = sizes[i][0], lh = sizes[i][1], scale = sizes[i][2];
        uint32_t viewport = hm_mode(lw, lh) | (scale == 2 ? HM_RETINA : 0);
        uint32_t w = lw * scale, h = lh * scale, mode = hm_mode(w, h);
        size_t bytes = 4 * w * h;
        hv_wayland_resize(gpu, lw, lh, scale);
        assert(interrupt && hv_wayland_read(gpu, HM_VIEWPORT, 4) == hm_mode(lw, lh));
        assert(hv_wayland_read(gpu, HM_SCALED_VIEWPORT, 4) == viewport);
        assert(hm_view_width(viewport) == lw && hm_view_height(viewport) == lh && hm_scale(viewport) == scale);
        hv_wayland_write(gpu, HM_SCALED_VIEWPORT, viewport ^ HM_RETINA, 4);
        assert(interrupt); /* A scale-only change must survive a stale ack. */
        hv_wayland_write(gpu, HM_SCALED_VIEWPORT, viewport, 4);
        assert(!interrupt);
        hv_wayland_write(gpu, HM_OUTPUT, mode, 4);
        assert(hv_wayland_read(gpu, HM_OUTPUT, 4) == mode);
        assert(hv_wayland_snapshot(gpu, (uint8_t *)frame, bytes, NULL, NULL));
        packet->count = 1;
        uint32_t limit = hm_packet_rows(w);
        assert(limit && sizeof(*packet) + 4 * w * limit <= HM_CAPACITY);
        for (uint32_t y = 0; y < h; y += limit) {
            uint32_t rows = h - y < limit ? h - y : limit;
            packet->draws[0] = (struct hm_draw){0, y, w, rows, sizeof(*packet), HM_OPAQUE, 0, 255};
            for (uint32_t row = 0; row < rows; ++row)
                memset(packet->pixels + 4 * w * row, 1 + (y + row) % 251, 4 * w);
            uint32_t present = y + rows == h ? HM_PRESENT : 0;
            hv_wayland_write(gpu, 0, present | (sizeof(*packet) + 4 * w * rows), 4);
        }
        packet->draws[0] = (struct hm_draw){w-1, h-1, 1, 1, 0, HM_SOLID, 0xff00aaff, 255};
        hv_wayland_write(gpu, 0, HM_PRESENT | sizeof(*packet), 4);
        packet->count = 2;
        packet->draws[0].bgra = 0xffffffff;
        packet->draws[1] = packet->draws[0];
        packet->draws[1].y = h;
        hv_wayland_write(gpu, 0, HM_PRESENT | sizeof(*packet), 4);
        uint32_t width = 0, height = 0;
        assert(hv_wayland_snapshot(gpu, (uint8_t *)frame, bytes - 1, NULL, NULL));
        assert(!hv_wayland_snapshot(gpu, (uint8_t *)frame, bytes, &width, &height));
        assert(width == w && height == h);
        for (uint32_t y = 0; y < h; ++y) {
            uint32_t color = 0xff000000 | 0x010101 * (1 + y % 251);
            check(frame[w * y], color);
            check(frame[w * (y + 1) - 2], color);
        }
        check(frame[w*h - 1], 0xff00aaff);
        assert(hv_wayland_read(gpu, 4, 4) == (h <= limit));
        if (h <= limit) assert(!memcmp(frame, packet->pixels, bytes));
        for (uint32_t y = 0; y < h; y += limit) {
            hv_wayland_write(gpu, HM_CAPTURE_ROW, y, 4);
            uint32_t rows = hv_wayland_read(gpu, HM_CAPTURE_ROW, 4);
            assert(rows == (h - y < limit ? h - y : limit));
            assert(!memcmp(frame + w * y, packet->pixels, 4 * w * rows));
        }
        hv_wayland_write(gpu, HM_CAPTURE_ROW, h, 4);
        assert(!hv_wayland_read(gpu, HM_CAPTURE_ROW, 4));
        hv_wayland_write(gpu, HM_CAPTURE_ROW, UINT32_MAX, 4);
        assert(!hv_wayland_read(gpu, HM_CAPTURE_ROW, 4));
    }
    free(frame);
    hv_wayland_resize(gpu, 2048, 640, 2);
    assert(interrupt);
    hv_wayland_write(gpu, HM_VIEWPORT, hm_mode(2048, 640), 4);
    assert(!interrupt); /* A pre-HiDPI guest may acknowledge just the logical dimensions. */
    hv_wayland_write(gpu, HM_VIEWPORT, 0, 4);
    hv_wayland_resize(gpu, HM_WIDTH, HM_HEIGHT, 1);
    assert(!interrupt);
    hv_wayland_set_resize_irq(gpu, NULL, NULL);
}

/* A program's window lives on the host. Only changes travel. */
static void test_images(HvWayland *gpu, struct hm_packet *packet, uint32_t *frame, size_t bytes) {
    enum { W = 2060, H = 1500 }; /* larger than the original protocol's cache */
    assert(hv_wayland_read(gpu, HM_FEATURES, 4) == (HM_HAS_IMAGES | HM_HAS_REFRESH | HM_HAS_CURSOR));
    uint32_t used = sizeof *packet, rows = 600;
    packet->count = 1;
    packet->draws[0] = (struct hm_draw){.width = W, .height = H, .flags = HM_DEFINE, .bgra = 5};
    hv_wayland_write(gpu, 0, used, 4);
    for (uint32_t y = 0; y < H; y += rows) {
        uint32_t n = H - y < rows ? H - y : rows, *px = (uint32_t *)packet->pixels;
        packet->draws[0] = (struct hm_draw){0, y, W, n, used, HM_UPLOAD, 5, 0};
        for (uint32_t i = 0; i < W * n; i++) px[i] = 0xff000000 | (y + i / W) << 12 | i % W;
        hv_wayland_write(gpu, 0, used + 4 * W * n, 4);
    }
    /* Move it, twice, then change one pixel: the last frame shows both. */
    struct hm_source *from = (struct hm_source *)packet->pixels;
    for (int x = 10; x <= 20; x += 10) {
        packet->count = 1;
        packet->draws[0] = (struct hm_draw){x, 30, 100, 50, used, HM_IMAGE | HM_COPY, 5, 255};
        *from = (struct hm_source){1960 - x, 1450 - 30, {1, 0}, {0, 1}};
        hv_wayland_write(gpu, 0, HM_PRESENT | (used + sizeof *from), 4);
    }
    packet->count = 3;
    packet->draws[0] = (struct hm_draw){1961, 1450, 1, 1, used + 48, HM_UPLOAD, 5, 0};
    packet->draws[1] = (struct hm_draw){20, 30, 100, 50, used, HM_IMAGE | HM_COPY, 5, 255};
    /* Half size, and the image's own last pixel without reading past it. */
    packet->draws[2] = (struct hm_draw){200, 30, 50, 25, used + 24, HM_IMAGE | HM_NEAREST | HM_COPY, 5, 255};
    memcpy(packet->pixels + 48, &(uint32_t){0xff123456}, 4);
    memcpy(packet->pixels + 24, &(struct hm_source){1960 - 2 * 200, 1450 - 2 * 30, {2, 0}, {0, 2}}, 24);
    hv_wayland_write(gpu, 0, HM_PRESENT | (used + 52), 4);
    assert(!hv_wayland_snapshot(gpu, (uint8_t *)frame, bytes, NULL, NULL));
    check(frame[30 * HM_WIDTH + 10], 0xff000000 | 1450 << 12 | 1960);
    check(frame[30 * HM_WIDTH + 20], 0xff000000 | 1450 << 12 | 1960);
    check(frame[30 * HM_WIDTH + 21], 0xff123456);
    check(frame[79 * HM_WIDTH + 119], 0xff000000 | 1499 << 12 | 2059);
    check(frame[31 * HM_WIDTH + 201], 0xff000000 | 1453 << 12 | 1963);
    check(frame[54 * HM_WIDTH + 249], 0xff000000 | 1499 << 12 | 2059);

    /* A quarter turn, flipped: output rows walk the image's columns. */
    packet->count = 1;
    packet->draws[0] = (struct hm_draw){300, 30, 40, 100, used, HM_IMAGE | HM_COPY, 5, 255};
    *from = (struct hm_source){1960 - 30, 1450 - 300, {0, 1}, {1, 0}};
    hv_wayland_write(gpu, 0, HM_PRESENT | (used + 24), 4);
    assert(!hv_wayland_snapshot(gpu, (uint8_t *)frame, bytes, NULL, NULL));
    check(frame[129 * HM_WIDTH + 302], 0xff000000 | 1452 << 12 | 2059);

    /* Bad numbers, sizes and offsets change nothing. */
    const struct hm_draw bad[] = {
        {0, 0, 1, 1, used, HM_IMAGE, HM_IMAGES, 255}, {0, 0, 1, 1, used, HM_IMAGE, 6, 255},
        {0, 0, 1, 1, used + 2, HM_IMAGE, 5, 255}, {0, 0, 1, 1, used + 32, HM_IMAGE, 5, 255},
        {0, 0, 1, 1, used, HM_IMAGE | HM_SURFACE, 5, 255}, {0, 0, 1, 1, used, HM_SURFACE, 1, 255},
        {0, 0, 5000, 1, 0, HM_DEFINE, 5, 0}, {0, 0, 1, 1, 0, HM_DEFINE, HM_IMAGES, 0},
        {W - 1, 0, 2, 1, used, HM_UPLOAD, 5, 0}, {UINT32_MAX, 0, 2, 1, used, HM_UPLOAD, 5, 0},
        {0, 0, 4096, 4096, used, HM_UPLOAD, 5, 0}, {0, 0, 1, 1, used, HM_UPLOAD | HM_DEFINE, 5, 0},
    };
    for (size_t i = 0; i < sizeof bad / sizeof bad[0]; i++) {
        packet->count = 1;
        packet->draws[0] = bad[i];
        hv_wayland_write(gpu, 0, HM_PRESENT | (used + 32), 4);
    }
    /* Freed images show nothing. */
    uint32_t *again = malloc(bytes);
    assert(again && !hv_wayland_snapshot(gpu, (uint8_t *)again, bytes, NULL, NULL));
    assert(!memcmp(frame, again, bytes));
    packet->count = 2;
    packet->draws[0] = (struct hm_draw){.flags = HM_DEFINE, .bgra = 5};
    packet->draws[1] = (struct hm_draw){0, 0, 1, 1, used, HM_IMAGE, 5, 255};
    hv_wayland_write(gpu, 0, HM_PRESENT | (used + 32), 4);
    assert(!hv_wayland_snapshot(gpu, (uint8_t *)again, bytes, NULL, NULL));
    assert(!memcmp(frame, again, bytes));
    free(again);
}

/* A client's own texture, larger than the original protocol allowed. */
static void test_surfaces(HvWayland *gpu, struct hm_packet *packet, uint32_t *frame, size_t bytes) {
    enum { W = 2000, H = 1000 };
    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm_sRGB
        width:W height:H mipmapped:NO];
    id<MTLTexture> texture = [device newTextureWithDescriptor:desc];
    uint32_t *px = malloc(4 * W * H);
    for (int i = 0; i < W * H; i++) px[i] = 0xff000000 | i;
    [texture replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:px bytesPerRow:4 * W];
    /* An older compositor would show only the tag of one this large. */
    hv_wayland_write(gpu, HM_SURFACE_ENABLE, HM_MAGIC, 4);
    assert(!hv_wayland_share_texture(gpu, (__bridge void *)texture));
    hv_wayland_write(gpu, HM_SURFACE_ENABLE, HM_ANY_SIZE, 4);
    uint32_t token = hv_wayland_share_texture(gpu, (__bridge void *)texture);
    assert(token);
    /* Two windows show it, and stay whole when its client exits. */
    hv_wayland_write(gpu, HM_SURFACE_HOLD, token, 4);
    hv_wayland_write(gpu, HM_SURFACE_HOLD, token, 4);
    hv_wayland_unshare_texture(gpu, token);
    uint32_t used = sizeof *packet;
    for (int left = 1; left >= 0; left--) {
        packet->count = 2;
        packet->draws[0] = (struct hm_draw){0, 0, 10, 10, 0, HM_SOLID, 0xff000000, 255};
        packet->draws[1] = (struct hm_draw){0, 0, 10, 10, used, HM_SURFACE, token, 255};
        *(struct hm_source *)packet->pixels = (struct hm_source){W - 10, H - 10, {1, 0}, {0, 1}};
        hv_wayland_write(gpu, 0, HM_PRESENT | (used + 24), 4);
        assert(!hv_wayland_snapshot(gpu, (uint8_t *)frame, bytes, NULL, NULL));
        check(frame[9 * HM_WIDTH + 9], 0xff000000 | (W * H - 1));
        hv_wayland_write(gpu, HM_SURFACE_DONE, token, 4);
        for (int wait = 0; !hv_wayland_read(gpu, HM_SURFACE_DONE, 4); wait++) { assert(wait < 1000); usleep(100); }
    }
    hv_wayland_write(gpu, 0, HM_PRESENT | (used + 24), 4);
    assert(!hv_wayland_snapshot(gpu, (uint8_t *)frame, bytes, NULL, NULL));
    check(frame[9 * HM_WIDTH + 9], 0xff000000); /* now it is gone */
    /* A compositor that exits lets go of everything. */
    for (int i = 0; i < 200; i++) {
        token = hv_wayland_share_texture(gpu, (__bridge void *)texture);
        assert(token);
        if (i % 2) hv_wayland_write(gpu, HM_SURFACE_HOLD, token, 4);
        hv_wayland_unshare_texture(gpu, token);
        if (i % 50 == 49) {
            hv_wayland_write(gpu, 4, 1, 4);
            hv_wayland_write(gpu, HM_SURFACE_ENABLE, HM_ANY_SIZE, 4);
        }
    }
    free(px);
}

static _Atomic int raised;
static void refresh_irq(void *context, int level) { raised = level; }

static _Atomic int hurried;
static void hurry(void *context) { hurried++; }

/* Takes a frame at every refresh, or lets some pass, and returns the pace at the end. */
static uint32_t animate(HvWayland *gpu, int refreshes, int pass) {
    for (int i = 0; i < refreshes; i++) {
        hv_wayland_write(gpu, HM_REFRESH, 1, 4);
        for (int wait = 0; !raised; wait++) { assert(wait < 1000); usleep(100); }
        hv_wayland_write(gpu, HM_REFRESH, 0, 4);
        if (pass) usleep(hv_wayland_read(gpu, HM_REFRESH_PERIOD, 4) / 1000 * pass);
    }
    return hv_wayland_read(gpu, HM_REFRESH_PERIOD, 4);
}

/* One interrupt per request, at an even pace, and none when nobody asks. */
static void test_refresh(HvWayland *gpu) {
    hv_wayland_set_resize_irq(gpu, refresh_irq, NULL);
    hv_wayland_set_hurry(gpu, hurry, NULL);
    usleep(50000);
    assert(!raised && !hv_wayland_read(gpu, HM_REFRESH, 4));
    for (int i = 0; i < 10; i++) {
        hv_wayland_write(gpu, HM_REFRESH, 1, 4);
        for (int wait = 0; !raised; wait++) { assert(wait < 1000); usleep(100); }
        assert(hv_wayland_read(gpu, HM_REFRESH, 4) == 1);
        hv_wayland_write(gpu, HM_REFRESH, 0, 4);
        assert(!raised && !hv_wayland_read(gpu, HM_REFRESH, 4));
    }
    assert(hv_wayland_read(gpu, HM_REFRESH_PERIOD, 4) == 16666666);
    assert(hv_wayland_read(gpu, HM_REFRESH_AGE, 4) < 1000000000);
    usleep(200000); /* the clock stops */
    assert(!raised);
    hurried = 0;
    assert(animate(gpu, 100, 0) == 8333333 && hurried > 10); /* An animation that fills 60 gets 120, and fast CPUs, */
    assert(animate(gpu, 60, 1) == 16666666);  /* until it cannot keep up. */
    hurried = 0;
    assert(animate(gpu, 40, 0) == 16666666 && !hurried);  /* It waits before it tries again. */
    usleep(200000);
    assert(!raised);
    hv_wayland_input(gpu); /* and starts again, faster under a finger */
    hv_wayland_write(gpu, HM_REFRESH, 3000, 4);
    usleep(30000);
    assert(raised && hv_wayland_read(gpu, HM_REFRESH_PERIOD, 4) == 8333333);
    hv_wayland_write(gpu, HM_REFRESH, 0, 4);
    hv_wayland_save_battery(gpu, 1); /* unless that is to save the battery, even while it runs */
    hurried = 0;
    hv_wayland_input(gpu);
    assert(animate(gpu, 20, 0) == 16666666 && hurried <= 1);
    for (int i = 0; i < 3; i++) { /* A bumpy animation meanwhile is no reason to wait longer afterwards. */
        animate(gpu, 40, 0);
        animate(gpu, 20, 2);
    }
    hv_wayland_save_battery(gpu, 0);
    assert(animate(gpu, 100, 0) == 8333333);
    for (int i = 0; i < 8; i++) { /* but not for frames that keep missing it */
        hv_wayland_write(gpu, HM_REFRESH, 9000, 4);
        usleep(30000);
        assert(raised && (i || hv_wayland_read(gpu, HM_REFRESH_PERIOD, 4) == 8333333));
        if (i < 7) hv_wayland_write(gpu, HM_REFRESH, 0, 4);
    }
    assert(hv_wayland_read(gpu, HM_REFRESH_PERIOD, 4) == 16666666);
    hv_wayland_write(gpu, HM_REFRESH, 0, 4);
    /* A resize keeps the line up when a refresh is acknowledged. */
    uint32_t view = hv_wayland_read(gpu, HM_SCALED_VIEWPORT, 4);
    hv_wayland_write(gpu, HM_SCALED_VIEWPORT, view, 4);
    hv_wayland_resize(gpu, 900, 700, 1);
    hv_wayland_write(gpu, HM_REFRESH, 0, 4);
    assert(raised);
    hv_wayland_write(gpu, HM_SCALED_VIEWPORT, hm_mode(900, 700), 4);
    assert(!raised);
    hv_wayland_resize(gpu, HM_WIDTH, HM_HEIGHT, 1);
    hv_wayland_write(gpu, HM_SCALED_VIEWPORT, 0, 4);
    hv_wayland_set_resize_irq(gpu, NULL, NULL);
}

/* The pointer is a layer of its own: moving it draws nothing. */
static void test_cursor(HvWayland *gpu, struct hm_packet *packet) {
    CAMetalLayer *screen = [CAMetalLayer layer];
    screen.bounds = CGRectMake(0, 0, HM_WIDTH / 2, HM_HEIGHT / 2);
    screen.drawableSize = CGSizeMake(HM_WIDTH, HM_HEIGHT);
    hv_wayland_set_layer(gpu, (__bridge void *)screen);
    assert(hv_wayland_read(gpu, HM_FEATURES, 4) & HM_HAS_CURSOR);
    memset(packet->pixels, 0xff, 32 * 24 * 4);
    hv_wayland_write(gpu, HM_CURSOR_HOTSPOT, 4 << 16 | 6, 4);
    hv_wayland_write(gpu, HM_CURSOR, 32 << 16 | 24, 4);
    hv_wayland_write(gpu, HM_CURSOR_AT, 104 << 16 | 206, 4);
    usleep(100000);
    CALayer *cursor = screen.sublayers.firstObject;
    assert(cursor && !cursor.hidden && cursor.contents);
    assert(CGRectEqualToRect(cursor.frame, CGRectMake(50, 100, 16, 12)));
    /* It may hang over the left and top edges, and a size out of range changes nothing. */
    hv_wayland_write(gpu, HM_CURSOR_AT, 0, 4);
    hv_wayland_write(gpu, HM_CURSOR, (HM_CURSOR_AXIS + 1) << 16 | 24, 4);
    usleep(100000);
    assert(!cursor.hidden && CGPointEqualToPoint(cursor.frame.origin, CGPointMake(-2, -3)));
    /* The iPad moves it at once. Linux repeating that late does not pull it back, */
    int w = HM_WIDTH, h = HM_HEIGHT;
    hv_wayland_pointer(gpu, 0.25, 0.5);
    hv_wayland_pointer(gpu, 0.5, 0.5);
    CGPoint led = cursor.position;
    assert(fabs(led.x - (w / 2 - 4) * (HM_WIDTH / 2.0) / w) < 1);
    hv_wayland_write(gpu, HM_CURSOR_AT, (uint32_t)(w / 4 + 1) << 16 | (uint32_t)(h / 2), 4);
    usleep(50000);
    assert(CGPointEqualToPoint(cursor.position, led));
    /* but Linux putting it elsewhere does, and so does a later return. */
    hv_wayland_write(gpu, HM_CURSOR_AT, 104 << 16 | 206, 4);
    usleep(50000);
    assert(!CGPointEqualToPoint(cursor.position, led));
    usleep(250000);
    hv_wayland_write(gpu, HM_CURSOR_AT, (uint32_t)(w / 2) << 16 | (uint32_t)(h / 2), 4);
    usleep(50000);
    assert(fabs(cursor.position.x - led.x) < 1);
    hv_wayland_write(gpu, HM_CURSOR, 0, 4);
    usleep(100000);
    assert(cursor.hidden);
    hv_wayland_set_layer(gpu, NULL);
    usleep(100000);
    assert(!cursor.superlayer);
}

int main(void) {
    struct hm_packet *packet = calloc(1, HM_CAPACITY);
    size_t bytes = HM_WIDTH * HM_HEIGHT * 4;
    uint32_t *frame = calloc(1, bytes);
    assert(packet && frame);
    HvWayland *gpu = hv_wayland_create((uint8_t *)packet);
    assert(gpu && !hv_wayland_active(gpu));
    assert(hv_wayland_read(gpu, 0, 4) == HM_MAGIC);
    assert(!hv_wayland_read(NULL, 0, 4));
    assert(!hv_wayland_read(gpu, 4, 4));
    assert(!hv_wayland_read(gpu, 0, 8));

    packet->count = 3;
    packet->draws[0] = (struct hm_draw){0, 0, HM_WIDTH, HM_HEIGHT, 0, HM_SOLID, 0xff0000ff, 255};
    packet->draws[1] = (struct hm_draw){6, 8, 2, 1, sizeof(*packet), 0, 0, 255};
    packet->draws[2] = (struct hm_draw){0, 0, 2, 1, sizeof(*packet), HM_OPAQUE | HM_SWAP_RB, 0, 255};
    uint32_t colors[] = {0x80800000, 0xff00ff00};
    memcpy(packet->pixels, colors, sizeof colors);
    uint32_t submit = HM_PRESENT | (sizeof(*packet) + sizeof colors);
    hv_wayland_write(gpu, 0, submit, 4);
    memset(packet, 0, sizeof(*packet) + sizeof colors); /* immediately reusable */
    hv_wayland_drain(gpu);
    assert(hv_wayland_active(gpu) && hv_wayland_painted(gpu));
    assert(!hv_wayland_snapshot(gpu, (uint8_t *)frame, bytes, NULL, NULL));
    check(frame[0], 0xff000080);
    check(frame[1], 0xff00ff00);
    check(frame[8 * HM_WIDTH + 6], 0xff80007f);
    check(frame[8 * HM_WIDTH + 7], 0xff00ff00);
    check(frame[HM_WIDTH * HM_HEIGHT - 1], 0xff0000ff);

    packet->count = 1;
    packet->draws[0] = (struct hm_draw){6, 8, 1, 1, 0, HM_SOLID, 0xffffffff, 255};
    hv_wayland_write(gpu, 0, submit, 4);
    hv_wayland_drain(gpu);
    assert(!hv_wayland_snapshot(gpu, (uint8_t *)frame, bytes, NULL, NULL));
    check(frame[8 * HM_WIDTH + 6], 0xffffffff);
    check(frame[8 * HM_WIDTH + 7], 0xff00ff00);

    /* A bad command rejects the entire batch and leaves the target intact. */
    packet->draws[0].bgra = 0xff000000;
    packet->count = 2;
    packet->draws[1] = (struct hm_draw){0, 0, 3, 1, sizeof(*packet), 0, 0, 255};
    hv_wayland_write(gpu, 0, submit, 4);
    packet->draws[1].offset = UINT32_MAX;
    hv_wayland_write(gpu, 0, submit, 4);
    packet->draws[1].flags = HM_SOLID;
    packet->draws[1].x = UINT32_MAX;
    hv_wayland_write(gpu, 0, submit, 4);
    packet->count = HM_MAX_DRAWS + 1;
    hv_wayland_write(gpu, 0, submit, 4);
    hv_wayland_write(gpu, 0, HM_CAPACITY + 1u, 4);
    assert(!hv_wayland_snapshot(gpu, (uint8_t *)frame, bytes, NULL, NULL));
    check(frame[8 * HM_WIDTH + 6], 0xffffffff);
    /* A window can be drawn repeatedly while only its position changes.
       Overwriting a slot cannot change a preceding draw still on the GPU. */
    packet->count = 1;
    memcpy(packet->pixels, colors, sizeof colors);
    hv_wayland_write(gpu, HM_SLOT_REG + 4, sizeof colors, 4);
    packet->draws[0] = (struct hm_draw){60, 80, 1, 1, HM_SLOT_BYTES + 4, HM_CACHED, 2, 255};
    hv_wayland_write(gpu, 0, HM_PRESENT | sizeof(*packet), 4);
    memset(packet->pixels, 255, sizeof colors);
    hv_wayland_write(gpu, HM_SLOT_REG + 4, sizeof colors, 4);
    packet->draws[0].x = 61;
    hv_wayland_write(gpu, 0, HM_PRESENT | sizeof(*packet), 4);
    packet->draws[0].offset += 4; /* end of slot contents */
    packet->draws[0].x = 60;
    hv_wayland_write(gpu, 0, HM_PRESENT | sizeof(*packet), 4);
    assert(!hv_wayland_snapshot(gpu, (uint8_t *)frame, bytes, NULL, NULL));
    check(frame[80 * HM_WIDTH + 60], 0xff00ff00);
    check(frame[80 * HM_WIDTH + 61], 0xffffffff);
    assert(hv_wayland_read(gpu, 4, 4) == 1 && !memcmp(frame, packet->pixels, bytes));
    test_images(gpu, packet, frame, bytes);
    test_surfaces(gpu, packet, frame, bytes);
    test_refresh(gpu);
    test_cursor(gpu, packet);
    test_modes(gpu, packet);
    hv_wayland_write(gpu, 4, 1, 4);
    hv_wayland_drain(gpu);
    assert(!hv_wayland_active(gpu) && !hv_wayland_painted(gpu));
    /* A black screen with a pointer on it is not a desktop yet. */
    memset(packet, 0, sizeof *packet);
    packet->count = 1; /* on the cleared, 2048x640 screen test_modes leaves */
    packet->draws[0] = (struct hm_draw){100, 0, 64, 64, 0, HM_SOLID, 0xffffffff, 255};
    hv_wayland_write(gpu, 0, HM_PRESENT | sizeof(*packet), 4);
    hv_wayland_drain(gpu);
    assert(hv_wayland_active(gpu) && !hv_wayland_painted(gpu));
    packet->draws[0] = (struct hm_draw){0, 0, 2048, 640, 0, HM_SOLID, 0xff203040, 255};
    hv_wayland_write(gpu, 0, HM_PRESENT | sizeof(*packet), 4);
    hv_wayland_drain(gpu);
    assert(hv_wayland_painted(gpu));
    hv_wayland_destroy(gpu);
    free(packet);
    free(frame);
    puts("Wayland Metal composition, live resizing, damage, snapshots and invalid packets passed");
    return 0;
}
