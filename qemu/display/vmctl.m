/*
 * -display vmctl: vmctl shows the VM's screen in a window of its own
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 *
 * See vmctl-display.h for how the two talk. The app may come and go: with
 * nobody watching, the VM runs on and nothing is drawn.
 *
 * Everything here runs with the BQL held. GPU work that has finished comes
 * back through a bottom half.
 */

#include "qemu/osdep.h"

#include <IOSurface/IOSurface.h>
#include <mach/mach.h>
#include <servers/bootstrap.h>
#include <sys/socket.h>
#include <sys/un.h>
#ifdef CONFIG_OPENGL
#import <Metal/Metal.h>
#endif

#include "qemu/cutils.h"
#include "qemu/error-report.h"
#include "qemu/main-loop.h"
#include "qemu/module.h"
#include "qemu/sockets.h"
#include "qemu/timer.h"
#include "qapi/error.h"
#include "system/system.h"
#include "ui/console.h"
#include "ui/input.h"
#include "ui/kbd-state.h"
#include "ui/surface.h"
#ifdef CONFIG_OPENGL
#include "ui/egl-context.h"
#include "ui/egl-helpers.h"
#endif
#include "ui/vmctl-display.h"

/* An app that takes this much without reading it has hung */
#define MAX_UNSENT (32 * 1024 * 1024)
#define MAX_MESSAGE 4096

typedef struct Area {
    int x0, y0, x1, y1;
} Area;

typedef struct Buffer {
    IOSurfaceRef surface;
    bool shown;                 /* the app has it */
    Area stale;                 /* where it is older than the guest's screen */
#ifdef CONFIG_OPENGL
    id<MTLTexture> metal;
    EGLSurface egl;
    egl_fb fb;
#endif
} Buffer;

/* The surfaces of one size. GPU work in progress keeps them alive. */
typedef struct BufferSet {
    int refs;
    uint32_t id;
    int width, height;
    Buffer buffers[VMCTL_SURFACE_COUNT];
} BufferSet;

typedef struct VmctlDisplay {
    DisplayChangeListener dcl;
    DisplaySurface *surface;
    QKbdState *keyboard;
    Notifier mouse_mode;
    QEMUCursor *cursor;
    int cursor_x, cursor_y;
    bool cursor_visible;

    char *path;
    int listener;
    int app;                    /* its socket, or -1 */
    bool greeted;
    mach_port_t app_port;       /* takes our surfaces */
    GByteArray *received, *unsent;

    BufferSet *set;
    uint32_t last_set;
    int last_frame;             /* the newest picture's buffer, or -1 */
    bool dirty;                 /* the guest has drawn since */
    bool drawing;               /* the GPU is at work on a frame */

#ifdef CONFIG_OPENGL
    DisplayGLCtx gl;
    EGLContext context;
    bool scanout;               /* the guest's screen is a texture */
    uint32_t texture, texture_width, texture_height;
    bool y0_top;
    uint32_t x, y, width, height;
    id<MTLTexture> metal_texture;
    id<MTLCommandQueue> queue;
    id<MTLRenderPipelineState> pipeline;
    QEMUTimer *fence_timer;
    GLsync fence;
    BufferSet *fence_set;
    int fence_buffer;
#endif
} VmctlDisplay;

static VmctlDisplay *vmctl;

static void present(VmctlDisplay *d);
static void disconnect_app(VmctlDisplay *d);

/* ---- Rectangles ---- */

static bool rect_is_empty(Area r)
{
    return r.x0 >= r.x1 || r.y0 >= r.y1;
}

static Area rect_union(Area a, Area b)
{
    if (rect_is_empty(a)) {
        return b;
    }
    if (rect_is_empty(b)) {
        return a;
    }
    return (Area) { MIN(a.x0, b.x0), MIN(a.y0, b.y0),
                    MAX(a.x1, b.x1), MAX(a.y1, b.y1) };
}

/* ---- Sending ---- */

static void app_is_readable(void *opaque);
static void app_is_writable(void *opaque);

static void watch_app(VmctlDisplay *d)
{
    qemu_set_fd_handler(d->app, app_is_readable,
                        d->unsent->len ? app_is_writable : NULL, d);
}

static void app_is_writable(void *opaque)
{
    VmctlDisplay *d = opaque;
    ssize_t sent = write(d->app, d->unsent->data, d->unsent->len);

    if (sent > 0) {
        g_byte_array_remove_range(d->unsent, 0, sent);
    } else if (sent < 0 && errno != EAGAIN && errno != EINTR) {
        disconnect_app(d);
        return;
    }
    watch_app(d);
}

static void send_message(VmctlDisplay *d, uint32_t type,
                         const uint32_t *values, size_t count,
                         const void *extra, size_t extra_size)
{
    VmctlHeader header = { type, count * sizeof(*values) + extra_size };

    if (d->app < 0 || !d->greeted) {
        return;
    }
    if (d->unsent->len + header.size > MAX_UNSENT) {
        /* Not from here: callers go on using the connection */
        shutdown(d->app, SHUT_RDWR);
        return;
    }
    g_byte_array_append(d->unsent, (uint8_t *)&header, sizeof(header));
    g_byte_array_append(d->unsent, (const uint8_t *)values,
                        count * sizeof(*values));
    if (extra_size) {
        g_byte_array_append(d->unsent, extra, extra_size);
    }
    watch_app(d);
}

