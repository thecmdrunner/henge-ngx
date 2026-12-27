/* Henge's Linux display. wlroots submits premultiplied surface rectangles
   in painter's order. A persistent Metal render target keeps undamaged
   pixels between frames. No timer or framebuffer polling while idle. */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#include <TargetConditionals.h>
#if TARGET_OS_IPHONE
#import <QuartzCore/CADisplayLink.h>
#endif
#include <os/lock.h>
#include <stdatomic.h>
#include <unistd.h>
#include "wayland_metal.h"
#include "../tools/arch/metal-wire.h"

/* One draw with one instance per clipped region. The host fixes the entire
   shader and pipeline. The guest supplies only checked pixels and rectangles. */
static NSString *const source =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "struct Rect { uint4 bounds; uint4 paint; };\n"
     "struct V { float4 position [[position]]; uint index [[flat]]; };\n"
     "vertex V place(uint v [[vertex_id]], uint i [[instance_id]],"
     "               const device Rect *rects [[buffer(0)]], constant float2 &size [[buffer(1)]]) {\n"
     "    uint4 b = rects[i].bounds;\n"
     "    float2 p = float2(b.xy) + float2(b.zw) * float2(v & 1, v >> 1);\n"
     "    return V{float4(p / size * float2(2,-2) + float2(-1,1), 0, 1), i};\n"
     "}\n"
     "fragment float4 paint(V v [[stage_in]], const device Rect *rects [[buffer(0)]],"
     "                      const device uint *pixels [[buffer(1)]], const device uint *cache [[buffer(2)]]) {\n"
     "    Rect r = rects[v.index];\n"
     "    uint4 a = r.paint;\n"
     "    uint2 xy = min(uint2(v.position.xy) - r.bounds.xy, r.bounds.zw - 1);\n"
     "    uint p = a.z;\n"
     "    if (a.y & 16u) p = cache[(a.x >> 2) + xy.y * a.z + xy.x];\n"
     "    else if (!(a.y & 1u)) p = pixels[(a.x >> 2) + xy.y * r.bounds.z + xy.x];\n"
     "    float4 c = float4((p >> 16) & 255u, (p >> 8) & 255u, p & 255u, p >> 24) / 255.0f;\n"
     "    if (a.y & 8u) c = c.bgra;\n"
     "    if (a.y & 2u) c.a = 1.0f;\n"
     "    c *= float(a.w) / 255.0f;\n"
     "    if (a.y & 4u) c.a = 1.0f;\n"
     "    return c;\n"
     "}\n"
     "struct Source { packed_float2 origin, column, row; };\n"
     "fragment float4 paint_image(V v [[stage_in]], const device Rect *rects [[buffer(0)]],"
     "                            const device uchar *packet [[buffer(1)]], texture2d<float> image [[texture(0)]]) {\n"
     "    constexpr sampler smooth(filter::linear, address::clamp_to_edge, coord::pixel);\n"
     "    uint4 a = rects[v.index].paint;\n"
     "    Source s = *(const device Source *)(packet + a.x);\n"
     "    float2 p = float2(s.origin) + v.position.x * float2(s.column) + v.position.y * float2(s.row);\n"
     "    bool exact = all(abs(float2(s.column)) + abs(float2(s.row)) == 1.0f);\n"
     "    float4 c;\n"
     "    if ((a.y & 128u) || exact)\n"
     "        c = image.read(uint2(clamp(p, float2(0), float2(image.get_width(), image.get_height()) - 1)));\n"
     "    else c = image.sample(smooth, p);\n"
     "    if (a.y & 8u) c = c.bgra;\n"
     "    if (a.y & 2u) c.a = 1.0f;\n"
     "    c *= float(a.w) / 255.0f;\n"
     "    if (a.y & 4u) c.a = 1.0f;\n"
     "    return c;\n"
     "}\n";

enum { MAX_SURFACES = 63, IN_FLIGHT = 3 };

/* Frame timing, on request only. One record per frame, written out as CSV:
   when the guest's first packet and its present arrived, how long the guest
   waited in our registers, and when the frame was encoded, done and shown. */
enum { TRACE_FRAMES = 1 << 14 };
struct frame_trace {
    double first, submit, encoded, drawable, done, shown;
    double stall, import;
    uint32_t packets, imports;
    uint64_t bytes;
};
struct trace {
    _Atomic uint32_t points;
    struct point_trace { double when; int x, y, linux; } point[TRACE_FRAMES];
    _Atomic uint32_t count;
    struct frame_trace open, frames[TRACE_FRAMES];
};

enum { LED = 32 };
@interface HengeWaylandDisplay : NSObject {
@public
    uint8_t *upload;
    id<MTLDevice> device;
    id<MTLCommandQueue> queue;
    id<MTLRenderPipelineState> pipeline, imagePipeline;
    id<MTLTexture> desktop;
    id<MTLBuffer> cache;
    uint32_t cached[HM_SLOTS]; /* lengths of the most recently queued uploads */
    dispatch_queue_t work;
    dispatch_semaphore_t slots;
    _Atomic bool active, painted, failed, closing, acceptsSurfaces, anySize;
    id<MTLBuffer> staging[IN_FLIGHT]; /* copies of the guest's packets, reused so a frame allocates nothing */
    _Atomic uint32_t stagingUsed;
    id<MTLTexture> kept[HM_IMAGES]; /* on the work queue */
    uint64_t keptBytes;
    BOOL changed; /* drawn since the last present */
    id<MTLTexture> images[MAX_SURFACES];
    uint32_t tokens[MAX_SURFACES], sequence, readback;
    _Atomic uint64_t moved; /* bytes of pixels the guest sent since the pace was last judged */
    uint32_t holds[MAX_SURFACES]; /* windows of the compositor that show this client texture */
    BOOL gone[MAX_SURFACES]; /* the client has destroyed it */
    uint64_t lastUse[MAX_SURFACES], released; /* packets */
    _Atomic uint64_t submitted, finished;
    uint32_t viewport, mode, capturedRows, surfaceRow;
    void (*resizeIRQ)(void *, int);
    void *irqContext;
    void (*hurry)(void *);
    void *hurryContext;
    os_unfair_lock irqLock;
    BOOL resized, armed, refreshed; /* under irqLock */
    uint32_t period; /* nanoseconds between refreshes */
    double refreshedAt; /* under irqLock */
    unsigned skipped; /* refreshes since a request, while frames wait for the screen */
    _Atomic int drawing, showing; /* frames the guest sent, and frames on their way to the screen */
    _Atomic double input; /* when a finger or pointer last moved */
    _Atomic double slowUntil; /* frames too heavy for 120 Hz */
    _Atomic bool saving; /* 60 Hz at most, for the battery */
    double cost; /* recent seconds of guest work for a frame */
    int slowFrames; /* in a row on the GPU */
    _Atomic bool lost;
    unsigned errors;
    id pacer; /* HengePacer */
    dispatch_queue_t pointer;
    CALayer *cursor; /* on the pointer queue, inside the screen's layer */
    CGPoint cursorAt, cursorHotspot; /* in output pixels, under irqLock */
    BOOL cursorMoving; /* under irqLock */
    struct led { CGPoint at; double when; } led[LED]; /* where the iPad has put it, under irqLock */
    unsigned leads;
    CGPoint nextHotspot;
    BOOL listening;
    BOOL initialized;
    uint64_t frames, rectangles, bytes, imports, importedBytes;
    struct trace *_Atomic tracer; /* never freed while the display exists */
}
@property(atomic, strong) CAMetalLayer *layer;
@end
@interface HengeWaylandDisplay (Refresh)
- (void)askForRefresh;
@end
@interface HengeWaylandDisplay (Pointer)
- (void)change:(void (^)(void))block;
- (void)moveCursor;
- (void)placeCursor;
- (void)showCursor:(CGImageRef)image hotspot:(CGPoint)hotspot;
@end

