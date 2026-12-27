/* Chromium's GPU process on Wayland shows its work through buffers it gets
   from GBM and imports as dmabufs. See henge-pixmap.h for what ours are.

   libgbm finds this library as the backend for the desktop's DRM device. The
   first import of a buffer makes the texture and writes its name into the
   buffer. ANGLE imports a buffer again for each context that uses it, so all
   its images of one buffer have to stand for the same texture. */
#include <errno.h>
#include <sys/stat.h>
#include "../henge-pixmap.h"
#include "../metal-wire.h"
#include "gbm-backend.h"

struct SharedPixmap {
    SharedPixmap *next;
    dev_t dev;
    ino_t inode;
    unsigned users; /* GBM buffers and Vulkan memory objects */
    uint32_t width, height, id;
    VkDevice device;
    VkImage image;
    VkDeviceMemory memory;
};
/* An application's image, from its creation as a dmabuf image. */
struct Import {
    Import *next;
    VkImage image;
    uint32_t width, height;
    SharedPixmap *pixmap; /* once bound */
};
static pthread_mutex_t pixmap_lock = PTHREAD_MUTEX_INITIALIZER;
static SharedPixmap *pixmaps;
#define PIXMAP_MEMORY (UINT64_C(1) << 63) /* no memory object of the host's has this bit */
enum { PIXMAP_USAGE = VK_IMAGE_USAGE_TRANSFER_SRC_BIT | VK_IMAGE_USAGE_TRANSFER_DST_BIT | VK_IMAGE_USAGE_SAMPLED_BIT |
    VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_INPUT_ATTACHMENT_BIT, PIXMAP_AXIS = 4096 };

/* Called with the context locked. */
static uintptr_t pixmap_image(Context *ctx, uintptr_t image) {
    for (Import *i = ctx->imports; i; i = i->next)
        if (i->image == (VkImage)image && i->pixmap) return (uintptr_t)i->pixmap->image;
    return image;
}

static SharedPixmap *pixmap_get(int fd, uint32_t width, uint32_t height) {
    struct stat st;
    if (fstat(fd, &st) || !S_ISREG(st.st_mode) || !width || !height || width > PIXMAP_AXIS || height > PIXMAP_AXIS ||
        st.st_size != (off_t)pixmap_stride(width) * height) return NULL;
    pthread_mutex_lock(&pixmap_lock);
    SharedPixmap *p = pixmaps;
    while (p && (p->inode != st.st_ino || p->dev != st.st_dev)) p = p->next;
    if (!p && (p = calloc(1, sizeof *p))) {
        static uint32_t ids;
        *p = (SharedPixmap){.next=pixmaps, .dev=st.st_dev, .inode=st.st_ino, .width=width, .height=height, .id=++ids};
        pixmaps = p;
    }
    if (p && (p->width != width || p->height != height)) p = NULL;
    if (p) p->users++;
    pthread_mutex_unlock(&pixmap_lock);
    return p;
}

static void pixmap_put(SharedPixmap *p) {
    pthread_mutex_lock(&pixmap_lock);
    if (--p->users) p = NULL;
    else for (SharedPixmap **it = &pixmaps; *it; it = &(*it)->next)
        if (*it == p) { *it = p->next; break; }
    if (p && p->image) {
        raw_DestroyImage(p->device, p->image, NULL);
        raw_FreeMemory(p->device, p->memory, NULL);
    }
    pthread_mutex_unlock(&pixmap_lock);
    free(p);
}

/* Images of a device go with it. The buffers may outlive both. */
static void pixmap_forget(VkDevice device) {
    pthread_mutex_lock(&pixmap_lock);
    for (SharedPixmap *p = pixmaps; p; p = p->next)
        if (p->device == device) p->device = VK_NULL_HANDLE, p->image = VK_NULL_HANDLE, p->memory = VK_NULL_HANDLE;
    pthread_mutex_unlock(&pixmap_lock);
}

static uint32_t share_image(VkDevice device, VkImage image);

