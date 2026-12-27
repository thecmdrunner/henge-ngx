/* Real MoltenVK test on Apple Silicon or the iOS simulator. Exercise the Linux wire encoders with
   an in-process transport, without needing an Omarchy image. */
#include "arch_vulkan.h"
#include "../tools/arch/metal-wire.h"
#include <TargetConditionals.h>
#include <assert.h>
#include <stdio.h>
#define VK_ENABLE_BETA_EXTENSIONS
#include "codec.h"
#include "features.h"
#include "flat-spv.h"

static HvArchVulkan *gpu;
static struct hvk_exchange *mail;
static Wire wire;

static uintptr_t wire_handle(Wire *p, enum vk_kind kind, uintptr_t value) {
    (void)p;
    (void)kind;
    return value;
}

static VkResult send_record(unsigned op, uint32_t bytes) {
    struct hvk_command *cmd = (void *)mail->data;
    cmd->op = op;
    cmd->bytes = bytes;
    mail->bytes = sizeof *cmd + bytes;
    mail->result = VK_NOT_READY;
    hv_arch_vulkan_write(gpu, 0, HVK_MAGIC, 4);
    return mail->result;
}

static Wire *begin_call(const void *dispatch, unsigned op) {
    assert(dispatch);
    wire = (Wire){.data=mail->data + sizeof(struct hvk_command),
        .size=HVK_PAYLOAD - sizeof(struct hvk_command), .op=op};
    return &wire;
}
static VkResult end_call(Wire *p) {
    assert(!p->failed);
    VkResult r = send_record(p->op, p->pos);
    if (r >= 0)
        for (unsigned i = 0; i < p->replies; ++i) {
            Reply *reply = &p->output[i];
            copy_reply(reply, reply->target, p->data + reply->offset);
        }
    return r;
}
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wunused-function"
#include "vk-guest.inc"
#pragma clang diagnostic pop

static uint32_t share(VkImage image) {
    struct hvk_shared_image *request = (void *)(mail->data + sizeof(struct hvk_command));
    *request = (struct hvk_shared_image){.image=(uintptr_t)image};
    assert(send_record(OP_Share, sizeof *request) == VK_SUCCESS);
    return request->token;
}
static VkDeviceMemory storage(VkDevice device, VkPhysicalDeviceMemoryProperties *types,
                              const VkMemoryRequirements *req, unsigned required) {
    for (unsigned i = 0; i < types->memoryTypeCount; ++i) {
        if (!(req->memoryTypeBits & (1u << i)) || (types->memoryTypes[i].propertyFlags & required) != required)
            continue;
        VkDeviceMemory mem;
        VkMemoryAllocateInfo info = {.sType=VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
            .allocationSize=req->size, .memoryTypeIndex=i};
        assert(raw_AllocateMemory(device, &info, NULL, &mem) == VK_SUCCESS);
        return mem;
    }
    abort();
}

static VkShaderModule shader(VkDevice device, const uint32_t *code, size_t size) {
    VkShaderModuleCreateInfo info = {.sType=VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO, .codeSize=size, .pCode=code};
    VkShaderModule module;
    assert(gCreateShaderModule(device, &info, NULL, &module) == VK_SUCCESS);
    return module;
}

/* Draw two triangles as a strip, a fan and a list, with pipelines that take
   flat values from the first or the last vertex, all in one render pass. */