@implementation HengeWaylandDisplay
- (BOOL)allocateDesktop:(uint32_t)size {
    MTLTextureDescriptor *texture = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                width:size >> 16 height:size & 0xffff mipmapped:NO];
    texture.storageMode = MTLStorageModeShared;
    texture.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    id<MTLTexture> replacement = [device newTextureWithDescriptor:texture];
    if (!replacement) return NO;
    desktop = replacement;
    initialized = NO;
    return YES;
}

- (instancetype)init {
    if (!(self = [super init])) return nil;
    device = MTLCreateSystemDefaultDevice();
    queue = [device newCommandQueue];
    if (!queue) return nil;
    NSError *error = nil;
    id<MTLLibrary> lib = [device newLibraryWithSource:source options:nil error:&error];
    MTLRenderPipelineDescriptor *desc = [MTLRenderPipelineDescriptor new];
    desc.vertexFunction = [lib newFunctionWithName:@"place"];
    desc.fragmentFunction = [lib newFunctionWithName:@"paint"];
    MTLRenderPipelineColorAttachmentDescriptor *color = desc.colorAttachments[0];
    color.pixelFormat = MTLPixelFormatBGRA8Unorm;
    color.blendingEnabled = YES;
    color.sourceRGBBlendFactor = color.sourceAlphaBlendFactor = MTLBlendFactorOne;
    color.destinationRGBBlendFactor = color.destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    if (desc.vertexFunction && desc.fragmentFunction)
        pipeline = [device newRenderPipelineStateWithDescriptor:desc error:&error];
    desc.fragmentFunction = [lib newFunctionWithName:@"paint_image"];
    if (pipeline && desc.fragmentFunction)
        imagePipeline = [device newRenderPipelineStateWithDescriptor:desc error:&error];
    if (!imagePipeline) {
        fprintf(stderr, "henge: Wayland pipeline unavailable: %s\n", error.localizedDescription.UTF8String);
        return nil;
    }
    viewport = mode = hm_mode(HM_WIDTH, HM_HEIGHT);
    cache = [device newBufferWithLength:HM_SLOT_BYTES * HM_SLOTS options:MTLResourceStorageModePrivate];
    if (!cache || ![self allocateDesktop:mode]) return nil;
    irqLock = OS_UNFAIR_LOCK_INIT;
    period = NSEC_PER_SEC / 60;
    slots = dispatch_semaphore_create(IN_FLIGHT);
    work = dispatch_queue_create("co.hartl.henge.wayland", DISPATCH_QUEUE_SERIAL);
    pointer = dispatch_queue_create("co.hartl.henge.pointer",
        dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
    cursor = [CALayer layer];
    cursor.anchorPoint = CGPointZero;
    cursor.zPosition = 1;
    cursor.hidden = YES;
    return self;
}

/* The compositor's first frames are black with a pointer on them. The desktop
   counts as painted once most of a coarse grid of pixels has a colour. */
static bool has_picture(id<MTLTexture> texture) {
    enum { GRID = 8 };
    int lit = 0;
    for (int i = 0; i < GRID * GRID; i++) {
        uint32_t pixel = 0;
        NSUInteger x = (2 * (i % GRID) + 1) * texture.width / (2 * GRID);
        NSUInteger y = (2 * (i / GRID) + 1) * texture.height / (2 * GRID);
        [texture getBytes:&pixel bytesPerRow:4 * texture.width fromRegion:MTLRegionMake2D(x, y, 1, 1) mipmapLevel:0];
        lit += (pixel & 0xffffff) != 0;
    }
    return lit > GRID * GRID / 2;
}

/* After the desktop is on its way to the GPU: a free drawable can take a
   refresh, and clients wait for the desktop's work to finish. */
- (void)present:(struct frame_trace *)trace {
    CAMetalLayer *target = self.layer;
    if (!target || closing) return;
    CGSize size = CGSizeMake(desktop.width, desktop.height);
    if (!CGSizeEqualToSize(target.drawableSize, size)) target.drawableSize = size;
    double asked = trace ? CACurrentMediaTime() : 0;
    id<CAMetalDrawable> drawable = [target nextDrawable];
    if (trace) trace->drawable = CACurrentMediaTime() - asked;
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    if (!cb || !drawable || target != self.layer || drawable.texture.width != desktop.width ||
        drawable.texture.height != desktop.height) {
        changed = YES; /* the next frame shows this one too */
        return;
    }
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    [blit copyFromTexture:desktop toTexture:drawable.texture];
    [blit endEncoding];
    showing++;
    [drawable addPresentedHandler:^(id<MTLDrawable> d) {
        self->showing--;
        if (trace) trace->shown = d.presentedTime;
    }];
    [cb presentDrawable:drawable];
    [cb commit];
}

- (id<MTLTexture>)textureFor:(const struct hm_draw *)r {
    if (r->flags & HM_IMAGE) return kept[r->bgra];
    unsigned i = (r->bgra & 63) - 1;
    @synchronized (self) {
        return i < MAX_SURFACES && tokens[i] == r->bgra ? images[i] : nil;
    }
}

/* Kept images change before anything is drawn. The guest never replaces one
   that an earlier rectangle of the same frame still shows. */
- (void)update:(id<MTLBuffer>)packet count:(uint32_t)count with:(id<MTLCommandBuffer>)cb {
    const struct hm_draw *draws = ((const struct hm_packet *)packet.contents)->draws;
    id<MTLBlitCommandEncoder> blit = nil;
    for (uint32_t i = 0; i < count; i++) {
        const struct hm_draw *r = &draws[i];
        if (!(r->flags & (HM_DEFINE | HM_UPLOAD))) continue;
        id<MTLTexture> image = kept[r->bgra];
        if (r->flags & HM_DEFINE) {
            keptBytes -= 4 * image.width * image.height;
            kept[r->bgra] = image = nil;
            uint64_t size = 4ull * r->width * r->height;
            if (!size || keptBytes + size > HM_IMAGE_BYTES) continue;
            MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                width:r->width height:r->height mipmapped:NO];
            desc.storageMode = MTLStorageModePrivate;
            desc.usage = MTLTextureUsageShaderRead;
            kept[r->bgra] = [device newTextureWithDescriptor:desc];
            if (kept[r->bgra]) keptBytes += size;
            continue;
        }
        if (!image || r->x + r->width > image.width || r->y + r->height > image.height) continue;
        if (!blit) blit = [cb blitCommandEncoder];
        [blit copyFromBuffer:packet sourceOffset:r->offset sourceBytesPerRow:4 * r->width
             sourceBytesPerImage:4 * r->width * r->height sourceSize:MTLSizeMake(r->width, r->height, 1)
                   toTexture:image destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(r->x, r->y, 0)];
    }
    [blit endEncoding];
}