static VkResult pixmap_texture(SharedPixmap *p, VkDevice device, int fd, uint32_t type) {
    static const VkFormat formats[] = {VK_FORMAT_B8G8R8A8_UNORM, VK_FORMAT_B8G8R8A8_SRGB};
    VkImageFormatListCreateInfo views = {.sType=VK_STRUCTURE_TYPE_IMAGE_FORMAT_LIST_CREATE_INFO,
        .viewFormatCount=2, .pViewFormats=formats};
    VkImageCreateInfo info = {.sType=VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO, .pNext=&views,
        .flags=VK_IMAGE_CREATE_MUTABLE_FORMAT_BIT, .imageType=VK_IMAGE_TYPE_2D, .format=formats[0],
        .extent={p->width,p->height,1}, .mipLevels=1, .arrayLayers=1, .samples=VK_SAMPLE_COUNT_1_BIT,
        .tiling=VK_IMAGE_TILING_OPTIMAL, .usage=PIXMAP_USAGE};
    VkImage image;
    VkDeviceMemory memory;
    VkResult r = raw_CreateImage(device, &info, NULL, &image);
    if (r != VK_SUCCESS) return r;
    VkMemoryRequirements need;
    gGetImageMemoryRequirements(device, image, &need);
    VkMemoryAllocateInfo size = {.sType=VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
        .allocationSize=need.size, .memoryTypeIndex=type};
    r = need.memoryTypeBits >> type & 1 ? raw_AllocateMemory(device, &size, NULL, &memory) : VK_ERROR_INVALID_EXTERNAL_HANDLE;
    if (r != VK_SUCCESS) { raw_DestroyImage(device, image, NULL); return r; }
    r = raw_BindImageMemory(device, image, memory, 0);
    /* The host has names for some sixty images at a time. The compositor
       cannot show one without, and Chromium does without the GPU then. */
    struct hm_surface tag = {HM_SURFACE_MAGIC, r == VK_SUCCESS ? share_image(device, image) : 0, 1};
    if (r == VK_SUCCESS && (!tag.token || pwrite(fd, &tag, sizeof tag, p->width * 4) != sizeof tag))
        r = VK_ERROR_TOO_MANY_OBJECTS;
    if (r != VK_SUCCESS) {
        raw_DestroyImage(device, image, NULL);
        raw_FreeMemory(device, memory, NULL);
        return r;
    }
    p->device = device;
    p->image = image;
    p->memory = memory;
    return VK_SUCCESS;
}

static const void *chained(const void *next, VkStructureType type) {
    const VkBaseInStructure *b = next;
    while (b && b->sType != type) b = b->pNext;
    return b;
}
static bool pixmap_format(VkFormat format) {
    return format == VK_FORMAT_B8G8R8A8_UNORM || format == VK_FORMAT_B8G8R8A8_SRGB;
}

static VkResult gCreateImage(VkDevice device, const VkImageCreateInfo *input,
                             const VkAllocationCallbacks *allocator, VkImage *out) {
    Context *ctx = ((Handle *)device)->ctx;
    if (!ctx->pixmaps || input->tiling != VK_IMAGE_TILING_DRM_FORMAT_MODIFIER_EXT)
        return raw_CreateImage(device, input, allocator, out);
    const VkImageDrmFormatModifierExplicitCreateInfoEXT *layout =
        chained(input->pNext, VK_STRUCTURE_TYPE_IMAGE_DRM_FORMAT_MODIFIER_EXPLICIT_CREATE_INFO_EXT);
    if (!layout || layout->drmFormatModifier != PIXMAP_MODIFIER || layout->drmFormatModifierPlaneCount != 1 ||
        layout->pPlaneLayouts->offset || layout->pPlaneLayouts->rowPitch != pixmap_stride(input->extent.width) ||
        !pixmap_format(input->format) || input->mipLevels != 1 || input->arrayLayers != 1)
        return VK_ERROR_INVALID_DRM_FORMAT_MODIFIER_PLANE_LAYOUT_EXT;
    /* It never gets memory. It only answers questions about itself, until
       wire_handle() puts the buffer's texture in its place. */
    Import *import = calloc(1, sizeof *import);
    if (!import) return VK_ERROR_OUT_OF_HOST_MEMORY;
    VkImageCreateInfo info = *input;
    info.pNext = NULL;
    info.tiling = VK_IMAGE_TILING_OPTIMAL;
    info.initialLayout = VK_IMAGE_LAYOUT_UNDEFINED;
    VkResult r = raw_CreateImage(device, &info, NULL, out);
    if (r != VK_SUCCESS) { free(import); return r; }
    pthread_mutex_lock(&ctx->lock);
    *import = (Import){.next=ctx->imports, .image=*out, .width=info.extent.width, .height=info.extent.height};
    ctx->imports = import;
    pthread_mutex_unlock(&ctx->lock);
    return VK_SUCCESS;
}

