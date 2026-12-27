/* The interface between Mesa's libgbm and its backends, version 1, reduced
   to what pixmap.h needs. Mesa promises never to change these structures.
   From src/gbm/main/gbm_backend_abi.h:
   Copyright (c) 2021 NVIDIA Corporation, under the MIT license. */
#define GBM_FORMAT_XRGB8888 0x34325258u
#define GBM_FORMAT_ARGB8888 0x34325241u
#define GBM_BO_USE_SCANOUT 1u
#define GBM_BO_USE_RENDERING 4u
#define GBM_BO_IMPORT_FD_MODIFIER 0x5504u
union gbm_bo_handle { void *ptr; int32_t s32; uint32_t u32; int64_t s64; uint64_t u64; };
struct gbm_import_fd_modifier_data {
    uint32_t width, height, format, num_fds;
    int fds[4], strides[4], offsets[4];
    uint64_t modifier;
};
struct gbm_bo {
    struct gbm_device *gbm;
    uint32_t width, height, stride, format;
    union gbm_bo_handle handle;
    void *user_data;
    void (*destroy_user_data)(struct gbm_bo *, void *);
};
struct gbm_device {
    struct gbm_device *(*dummy)(int);
    const void *backend_desc;
    uint32_t backend_version;
    int fd;
    const char *name;
    void (*destroy)(struct gbm_device *);
    int (*is_format_supported)(struct gbm_device *, uint32_t format, uint32_t usage);
    int (*get_format_modifier_plane_count)(struct gbm_device *, uint32_t format, uint64_t modifier);
    struct gbm_bo *(*bo_create)(struct gbm_device *, uint32_t width, uint32_t height, uint32_t format,
                                uint32_t usage, const uint64_t *modifiers, const unsigned count);
    struct gbm_bo *(*bo_import)(struct gbm_device *, uint32_t type, void *buffer, uint32_t usage);
    void *(*bo_map)(struct gbm_bo *, uint32_t x, uint32_t y, uint32_t width, uint32_t height,
                    uint32_t flags, uint32_t *stride, void **data);
    void (*bo_unmap)(struct gbm_bo *, void *data);
    int (*bo_write)(struct gbm_bo *, const void *pixels, size_t size);
    int (*bo_get_fd)(struct gbm_bo *);
    int (*bo_get_planes)(struct gbm_bo *);
    union gbm_bo_handle (*bo_get_handle)(struct gbm_bo *, int plane);
    int (*bo_get_plane_fd)(struct gbm_bo *, int plane);
    uint32_t (*bo_get_stride)(struct gbm_bo *, int plane);
    uint32_t (*bo_get_offset)(struct gbm_bo *, int plane);
    uint64_t (*bo_get_modifier)(struct gbm_bo *);
    void (*bo_destroy)(struct gbm_bo *);
    struct gbm_surface *(*surface_create)(struct gbm_device *, uint32_t width, uint32_t height,
        uint32_t format, uint32_t flags, const uint64_t *modifiers, const unsigned count);
    struct gbm_bo *(*surface_lock_front_buffer)(struct gbm_surface *);
    void (*surface_release_buffer)(struct gbm_surface *, struct gbm_bo *);
    int (*surface_has_free_buffers)(struct gbm_surface *);
    void (*surface_destroy)(struct gbm_surface *);
};
struct gbm_backend {
    uint32_t backend_version;
    const char *backend_name;
    struct gbm_device *(*create_device)(int fd, uint32_t version);
};