- (void)render:(id<MTLBuffer>)packet length:(size_t)length count:(uint32_t)count present:(BOOL)present slot:(int)slot
        number:(uint64_t)number trace:(struct frame_trace *)trace {
    unsigned staged = 0;
    while (staging[staged] != packet) staged++;
    id<MTLCommandBuffer> cb = closing || failed ? nil : [queue commandBuffer];
    if (!cb) {
        failed = true;
        finished = number;
        stagingUsed &= ~(1u << staged);
        dispatch_semaphore_signal(slots);
        return;
    }
    if (slot >= 0) {
        /* Serial command buffers order a replacement after any draws
           still sampling the old slot, without a CPU/GPU wait. */
        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        [blit copyFromBuffer:packet sourceOffset:0 toBuffer:cache destinationOffset:slot * HM_SLOT_BYTES size:length];
        [blit endEncoding];
        bytes += length;
    } else if (count) {
        [self update:packet count:count with:cb];
        const struct hm_draw *draws = ((const struct hm_packet *)packet.contents)->draws;
        MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture = desktop;
        pass.colorAttachments[0].loadAction = initialized ? MTLLoadActionLoad : MTLLoadActionClear;
        pass.colorAttachments[0].storeAction = MTLStoreActionStore;
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
        id<MTLRenderCommandEncoder> encoder = nil;
        id<MTLTexture> bound = nil;
        for (uint32_t i = 0, end; i < count; i = end) {
            end = i + 1;
            uint32_t kind = draws[i].flags & (HM_DEFINE | HM_UPLOAD | HM_IMAGE | HM_SURFACE);
            if (kind & (HM_DEFINE | HM_UPLOAD)) continue;
            id<MTLTexture> image = kind ? [self textureFor:&draws[i]] : nil;
            if (kind && !image) continue;
            /* One instanced draw for each run of rectangles from the same place. */
            while (end < count && (draws[end].flags & (HM_DEFINE | HM_UPLOAD | HM_IMAGE | HM_SURFACE)) == kind &&
                   (!kind || draws[end].bgra == draws[i].bgra)) end++;
            if (!encoder) {
                encoder = [cb renderCommandEncoderWithDescriptor:pass];
                float size[2] = {(float)desktop.width, (float)desktop.height};
                [encoder setVertexBuffer:packet offset:offsetof(struct hm_packet, draws) atIndex:0];
                [encoder setVertexBytes:size length:sizeof size atIndex:1];
                [encoder setFragmentBuffer:packet offset:offsetof(struct hm_packet, draws) atIndex:0];
                [encoder setFragmentBuffer:packet offset:0 atIndex:1];
                [encoder setFragmentBuffer:cache offset:0 atIndex:2];
            }
            if (i == 0 || image != bound || !kind) [encoder setRenderPipelineState:kind ? imagePipeline : pipeline];
            if (image && image != bound) [encoder setFragmentTexture:image atIndex:0];
            bound = image;
            [encoder drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4
                      instanceCount:end - i baseInstance:i];
            changed = YES;
        }
        [encoder endEncoding];
        if (encoder) initialized = YES;
        bytes += length;
        rectangles += count;
    }
    if (present && !changed) present = NO; /* A frame without damage leaves the screen as it is. */
    if (present) changed = NO;
    if (trace) trace->encoded = CACurrentMediaTime();
    id<MTLTexture> shown = present && initialized && !painted ? desktop : nil;
    [cb addCompletedHandler:^(id<MTLCommandBuffer> buffer) {
        if (trace) trace->done = CACurrentMediaTime();
        if (shown && has_picture(shown)) self->painted = true;
        if (buffer.status == MTLCommandBufferStatusError) [self dropped:buffer.error];
        else self->errors = 0;
        /* The first frames after a pause find the GPU at its lowest speed. */
        self->slowFrames = buffer.GPUEndTime - buffer.GPUStartTime > 0.007 ? self->slowFrames + 1 : 0;
        if (self->slowFrames > 5) self->slowUntil = CACurrentMediaTime() + 1;
        self->finished = number;
        self->stagingUsed &= ~(1u << staged);
        dispatch_semaphore_signal(self->slots);
    }];
    [cb commit];
    if (present && initialized) {
        if (!frames++) fprintf(stderr, "henge: Wayland composed on Metal (%zux%zu)\n",
                               (size_t)desktop.width, (size_t)desktop.height);
        active = true;
        [self present:trace];
    }
}

/* iPadOS refuses work from an app in the background. The guest draws
   everything again at the next refresh, once there is one. */
- (void)dropped:(NSError *)error {
    fprintf(stderr, "henge: Wayland Metal error: %s\n", error.localizedDescription.UTF8String);
    if (error.code == MTLCommandBufferErrorAccessRevoked || ++errors > 100) { failed = true; return; }
    lost = true;
    [self askForRefresh];
}

/* Call with the display locked. */
- (void)dropSurface:(unsigned)i {
    images[i] = nil;
    tokens[i] = 0;
    holds[i] = 0;
    gone[i] = NO;
    lastUse[i] = 0;
}
@end

HvWayland *hv_wayland_create(uint8_t *upload) {
    if (getenv("HV_ARCH_METAL") && !atoi(getenv("HV_ARCH_METAL"))) return NULL;
    @autoreleasepool {
        HengeWaylandDisplay *d = [HengeWaylandDisplay new];
        if (!d) return NULL;
        d->upload = upload;
        return (__bridge_retained HvWayland *)d;
    }
}

/* Packets already sent can still draw the texture, and they are drawn in this queue. */
static void drop_after_draws(HengeWaylandDisplay *d, uint32_t token) {
    unsigned i = (token & 63) - 1;
    dispatch_async(d->work, ^{
        @synchronized (d) {
            if (d->tokens[i] != token) return;
            if (d->holds[i]) d->gone[i] = YES;
            else [d dropSurface:i];
        }
    });
}

/* Vulkan and wlroots run on independent vCPUs. Retain the texture across
   each import, even if the client concurrently destroys its swapchain. */
uint32_t hv_wayland_share_texture(HvWayland *display, void *texture) {
    HengeWaylandDisplay *d = (__bridge HengeWaylandDisplay *)display;
    id<MTLTexture> t = (__bridge id<MTLTexture>)texture;
    if (!d || !d->acceptsSurfaces || d->failed || d->closing || !t ||
        t.device != d->device || t.textureType != MTLTextureType2D || t.sampleCount != 1 ||
        t.width > (d->anySize ? HM_IMAGE_AXIS : HM_WIDTH) || t.height > (d->anySize ? HM_IMAGE_AXIS : HM_HEIGHT) ||
        t.framebufferOnly || !(t.usage & MTLTextureUsageShaderRead) ||
        (t.pixelFormat != MTLPixelFormatBGRA8Unorm && t.pixelFormat != MTLPixelFormatBGRA8Unorm_sRGB))
        return 0;
    /* Pixels pass through as they are, like those of any other window. */
    if (t.pixelFormat == MTLPixelFormatBGRA8Unorm_sRGB) t = [t newTextureViewWithPixelFormat:MTLPixelFormatBGRA8Unorm];
    if (!t) return 0;
    @synchronized (d) {
        for (unsigned i = 0; i < MAX_SURFACES; ++i) {
            if (d->images[i]) continue;
            d->images[i] = t;
            d->tokens[i] = ((++d->sequence & 0x1ffffffu) << 6) | (i + 1);
            return d->tokens[i];
        }
    }
    return 0;
}