#define SEND(d, type, ...) do {                                         \
        const uint32_t values_[] = { __VA_ARGS__ };                     \
        send_message(d, type, values_, ARRAY_SIZE(values_), NULL, 0);   \
    } while (0)

typedef struct SurfaceMessage {
    mach_msg_header_t header;
    mach_msg_body_t body;
    mach_msg_port_descriptor_t surface;
} SurfaceMessage;

static void send_surfaces(VmctlDisplay *d)
{
    BufferSet *set = d->set;

    if (d->app < 0 || !d->greeted || !set) {
        return;
    }
    for (int i = 0; i < VMCTL_SURFACE_COUNT; i++) {
        SurfaceMessage message = {
            .header = {
                .msgh_bits = MACH_MSGH_BITS_SET(MACH_MSG_TYPE_COPY_SEND, 0, 0,
                                                MACH_MSGH_BITS_COMPLEX),
                .msgh_size = sizeof(message),
                .msgh_remote_port = d->app_port,
                .msgh_id = set->id * VMCTL_SURFACE_COUNT + i,
            },
            .body.msgh_descriptor_count = 1,
            .surface = {
                .name = IOSurfaceCreateMachPort(set->buffers[i].surface),
                .disposition = MACH_MSG_TYPE_MOVE_SEND,
                .type = MACH_MSG_PORT_DESCRIPTOR,
            },
        };
        kern_return_t result = mach_msg(&message.header,
                                        MACH_SEND_MSG | MACH_SEND_TIMEOUT,
                                        sizeof(message), 0, MACH_PORT_NULL,
                                        100, MACH_PORT_NULL);
        if (result != KERN_SUCCESS) {
            warn_report("vmctl display: cannot send the screen: %s",
                        mach_error_string(result));
            mach_msg_destroy(&message.header);
            shutdown(d->app, SHUT_RDWR);
            return;
        }
        /* What an earlier app had is ours again */
        set->buffers[i].shown = false;
    }
    SEND(d, VMCTL_SURFACES, set->id, set->width, set->height,
         VMCTL_SURFACE_COUNT);
}

static void send_cursor(VmctlDisplay *d)
{
    QEMUCursor *c = d->cursor;

    if (c) {
        uint32_t values[] = { c->width, c->height, c->hot_x, c->hot_y };
        send_message(d, VMCTL_CURSOR, values, ARRAY_SIZE(values),
                     c->data, (size_t)c->width * c->height * 4);
    }
    SEND(d, VMCTL_CURSOR_AT, d->cursor_x, d->cursor_y, d->cursor_visible);
}

static void mouse_mode_changed(Notifier *notifier, void *data)
{
    VmctlDisplay *d = container_of(notifier, VmctlDisplay, mouse_mode);

    SEND(d, VMCTL_MOUSE_MODE, qemu_input_is_absolute(d->dcl.con));
}

/* ---- Buffers ---- */

static void set_unref(VmctlDisplay *d, BufferSet *set)
{
    if (!set || --set->refs) {
        return;
    }
    for (int i = 0; i < VMCTL_SURFACE_COUNT; i++) {
        Buffer *b = &set->buffers[i];
#ifdef CONFIG_OPENGL
        [b->metal release];
        if (b->egl) {
            eglMakeCurrent(qemu_egl_display, b->egl, b->egl, d->context);
            eglReleaseTexImage(qemu_egl_display, b->egl, EGL_BACK_BUFFER);
            egl_fb_destroy(&b->fb);
            eglMakeCurrent(qemu_egl_display, EGL_NO_SURFACE, EGL_NO_SURFACE,
                           d->context);
            qemu_egl_destroy_surface(b->egl);
        }
#endif
        if (b->surface) {
            CFRelease(b->surface);
        }
    }
    g_free(set);
}

static IOSurfaceRef create_surface(int width, int height)
{
    /* BGRA, which is QEMU's x8r8g8b8 and what Core Animation shows */
    NSDictionary *properties = @{
        (id)kIOSurfaceWidth: @(width),
        (id)kIOSurfaceHeight: @(height),
        (id)kIOSurfaceBytesPerElement: @4,
        (id)kIOSurfacePixelFormat: @((uint32_t)'BGRA'),
    };
    return IOSurfaceCreate((CFDictionaryRef)properties);
}

/* Make sure there are buffers of this size. */
static bool prepare_buffers(VmctlDisplay *d, int width, int height)
{
    BufferSet *set = d->set;

    if (set && set->width == width && set->height == height) {
        return true;
    }
    if (width <= 0 || height <= 0) {
        return false;
    }

    set = g_new0(BufferSet, 1);
    set->refs = 1;
    set->width = width;
    set->height = height;
    for (int i = 0; i < VMCTL_SURFACE_COUNT; i++) {
        set->buffers[i].surface = create_surface(width, height);
        set->buffers[i].stale = (Area) { 0, 0, width, height };
        if (!set->buffers[i].surface) {
            warn_report_once("vmctl display: no memory for a screen of %dx%d",
                             width, height);
            set_unref(d, set);
            return false;
        }
    }
    set->id = ++d->last_set;
    set_unref(d, d->set);
    d->set = set;
    d->last_frame = -1;
    send_surfaces(d);
    return true;
}

