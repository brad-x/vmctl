/*
 * What QEMU and vmctl say to each other about a VM's display.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 *
 * They talk over a Unix socket that QEMU listens on. Every message is a
 * header and then `size` bytes, all in this computer's own byte order.
 *
 * The picture itself isn't sent: it is in a few IOSurfaces, memory that both
 * processes and the GPU can use. They arrive as Mach ports, which a socket
 * can't carry, so the app makes a Mach service with a name nobody can guess
 * and says the name in its hello. For a new set of surfaces QEMU first sends
 * the ports there, one message for each, and then VMCTL_SURFACES here.
 *
 * QEMU draws only into surfaces the app isn't showing: a surface is the
 * app's from VMCTL_FRAME until the app returns it with VMCTL_FRAME_DONE.
 *
 * vmctl's side is QEMUDisplayConnection.swift: change both together.
 */
#ifndef VMCTL_DISPLAY_H
#define VMCTL_DISPLAY_H

#include <stdint.h>

#define VMCTL_DISPLAY_VERSION 1
#define VMCTL_SURFACE_COUNT 3

typedef struct VmctlHeader {
    uint32_t type;
    uint32_t size;
} VmctlHeader;

/* From the app */
enum {
    VMCTL_HELLO = 1,    /* version, then the Mach service's name */
    VMCTL_FRAME_DONE,   /* set, index */
    VMCTL_KEY,          /* Linux key code, down */
    VMCTL_BUTTON,       /* InputButton, down */
    VMCTL_MOVE_TO,      /* x, y, and the width and height they're in */
    VMCTL_MOVE_BY,      /* x, y */
    VMCTL_WINDOW,       /* width, height in pixels; in mm; refresh in mHz */
    VMCTL_RELEASE_KEYS,
};

/* From QEMU */
enum {
    VMCTL_WELCOME = 101, /* version */
    VMCTL_SURFACES,      /* set, width, height, count */
    VMCTL_FRAME,         /* set, index */
    VMCTL_CURSOR,        /* width, height, hot x, hot y, then BGRA pixels */
    VMCTL_CURSOR_AT,     /* x, y, visible */
    VMCTL_MOUSE_MODE,    /* 1: positions (VMCTL_MOVE_TO), 0: movements */
};

#endif