void hv_wayland_unshare_texture(HvWayland *display, uint32_t token) {
    HengeWaylandDisplay *d = (__bridge HengeWaylandDisplay *)display;
    unsigned i = (token & 63) - 1;
    if (!d || i >= MAX_SURFACES) return;
    @synchronized (d) {
        if (d->tokens[i] != token) return;
        /* A window on the screen keeps its last frame until it has another. */
        if (d->holds[i]) d->gone[i] = YES;
        else drop_after_draws(d, token);
    }
}

static uint32_t import_texture(HengeWaylandDisplay *d, uint32_t token, unsigned slot) {
    unsigned i = (token & 63) - 1;
    if (i >= MAX_SURFACES || !d->acceptsSurfaces) return 0;
    id<MTLTexture> t;
    @synchronized (d) {
        if (d->tokens[i] != token) return 0;
        t = d->images[i];
    }
    if (!t) return 0;
    __block uint32_t result = 0;
    dispatch_sync(d->work, ^{
        @autoreleasepool {
            if (d->closing || d->failed) return;
            bool readback = slot == HM_SLOTS;
            NSUInteger row = 4 * t.width, first = readback ? d->surfaceRow : 0;
            if (first >= t.height || (!readback && (t.width > HM_WIDTH || t.height > HM_HEIGHT))) return;
            NSUInteger rows = readback ? MIN(t.height - first, hm_packet_rows((uint32_t)t.width)) : t.height;
            NSUInteger len = row * rows;
            id<MTLBuffer> target = readback ?
                [d->device newBufferWithLength:len options:MTLResourceStorageModeShared] : d->cache;
            if (!target) return;
            id<MTLCommandBuffer> cb = [d->queue commandBuffer];
            id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
            if (!blit) return;
            [blit copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,first,0)
                  sourceSize:MTLSizeMake(t.width,rows,1) toBuffer:target
                  destinationOffset:readback ? 0 : slot * HM_SLOT_BYTES
                  destinationBytesPerRow:row destinationBytesPerImage:len];
            [blit endEncoding];
            [cb commit];
            /* wl_buffer.release permits immediate reuse by the client. */
            [cb waitUntilCompleted];
            if (cb.status != MTLCommandBufferStatusCompleted) return;
            if (readback) memcpy(d->upload + sizeof(struct hm_packet), target.contents, len);
            else {
                if (!d->imports++) fprintf(stderr, "henge: Wayland importing Metal textures directly\n");
                d->importedBytes += len;
            }
            result = (uint32_t)len;
        }
    });
    return result;
}

/* The compositor shows a client's texture from here to its release. */
static void hold_surface(HengeWaylandDisplay *d, uint32_t token) {
    unsigned i = (token & 63) - 1;
    if (i >= MAX_SURFACES) return;
    @synchronized (d) {
        if (d->tokens[i] == token) d->holds[i]++;
    }
}

/* wl_buffer.release lets the client draw into its texture again. The guest
   asks until the last packet that read it has left the GPU, almost always
   once. Never wait here: this register holds up the VM's other devices. */
static void release_surface(HengeWaylandDisplay *d, uint32_t token) {
    unsigned i = (token & 63) - 1;
    d->released = 0;
    if (i >= MAX_SURFACES) return;
    @synchronized (d) {
        if (d->tokens[i] != token) return;
        d->released = d->lastUse[i];
        if (d->holds[i] && !--d->holds[i] && d->gone[i]) drop_after_draws(d, token);
    }
}

/* Numbered when the guest sends a packet, not when it is encoded. */
static void use_surfaces(HengeWaylandDisplay *d, const struct hm_packet *packet, uint64_t number) {
    for (uint32_t n = 0; n < packet->count; n++) {
        if (!(packet->draws[n].flags & HM_SURFACE)) continue;
        uint32_t token = packet->draws[n].bgra;
        unsigned i = (token & 63) - 1;
        @synchronized (d) {
            if (i < MAX_SURFACES && d->tokens[i] == token) d->lastUse[i] = number;
        }
    }
}

/* A new size and a screen refresh share the display's one interrupt. */
static void update_irq(HengeWaylandDisplay *d, int resized, int armed, int refreshed) {
    os_unfair_lock_lock(&d->irqLock);
    if (resized >= 0) d->resized = resized;
    if (armed >= 0) d->armed = armed;
    if (refreshed >= 0) d->refreshed = refreshed;
    if (d->resizeIRQ) d->resizeIRQ(d->irqContext, d->resized || d->refreshed);
    os_unfair_lock_unlock(&d->irqLock);
}

enum { NO_FRAME, FRAME, LATE_FRAME };
/* The screen refreshed. Returns whether a frame was waiting for it. */
static int refresh(HengeWaylandDisplay *d, double period, double when) {
    if (period > 0) d->period = (uint32_t)(period * 1e9);
    os_unfair_lock_lock(&d->irqLock);
    int waiting = d->armed ? LATE_FRAME : NO_FRAME;
    /* A frame takes 17 ms to reach the screen, one refresh at 60 Hz and two
       at 120, or three after a late one. More in line would stay in line, and
       lag behind the finger for as long as it moves: sit one out. With nobody
       to notice the lag, a longer line hides late frames instead. */
    int most = (period < 0.012 ? 3 : 1) + (when - d->input < 1 ? 0 : 2);
    bool behind = d->drawing + d->showing > most;
    if (waiting && (!behind || ++d->skipped > 3)) {
        waiting = FRAME;
        d->skipped = 0;
        d->armed = NO;
        d->refreshed = YES;
        d->refreshedAt = when;
        if (d->resizeIRQ) d->resizeIRQ(d->irqContext, 1);
    }
    os_unfair_lock_unlock(&d->irqLock);
    return waiting;
}

/* Tells the guest when the screen refreshes, while it has frames to show.
   What someone moves follows a 120 Hz screen, if its frames fit. So does an
   animation that fills 60 and then keeps up, unless a program draws it in
   software, which takes several times the power. Video and the rest get an
   even 60, and a still desktop stops the clock. */