static void mark_stale(VmctlDisplay *d, Area area)
{
    for (int i = 0; d->set && i < VMCTL_SURFACE_COUNT; i++) {
        Area *stale = &d->set->buffers[i].stale;
        *stale = rect_union(*stale, area);
    }
    d->dirty = true;
}

/* One that nobody shows: not the app, nor macOS on its behalf */
static int free_buffer(VmctlDisplay *d)
{
    int oldest = -1;

    for (int i = 1; i <= VMCTL_SURFACE_COUNT; i++) {
        int index = (d->last_frame + i) % VMCTL_SURFACE_COUNT;
        Buffer *b = &d->set->buffers[index];
        if (!b->shown && !IOSurfaceIsInUse(b->surface)) {
            oldest = index;
            break;
        }
    }
    return oldest;
}

static void frame_is_ready(VmctlDisplay *d, BufferSet *set, int index)
{
    if (set != d->set) {
        return;                 /* the screen changed its size meanwhile */
    }
    d->last_frame = index;
    if (d->app >= 0 && d->greeted) {
        set->buffers[index].shown = true;
        SEND(d, VMCTL_FRAME, set->id, index);
    }
}

/* ---- Drawing without 3D ---- */

static void copy_screen(DisplaySurface *from, Buffer *to)
{
    Area r = to->stale;
    pixman_image_t *image;

    r.x0 = MAX(r.x0, 0);
    r.y0 = MAX(r.y0, 0);
    r.x1 = MIN(r.x1, surface_width(from));
    r.y1 = MIN(r.y1, surface_height(from));
    to->stale = (Area) { 0 };
    if (rect_is_empty(r)) {
        return;
    }

    IOSurfaceLock(to->surface, 0, NULL);
    /* The alpha channel makes pixman write opaque pixels */
    image = pixman_image_create_bits(PIXMAN_a8r8g8b8,
                                     IOSurfaceGetWidth(to->surface),
                                     IOSurfaceGetHeight(to->surface),
                                     IOSurfaceGetBaseAddress(to->surface),
                                     IOSurfaceGetBytesPerRow(to->surface));
    pixman_image_composite32(PIXMAN_OP_SRC, from->image, NULL, image,
                             r.x0, r.y0, 0, 0, r.x0, r.y0,
                             r.x1 - r.x0, r.y1 - r.y0);
    pixman_image_unref(image);
    IOSurfaceUnlock(to->surface, 0, NULL);
}

/* ---- Drawing with 3D ---- */

#ifdef CONFIG_OPENGL

static bool prepare_egl(VmctlDisplay *d, BufferSet *set, Buffer *b)
{
    EGLint target = 0;

    if (b->egl) {
        return true;
    }
    if (!eglGetConfigAttrib(qemu_egl_display, qemu_egl_config,
                            EGL_BIND_TO_TEXTURE_TARGET_ANGLE, &target)) {
        return false;
    }
    const EGLint attributes[] = {
        EGL_WIDTH, set->width,
        EGL_HEIGHT, set->height,
        EGL_IOSURFACE_PLANE_ANGLE, 0,
        EGL_TEXTURE_TARGET, target,
        EGL_TEXTURE_INTERNAL_FORMAT_ANGLE, GL_BGRA_EXT,
        EGL_TEXTURE_FORMAT, EGL_TEXTURE_RGBA,
        EGL_TEXTURE_TYPE_ANGLE, GL_UNSIGNED_BYTE,
        EGL_IOSURFACE_USAGE_HINT_ANGLE, EGL_IOSURFACE_WRITE_HINT_ANGLE,
        EGL_NONE,
    };
    b->egl = qemu_egl_init_buffer_surface(d->context, EGL_IOSURFACE_ANGLE,
                                          b->surface, attributes);
    if (!b->egl) {
        return false;
    }
    egl_fb_setup_new_tex_target(&b->fb, set->width, set->height,
                                target == EGL_TEXTURE_2D ?
                                GL_TEXTURE_2D : GL_TEXTURE_RECTANGLE);
    eglBindTexImage(qemu_egl_display, b->egl, EGL_BACK_BUFFER);
    return true;
}

static void finish_drawing(VmctlDisplay *d, BufferSet *set, int index, bool ok)
{
    d->drawing = false;
    if (ok) {
        frame_is_ready(d, set, index);
    }
    set_unref(d, set);
    present(d);                 /* the guest may have drawn more */
}

/*
 * The app must not show a frame the GPU hasn't finished. Waiting for the GPU
 * here would stop the VM, so look again a little later instead.
 */
