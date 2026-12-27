/* Fences and semaphores as sync files. Chromium shows nothing ANGLE drew on
   Vulkan without them: each buffer it passes on goes with one, and nobody
   after it waits for the GPU.

   Chromium asks such a file about itself, so it has to be the kernel's own
   kind. But this kernel only gives out files that say "done": any dmabuf
   without work of its own has one. So an export first waits until that is
   true, which Vulkan allows. ANGLE also frees what the GPU used by it. */
#include <poll.h>
#include <sys/ioctl.h>
#include <linux/dma-buf.h>

/* The two calls of <drm/drm.h> this needs. */
struct sync_dumb { uint32_t height, width, bpp, flags, handle, pitch; uint64_t size; };
struct sync_prime { uint32_t handle, flags; int32_t fd; };

static int sync_source(void) {
    int card = open("/dev/dri/card0", O_RDWR | O_CLOEXEC);
    if (card < 0) return -1;
    struct sync_dumb page = {.width=16, .height=16, .bpp=32};
    struct sync_prime file = {.flags=O_CLOEXEC, .fd=-1};
    if (!ioctl(card, _IOWR('d', 0xb2, struct sync_dumb), &page)) {
        file.handle = page.handle;
        if (ioctl(card, _IOWR('d', 0x2d, struct sync_prime), &file)) file.fd = -1;
    }
    close(card);
    return file.fd;
}
static int sync_file(int source) {
    struct dma_buf_export_sync_file file = {.flags=DMA_BUF_SYNC_RW, .fd=-1};
    return source < 0 || ioctl(source, DMA_BUF_IOCTL_EXPORT_SYNC_FILE, &file) ? -1 : file.fd;
}
static VkResult sync_export(VkDevice device, VkFence fence, int *fd) {
    VkResult r;
    while ((r = gGetFenceStatus(device, fence)) == VK_NOT_READY)
        nanosleep(&(struct timespec){.tv_nsec=200000}, NULL);
    if (r != VK_SUCCESS) return r;
    *fd = sync_file(((Handle *)device)->ctx->syncs);
    return *fd < 0 ? VK_ERROR_TOO_MANY_OBJECTS : VK_SUCCESS;
}

/* Waits for what a file of someone else's stands for, then signals the
   semaphore or fence after all earlier work of the queue. */
static VkResult sync_import(VkDevice device, int fd, VkSemaphore semaphore, VkFence fence) {
    struct pollfd wait = {.fd=fd, .events=POLLIN};
    while (fd >= 0 && poll(&wait, 1, -1) < 0)
        if (errno != EINTR) return VK_ERROR_INVALID_EXTERNAL_HANDLE;
    VkQueue queue; /* the device has just one */
    gGetDeviceQueue(device, 0, 0, &queue);
    VkSubmitInfo submit = {.sType=VK_STRUCTURE_TYPE_SUBMIT_INFO, .signalSemaphoreCount=1, .pSignalSemaphores=&semaphore};
    VkResult r = gQueueSubmit(queue, semaphore ? 1 : 0, &submit, fence);
    if (r == VK_SUCCESS && fd >= 0) close(fd);
    return r;
}

/* An export takes the state away from the fence or semaphore. */
static VkResult gGetFenceFdKHR(VkDevice device, const VkFenceGetFdInfoKHR *info, int *fd) {
    if (info->handleType != VK_EXTERNAL_FENCE_HANDLE_TYPE_SYNC_FD_BIT) return VK_ERROR_TOO_MANY_OBJECTS;
    VkResult r = sync_export(device, info->fence, fd);
    return r == VK_SUCCESS ? gResetFences(device, 1, &info->fence) : r;
}
static VkResult gImportFenceFdKHR(VkDevice device, const VkImportFenceFdInfoKHR *info) {
    if (info->handleType != VK_EXTERNAL_FENCE_HANDLE_TYPE_SYNC_FD_BIT) return VK_ERROR_INVALID_EXTERNAL_HANDLE;
    return sync_import(device, info->fd, VK_NULL_HANDLE, info->fence);
}
static VkResult gGetSemaphoreFdKHR(VkDevice device, const VkSemaphoreGetFdInfoKHR *info, int *fd) {
    if (info->handleType != VK_EXTERNAL_SEMAPHORE_HANDLE_TYPE_SYNC_FD_BIT) return VK_ERROR_TOO_MANY_OBJECTS;
    VkQueue queue;
    gGetDeviceQueue(device, 0, 0, &queue);
    VkFence fence;
    VkFenceCreateInfo fresh = {.sType=VK_STRUCTURE_TYPE_FENCE_CREATE_INFO};
    VkResult r = gCreateFence(device, &fresh, NULL, &fence);
    if (r != VK_SUCCESS) return r;
    VkPipelineStageFlags all = VK_PIPELINE_STAGE_ALL_COMMANDS_BIT;
    VkSubmitInfo submit = {.sType=VK_STRUCTURE_TYPE_SUBMIT_INFO, .waitSemaphoreCount=1,
        .pWaitSemaphores=&info->semaphore, .pWaitDstStageMask=&all};
    r = gQueueSubmit(queue, 1, &submit, fence);
    if (r == VK_SUCCESS) r = sync_export(device, fence, fd);
    gDestroyFence(device, fence, NULL);
    return r;
}
static VkResult gImportSemaphoreFdKHR(VkDevice device, const VkImportSemaphoreFdInfoKHR *info) {
    if (info->handleType != VK_EXTERNAL_SEMAPHORE_HANDLE_TYPE_SYNC_FD_BIT) return VK_ERROR_INVALID_EXTERNAL_HANDLE;
    return sync_import(device, info->fd, info->semaphore, VK_NULL_HANDLE);
}

static void gGetPhysicalDeviceExternalFenceProperties(VkPhysicalDevice gpu,
        const VkPhysicalDeviceExternalFenceInfo *info, VkExternalFenceProperties *out) {
    raw_GetPhysicalDeviceExternalFenceProperties(gpu, info, out);
    if (!((Handle *)gpu)->ctx->pixmaps || info->handleType != VK_EXTERNAL_FENCE_HANDLE_TYPE_SYNC_FD_BIT) return;
    out->exportFromImportedHandleTypes = out->compatibleHandleTypes = info->handleType;
    out->externalFenceFeatures = VK_EXTERNAL_FENCE_FEATURE_EXPORTABLE_BIT | VK_EXTERNAL_FENCE_FEATURE_IMPORTABLE_BIT;
}
static void gGetPhysicalDeviceExternalSemaphoreProperties(VkPhysicalDevice gpu,
        const VkPhysicalDeviceExternalSemaphoreInfo *info, VkExternalSemaphoreProperties *out) {
    raw_GetPhysicalDeviceExternalSemaphoreProperties(gpu, info, out);
    const VkSemaphoreTypeCreateInfo *type = chained(info->pNext, VK_STRUCTURE_TYPE_SEMAPHORE_TYPE_CREATE_INFO);
    if (!((Handle *)gpu)->ctx->pixmaps || info->handleType != VK_EXTERNAL_SEMAPHORE_HANDLE_TYPE_SYNC_FD_BIT ||
        (type && type->semaphoreType != VK_SEMAPHORE_TYPE_BINARY)) return;
    out->exportFromImportedHandleTypes = out->compatibleHandleTypes = info->handleType;
    out->externalSemaphoreFeatures =
        VK_EXTERNAL_SEMAPHORE_FEATURE_EXPORTABLE_BIT | VK_EXTERNAL_SEMAPHORE_FEATURE_IMPORTABLE_BIT;
}