@interface HengePacer : NSObject {
@public
    __weak HengeWaylandDisplay *display;
    _Atomic bool running;
    double used;
    int rate;
    int ticks, frames; /* of the last half second */
    BOOL keepsUp;
    double evenUntil, wait; /* before an animation may try 120 again */
#if TARGET_OS_IPHONE
    CADisplayLink *link;
    CFRunLoopRef loop;
#else
    dispatch_queue_t clock;
    dispatch_source_t timer;
#endif
}
@end
@implementation HengePacer
- (instancetype)initWithDisplay:(HengeWaylandDisplay *)d {
    if (!(self = [super init])) return nil;
    display = d;
    wait = 1;
#if TARGET_OS_IPHONE
    dispatch_semaphore_t ready = dispatch_semaphore_create(0);
    NSThread *thread = [[NSThread alloc] initWithBlock:^{
        self->link = [CADisplayLink displayLinkWithTarget:self selector:@selector(tick)];
        self->link.paused = YES;
        [self->link addToRunLoop:NSRunLoop.currentRunLoop forMode:NSRunLoopCommonModes];
        self->loop = (CFRunLoopRef)CFRetain(CFRunLoopGetCurrent());
        dispatch_semaphore_signal(ready);
        CFRunLoopRun(); /* until the link, its only source, is gone */
    }];
    thread.name = @"henge screen refresh";
    thread.qualityOfService = NSQualityOfServiceUserInteractive;
    [thread start];
    dispatch_semaphore_wait(ready, DISPATCH_TIME_FOREVER);
#else
    dispatch_queue_attr_t high = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
    clock = dispatch_queue_create("co.hartl.henge.refresh", high);
    timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, DISPATCH_TIMER_STRICT, clock);
    __weak HengePacer *me = self;
    dispatch_source_set_event_handler(timer, ^{ [me tick]; });
    dispatch_source_set_timer(timer, DISPATCH_TIME_FOREVER, DISPATCH_TIME_FOREVER, 0);
    dispatch_activate(timer);
#endif
    return self;
}

- (void)setRate:(int)hz {
    if (rate == hz) return;
    rate = hz;
#if TARGET_OS_IPHONE
    if (hz) link.preferredFrameRateRange = hz > 60 ? CAFrameRateRangeMake(80, 120, 120) : CAFrameRateRangeMake(60, 60, 60);
    link.paused = !hz;
#else
    uint64_t step = hz ? NSEC_PER_SEC / hz : DISPATCH_TIME_FOREVER;
    dispatch_source_set_timer(timer, hz ? dispatch_time(DISPATCH_TIME_NOW, step) : DISPATCH_TIME_FOREVER, step, 0);
#endif
}

- (int)wanted {
    HengeWaylandDisplay *d = display;
    double now = CACurrentMediaTime();
    return d && !d->saving && now > d->slowUntil && (keepsUp || now - d->input < (rate > 60 ? 1 : 0.25)) ? 120 : 60;
}

- (void)count:(BOOL)frame at:(double)now slow:(BOOL)slow {
    HengeWaylandDisplay *d = display;
    if (d->saving) { /* 60 Hz by choice says nothing about 120 */
        keepsUp = NO;
        ticks = frames = 0;
        d->moved = 0;
        return;
    }
    ticks++;
    frames += frame;
    if (!(slow && keepsUp) && ticks < rate / 2) return;
    uint64_t moved = atomic_exchange(&d->moved, 0);
    BOOL full = !slow && frames * 10 >= ticks * 9 && moved < (uint64_t)frames * (4u << 20);
    ticks = frames = 0;
    if (full) {
        if (rate > 60) wait = MAX(1, wait / 2);
        keepsUp = now > evenUntil;
    } else if (keepsUp) {
        keepsUp = NO;
        evenUntil = now + wait;
        wait = MIN(30, 2 * wait);
    }
}

- (void)tick {
    HengeWaylandDisplay *d = display;
    if (!d || !rate) return;
    double now = CACurrentMediaTime();
#if TARGET_OS_IPHONE
    double step = link.targetTimestamp - link.timestamp, when = link.timestamp;
#else
    double step = 1.0 / rate, when = now;
#endif
    int waiting = refresh(d, step, when);
    if (waiting) used = now;
    /* Untouched, the guest soon runs on slow CPUs, where frames miss a 120 Hz refresh. */
    if (waiting && rate > 60 && d->hurry) d->hurry(d->hurryContext);
    [self count:waiting == FRAME at:now slow:now < d->slowUntil];
    if (now - used < 0.1) { [self setRate:[self wanted]]; return; }
    [self setRate:0];
    keepsUp = NO;
    ticks = frames = 0;
    running = false;
    os_unfair_lock_lock(&d->irqLock);
    bool armed = d->armed; /* asked for between the check and the pause */
    os_unfair_lock_unlock(&d->irqLock);
    if (armed) [self resume];
}

- (void)resume {
    if (atomic_exchange(&running, true)) return;
    dispatch_block_t go = ^{
        self->used = CACurrentMediaTime();
        [self setRate:[self wanted]];
    };
#if TARGET_OS_IPHONE
    CFRunLoopPerformBlock(loop, kCFRunLoopCommonModes, go);
    CFRunLoopWakeUp(loop);
#else
    dispatch_async(clock, go);
#endif
}

- (void)stop {
#if TARGET_OS_IPHONE
    CFRunLoopPerformBlock(loop, kCFRunLoopCommonModes, ^{ [self->link invalidate]; CFRunLoopStop(self->loop); });
    CFRunLoopWakeUp(loop);
#else
    dispatch_source_cancel(timer);
#endif
}
@end

@implementation HengeWaylandDisplay (Refresh)
- (void)askForRefresh {
    update_irq(self, -1, 1, 0);
    @synchronized (self) {
        if (!pacer) pacer = [[HengePacer alloc] initWithDisplay:self];
    }
    [(HengePacer *)pacer resume];
}
@end

/* The pointer moves on its own, between and without Linux's frames, as the iPad's does. */
@implementation HengeWaylandDisplay (Pointer)
/* On the pointer queue. Only the last of several positions matters. */
- (void)moveCursor {
    os_unfair_lock_lock(&irqLock);
    CGPoint at = CGPointMake(cursorAt.x - cursorHotspot.x, cursorAt.y - cursorHotspot.y);
    cursorMoving = NO;
    os_unfair_lock_unlock(&irqLock);
    CALayer *screen = cursor.superlayer;
    uint32_t width = mode >> 16;
    CGFloat scale = screen && width ? screen.bounds.size.width / width : 1;
    cursor.affineTransform = CGAffineTransformMakeScale(scale, scale);
    cursor.position = CGPointMake(at.x * scale, at.y * scale);
}

- (void)change:(void (^)(void))block {
    dispatch_async(pointer, ^{
        @autoreleasepool {
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            block();
            [CATransaction commit];
        }
    });
}

- (void)placeCursor {
    os_unfair_lock_lock(&irqLock);
    BOOL first = !cursorMoving;
    cursorMoving = YES;
    os_unfair_lock_unlock(&irqLock);
    if (first) [self change:^{ [self moveCursor]; }];
}

- (void)showCursor:(CGImageRef)image hotspot:(CGPoint)hotspot {
    id contents = (__bridge id)image;
    CGSize size = image ? CGSizeMake(CGImageGetWidth(image), CGImageGetHeight(image)) : CGSizeZero;
    [self change:^{
        self->cursor.hidden = !contents;
        if (!contents) return;
        os_unfair_lock_lock(&self->irqLock);
        self->cursorHotspot = hotspot;
        os_unfair_lock_unlock(&self->irqLock);
        self->cursor.contents = contents;
        self->cursor.bounds = CGRectMake(0, 0, size.width, size.height);
        [self moveCursor];
    }];
}
@end