static void check_fence(void *opaque)
{
    VmctlDisplay *d = opaque;
    GLenum state;

    eglMakeCurrent(qemu_egl_display, EGL_NO_SURFACE, EGL_NO_SURFACE,
                   d->context);
    state = glClientWaitSync(d->fence, 0, 0);
    if (state == GL_TIMEOUT_EXPIRED) {
        timer_mod(d->fence_timer,
                  qemu_clock_get_us(QEMU_CLOCK_REALTIME) + 500);
        return;
    }
    glDeleteSync(d->fence);
    d->fence = NULL;
    finish_drawing(d, d->fence_set, d->fence_buffer, state != GL_WAIT_FAILED);
}

static bool draw_gl(VmctlDisplay *d, BufferSet *set, int index)
{
    Buffer *b = &set->buffers[index];
    egl_fb source = {
        .texture = d->texture,
        .texture_target = GL_TEXTURE_2D,
    };
    /* Row 0 of our surface is the top of the screen */
    bool flip = !d->y0_top;
    int top = d->y0_top ? d->y : d->texture_height - d->y - d->height;

    if (!prepare_egl(d, set, b)) {
        return false;
    }
    eglMakeCurrent(qemu_egl_display, b->egl, b->egl, d->context);
    glBindFramebuffer(GL_FRAMEBUFFER, b->fb.framebuffer);
    glDisable(GL_BLEND);
    glDisable(GL_SCISSOR_TEST);
    /* What the guest leaves in the alpha channel means nothing */
    glColorMask(GL_FALSE, GL_FALSE, GL_FALSE, GL_TRUE);
    glClearColor(0, 0, 0, 1);
    glClear(GL_COLOR_BUFFER_BIT);
    glColorMask(GL_TRUE, GL_TRUE, GL_TRUE, GL_FALSE);
    /* The guest's screen can be a part of its texture */
    glViewport(-(int)d->x, -top, d->texture_width, d->texture_height);
    glBindTexture(source.texture_target, source.texture);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
    qemu_gl_run_texture_blit(d->gl.gls, flip);
    glColorMask(GL_TRUE, GL_TRUE, GL_TRUE, GL_TRUE);

    d->fence = glFenceSync(GL_SYNC_GPU_COMMANDS_COMPLETE, 0);
    glFlush();
    return d->fence != NULL;
}

/* Draws the guest's picture as it is, but opaque, in any pixel format */
static NSString *const shader =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "vertex float4 whole(uint id [[vertex_id]]) {\n"
     "    return float4(float2((id << 1) & 2, id & 2) * 2 - 1, 0, 1);\n"
     "}\n"
     "fragment float4 copy(float4 at [[position]],\n"
     "                     texture2d<float> from [[texture(0)]],\n"
     "                     constant uint2 &origin [[buffer(0)]]) {\n"
     "    return float4(from.read(uint2(at.xy) + origin).rgb, 1);\n"
     "}\n";

static bool prepare_metal(VmctlDisplay *d, id<MTLDevice> device)
{
    NSError *error = nil;

    if (d->pipeline) {
        return true;
    }
    d->queue = [device newCommandQueue];
    id<MTLLibrary> library = [device newLibraryWithSource:shader options:nil
                                                    error:&error];
    if (library) {
        MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
        p.vertexFunction = [[library newFunctionWithName:@"whole"] autorelease];
        p.fragmentFunction = [[library newFunctionWithName:@"copy"] autorelease];
        p.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
        d->pipeline = [device newRenderPipelineStateWithDescriptor:p
                                                             error:&error];
        [p release];
        [library release];
    }
    if (!d->pipeline) {
        warn_report_once("vmctl display: %s",
                         error.localizedDescription.UTF8String);
    }
    return d->queue && d->pipeline;
}

typedef struct MetalFrame {
    BufferSet *set;
    int index;
    bool ok;
} MetalFrame;

static void metal_is_done(void *opaque)
{
    g_autofree MetalFrame *frame = opaque;

    finish_drawing(vmctl, frame->set, frame->index, frame->ok);
}

static bool draw_metal(VmctlDisplay *d, BufferSet *set, int index, bool wait)
{
    Buffer *b = &set->buffers[index];
    id<MTLDevice> device = d->metal_texture.device;
    uint32_t origin[2] = { d->x, d->y };

    if (!prepare_metal(d, device)) {
        return false;
    }
    if (!b->metal) {
        MTLTextureDescriptor *t = [MTLTextureDescriptor
            texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                         width:set->width height:set->height
                                     mipmapped:NO];
        t.usage = MTLTextureUsageRenderTarget;
        b->metal = [device newTextureWithDescriptor:t iosurface:b->surface
                                              plane:0];
        if (!b->metal) {
            return false;
        }
    }

    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor
                                     renderPassDescriptor];
    pass.colorAttachments[0].texture = b->metal;
    pass.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;

    id<MTLCommandBuffer> commands = [d->queue commandBuffer];
    id<MTLRenderCommandEncoder> encoder =
        [commands renderCommandEncoderWithDescriptor:pass];
    [encoder setRenderPipelineState:d->pipeline];
    [encoder setFragmentTexture:d->metal_texture atIndex:0];
    [encoder setFragmentBytes:origin length:sizeof(origin) atIndex:0];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0
                vertexCount:3];
    [encoder endEncoding];

    if (wait) {
        [commands commit];
        [commands waitUntilCompleted];
        return commands.status == MTLCommandBufferStatusCompleted;
    }

    MetalFrame *frame = g_new0(MetalFrame, 1);
    frame->set = set;
    frame->index = index;
    [commands addCompletedHandler:^(id<MTLCommandBuffer> done) {
        frame->ok = done.status == MTLCommandBufferStatusCompleted;
        aio_bh_schedule_oneshot(qemu_get_aio_context(), metal_is_done, frame);
    }];
    [commands commit];
    return true;
}

