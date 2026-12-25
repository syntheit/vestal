// pointer WIDTHxHEIGHT OP...: a virtual mouse on the wlroots compositor or Hyprland at
// $WAYLAND_DISPLAY, whose only output is WIDTHxHEIGHT. It is unplugged at the end.
//   move X Y    to a point of the output
//   down, up    the left button
//   wait MS     lets the program under the pointer react; start with one, so
//               it has seen the mouse before the first event
#include <linux/input-event-codes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <wayland-client.h>
#include "wlr-virtual-pointer.h"

static struct zwlr_virtual_pointer_manager_v1 *manager;

static void global(void *data, struct wl_registry *registry, uint32_t name, const char *interface, uint32_t version) {
    if (!strcmp(interface, zwlr_virtual_pointer_manager_v1_interface.name))
        manager = wl_registry_bind(registry, name, &zwlr_virtual_pointer_manager_v1_interface, 1);
}
static void global_remove(void *data, struct wl_registry *registry, uint32_t name) {}
static const struct wl_registry_listener listener = {global, global_remove};

static uint32_t now(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec * 1000 + t.tv_nsec / 1000000;
}

static int fail(const char *message) {
    fprintf(stderr, "pointer: %s\n", message);
    return 1;
}

int main(int argc, char **argv) {
    unsigned width, height;
    if (argc < 2 || sscanf(argv[1], "%ux%u", &width, &height) != 2) return fail("the first argument is the output's WIDTHxHEIGHT");
    struct wl_display *display = wl_display_connect(NULL);
    if (!display) return fail("no compositor");
    wl_registry_add_listener(wl_display_get_registry(display), &listener, NULL);
    wl_display_roundtrip(display);
    if (!manager) return fail("the compositor has no virtual pointers");
    struct zwlr_virtual_pointer_v1 *pointer = zwlr_virtual_pointer_manager_v1_create_virtual_pointer(manager, NULL);
    wl_display_roundtrip(display);

    for (char **op = argv + 2; *op; op++) {
        int left = argv + argc - op - 1;
        if (!strcmp(*op, "move") && left >= 2) {
            zwlr_virtual_pointer_v1_motion_absolute(pointer, now(), atoi(op[1]), atoi(op[2]), width, height);
            op += 2;
        } else if (!strcmp(*op, "down") || !strcmp(*op, "up")) {
            zwlr_virtual_pointer_v1_button(pointer, now(), BTN_LEFT, !strcmp(*op, "down"));
        } else if (!strcmp(*op, "wait") && left >= 1) {
            int ms = atoi(*++op);
            nanosleep(&(struct timespec){ms / 1000, ms % 1000 * 1000000L}, NULL);
            continue;
        } else {
            return fail(*op);
        }
        zwlr_virtual_pointer_v1_frame(pointer);
        if (wl_display_roundtrip(display) < 0) return fail("the compositor went away");
    }
    return 0;
}