static void trace_point(HengeWaylandDisplay *d, CGPoint at, int linux) {
    struct trace *t = d->tracer;
    uint32_t i = t ? t->points++ : TRACE_FRAMES;
    if (i < TRACE_FRAMES) t->point[i] = (struct point_trace){CACurrentMediaTime(), (int)at.x, (int)at.y, linux};
}

/* Under irqLock. Whether Linux only repeats, in its own rounding, where the
   iPad has just put the pointer. Anywhere else, Linux moved it. */
static bool has_led(HengeWaylandDisplay *d, CGPoint at) {
    double now = CACurrentMediaTime();
    for (unsigned i = 0; i < LED; i++)
        if (d->led[i].when > now - 0.25 && fabs(d->led[i].at.x - at.x) <= 2 && fabs(d->led[i].at.y - at.y) <= 2) return true;
    return false;
}

static CGImageRef cursor_image(const uint8_t *pixels, uint32_t width, uint32_t height) {
    CFDataRef copy = CFDataCreate(NULL, pixels, 4 * width * height);
    CGDataProviderRef provider = copy ? CGDataProviderCreateWithCFData(copy) : NULL;
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGImageRef image = provider ? CGImageCreate(width, height, 8, 32, 4 * width, space,
        (CGBitmapInfo)kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little, provider, NULL, true,
        kCGRenderingIntentDefault) : NULL;
    CGColorSpaceRelease(space);
    if (provider) CGDataProviderRelease(provider);
    if (copy) CFRelease(copy);
    return image;
}

void hv_wayland_set_resize_irq(HvWayland *display, void (*irq)(void *, int), void *context) {
    HengeWaylandDisplay *d = (__bridge HengeWaylandDisplay *)display;
    if (!d) return;
    d->resizeIRQ = irq;
    d->irqContext = context;
}

void hv_wayland_set_hurry(HvWayland *display, void (*hurry)(void *), void *context) {
    HengeWaylandDisplay *d = (__bridge HengeWaylandDisplay *)display;
    if (!d) return;
    d->hurryContext = context;
    d->hurry = hurry;
}

void hv_wayland_save_battery(HvWayland *display, int saving) {
    HengeWaylandDisplay *d = (__bridge HengeWaylandDisplay *)display;
    if (d) d->saving = saving;
}

void hv_wayland_resize(HvWayland *display, uint32_t width, uint32_t height, uint32_t scale) {
    HengeWaylandDisplay *d = (__bridge HengeWaylandDisplay *)display;
    if (!d || !hm_valid_viewport(width, height) || (scale != 1 && scale != 2)) return;
    uint32_t viewport = hm_mode(width, height) | (scale == 2 ? HM_RETINA : 0);
    os_unfair_lock_lock(&d->irqLock);
    bool changed = d->viewport != viewport;
    d->viewport = viewport;
    os_unfair_lock_unlock(&d->irqLock);
    if (changed && d->listening) update_irq(d, 1, -1, -1);
}

static uint32_t snapshot_rows(HengeWaylandDisplay *d, uint8_t *bgra, size_t bytes, uint32_t y,
                              bool partial, uint32_t *width, uint32_t *height);

uint64_t hv_wayland_read(void *opaque, uint64_t off, unsigned size) {
    HengeWaylandDisplay *d = (__bridge HengeWaylandDisplay *)opaque;
    if (!d || d->failed || size != 4) return 0;
    if (off == 4) {
        /* Synchronous only when a Linux client explicitly captures the
           output. The guest cannot supply a readback address or length. */
        return hv_wayland_snapshot(opaque, d->upload + sizeof(struct hm_packet),
                                   HM_CAPACITY - sizeof(struct hm_packet), NULL, NULL) == 0;
    }
    if (off == HM_VIEWPORT) return d->viewport & ~HM_RETINA;
    if (off == HM_SCALED_VIEWPORT) return d->viewport;
    if (off == HM_CAPTURE_ROW) return d->capturedRows;
    if (off == HM_OUTPUT) return d->mode;
    if (off == HM_FEATURES) return HM_HAS_IMAGES | HM_HAS_REFRESH | HM_HAS_CURSOR;
    if (off == HM_REFRESH) return d->refreshed;
    if (off == HM_REFRESH_PERIOD) return d->period;
    if (off == HM_REFRESH_AGE) return (uint32_t)(MIN(1, MAX(0, CACurrentMediaTime() - d->refreshedAt)) * 1e9);
    if (off == HM_LOST) return atomic_exchange(&d->lost, false);
    if (off == HM_SURFACE_READ) return d->readback;
    if (off == HM_SURFACE_DONE) return d->finished >= d->released;
    if (off >= HM_SURFACE_REG && off < HM_SURFACE_READ && !(off & 3))
        return d->cached[(off - HM_SURFACE_REG) / 4];
    return off == 0 ? HM_MAGIC : 0;
}

/* Validate the immutable Metal allocation, never the live shared mapping.
   Each accepted command is bounded by the submitted pixel payload as well
   as the host render target. */
static bool valid_packet(const struct hm_packet *packet, size_t length, const uint32_t cached[HM_SLOTS], uint32_t mode) {
    if (packet->count > HM_MAX_DRAWS) return false;
    const uint32_t width = mode >> 16, height = mode & 0xffff;
    for (uint32_t i = 0; i < packet->count; i++) {
        const struct hm_draw *r = &packet->draws[i];
        if (r->flags & (HM_DEFINE | HM_UPLOAD)) {
            bool define = r->flags & HM_DEFINE;
            if (r->bgra >= HM_IMAGES || r->flags & (r->flags - 1) || r->width > HM_IMAGE_AXIS || r->height > HM_IMAGE_AXIS ||
                (!define && (!r->width || !r->height || r->x > HM_IMAGE_AXIS || r->y > HM_IMAGE_AXIS ||
                             (r->offset & 3) || r->offset < sizeof(*packet) || r->offset > length ||
                             4 * r->width * r->height > length - r->offset))) return false;
            continue;
        }
        if (!r->width || r->width > width || r->x > width - r->width ||
            !r->height || r->height > height || r->y > height - r->height ||
            r->alpha > 255) return false;
        if (r->flags & (HM_IMAGE | HM_SURFACE)) {
            if ((r->flags & ~(HM_IMAGE | HM_SURFACE | HM_OPAQUE | HM_COPY | HM_SWAP_RB | HM_NEAREST)) ||
                (r->flags & HM_IMAGE && (r->flags & HM_SURFACE || r->bgra >= HM_IMAGES)) ||
                (r->offset & 3) || r->offset < sizeof(*packet) || r->offset > length ||
                length - r->offset < sizeof(struct hm_source)) return false;
            continue;
        }
        if (r->flags & ~(HM_SOLID | HM_OPAQUE | HM_COPY | HM_SWAP_RB | HM_CACHED)) return false;
        if (r->flags & HM_CACHED) {
            uint32_t slot = r->offset / HM_SLOT_BYTES, start = r->offset % HM_SLOT_BYTES;
            uint32_t stride = r->bgra;
            if (slot >= HM_SLOTS || (r->offset & 3) || (r->flags & HM_SOLID) ||
                stride < r->width || stride > HM_WIDTH ||
                start + 4 * (stride * (r->height - 1) + r->width) > cached[slot]) return false;
            continue;
        }
        if (!(r->flags & HM_SOLID) && ((r->offset & 3) || r->offset < sizeof(*packet) ||
            r->offset > length || 4 * r->width * r->height > length - r->offset)) return false;
    }
    return true;
}