static void draw_3d(VmctlDisplay *d, int index)
{
    BufferSet *set = d->set;
    bool ok;

    set->refs++;
    d->drawing = true;
    if (d->metal_texture) {
        ok = draw_metal(d, set, index, false);
    } else {
        ok = draw_gl(d, set, index);
        if (ok) {
            d->fence_set = set;
            d->fence_buffer = index;
            timer_mod(d->fence_timer,
                      qemu_clock_get_us(QEMU_CLOCK_REALTIME) + 500);
        }
    }
    /* Should the guest go back to a screen without 3D */
    set->buffers[index].stale = (Area) { 0, 0, set->width, set->height };
    if (!ok) {
        warn_report_once("vmctl display: cannot draw the guest's 3D screen");
        d->drawing = false;
        set_unref(d, set);
    }
}

#endif /* CONFIG_OPENGL */

/* Show what the guest has drawn, if anyone watches and a buffer is free. */
static void present(VmctlDisplay *d)
{
    int index;

    if (!d->dirty || d->drawing || d->app < 0 || !d->greeted || !d->set) {
        return;
    }
    index = free_buffer(d);
    if (index < 0) {
        return;                 /* again at the next refresh or FRAME_DONE */
    }
    d->dirty = false;

    @autoreleasepool {
#ifdef CONFIG_OPENGL
        if (d->scanout) {
            draw_3d(d, index);
            return;
        }
#endif
        copy_screen(d->surface, &d->set->buffers[index]);
        frame_is_ready(d, d->set, index);
    }
}

/* ---- What QEMU tells its displays ---- */

static void vmctl_refresh(DisplayChangeListener *dcl)
{
    VmctlDisplay *d = container_of(dcl, VmctlDisplay, dcl);

    qemu_console_hw_update(dcl->con);
    present(d);
}

static void vmctl_update(DisplayChangeListener *dcl, int x, int y, int w, int h)
{
    VmctlDisplay *d = container_of(dcl, VmctlDisplay, dcl);

    mark_stale(d, (Area) { x, y, x + w, y + h });
}

/* The guest's screen is d->surface, all of it */
static void use_surface(VmctlDisplay *d)
{
    int width = surface_width(d->surface), height = surface_height(d->surface);

    if (prepare_buffers(d, width, height)) {
        mark_stale(d, (Area) { 0, 0, width, height });
    }
}

static void vmctl_switch(DisplayChangeListener *dcl, DisplaySurface *surface)
{
    VmctlDisplay *d = container_of(dcl, VmctlDisplay, dcl);

    d->surface = surface;
#ifdef CONFIG_OPENGL
    if (d->scanout) {
        return;
    }
#endif
    if (surface) {
        use_surface(d);
    }
}

static void vmctl_mouse_set(DisplayChangeListener *dcl, int x, int y, bool on)
{
    VmctlDisplay *d = container_of(dcl, VmctlDisplay, dcl);

    d->cursor_x = x;
    d->cursor_y = y;
    d->cursor_visible = on;
    SEND(d, VMCTL_CURSOR_AT, x, y, on);
}

static void vmctl_cursor_define(DisplayChangeListener *dcl, QEMUCursor *cursor)
{
    VmctlDisplay *d = container_of(dcl, VmctlDisplay, dcl);

    cursor_unref(d->cursor);
    d->cursor = cursor ? cursor_ref(cursor) : NULL;
    send_cursor(d);
}

static const DisplayChangeListenerOps ops_2d = {
    .dpy_name             = "vmctl",
    .dpy_refresh          = vmctl_refresh,
    .dpy_gfx_update       = vmctl_update,
    .dpy_gfx_switch       = vmctl_switch,
    .dpy_gfx_check_format = qemu_pixman_check_format,
    .dpy_mouse_set        = vmctl_mouse_set,
    .dpy_cursor_define    = vmctl_cursor_define,
};

#ifdef CONFIG_OPENGL

static void vmctl_scanout_disable(DisplayChangeListener *dcl)
{
    VmctlDisplay *d = container_of(dcl, VmctlDisplay, dcl);

    d->scanout = false;
    d->texture = 0;
    [d->metal_texture release];
    d->metal_texture = nil;
    if (d->surface) {
        use_surface(d);
    }
}

