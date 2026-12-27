/* OpenGL takes flat values from the last vertex of a primitive, Metal from
   the first. The Apple GPU does either, through an encoder method Metal does
   not document. MoltenVK neither uses it nor shows its encoders, so mark
   the descriptors it fills in, then the pipelines Metal makes from those, and
   tell the encoder as each is bound. (MoltenVK fills in a descriptor on the
   caller's thread, but has Metal compile it on another.)
   Triangle fans are the exception: MoltenVK lists each with the shared vertex
   last, so in this mode they take its value instead of the newest one's.
   Included by arch_vulkan.m only. */
#import <objc/message.h>
#import <objc/runtime.h>

static _Thread_local bool last_vertex;      /* mark descriptors this thread fills in */
static _Atomic bool any_last_vertex;
static const char last_mark;
static void (*real_set_rasterization)(id, SEL, BOOL);
static void (*real_set_pipeline)(id, SEL, id);
static void (*real_make_pipeline)(id, SEL, MTLRenderPipelineDescriptor *, MTLPipelineOption,
                                  MTLNewRenderPipelineStateWithReflectionCompletionHandler);
static void (*real_make_plain)(id, SEL, MTLRenderPipelineDescriptor *, MTLNewRenderPipelineStateCompletionHandler);

static SEL provoking_selector(void) { return NSSelectorFromString(@"setProvokingVertexMode:"); }

static void mark_last(id object, bool last) {
    if (object) objc_setAssociatedObject(object, &last_mark, last ? @YES : nil, OBJC_ASSOCIATION_ASSIGN);
}
static bool marked_last(id object) { return objc_getAssociatedObject(object, &last_mark) != nil; }

/* The one property MoltenVK sets on every render pipeline descriptor. */
static void set_rasterization(id descriptor, SEL name, BOOL on) {
    if (last_vertex) atomic_store(&any_last_vertex, true);
    if (atomic_load(&any_last_vertex)) mark_last(descriptor, last_vertex);
    real_set_rasterization(descriptor, name, on);
}

static void set_pipeline(id encoder, SEL name, id pipeline) {
    real_set_pipeline(encoder, name, pipeline);
    if (atomic_load_explicit(&any_last_vertex, memory_order_relaxed))
        ((void (*)(id, SEL, NSUInteger))objc_msgSend)(encoder, provoking_selector(),
            marked_last(pipeline));
}

static void make_pipeline(id device, SEL name, MTLRenderPipelineDescriptor *info, MTLPipelineOption options,
                          MTLNewRenderPipelineStateWithReflectionCompletionHandler done) {
    if (marked_last(info)) {
        MTLNewRenderPipelineStateWithReflectionCompletionHandler next = done;
        done = ^(id<MTLRenderPipelineState> p, MTLRenderPipelineReflection *r, NSError *e) { mark_last(p, true); next(p, r, e); };
    }
    real_make_pipeline(device, name, info, options, done);
}

static void make_plain(id device, SEL name, MTLRenderPipelineDescriptor *info,
                       MTLNewRenderPipelineStateCompletionHandler done) {
    if (marked_last(info)) {
        MTLNewRenderPipelineStateCompletionHandler next = done;
        done = ^(id<MTLRenderPipelineState> p, NSError *e) { mark_last(p, true); next(p, e); };
    }
    real_make_plain(device, name, info, done);
}

static IMP hook(Class type, SEL name, IMP ours) {
    Method m = class_getInstanceMethod(type, name);
    return m ? method_setImplementation(m, ours) : NULL;
}

/* Two triangles in a strip, drawn with either mode in one pass. Offer the
   feature only where the pixels prove it, whatever this Metal calls it. */