void hv_wayland_write(void *opaque, uint64_t off, uint64_t value, unsigned size) {
    HengeWaylandDisplay *d = (__bridge HengeWaylandDisplay *)opaque;
    if (!d || d->closing || size != 4) return;
    if (off == 4) {
        d->acceptsSurfaces = d->anySize = false;
        d->listening = NO;
        d->capturedRows = 0;
        update_irq(d, 0, 0, 0);
        [d showCursor:NULL hotspot:CGPointZero];
        memset(d->cached, 0, sizeof d->cached);
        @synchronized (d) {
            for (unsigned i = 0; i < MAX_SURFACES; i++) {
                d->holds[i] = 0;
                if (d->gone[i]) [d dropSurface:i];
            }
        }
        dispatch_async(d->work, ^{
            d->active = d->painted = false;
            d->initialized = d->changed = NO;
            for (unsigned i = 0; i < HM_IMAGES; i++) d->kept[i] = nil;
            d->keptBytes = 0;
        });
        return;
    }
    if (d->failed || (off & 3)) return;
    if (off == HM_VIEWPORT || off == HM_SCALED_VIEWPORT) {
        d->listening = value != 0;
        os_unfair_lock_lock(&d->irqLock);
        uint32_t expected = off == HM_VIEWPORT ? d->viewport & ~HM_RETINA : d->viewport;
        d->resized = d->listening && value != expected;
        if (d->resizeIRQ) d->resizeIRQ(d->irqContext, d->resized || d->refreshed);
        os_unfair_lock_unlock(&d->irqLock);
        return;
    }
    if (off == HM_REFRESH) {
        if (!value) { update_irq(d, -1, -1, 0); return; }
        double work = value / 1e6;
        d->cost = 0.8 * d->cost + 0.2 * work;
        if (d->cost > 0.006) d->slowUntil = CACurrentMediaTime() + 1;
        [d askForRefresh];
        return;
    }
    if (off == HM_CURSOR_AT) {
        CGPoint at = CGPointMake((int16_t)(value >> 16), (int16_t)value);
        trace_point(d, at, 1);
        os_unfair_lock_lock(&d->irqLock);
        bool known = has_led(d, at);
        if (!known) d->cursorAt = at;
        os_unfair_lock_unlock(&d->irqLock);
        if (!known) [d placeCursor];
        return;
    }
    if (off == HM_CURSOR_HOTSPOT) {
        d->nextHotspot = CGPointMake((int16_t)(value >> 16), (int16_t)value);
        return;
    }
    if (off == HM_CURSOR) {
        uint32_t w = (uint32_t)value >> 16, h = value & 0xffff;
        if (value && (!w || !h || w > HM_CURSOR_AXIS || h > HM_CURSOR_AXIS)) return;
        CGImageRef image = value ? cursor_image(d->upload + sizeof(struct hm_packet), w, h) : NULL;
        [d showCursor:image hotspot:d->nextHotspot];
        CGImageRelease(image);
        return;
    }
    if (off == HM_SURFACE_ROW) {
        d->surfaceRow = (uint32_t)value;
        return;
    }
    if (off == HM_SURFACE_HOLD) {
        hold_surface(d, (uint32_t)value);
        return;
    }
    if (off == HM_SURFACE_DONE) {
        release_surface(d, (uint32_t)value);
        return;
    }
    if (off == HM_CAPTURE_ROW) {
        d->capturedRows = snapshot_rows(d, d->upload + sizeof(struct hm_packet),
            HM_CAPACITY - sizeof(struct hm_packet), (uint32_t)value, true, NULL, NULL);
        return;
    }
    if (off == HM_OUTPUT) {
        uint32_t mode = (uint32_t)value;
        if (mode == d->mode || !hm_valid_size(mode >> 16, mode & 0xffff)) return;
        /* Finish encoding old-size packets before replacing the target.
           In-flight Metal command buffers retain their own textures. */
        dispatch_sync(d->work, ^{
            @autoreleasepool {
                if ([d allocateDesktop:mode]) {
                    d->mode = mode;
                    d->capturedRows = 0;
                    fprintf(stderr, "henge: Wayland output %ux%u\n", mode >> 16, mode & 0xffff);
                }
            }
        });
        return;
    }
    if (off == HM_SURFACE_ENABLE) {
        d->anySize = value == HM_ANY_SIZE;
        d->acceptsSurfaces = value == HM_MAGIC || value == HM_ANY_SIZE;
        return;
    }
    if (off >= HM_SURFACE_REG && off <= HM_SURFACE_READ) {
        unsigned slot = (unsigned)(off - HM_SURFACE_REG) / 4;
        struct trace *t = d->tracer;
        double began = t ? CACurrentMediaTime() : 0;
        uint32_t bytes = import_texture(d, (uint32_t)value, slot);
        if (t) {
            if (!t->open.first) t->open.first = began;
            t->open.import += CACurrentMediaTime() - began;
            t->open.imports++;
        }
        if (slot == HM_SLOTS) d->readback = bytes;
        else d->cached[slot] = bytes;
        return;
    }
    if (off >= HM_SLOT_REG + 4 * HM_SLOTS) return;
    int slot = off ? (int)((off - HM_SLOT_REG) / 4) : -1;
    size_t length = (uint32_t)value & ~HM_PRESENT;
    if (slot >= 0) {
        if (!length || (length & 3) || length > HM_SLOT_BYTES || (value & HM_PRESENT)) return;
    } else if (length < sizeof(struct hm_packet) || length > HM_CAPACITY) return;
    struct trace *t = d->tracer;
    double began = t ? CACurrentMediaTime() : 0;
    @autoreleasepool {
        /* No Metal work ever keeps a guest pointer. Bound the outstanding
           copies even if the display is blocked or offscreen. */
        if (dispatch_semaphore_wait(d->slots, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC))) {
            d->failed = true;
            return;
        }
        const uint8_t *start = d->upload + (slot >= 0 ? sizeof(struct hm_packet) : 0);
        /* The semaphore leaves at least one free. Only this thread takes them. */
        unsigned staged = (unsigned)__builtin_ctz(~d->stagingUsed);
        if (!d->staging[staged])
            d->staging[staged] = [d->device newBufferWithLength:HM_CAPACITY options:MTLResourceStorageModeShared];
        id<MTLBuffer> data = d->staging[staged];
        if (data) memcpy(data.contents, start, length);
        if (!data || (slot < 0 && !valid_packet(data.contents, length, d->cached, d->mode))) {
            if (!data) d->failed = true;
            dispatch_semaphore_signal(d->slots);
            return;
        }
        d->stagingUsed |= 1u << staged;
        if (slot >= 0) d->cached[slot] = (uint32_t)length;
        uint32_t count = slot >= 0 ? 0 : ((const struct hm_packet *)data.contents)->count;
        uint64_t number = ++d->submitted;
        d->moved += length;
        if (count) use_surfaces(d, data.contents, number);
        struct frame_trace *frame = NULL;
        if (t) {
            if (!t->open.first) t->open.first = began;
            t->open.packets++;
            t->open.bytes += length;
            t->open.submit = CACurrentMediaTime();
            t->open.stall += t->open.submit - began;
            if (value & HM_PRESENT) {
                uint32_t n = t->count;
                if (n < TRACE_FRAMES) {
                    frame = &t->frames[n];
                    *frame = t->open;
                    t->count = n + 1;
                }
                t->open = (struct frame_trace){0};
            }
        }
        bool present = value & HM_PRESENT;
        d->drawing += present;
        dispatch_async(d->work, ^{
            @autoreleasepool { [d render:data length:length count:count present:present slot:slot number:number trace:frame]; }
            d->drawing -= present;
        });
    }
}