static void vmctl_scanout_texture(DisplayChangeListener *dcl,
                                  uint32_t texture, bool y0_top,
                                  uint32_t texture_width,
                                  uint32_t texture_height,
                                  uint32_t x, uint32_t y,
                                  uint32_t width, uint32_t height,
                                  ScanoutTextureNative native)
{
    VmctlDisplay *d = container_of(dcl, VmctlDisplay, dcl);
    id<MTLTexture> metal = native.type == SCANOUT_TEXTURE_NATIVE_TYPE_METAL ?
        (id<MTLTexture>)native.handle : nil;

    [metal retain];
    [d->metal_texture release];
    d->metal_texture = metal;
    d->scanout = true;
    d->texture = texture;
    d->y0_top = y0_top;
    d->texture_width = texture_width;
    d->texture_height = texture_height;
    d->x = x;
    d->y = y;
    d->width = width;
    d->height = height;
    prepare_buffers(d, width, height);
    d->dirty = true;
}

/*
 * Read the texture now and not at the next refresh: the guest may draw its
 * next frame into it as soon as this returns.
 */
static void vmctl_gl_update(DisplayChangeListener *dcl,
                            uint32_t x, uint32_t y, uint32_t w, uint32_t h)
{
    VmctlDisplay *d = container_of(dcl, VmctlDisplay, dcl);

    d->dirty = true;
    present(d);
}

/* For screendump, which also works with nobody watching */
static DisplaySurface *coroutine_fn vmctl_capture(DisplayChangeListener *dcl,
                                                  const ScanoutTexture *texture,
                                                  Error **errp)
{
    VmctlDisplay *d = container_of(dcl, VmctlDisplay, dcl);
    BufferSet *set = d->set;
    DisplaySurface *copy;
    int index = d->last_frame;

    if (!d->scanout || !set) {
        error_setg(errp, "there is no picture yet");
        return NULL;
    }
    if (d->app < 0 || !d->greeted || index < 0) {
        bool ok = false;

        index = free_buffer(d);
        if (index >= 0 && !d->drawing) {
            @autoreleasepool {
                if (d->metal_texture) {
                    ok = draw_metal(d, set, index, true);
                } else if (draw_gl(d, set, index)) {
                    glFinish();
                    glDeleteSync(d->fence);
                    d->fence = NULL;
                    ok = true;
                }
            }
        }
        if (!ok) {
            error_setg(errp, "cannot read the guest's 3D screen");
            return NULL;
        }
        set->buffers[index].stale = (Area) { 0, 0, set->width, set->height };
        d->last_frame = index;
    }

    IOSurfaceRef from = set->buffers[index].surface;
    copy = qemu_create_displaysurface(set->width, set->height);
    IOSurfaceLock(from, kIOSurfaceLockReadOnly, NULL);
    for (int y = 0; y < set->height; y++) {
        memcpy((uint8_t *)surface_data(copy) + y * surface_stride(copy),
               (uint8_t *)IOSurfaceGetBaseAddress(from) +
               y * IOSurfaceGetBytesPerRow(from), set->width * 4);
    }
    IOSurfaceUnlock(from, kIOSurfaceLockReadOnly, NULL);
    return copy;
}

static const DisplayChangeListenerOps ops_3d = {
    .dpy_name               = "vmctl-gl",
    .dpy_refresh            = vmctl_refresh,
    .dpy_gfx_update         = vmctl_update,
    .dpy_gfx_switch         = vmctl_switch,
    .dpy_gfx_check_format   = qemu_pixman_check_format,
    .dpy_mouse_set          = vmctl_mouse_set,
    .dpy_cursor_define      = vmctl_cursor_define,
    .dpy_gl_capture         = vmctl_capture,
    .dpy_gl_scanout_disable = vmctl_scanout_disable,
    .dpy_gl_scanout_texture = vmctl_scanout_texture,
    .dpy_gl_update          = vmctl_gl_update,
};

static bool is_compatible(DisplayGLCtx *gl, DisplayChangeListener *dcl)
{
    return dcl->ops == &ops_3d;
}

static QEMUGLContext create_context(DisplayGLCtx *gl, QEMUGLParams *params)
{
    VmctlDisplay *d = container_of(gl, VmctlDisplay, gl);

    eglMakeCurrent(qemu_egl_display, EGL_NO_SURFACE, EGL_NO_SURFACE,
                   d->context);
    return qemu_egl_create_context(gl, params, d->context);
}

static const DisplayGLCtxOps gl_ops = {
    .dpy_gl_ctx_is_compatible_dcl = is_compatible,
    .dpy_gl_ctx_create       = create_context,
    .dpy_gl_ctx_destroy      = qemu_egl_destroy_context,
    .dpy_gl_ctx_make_current = qemu_egl_make_context_current,
};

static void start_3d(VmctlDisplay *d)
{
    if (qemu_egl_init_dpy_cocoa(DISPLAY_GL_MODE_ES) ||
        !(d->context = qemu_egl_init_ctx())) {
        error_report("-display vmctl: this QEMU cannot draw 3D here");
        exit(1);
    }
    d->gl.ops = &gl_ops;
    d->gl.gls = qemu_gl_init_shader();
    d->fence_timer = timer_new_us(QEMU_CLOCK_REALTIME, check_fence, d);
    for (int i = 0; ; i++) {
        QemuConsole *con = qemu_console_lookup_by_index(i);
        if (!con) {
            break;
        }
        qemu_console_set_display_gl_ctx(con, &d->gl);
    }
    /* We draw on the main loop's thread, which isn't this one */
    eglMakeCurrent(qemu_egl_display, EGL_NO_SURFACE, EGL_NO_SURFACE,
                   EGL_NO_CONTEXT);
}