static void gDestroyImage(VkDevice device, VkImage image, const VkAllocationCallbacks *allocator) {
    Context *ctx = ((Handle *)device)->ctx;
    pthread_mutex_lock(&ctx->lock);
    for (Import **it = &ctx->imports; *it; it = &(*it)->next)
        if ((*it)->image == image) {
            Import *import = *it;
            *it = import->next;
            free(import);
            break;
        }
    pthread_mutex_unlock(&ctx->lock);
    raw_DestroyImage(device, image, allocator);
}

static VkResult gAllocateMemory(VkDevice device, const VkMemoryAllocateInfo *input,
                                const VkAllocationCallbacks *allocator, VkDeviceMemory *out) {
    Context *ctx = ((Handle *)device)->ctx;
    const VkImportMemoryFdInfoKHR *from = chained(input->pNext, VK_STRUCTURE_TYPE_IMPORT_MEMORY_FD_INFO_KHR);
    if (!from || !from->handleType || !ctx->pixmaps) return raw_AllocateMemory(device, input, allocator, out);
    const VkMemoryDedicatedAllocateInfo *whole = chained(input->pNext, VK_STRUCTURE_TYPE_MEMORY_DEDICATED_ALLOCATE_INFO);
    if (from->handleType != VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT || !whole || !whole->image)
        return VK_ERROR_INVALID_EXTERNAL_HANDLE;
    uint32_t width = 0, height = 0;
    pthread_mutex_lock(&ctx->lock);
    for (Import *i = ctx->imports; i; i = i->next)
        if (i->image == whole->image) width = i->width, height = i->height;
    pthread_mutex_unlock(&ctx->lock);
    SharedPixmap *p = pixmap_get(from->fd, width, height);
    if (!p) return VK_ERROR_INVALID_EXTERNAL_HANDLE;
    pthread_mutex_lock(&pixmap_lock);
    VkResult r = !p->image ? pixmap_texture(p, device, from->fd, input->memoryTypeIndex) :
        p->device == device ? VK_SUCCESS : VK_ERROR_INVALID_EXTERNAL_HANDLE;
    pthread_mutex_unlock(&pixmap_lock);
    if (r != VK_SUCCESS) { pixmap_put(p); return r; }
    close(from->fd);
    *out = (VkDeviceMemory)(PIXMAP_MEMORY | (uintptr_t)p);
    return VK_SUCCESS;
}
static SharedPixmap *pixmap_of(VkDeviceMemory memory) {
    return (uintptr_t)memory & PIXMAP_MEMORY ? (SharedPixmap *)((uintptr_t)memory & ~PIXMAP_MEMORY) : NULL;
}
static void gFreeMemory(VkDevice device, VkDeviceMemory memory, const VkAllocationCallbacks *allocator) {
    if (pixmap_of(memory)) pixmap_put(pixmap_of(memory));
    else raw_FreeMemory(device, memory, allocator);
}
static VkResult gBindImageMemory(VkDevice device, VkImage image, VkDeviceMemory memory, VkDeviceSize offset) {
    Context *ctx = ((Handle *)device)->ctx;
    if (!pixmap_of(memory)) return raw_BindImageMemory(device, image, memory, offset);
    pthread_mutex_lock(&ctx->lock);
    for (Import *i = ctx->imports; i; i = i->next)
        if (i->image == image) i->pixmap = pixmap_of(memory);
    pthread_mutex_unlock(&ctx->lock);
    return VK_SUCCESS;
}
static VkResult gBindImageMemory2(VkDevice device, uint32_t count, const VkBindImageMemoryInfo *infos) {
    VkResult result = VK_SUCCESS;
    for (uint32_t i = 0; i < count; i++) {
        VkResult r = pixmap_of(infos[i].memory) ? gBindImageMemory(device, infos[i].image, infos[i].memory, 0) :
            raw_BindImageMemory2(device, 1, &infos[i]);
        if (r != VK_SUCCESS) result = r;
    }
    return result;
}