void hv_wayland_input(HvWayland *display) {
    HengeWaylandDisplay *d = (__bridge HengeWaylandDisplay *)display;
    if (d) d->input = CACurrentMediaTime();
}

/* UIKit reports the pointer once for each refresh. By way of Linux it would
   arrive unevenly, twice in one refresh and not at all in the next. */
void hv_wayland_pointer(HvWayland *display, double x, double y) {
    HengeWaylandDisplay *d = (__bridge HengeWaylandDisplay *)display;
    if (!d) return;
    double now = d->input = CACurrentMediaTime();
    uint32_t width = d->mode >> 16, height = d->mode & 0xffff;
    if (!width || !height) return;
    CGPoint at = CGPointMake(floor(MIN(MAX(x, 0) * width, width - 1)), floor(MIN(MAX(y, 0) * height, height - 1)));
    trace_point(d, at, 0);
    os_unfair_lock_lock(&d->irqLock);
    d->led[d->leads++ % LED] = (struct led){at, now};
    d->cursorAt = at;
    os_unfair_lock_unlock(&d->irqLock);
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    [d moveCursor];
    [CATransaction commit];
}

/* NULL starts a recording, a path ends it. Under the MMIO callbacks' lock. */
void hv_wayland_trace(HvWayland *display, const char *path) {
    HengeWaylandDisplay *d = (__bridge HengeWaylandDisplay *)display;
    if (!d) return;
    struct trace *t = d->tracer;
    if (!path) {
        if (t) return;
        d->tracer = calloc(1, sizeof *t);
        return;
    }
    if (!t) return;
    d->tracer = NULL;
    /* The last frames are still on their way to the screen. */
    usleep(200000);
    FILE *f = fopen(path, "w");
    if (f) {
        fprintf(f, "first,submit,encoded,drawable,done,shown,stall,import,packets,imports,bytes\n");
        for (uint32_t i = 0; i < t->count; i++) {
            const struct frame_trace *r = &t->frames[i];
            fprintf(f, "%.6f,%.6f,%.6f,%.6f,%.6f,%.6f,%.6f,%.6f,%u,%u,%llu\n", r->first, r->submit, r->encoded,
                    r->drawable, r->done, r->shown, r->stall, r->import, r->packets, r->imports, r->bytes);
        }
        fclose(f);
    }
    char points[1024];
    snprintf(points, sizeof points, "%s.pointer", path);
    if (t->points && (f = fopen(points, "w"))) {
        fprintf(f, "when,x,y,linux\n");
        for (uint32_t i = 0; i < MIN(t->points, TRACE_FRAMES); i++)
            fprintf(f, "%.6f,%d,%d,%d\n", t->point[i].when, t->point[i].x, t->point[i].y, t->point[i].linux);
        fclose(f);
    }
    /* A presented handler can still be pending when the layer is hidden. Keep the page: this is a test tool. */
}

int hv_wayland_active(HvWayland *display) {
    HengeWaylandDisplay *d = (__bridge HengeWaylandDisplay *)display;
    return d && d->active && !d->failed;
}

int hv_wayland_painted(HvWayland *display) {
    return hv_wayland_active(display) && ((__bridge HengeWaylandDisplay *)display)->painted;
}

void hv_wayland_set_layer(HvWayland *display, void *layer) {
    HengeWaylandDisplay *d = (__bridge HengeWaylandDisplay *)display;
    if (!d) return;
    CAMetalLayer *target = (__bridge CAMetalLayer *)layer;
    if (target == d.layer) return;
    d.layer = target;
    [d change:^{
        [d->cursor removeFromSuperlayer];
        if (!target) return;
        [target addSublayer:d->cursor];
        [d moveCursor];
    }];
    if (target) dispatch_async(d->work, ^{
        @autoreleasepool {
            if (!d->active || !d->initialized || d.layer != target) return;
            [d present:NULL];
        }
    });
}

void hv_wayland_drain(HvWayland *display) {
    HengeWaylandDisplay *d = (__bridge HengeWaylandDisplay *)display;
    if (!d) return;
    dispatch_sync(d->work, ^{
        @autoreleasepool {
            id<MTLCommandBuffer> cb = [d->queue commandBuffer];
            [cb commit];
            [cb waitUntilCompleted];
        }
    });
}

/* Explicit captures only. A host snapshot is all-or-nothing. The Wayland
   screencopy path can read a larger desktop one bounded strip at a time. */
static uint32_t snapshot_rows(HengeWaylandDisplay *d, uint8_t *bgra, size_t bytes, uint32_t y,
                              bool partial, uint32_t *width, uint32_t *height) {
    if (!d || !bgra) return 0;
    __block uint32_t result = 0;
    dispatch_sync(d->work, ^{
        @autoreleasepool {
            if (!d->active || d->failed || !d->initialized) return;
            NSUInteger w = d->desktop.width, h = d->desktop.height;
            if (y >= h) return;
            size_t rows = MIN(h - y, bytes / (4 * w));
            if (!rows || (!partial && rows != h)) return;
            id<MTLCommandBuffer> cb = [d->queue commandBuffer];
            [cb commit];
            [cb waitUntilCompleted];
            if (cb.status != MTLCommandBufferStatusCompleted) return;
            [d->desktop getBytes:bgra bytesPerRow:4 * w fromRegion:MTLRegionMake2D(0, y, w, rows)
                    mipmapLevel:0];
            if (width) *width = (uint32_t)w;
            if (height) *height = (uint32_t)h;
            result = (uint32_t)rows;
        }
    });
    return result;
}

int hv_wayland_snapshot(HvWayland *display, uint8_t *bgra, size_t bytes, uint32_t *width, uint32_t *height) {
    HengeWaylandDisplay *d = (__bridge HengeWaylandDisplay *)display;
    return snapshot_rows(d, bgra, bytes, 0, false, width, height) ? 0 : -1;
}

void hv_wayland_destroy(HvWayland *display) {
    if (!display) return;
    HengeWaylandDisplay *d = (__bridge_transfer HengeWaylandDisplay *)display;
    d->closing = true;
    [(HengePacer *)d->pacer stop];
    d.layer = nil;
    hv_wayland_drain(display);
    fprintf(stderr, "henge: Wayland Metal %llu frames, %llu rectangles, %llu bytes uploaded\n",
            d->frames, d->rectangles, d->bytes);
    if (d->imports) fprintf(stderr, "henge: %llu direct Wayland texture imports (%llu bytes on GPU)\n",
                            d->imports, d->importedBytes);
}