#endif /* CONFIG_OPENGL */

/* ---- The app ---- */

static void disconnect_app(VmctlDisplay *d)
{
    if (d->app < 0) {
        return;
    }
    qemu_set_fd_handler(d->app, NULL, NULL, NULL);
    close(d->app);
    d->app = -1;
    d->greeted = false;
    g_byte_array_set_size(d->received, 0);
    g_byte_array_set_size(d->unsent, 0);
    if (d->app_port) {
        mach_port_deallocate(mach_task_self(), d->app_port);
        d->app_port = MACH_PORT_NULL;
    }
    for (int i = 0; d->set && i < VMCTL_SURFACE_COUNT; i++) {
        d->set->buffers[i].shown = false;
    }
    /* No key or button stays down behind the user's back */
    qkbd_state_lift_all_keys(d->keyboard);
    for (int b = 0; b < INPUT_BUTTON__MAX; b++) {
        qemu_input_queue_btn(d->dcl.con, b, false);
    }
    qemu_input_event_sync();
}

static bool greet_app(VmctlDisplay *d, const uint8_t *data, size_t size)
{
    uint32_t version;
    g_autofree char *service = NULL;
    kern_return_t result;

    if (d->greeted || size <= sizeof(version)) {
        return false;
    }
    memcpy(&version, data, sizeof(version));
    if (version != VMCTL_DISPLAY_VERSION) {
        warn_report("vmctl display: the app speaks version %u, "
                    "but this QEMU version %u", version, VMCTL_DISPLAY_VERSION);
        return false;
    }
    service = g_strndup((const char *)data + sizeof(version),
                        size - sizeof(version));
    result = bootstrap_look_up(bootstrap_port, service, &d->app_port);
    if (result != KERN_SUCCESS) {
        warn_report("vmctl display: cannot reach the app: %s",
                    bootstrap_strerror(result));
        return false;
    }
    d->greeted = true;
    SEND(d, VMCTL_WELCOME, VMCTL_DISPLAY_VERSION);
    SEND(d, VMCTL_MOUSE_MODE, qemu_input_is_absolute(d->dcl.con));
    send_cursor(d);
    send_surfaces(d);
    d->dirty = true;
    present(d);
    return true;
}

static void frame_done(VmctlDisplay *d, uint32_t set, uint32_t index)
{
    if (d->set && d->set->id == set && index < VMCTL_SURFACE_COUNT) {
        d->set->buffers[index].shown = false;
        present(d);
    }
}

static void window_changed(VmctlDisplay *d, const uint32_t *v)
{
    QemuUIInfo info = {
        .width = v[0], .height = v[1],
        .width_mm = v[2], .height_mm = v[3],
        .refresh_rate = v[4],
    };

    if (v[4]) {
        qemu_console_listener_set_refresh(&d->dcl, MAX(1, 1000000 / v[4]));
    }
    if (v[0] && v[1]) {
        qemu_console_set_ui_info(d->dcl.con, &info, true);
    }
}

/* Returns whether the message makes sense. */
static bool handle_message(VmctlDisplay *d, uint32_t type,
                           const uint8_t *data, size_t size)
{
    static const uint8_t counts[] = {
        [VMCTL_FRAME_DONE] = 2, [VMCTL_KEY] = 2, [VMCTL_BUTTON] = 2,
        [VMCTL_MOVE_TO] = 4, [VMCTL_MOVE_BY] = 2, [VMCTL_WINDOW] = 5,
        [VMCTL_RELEASE_KEYS] = 0,
    };
    QemuConsole *con = d->dcl.con;
    uint32_t v[5] = { 0 };

    if (type == VMCTL_HELLO) {
        return greet_app(d, data, size);
    }
    if (!d->greeted) {
        return false;
    }
    if (type >= ARRAY_SIZE(counts)) {
        return true;            /* from a newer app */
    }
    if (size != counts[type] * sizeof(uint32_t)) {
        return false;
    }
    memcpy(v, data, size);

    switch (type) {
    case VMCTL_FRAME_DONE:
        frame_done(d, v[0], v[1]);
        break;
    case VMCTL_KEY:
        qkbd_state_key_event(d->keyboard, v[0], v[1]);
        break;
    case VMCTL_BUTTON:
        if (v[0] >= INPUT_BUTTON__MAX) {
            return false;
        }
        qemu_input_queue_btn(con, v[0], v[1]);
        qemu_input_event_sync();
        break;
    case VMCTL_MOVE_TO:
        if (!v[2] || !v[3] || v[2] > INT_MAX || v[3] > INT_MAX) {
            return false;
        }
        qemu_input_queue_abs(con, INPUT_AXIS_X, MIN(v[0], v[2]), 0, v[2]);
        qemu_input_queue_abs(con, INPUT_AXIS_Y, MIN(v[1], v[3]), 0, v[3]);
        qemu_input_event_sync();
        break;
    case VMCTL_MOVE_BY:
        qemu_input_queue_rel(con, INPUT_AXIS_X, (int32_t)v[0]);
        qemu_input_queue_rel(con, INPUT_AXIS_Y, (int32_t)v[1]);
        qemu_input_event_sync();
        break;
    case VMCTL_WINDOW:
        window_changed(d, v);
        break;
    case VMCTL_RELEASE_KEYS:
        qkbd_state_lift_all_keys(d->keyboard);
        break;
    }
    return true;
}