static void gGetPhysicalDeviceFormatProperties2(VkPhysicalDevice gpu, VkFormat format, VkFormatProperties2 *out) {
    raw_GetPhysicalDeviceFormatProperties2(gpu, format, out);
    if (!((Handle *)gpu)->ctx->pixmaps) return;
    VkDrmFormatModifierPropertiesEXT ours = {.drmFormatModifier=PIXMAP_MODIFIER, .drmFormatModifierPlaneCount=1,
        .drmFormatModifierTilingFeatures=out->formatProperties.optimalTilingFeatures & ~VK_FORMAT_FEATURE_STORAGE_IMAGE_BIT};
    for (VkBaseOutStructure *b = out->pNext; b; b = b->pNext)
        if (b->sType == VK_STRUCTURE_TYPE_DRM_FORMAT_MODIFIER_PROPERTIES_LIST_EXT) {
            VkDrmFormatModifierPropertiesListEXT *list = (void *)b;
            enumerate(&list->drmFormatModifierCount, list->pDrmFormatModifierProperties, &ours, sizeof ours,
                      pixmap_format(format));
        }
}
static VkResult gGetPhysicalDeviceImageFormatProperties2(VkPhysicalDevice gpu,
        const VkPhysicalDeviceImageFormatInfo2 *input, VkImageFormatProperties2 *out) {
    if (!((Handle *)gpu)->ctx->pixmaps || input->tiling != VK_IMAGE_TILING_DRM_FORMAT_MODIFIER_EXT)
        return raw_GetPhysicalDeviceImageFormatProperties2(gpu, input, out);
    const VkPhysicalDeviceImageDrmFormatModifierInfoEXT *layout =
        chained(input->pNext, VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_IMAGE_DRM_FORMAT_MODIFIER_INFO_EXT);
    const VkPhysicalDeviceExternalImageFormatInfo *from =
        chained(input->pNext, VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_EXTERNAL_IMAGE_FORMAT_INFO);
    if (!layout || layout->drmFormatModifier != PIXMAP_MODIFIER || !pixmap_format(input->format) ||
        !from || from->handleType != VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT || input->type != VK_IMAGE_TYPE_2D ||
        (input->usage & ~PIXMAP_USAGE) || (input->flags & ~VK_IMAGE_CREATE_MUTABLE_FORMAT_BIT))
        return VK_ERROR_FORMAT_NOT_SUPPORTED;
    VkPhysicalDeviceImageFormatInfo2 info = *input;
    info.pNext = NULL;
    info.tiling = VK_IMAGE_TILING_OPTIMAL;
    VkResult r = raw_GetPhysicalDeviceImageFormatProperties2(gpu, &info, out);
    if (r != VK_SUCCESS) return r;
    out->imageFormatProperties.maxExtent = (VkExtent3D){PIXMAP_AXIS, PIXMAP_AXIS, 1};
    out->imageFormatProperties.maxMipLevels = out->imageFormatProperties.maxArrayLayers = 1;
    out->imageFormatProperties.sampleCounts = VK_SAMPLE_COUNT_1_BIT;
    for (VkBaseOutStructure *b = out->pNext; b; b = b->pNext)
        if (b->sType == VK_STRUCTURE_TYPE_EXTERNAL_IMAGE_FORMAT_PROPERTIES)
            ((VkExternalImageFormatProperties *)b)->externalMemoryProperties = (VkExternalMemoryProperties){
                VK_EXTERNAL_MEMORY_FEATURE_DEDICATED_ONLY_BIT | VK_EXTERNAL_MEMORY_FEATURE_IMPORTABLE_BIT, 0,
                VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT};
    return VK_SUCCESS;
}