static bool probe_provoking(id<MTLDevice> device) {
    static NSString *const code = @"using namespace metal;\n"
        "struct V { float4 at [[position]]; uint id [[flat]]; };\n"
        "vertex V v(uint i [[vertex_id]], constant float &x [[buffer(0)]]) {\n"
        "    V o; o.at = float4(x + (i > 1), i & 1 ? 1 : -1, 0, 1); o.id = i + 1; return o; }\n"
        "fragment uint f(V in [[stage_in]]) { return in.id; }\n";
    NSError *error = nil;
    id<MTLLibrary> library = [device newLibraryWithSource:code options:nil error:&error];
    MTLTextureDescriptor *t = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Uint
                                                                                 width:64 height:16 mipmapped:NO];
    t.usage = MTLTextureUsageRenderTarget;
    t.storageMode = MTLStorageModePrivate;
    id<MTLTexture> target = [device newTextureWithDescriptor:t];
    id<MTLBuffer> result = [device newBufferWithLength:64 * 16 * 4 options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> commands = [[device newCommandQueue] commandBuffer];
    if (!library || !target || !result || !commands) return false;
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = target;
    pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> encoder = [commands renderCommandEncoderWithDescriptor:pass];
    bool ready = [encoder respondsToSelector:provoking_selector()];
    MTLRenderPipelineDescriptor *info = [MTLRenderPipelineDescriptor new];
    if (ready && !real_set_pipeline) {
        real_set_rasterization = (void *)hook([info class], @selector(setRasterizationEnabled:), (IMP)set_rasterization);
        real_set_pipeline = (void *)hook([encoder class], @selector(setRenderPipelineState:), (IMP)set_pipeline);
        real_make_pipeline = (void *)hook([device class],
            @selector(newRenderPipelineStateWithDescriptor:options:completionHandler:), (IMP)make_pipeline);
        real_make_plain = (void *)hook([device class],
            @selector(newRenderPipelineStateWithDescriptor:completionHandler:), (IMP)make_plain);
    }
    info.vertexFunction = [library newFunctionWithName:@"v"];
    info.fragmentFunction = [library newFunctionWithName:@"f"];
    info.colorAttachments[0].pixelFormat = MTLPixelFormatR32Uint;
    for (int last = 0; last < 2 && ready; last++) {
        __block id<MTLRenderPipelineState> pipeline = nil;
        dispatch_semaphore_t made = dispatch_semaphore_create(0);
        last_vertex = last;
        info.rasterizationEnabled = YES;
        last_vertex = false;
        [device newRenderPipelineStateWithDescriptor:info completionHandler:^(id<MTLRenderPipelineState> p, NSError *e) {
            (void)e;
            pipeline = p;
            dispatch_semaphore_signal(made);
        }];
        dispatch_semaphore_wait(made, DISPATCH_TIME_FOREVER);
        if (!pipeline) { ready = false; break; }
        float x = last - 1;
        [encoder setRenderPipelineState:pipeline];
        [encoder setVertexBytes:&x length:sizeof x atIndex:0];
        [encoder drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
    }
    [encoder endEncoding];
    id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
    [blit copyFromTexture:target sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
               sourceSize:MTLSizeMake(64, 16, 1) toBuffer:result destinationOffset:0
   destinationBytesPerRow:64 * 4 destinationBytesPerImage:64 * 16 * 4];
    [blit endEncoding];
    [commands commit];
    [commands waitUntilCompleted];
    /* Lower left and upper right of each half: triangles 0-1-2 and 1-2-3. */
    const uint32_t *p = result.contents;
    bool ok = ready && commands.status == MTLCommandBufferStatusCompleted;
    for (int last = 0; last < 2 && ok; last++)
        ok = p[12 * 64 + last * 32 + 4] == (last ? 3 : 1) && p[3 * 64 + last * 32 + 28] == (last ? 4 : 2);
    fprintf(stderr, "henge: last-vertex flat shading %s\n", ok ? "available" : "unavailable");
    return ok;
}

static bool provoking_vertex(void) {
    static bool available;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        available = device && !getenv("HV_NO_PROVOKING_VERTEX") && probe_provoking(device);
    });
    return available;
}
