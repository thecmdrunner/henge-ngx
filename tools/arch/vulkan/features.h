/* Additions the pinned wire format has no field for. A word in page 0 says
   which of them this host has: older hosts read as zero there and older
   drivers never look. codec.h and protocol.h must not change for these,
   because the driver on an installed disk checks their revision. */
#ifndef HENGE_VULKAN_FEATURES_H
#define HENGE_VULKAN_FEATURES_H
#define HVK_FEATURES 3u         /* index of the word in page 0 */
#define HVK_PROVOKING_VERTEX 1u /* the GPU can take flat values from the last vertex */

/* In VkPipelineRasterizationStateCreateInfo.flags, which Vulkan reserves.
   Set for VK_PROVOKING_VERTEX_MODE_LAST_VERTEX_EXT. */
#define HVK_LAST_VERTEX 1u
#endif