/* The commands of these extensions, which the wire format does not have. */
static VkResult gGetMemoryFdKHR(VkDevice device, const VkMemoryGetFdInfoKHR *info, int *fd) {
    return VK_ERROR_TOO_MANY_OBJECTS; /* nothing can be exported */
}
static VkResult gGetMemoryFdPropertiesKHR(VkDevice device, VkExternalMemoryHandleTypeFlagBits type, int fd,
                                          VkMemoryFdPropertiesKHR *out) {
    if (type != VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT) return VK_ERROR_INVALID_EXTERNAL_HANDLE;
    VkPhysicalDeviceMemoryProperties memory;
    gGetPhysicalDeviceMemoryProperties(((Handle *)device)->ctx->physical, &memory);
    out->memoryTypeBits = 0;
    for (uint32_t i = 0; i < memory.memoryTypeCount; i++)
        if (memory.memoryTypes[i].propertyFlags & VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT) out->memoryTypeBits |= 1u << i;
    return VK_SUCCESS;
}
static VkResult gGetImageDrmFormatModifierPropertiesEXT(VkDevice device, VkImage image,
                                                        VkImageDrmFormatModifierPropertiesEXT *out) {
    out->drmFormatModifier = PIXMAP_MODIFIER;
    return VK_SUCCESS;
}

/* GBM. Plain memory for the CPU is not on offer: callers have other ways. */
typedef struct { struct gbm_bo bo; SharedPixmap *pixmap; int fd; } PixmapBuffer;

static int gbm_supported(struct gbm_device *gbm, uint32_t format, uint32_t usage) {
    return (format == GBM_FORMAT_ARGB8888 || format == GBM_FORMAT_XRGB8888) &&
        !(usage & ~(GBM_BO_USE_SCANOUT | GBM_BO_USE_RENDERING));
}
static int gbm_planes(struct gbm_device *gbm, uint32_t format, uint64_t modifier) {
    return gbm_supported(gbm, format, 0) && modifier == PIXMAP_MODIFIER ? 1 : -1;
}
static struct gbm_bo *gbm_buffer(struct gbm_device *gbm, int fd, uint32_t width, uint32_t height, uint32_t format) {
    PixmapBuffer *b = fd < 0 ? NULL : calloc(1, sizeof *b);
    SharedPixmap *p = b ? pixmap_get(fd, width, height) : NULL;
    if (!p) {
        if (fd >= 0) { close(fd); errno = EINVAL; }
        free(b);
        return NULL;
    }
    b->bo = (struct gbm_bo){.gbm=gbm, .width=width, .height=height, .stride=pixmap_stride(width), .format=format,
        .handle.u64=p->id};
    b->pixmap = p;
    b->fd = fd;
    return &b->bo;
}
static struct gbm_bo *gbm_create(struct gbm_device *gbm, uint32_t width, uint32_t height, uint32_t format,
                                 uint32_t usage, const uint64_t *modifiers, const unsigned count) {
    bool wanted = !count;
    for (unsigned i = 0; i < count; i++) wanted |= modifiers[i] == PIXMAP_MODIFIER;
    if (!wanted || !gbm_supported(gbm, format, usage) || !width || !height || width > PIXMAP_AXIS || height > PIXMAP_AXIS) {
        errno = ENOTSUP;
        return NULL;
    }
    int fd = memfd_create("henge-pixmap", MFD_CLOEXEC | MFD_ALLOW_SEALING);
    if (fd >= 0 && (ftruncate(fd, (off_t)pixmap_stride(width) * height) || fcntl(fd, F_ADD_SEALS, PIXMAP_SEALS))) {
        close(fd);
        fd = -1;
    }
    return gbm_buffer(gbm, fd, width, height, format);
}
static struct gbm_bo *gbm_import(struct gbm_device *gbm, uint32_t type, void *data, uint32_t usage) {
    const struct gbm_import_fd_modifier_data *from = data;
    if (type != GBM_BO_IMPORT_FD_MODIFIER || from->num_fds != 1 || from->modifier != PIXMAP_MODIFIER ||
        from->offsets[0] || from->strides[0] != (int)pixmap_stride(from->width) ||
        !gbm_supported(gbm, from->format, usage)) {
        errno = ENOTSUP;
        return NULL;
    }
    return gbm_buffer(gbm, fcntl(from->fds[0], F_DUPFD_CLOEXEC, 0), from->width, from->height, from->format);
}
static void *gbm_map(struct gbm_bo *bo, uint32_t x, uint32_t y, uint32_t width, uint32_t height,
                     uint32_t flags, uint32_t *stride, void **data) { errno = ENOSYS; return NULL; }