static void flat_shading(VkPhysicalDevice physical, VkPhysicalDeviceMemoryProperties *types) {
    const float priority = 1;
    VkPhysicalDeviceVulkan12Features features = {.sType=VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_FEATURES,
        .imagelessFramebuffer=VK_TRUE};
    VkDeviceQueueCreateInfo qci = {.sType=VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,
        .queueCount=1, .pQueuePriorities=&priority};
    const char *extension = VK_EXT_PROVOKING_VERTEX_EXTENSION_NAME;
    VkDeviceCreateInfo ci = {.sType=VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO, .pNext=&features,
        .queueCreateInfoCount=1, .pQueueCreateInfos=&qci,
        .enabledExtensionCount=1, .ppEnabledExtensionNames=&extension};
    VkDevice device;
    assert(raw_CreateDevice(physical, &ci, NULL, &device) == VK_SUCCESS);
    VkQueue q;
    gGetDeviceQueue(device, 0, 0, &q);

    enum { N = 16, CELLS = 6 };
    VkMemoryRequirements req;
    VkBuffer buffer;
    VkBufferCreateInfo bi = {.sType=VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO, .size=N*N*CELLS*4 + 6*2,
        .usage=VK_BUFFER_USAGE_TRANSFER_DST_BIT | VK_BUFFER_USAGE_INDEX_BUFFER_BIT};
    assert(gCreateBuffer(device, &bi, NULL, &buffer) == VK_SUCCESS);
    gGetBufferMemoryRequirements(device, buffer, &req);
    VkDeviceMemory memory = storage(device, types, &req,
        VK_MEMORY_PROPERTY_HOST_COHERENT_BIT | VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT);
    assert(gBindBufferMemory(device, buffer, memory, 0) == VK_SUCCESS);
    void *offset = NULL;
    assert(raw_MapMemory(device, memory, 0, VK_WHOLE_SIZE, 0, &offset) == VK_SUCCESS);
    uint8_t *pixels = (uint8_t *)mail + HVK_CONTROL_SIZE + (uintptr_t)offset;
    memcpy(pixels + N*N*CELLS*4, (uint16_t[]){0,1,2, 2,1,3}, 6*2);

    VkImage image;
    VkImageCreateInfo image_info = {.sType=VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO,
        .imageType=VK_IMAGE_TYPE_2D, .format=VK_FORMAT_R8G8B8A8_UNORM, .extent={N*CELLS,N,1},
        .mipLevels=1, .arrayLayers=1, .samples=VK_SAMPLE_COUNT_1_BIT, .tiling=VK_IMAGE_TILING_OPTIMAL,
        .usage=VK_IMAGE_USAGE_TRANSFER_SRC_BIT | VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT};
    assert(raw_CreateImage(device, &image_info, NULL, &image) == VK_SUCCESS);
    gGetImageMemoryRequirements(device, image, &req);
    VkDeviceMemory image_memory = storage(device, types, &req, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT);
    assert(raw_BindImageMemory(device, image, image_memory, 0) == VK_SUCCESS);
    VkImageSubresourceRange whole = {VK_IMAGE_ASPECT_COLOR_BIT,0,1,0,1};
    VkImageView view;
    VkImageViewCreateInfo view_info = {.sType=VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO, .image=image,
        .viewType=VK_IMAGE_VIEW_TYPE_2D, .format=image_info.format, .subresourceRange=whole};
    assert(gCreateImageView(device, &view_info, NULL, &view) == VK_SUCCESS);

    VkPipelineLayout layout;
    VkPipelineLayoutCreateInfo layout_info = {.sType=VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO};
    assert(gCreatePipelineLayout(device, &layout_info, NULL, &layout) == VK_SUCCESS);
    VkShaderModule vertex = shader(device, flat_vertex, sizeof flat_vertex);
    VkShaderModule fragment = shader(device, flat_fragment, sizeof flat_fragment);
    VkPipelineShaderStageCreateInfo stages[] = {
        {.sType=VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage=VK_SHADER_STAGE_VERTEX_BIT, .module=vertex, .pName="main"},
        {.sType=VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage=VK_SHADER_STAGE_FRAGMENT_BIT, .module=fragment, .pName="main"}};
    VkPipelineVertexInputStateCreateInfo input = {.sType=VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO};
    VkPipelineViewportStateCreateInfo viewport = {.sType=VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO,
        .viewportCount=1, .scissorCount=1};
    VkPipelineMultisampleStateCreateInfo samples = {.sType=VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO,
        .rasterizationSamples=VK_SAMPLE_COUNT_1_BIT};
    VkPipelineColorBlendAttachmentState blend = {.colorWriteMask=0xf};
    VkPipelineColorBlendStateCreateInfo blending = {.sType=VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO,
        .attachmentCount=1, .pAttachments=&blend};
    VkDynamicState states[] = {VK_DYNAMIC_STATE_VIEWPORT, VK_DYNAMIC_STATE_SCISSOR};
    VkPipelineDynamicStateCreateInfo dynamic = {.sType=VK_STRUCTURE_TYPE_PIPELINE_DYNAMIC_STATE_CREATE_INFO,
        .dynamicStateCount=2, .pDynamicStates=states};

    /* Without a view until the pass begins, as ANGLE does it. The wire format still wants the array. */
    VkAttachmentDescription described = {.format=image_info.format, .samples=VK_SAMPLE_COUNT_1_BIT,
        .loadOp=VK_ATTACHMENT_LOAD_OP_CLEAR, .storeOp=VK_ATTACHMENT_STORE_OP_STORE,
        .finalLayout=VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL};
    VkAttachmentReference color = {0, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL};
    VkSubpassDescription subpass = {.colorAttachmentCount=1, .pColorAttachments=&color};
    VkSubpassDependency after = {0, VK_SUBPASS_EXTERNAL, VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT,
        VK_PIPELINE_STAGE_TRANSFER_BIT, VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT, VK_ACCESS_TRANSFER_READ_BIT, 0};
    VkRenderPassCreateInfo pass_info = {.sType=VK_STRUCTURE_TYPE_RENDER_PASS_CREATE_INFO, .attachmentCount=1,
        .pAttachments=&described, .subpassCount=1, .pSubpasses=&subpass, .dependencyCount=1, .pDependencies=&after};
    VkRenderPass pass;
    assert(gCreateRenderPass(device, &pass_info, NULL, &pass) == VK_SUCCESS);
    VkFramebufferAttachmentImageInfo promised = {.sType=VK_STRUCTURE_TYPE_FRAMEBUFFER_ATTACHMENT_IMAGE_INFO,
        .usage=image_info.usage, .width=N*CELLS, .height=N, .layerCount=1,
        .viewFormatCount=1, .pViewFormats=&image_info.format};
    VkFramebufferAttachmentsCreateInfo promise = {.sType=VK_STRUCTURE_TYPE_FRAMEBUFFER_ATTACHMENTS_CREATE_INFO,
        .attachmentImageInfoCount=1, .pAttachmentImageInfos=&promised};
    VkImageView none = VK_NULL_HANDLE;
    VkFramebufferCreateInfo frame_info = {.sType=VK_STRUCTURE_TYPE_FRAMEBUFFER_CREATE_INFO, .pNext=&promise,
        .flags=VK_FRAMEBUFFER_CREATE_IMAGELESS_BIT, .renderPass=pass, .attachmentCount=1,
        .pAttachments=&none, .width=N*CELLS, .height=N, .layers=1};
    VkFramebuffer frame;
    assert(raw_CreateFramebuffer(device, &frame_info, NULL, &frame) == VK_SUCCESS);

    const VkPrimitiveTopology shapes[] = {VK_PRIMITIVE_TOPOLOGY_TRIANGLE_STRIP,
        VK_PRIMITIVE_TOPOLOGY_TRIANGLE_FAN, VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST};
    VkPipelineInputAssemblyStateCreateInfo assembly[CELLS];
    VkPipelineRasterizationStateCreateInfo raster[CELLS];
    VkGraphicsPipelineCreateInfo infos[CELLS];
    VkPipeline pipelines[CELLS];
    for (unsigned i = 0; i < CELLS; ++i) {
        assembly[i] = (VkPipelineInputAssemblyStateCreateInfo){
            .sType=VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO, .topology=shapes[i / 2]};
        raster[i] = (VkPipelineRasterizationStateCreateInfo){
            .sType=VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO, .lineWidth=1,
            .flags=i & 1 ? HVK_LAST_VERTEX : 0};
        infos[i] = (VkGraphicsPipelineCreateInfo){.sType=VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO,
            .renderPass=pass, .stageCount=2, .pStages=stages, .pVertexInputState=&input,
            .pInputAssemblyState=&assembly[i], .pViewportState=&viewport, .pRasterizationState=&raster[i],
            .pMultisampleState=&samples, .pColorBlendState=&blending, .pDynamicState=&dynamic, .layout=layout};
    }
    assert(raw_CreateGraphicsPipelines(device, VK_NULL_HANDLE, CELLS, infos, NULL, pipelines) == VK_SUCCESS);

    VkCommandPool pool;
    VkCommandPoolCreateInfo pc = {.sType=VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO};
    assert(gCreateCommandPool(device, &pc, NULL, &pool) == VK_SUCCESS);
    VkCommandBufferAllocateInfo ac = {.sType=VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
        .commandPool=pool, .commandBufferCount=1, .level=VK_COMMAND_BUFFER_LEVEL_PRIMARY};
    VkCommandBuffer cmd;
    assert(gAllocateCommandBuffers(device, &ac, &cmd) == VK_SUCCESS);
    VkCommandBufferBeginInfo begin = {.sType=VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO};
    assert(gBeginCommandBuffer(cmd, &begin) == VK_SUCCESS);
    VkClearValue clear = {0};
    VkRenderPassAttachmentBeginInfo views = {.sType=VK_STRUCTURE_TYPE_RENDER_PASS_ATTACHMENT_BEGIN_INFO,
        .attachmentCount=1, .pAttachments=&view};
    VkRenderPassBeginInfo rendering = {.sType=VK_STRUCTURE_TYPE_RENDER_PASS_BEGIN_INFO, .pNext=&views,
        .renderPass=pass, .framebuffer=frame, .renderArea={{0,0},{N*CELLS,N}}, .clearValueCount=1, .pClearValues=&clear};
    gCmdBeginRenderPass(cmd, &rendering, VK_SUBPASS_CONTENTS_INLINE);
    gCmdBindIndexBuffer(cmd, buffer, N*N*CELLS*4, VK_INDEX_TYPE_UINT16);
    for (unsigned i = 0; i < CELLS; ++i) {
        VkViewport port = {N*i,0,N,N,0,1};
        VkRect2D scissor = {{N*i,0},{N,N}};
        gCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, pipelines[i]);
        gCmdSetViewport(cmd, 0, 1, &port);
        gCmdSetScissor(cmd, 0, 1, &scissor);
        if (i / 2 == 2) gCmdDrawIndexed(cmd, 6, 1, 0, 0, 0);
        else gCmdDraw(cmd, 4, 1, i / 2 * 4, 0);
    }
    gCmdEndRenderPass(cmd);
    VkBufferImageCopy copy = {.imageSubresource={VK_IMAGE_ASPECT_COLOR_BIT,0,0,1}, .imageExtent=image_info.extent};
    gCmdCopyImageToBuffer(cmd, image, described.finalLayout, buffer, 1, &copy);
    assert(gEndCommandBuffer(cmd) == VK_SUCCESS);
    VkSubmitInfo submit = {.sType=VK_STRUCTURE_TYPE_SUBMIT_INFO, .commandBufferCount=1, .pCommandBuffers=&cmd};
    assert(gQueueSubmit(q, 1, &submit, VK_NULL_HANDLE) == VK_SUCCESS);
    hv_arch_vulkan_drain(gpu);

    /* The vertex each of the two triangles took its value from. The last-vertex
       fan should be 7 and 8: see arch_provoking.h. */
    const uint8_t expected[CELLS][2] = {{1,2}, {3,4}, {6,7}, {5,5}, {1,3}, {3,4}};
    for (unsigned i = 0; i < CELLS; ++i) {
        bool fan = i / 2 == 1;
        const uint8_t *cell = pixels + i*N*4, *a = cell + ((fan ? N-3 : 2)*N*CELLS + 2)*4,
                      *b = cell + ((fan ? 2 : N-3)*N*CELLS + N-3)*4;
        if (*a != expected[i][0] || *b != expected[i][1]) {
            fprintf(stderr, "flat shading case %u took vertices %u and %u, not %u and %u\n",
                    i, *a, *b, expected[i][0], expected[i][1]);
            abort();
        }
    }
    for (unsigned i = 0; i < CELLS; ++i) gDestroyPipeline(device, pipelines[i], NULL);
    gDestroyCommandPool(device, pool, NULL);
    gDestroyShaderModule(device, vertex, NULL);
    gDestroyShaderModule(device, fragment, NULL);
    gDestroyPipelineLayout(device, layout, NULL);
    gDestroyFramebuffer(device, frame, NULL);
    gDestroyRenderPass(device, pass, NULL);
    gDestroyImageView(device, view, NULL);
    raw_DestroyImage(device, image, NULL);
    raw_FreeMemory(device, image_memory, NULL);
    gUnmapMemory(device, memory);
    gDestroyBuffer(device, buffer, NULL);
    raw_FreeMemory(device, memory, NULL);
    raw_DestroyDevice(device, NULL);
}