static void app_is_readable(void *opaque)
{
    VmctlDisplay *d = opaque;
    uint8_t buffer[16384];
    ssize_t count = read(d->app, buffer, sizeof(buffer));
    size_t used = 0;

    if (count < 0 && (errno == EAGAIN || errno == EINTR)) {
        return;
    }
    if (count <= 0) {
        disconnect_app(d);
        return;
    }
    g_byte_array_append(d->received, buffer, count);

    while (d->received->len - used >= sizeof(VmctlHeader)) {
        VmctlHeader header;
        memcpy(&header, d->received->data + used, sizeof(header));
        if (header.size > MAX_MESSAGE) {
            disconnect_app(d);
            return;
        }
        if (d->received->len - used < sizeof(header) + header.size) {
            break;
        }
        if (!handle_message(d, header.type,
                            d->received->data + used + sizeof(header),
                            header.size)) {
            disconnect_app(d);
            return;
        }
        used += sizeof(header) + header.size;
    }
    if (used) {
        g_byte_array_remove_range(d->received, 0, used);
    }
}

/* The newest app wins: an earlier one may have hung. */
static void app_connects(void *opaque)
{
    VmctlDisplay *d = opaque;
    int fd = accept(d->listener, NULL, NULL), on = 1;
    uid_t user;
    gid_t group;

    if (fd < 0) {
        return;
    }
    if (getpeereid(fd, &user, &group) || user != geteuid()) {
        close(fd);
        return;
    }
    disconnect_app(d);
    qemu_set_cloexec(fd);
    qemu_set_blocking(fd, false, &error_abort);
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof(on));
    d->app = fd;
    watch_app(d);
}

static void listen_for_apps(VmctlDisplay *d)
{
    struct sockaddr_un address = { .sun_family = AF_UNIX };
    mode_t mask;
    int result;

    if (strlen(d->path) >= sizeof(address.sun_path)) {
        error_report("-display vmctl: the socket's path is too long: %s",
                     d->path);
        exit(1);
    }
    pstrcpy(address.sun_path, sizeof(address.sun_path), d->path);
    unlink(d->path);
    d->listener = qemu_socket(AF_UNIX, SOCK_STREAM, 0);
    mask = umask(0077);
    result = d->listener < 0 ? -1 :
        bind(d->listener, (struct sockaddr *)&address, sizeof(address));
    umask(mask);
    if (result || listen(d->listener, 4)) {
        error_report("-display vmctl: cannot listen on %s: %s", d->path,
                     strerror(errno));
        exit(1);
    }
    qemu_set_blocking(d->listener, false, &error_abort);
    qemu_set_fd_handler(d->listener, app_connects, NULL, d);
}

/* ---- Start and end ---- */

static void vmctl_early_init(DisplayOptions *options)
{
    if (options->has_gl && options->gl != DISPLAY_GL_MODE_OFF) {
        if (options->gl != DISPLAY_GL_MODE_ES) {
            error_report("-display vmctl: 3D needs gl=es");
            exit(1);
        }
        display_opengl = 1;
    }
}

static void vmctl_init(DisplayState *ds, DisplayOptions *options)
{
    VmctlDisplay *d = g_new0(VmctlDisplay, 1);

    vmctl = d;
    d->app = -1;
    d->last_frame = -1;
    d->received = g_byte_array_new();
    d->unsent = g_byte_array_new();
    d->path = g_strdup(options->u.vmctl.socket);
    d->dcl.con = qemu_console_lookup_default();
    d->keyboard = qkbd_state_init(d->dcl.con);
    d->dcl.ops = &ops_2d;
#ifdef CONFIG_OPENGL
    if (display_opengl) {
        start_3d(d);
        d->dcl.ops = &ops_3d;
    }
#endif
    d->mouse_mode.notify = mouse_mode_changed;
    qemu_add_mouse_mode_change_notifier(&d->mouse_mode);
    qemu_console_register_listener(d->dcl.con, &d->dcl, d->dcl.ops);
    listen_for_apps(d);
}

static void vmctl_cleanup(void)
{
    if (vmctl) {
        unlink(vmctl->path);
    }
}

static QemuDisplay qemu_display_vmctl = {
    .type       = DISPLAY_TYPE_VMCTL,
    .early_init = vmctl_early_init,
    .init       = vmctl_init,
    .cleanup    = vmctl_cleanup,
};

static void register_vmctl(void)
{
    qemu_display_register(&qemu_display_vmctl);
}

type_init(register_vmctl);

#ifdef CONFIG_OPENGL
module_dep("ui-opengl");
#endif