static void gbm_unmap(struct gbm_bo *bo, void *data) {}
static int gbm_write(struct gbm_bo *bo, const void *pixels, size_t size) { errno = ENOSYS; return -1; }
static int gbm_fd(struct gbm_bo *bo) { return fcntl(((PixmapBuffer *)bo)->fd, F_DUPFD_CLOEXEC, 0); }
static int gbm_plane_fd(struct gbm_bo *bo, int plane) { return plane ? -1 : gbm_fd(bo); }
static int gbm_plane_count(struct gbm_bo *bo) { return 1; }
static union gbm_bo_handle gbm_handle(struct gbm_bo *bo, int plane) { return bo->handle; }
static uint32_t gbm_stride(struct gbm_bo *bo, int plane) { return bo->stride; }
static uint32_t gbm_offset(struct gbm_bo *bo, int plane) { return 0; }
static uint64_t gbm_modifier(struct gbm_bo *bo) { return PIXMAP_MODIFIER; }
static void gbm_bo_free(struct gbm_bo *bo) {
    PixmapBuffer *b = (PixmapBuffer *)bo;
    pixmap_put(b->pixmap);
    close(b->fd);
    free(b);
}
static struct gbm_surface *gbm_no_surface(struct gbm_device *gbm, uint32_t width, uint32_t height, uint32_t format,
    uint32_t flags, const uint64_t *modifiers, const unsigned count) { errno = ENOSYS; return NULL; }
static void gbm_free(struct gbm_device *gbm) { free(gbm); }

static struct gbm_device *gbm_open(int fd, uint32_t version) {
    /* NULL makes libgbm go on to Mesa's own backend, as without this one. */
    struct gbm_device *gbm = version >= 1 && (in_chromium || pixmap_client(getpid())) ? malloc(sizeof *gbm) : NULL;
    if (gbm) *gbm = (struct gbm_device){.backend_version=1, .fd=fd, .name="henge", .destroy=gbm_free,
        .is_format_supported=gbm_supported, .get_format_modifier_plane_count=gbm_planes,
        .bo_create=gbm_create, .bo_import=gbm_import, .bo_map=gbm_map, .bo_unmap=gbm_unmap, .bo_write=gbm_write,
        .bo_get_fd=gbm_fd, .bo_get_planes=gbm_plane_count, .bo_get_handle=gbm_handle, .bo_get_plane_fd=gbm_plane_fd,
        .bo_get_stride=gbm_stride, .bo_get_offset=gbm_offset, .bo_get_modifier=gbm_modifier, .bo_destroy=gbm_bo_free,
        .surface_create=gbm_no_surface};
    return gbm;
}
__attribute__((visibility("default"))) const struct gbm_backend *gbmint_get_backend(const void *core) {
    static const struct gbm_backend backend = {1, "henge", gbm_open};
    return &backend;
}