static void exercise(HvWayland *display, struct hm_packet *packet, bool abandon) {
    assert(send_record(OP_Open, 0) == VK_SUCCESS);
    assert(hv_arch_vulkan_read(gpu, 8, 4) == 1);
    VkPhysicalDevice physical = (VkPhysicalDevice)mail->physical;
    VkPhysicalDeviceDriverProperties driver = {.sType=VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DRIVER_PROPERTIES};
    VkPhysicalDeviceProperties2 props = {.sType=VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROPERTIES_2, .pNext=&driver};
    raw_GetPhysicalDeviceProperties2(physical, &props);
    assert(props.pNext == &driver && !driver.pNext);
    assert(!strncmp(props.properties.deviceName, "Henge Metal", 11));
    assert(!driver.conformanceVersion.major && props.properties.apiVersion == VK_API_VERSION_1_3);
    VkFormat format = VK_FORMAT_B8G8R8A8_UNORM;
    VkFormatProperties first;
    gGetPhysicalDeviceFormatProperties(physical, format, &first);
    VkFormatProperties3 wide = {.sType=VK_STRUCTURE_TYPE_FORMAT_PROPERTIES_3};
    VkFormatProperties2 second = {.sType=VK_STRUCTURE_TYPE_FORMAT_PROPERTIES_2, .pNext=&wide};
    raw_GetPhysicalDeviceFormatProperties2(physical, format, &second);
    assert(first.linearTilingFeatures == second.formatProperties.linearTilingFeatures);
    assert(first.optimalTilingFeatures & VK_FORMAT_FEATURE_SAMPLED_IMAGE_BIT);
    assert(wide.optimalTilingFeatures & VK_FORMAT_FEATURE_2_SAMPLED_IMAGE_BIT);
#if TARGET_OS_SIMULATOR
    /* A shared linear texture aborts in simulator Metal. Both feature
       queries must let apps select the staged upload path instead. */
    assert(!first.linearTilingFeatures && !wide.linearTilingFeatures);
    VkImageFormatProperties linear;
    assert(gGetPhysicalDeviceImageFormatProperties(physical, format, VK_IMAGE_TYPE_2D,
        VK_IMAGE_TILING_LINEAR, VK_IMAGE_USAGE_SAMPLED_BIT, 0, &linear) == VK_ERROR_FORMAT_NOT_SUPPORTED);
    VkPhysicalDeviceImageFormatInfo2 query = {.sType=VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_IMAGE_FORMAT_INFO_2,
        .format=format,.type=VK_IMAGE_TYPE_2D,.tiling=VK_IMAGE_TILING_LINEAR,.usage=VK_IMAGE_USAGE_SAMPLED_BIT};
    VkImageFormatProperties2 answer = {.sType=VK_STRUCTURE_TYPE_IMAGE_FORMAT_PROPERTIES_2};
    assert(raw_GetPhysicalDeviceImageFormatProperties2(physical, &query, &answer) == VK_ERROR_FORMAT_NOT_SUPPORTED);
#endif
    VkPhysicalDeviceMemoryProperties types;
    gGetPhysicalDeviceMemoryProperties(physical, &types);
    assert(types.memoryTypeCount && types.memoryHeaps[0].size <= 1536u << 20);
    if (hv_arch_vulkan_read(gpu, HVK_FEATURES * 4, 4) & HVK_PROVOKING_VERTEX) flat_shading(physical, &types);
    const float priority = 1;
    VkDeviceQueueCreateInfo qci = {.sType=VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,
        .queueCount=1, .pQueuePriorities=&priority};
    VkDeviceCreateInfo ci = {.sType=VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO,
        .queueCreateInfoCount=1, .pQueueCreateInfos=&qci};
    VkDevice device;
    assert(raw_CreateDevice(physical, &ci, NULL, &device) == VK_SUCCESS);
    VkMemoryAllocateInfo over = {.sType=VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
        .allocationSize=types.memoryHeaps[0].size + 1};
    VkDeviceMemory rejected = VK_NULL_HANDLE;
    assert(raw_AllocateMemory(device, &over, NULL, &rejected) == VK_ERROR_OUT_OF_DEVICE_MEMORY);
    assert(!rejected);
    VkQueue q, same;
    gGetDeviceQueue(device, 0, 0, &q);
    gGetDeviceQueue(device, 0, 0, &same);
    assert(q && q == same);

    VkMemoryRequirements req;
    VkBuffer buffer;
    VkBufferCreateInfo bi = {.sType=VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO, .size=65536,
        .usage=VK_BUFFER_USAGE_TRANSFER_DST_BIT, .sharingMode=VK_SHARING_MODE_EXCLUSIVE};
    assert(gCreateBuffer(device, &bi, NULL, &buffer) == VK_SUCCESS);
    gGetBufferMemoryRequirements(device, buffer, &req);
    VkDeviceMemory memory = storage(device, &types, &req,
        VK_MEMORY_PROPERTY_HOST_COHERENT_BIT | VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT);
    assert(gBindBufferMemory(device, buffer, memory, 0) == VK_SUCCESS);
    void *offset = NULL;
    assert(raw_MapMemory(device, memory, 0, VK_WHOLE_SIZE, 0, &offset) == VK_SUCCESS);
    assert((uintptr_t)offset <= HVK_MEMORY_SIZE - bi.size);
    uint32_t *mapped = (void *)((uint8_t *)mail + HVK_CONTROL_SIZE + (uintptr_t)offset);
    memset(mapped, 0, bi.size);

    /* Zink destroys a push descriptor set layout when a GL context is
       recreated, while descriptor sets allocated from that layout remain in
       batch pools and are updated by the next context. Keep the native layout
       alive while the device exists so MoltenVK's sets keep a valid pointer. */
    VkDescriptorSetLayoutBinding dsl_binding = {.binding=0,
        .descriptorType=VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER, .descriptorCount=1,
        .stageFlags=VK_SHADER_STAGE_ALL_GRAPHICS};
    VkDescriptorSetLayoutCreateInfo dsl_ci = {.sType=VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO,
        .bindingCount=1, .pBindings=&dsl_binding};
    VkDescriptorSetLayout dsl;
    assert(gCreateDescriptorSetLayout(device, &dsl_ci, NULL, &dsl) == VK_SUCCESS);
    VkDescriptorPoolSize ds_size = {.type=VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER, .descriptorCount=1};
    VkDescriptorPoolCreateInfo dp_ci = {.sType=VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO,
        .maxSets=1, .poolSizeCount=1, .pPoolSizes=&ds_size};
    VkDescriptorPool dp;
    assert(gCreateDescriptorPool(device, &dp_ci, NULL, &dp) == VK_SUCCESS);
    VkDescriptorSet ds;
    VkDescriptorSetAllocateInfo ds_ai = {.sType=VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO,
        .descriptorPool=dp, .descriptorSetCount=1, .pSetLayouts=&dsl};
    assert(gAllocateDescriptorSets(device, &ds_ai, &ds) == VK_SUCCESS);
    gDestroyDescriptorSetLayout(device, dsl, NULL);
    VkDescriptorBufferInfo ds_range = {.buffer=buffer, .offset=0, .range=bi.size};
    VkWriteDescriptorSet ds_write = {.sType=VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET,
        .dstSet=ds, .dstBinding=0, .dstArrayElement=0, .descriptorCount=1,
        .descriptorType=VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER, .pBufferInfo=&ds_range};
    gUpdateDescriptorSets(device, 1, &ds_write, 0, NULL);
    gDestroyDescriptorPool(device, dp, NULL);

    enum { W = 67, H = 17 };
    VkImage image;
    VkImageCreateInfo image_info = {.sType=VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO,
        .imageType=VK_IMAGE_TYPE_2D, .format=VK_FORMAT_B8G8R8A8_UNORM, .extent={W,H,1},
        .mipLevels=1, .arrayLayers=1, .samples=VK_SAMPLE_COUNT_1_BIT, .tiling=VK_IMAGE_TILING_OPTIMAL,
        .usage=VK_IMAGE_USAGE_TRANSFER_SRC_BIT | VK_IMAGE_USAGE_TRANSFER_DST_BIT | VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT};
    assert(raw_CreateImage(device, &image_info, NULL, &image) == VK_SUCCESS);
    gGetImageMemoryRequirements(device, image, &req);
    VkDeviceMemory image_memory = storage(device, &types, &req, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT);
    assert(raw_BindImageMemory(device, image, image_memory, 0) == VK_SUCCESS);
    assert(!share(image));
    hv_wayland_write(display, HM_SURFACE_ENABLE, HM_MAGIC, 4);
    uint32_t token = share(image);
    assert(token && token == share(image));
    assert(!share((VkImage)buffer));

    VkCommandPool pool;
    VkCommandPoolCreateInfo pc = {.sType=VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO};
    assert(gCreateCommandPool(device, &pc, NULL, &pool) == VK_SUCCESS);
    VkCommandBufferAllocateInfo ac = {.sType=VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
        .commandPool=pool,.commandBufferCount=1,.level=VK_COMMAND_BUFFER_LEVEL_PRIMARY};
    VkCommandBuffer cmd;
    assert(gAllocateCommandBuffers(device, &ac, &cmd) == VK_SUCCESS);
    VkCommandBufferBeginInfo begin = {.sType=VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO};
    assert(gBeginCommandBuffer(cmd, &begin) == VK_SUCCESS);
    gCmdFillBuffer(cmd, buffer, 0, bi.size, 0x9a6f53e2);
    VkImageMemoryBarrier init = {.sType=VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER,
        .oldLayout=VK_IMAGE_LAYOUT_UNDEFINED, .newLayout=VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL,
        .dstAccessMask=VK_ACCESS_TRANSFER_WRITE_BIT, .image=image,
        .srcQueueFamilyIndex=VK_QUEUE_FAMILY_IGNORED, .dstQueueFamilyIndex=VK_QUEUE_FAMILY_IGNORED,
        .subresourceRange={VK_IMAGE_ASPECT_COLOR_BIT,0,1,0,1}};
    gCmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT,VK_PIPELINE_STAGE_TRANSFER_BIT,
        0,0,NULL,0,NULL,1,&init);
    VkClearColorValue red = {.float32={1,0,0,1}};
    gCmdClearColorImage(cmd,image,init.newLayout,&red,1,&init.subresourceRange);
    VkMemoryBarrier read = {.sType=VK_STRUCTURE_TYPE_MEMORY_BARRIER,
        .srcAccessMask=VK_ACCESS_TRANSFER_WRITE_BIT,.dstAccessMask=VK_ACCESS_HOST_READ_BIT};
    gCmdPipelineBarrier(cmd,VK_PIPELINE_STAGE_TRANSFER_BIT,VK_PIPELINE_STAGE_HOST_BIT,
        0,1,&read,0,NULL,0,NULL);
    assert(gEndCommandBuffer(cmd) == VK_SUCCESS);
    VkSubmitInfo submit = {.sType=VK_STRUCTURE_TYPE_SUBMIT_INFO,.commandBufferCount=1,.pCommandBuffers=&cmd};
    assert(gQueueSubmit(q, 1, &submit, VK_NULL_HANDLE) == VK_SUCCESS);
    hv_arch_vulkan_drain(gpu);
    for (size_t i = 0; i < bi.size/4; ++i) assert(mapped[i] == 0x9a6f53e2);

    hv_wayland_write(display, HM_SURFACE_REG, token, 4);
    assert(hv_wayland_read(display, HM_SURFACE_REG, 4) == W*H*4);
    packet->count = 1;
    packet->draws[0] = (struct hm_draw){0,0,W,H,0,HM_CACHED,W,255};
    hv_wayland_write(display, 0, HM_PRESENT | sizeof *packet, 4);
    hv_wayland_drain(display);
    assert(hv_wayland_read(display, 4, 4) == 1);
    const uint32_t *pixels = (void *)packet->pixels;
    assert(pixels[HM_WIDTH*(H-1) + W-1] == 0xffff0000);
    hv_wayland_write(display, HM_SURFACE_READ, token, 4);
    assert(hv_wayland_read(display, HM_SURFACE_READ, 4) == W*H*4);
    for (unsigned i = 0; i < W*H; ++i) assert(pixels[i] == 0xffff0000);

    if (abandon) {
        /* Same callback as the panel after the OFD lease expires. */
        hv_arch_vulkan_write(gpu, HVK_REAP, HVK_MAGIC, 4);
    } else {
        gDestroyCommandPool(device, pool, NULL);
        raw_DestroyImage(device, image, NULL);
        assert(!share(image));
        raw_FreeMemory(device, image_memory, NULL);
        gUnmapMemory(device, memory);
        gDestroyBuffer(device, buffer, NULL);
        raw_FreeMemory(device, memory, NULL);
        raw_DestroyDevice(device, NULL);
        assert(send_record(OP_Close, 0) == VK_SUCCESS);
    }
    hv_wayland_write(display, HM_SURFACE_REG, token, 4);
    assert(!hv_wayland_read(display, HM_SURFACE_REG, 4));
    hv_wayland_write(display, 4, 1, 4);
    assert(!hv_arch_vulkan_read(gpu, 8, 4));
}

int main(void) {
    assert(!hv_arch_vulkan_read(NULL, 0, 4));
    hv_arch_vulkan_write(NULL, 0, HVK_MAGIC, 4);
    hv_arch_vulkan_drain(NULL);
    hv_arch_vulkan_destroy(NULL);
    struct hm_packet *packet = calloc(1, HM_CAPACITY);
    assert(packet);
    HvWayland *display = hv_wayland_create((uint8_t *)packet);
    assert(display);
    gpu = hv_arch_vulkan_create(display);
    assert(gpu);
    mail = hv_arch_vulkan_shared(gpu);
    assert(hv_arch_vulkan_read(gpu,0,4) == HVK_MAGIC);
    assert(hv_arch_vulkan_read(gpu,4,4) == HVK_REVISION);
    assert(!hv_arch_vulkan_read(gpu,0,8));
    mail->version = HVK_MAGIC;
    assert(send_record(OP_Open, 0) == VK_ERROR_INCOMPATIBLE_DRIVER);
    mail->revision = HVK_REVISION;
    assert(send_record(OP_Open, HVK_PAYLOAD) == VK_ERROR_INCOMPATIBLE_DRIVER);
    assert(send_record(OP_Close, 0) == VK_ERROR_DEVICE_LOST);
    exercise(display, packet, false);
    exercise(display, packet, true);
    exercise(display, packet, false);
    hv_arch_vulkan_destroy(gpu);
    hv_wayland_destroy(display);
    free(packet);
    puts("Vulkan memory, GPU transfer, direct Wayland output and client recovery passed");
    return 0;
}
