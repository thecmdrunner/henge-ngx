/* Included in wlroots' seat. On the iPad, content moves as far as the
   fingers do. Programs multiply a trackpad's distance, each by its own
   amount, so this divides by the same first. */
#include <limits.h>
#include <math.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

enum hm_toolkit { HM_EXACT, HM_CHROMIUM, HM_FIREFOX, HM_GTK3, HM_GTK4, HM_QT, HM_X11 };

static enum hm_toolkit hm_toolkit(pid_t pid) {
    /* The compositor itself opened the connection it gave to Xwayland. */
    if (pid == getpid()) return HM_X11;
    char path[PATH_MAX], file[PATH_MAX + 32];
    snprintf(file, sizeof file, "/proc/%d/exe", (int)pid);
    ssize_t n = readlink(file, path, sizeof path - 1);
    if (n > 0) {
        path[n] = 0;
        char *name = strrchr(path, '/');
        if (name && (strncmp(name + 1, "firefox", 7) == 0 || strncmp(name + 1, "thunderbird", 11) == 0))
            return HM_FIREFOX;
        if (name) *name = 0;
        /* Chrome, Chromium and every Electron app ship this next to them. */
        snprintf(file, sizeof file, "%s/chrome_100_percent.pak", path);
        if (access(file, F_OK) == 0) return HM_CHROMIUM;
    }
    snprintf(file, sizeof file, "/proc/%d/maps", (int)pid);
    FILE *maps = fopen(file, "re");
    enum hm_toolkit found = HM_EXACT;
    while (maps && fgets(file, sizeof file, maps)) {
        if (strstr(file, "/libgtk-3.so")) found = HM_GTK3;
        else if (strstr(file, "/libgtk-4.so")) found = HM_GTK4;
        /* Qt Quick moves by the distance itself, and can have Widgets loaded too. */
        else if (strstr(file, "/libQt5Quick.so") || strstr(file, "/libQt6Quick.so")) { found = HM_EXACT; break; }
        else if (found == HM_EXACT && (strstr(file, "/libQt5Widgets.so") || strstr(file, "/libQt6Widgets.so")))
            found = HM_QT;
    }
    if (maps) fclose(maps);
    return found;
}

/* False when the event is not for the window now under the pointer. */
static bool hm_finger_scroll(struct wlr_seat *seat, struct wl_client *client, uint32_t time, double *value) {
    /* A new surface can get a closed one's address. Both together with the same client number are the same window. */
    static struct wlr_surface *last;
    static pid_t owner;
    static enum hm_toolkit toolkit;
    /* Scrolling stays in the window where it began, so momentum does not run on in another. Only compared, never read. */
    static struct wlr_surface *window;
    static uint32_t latest;
    struct wlr_surface *surface = seat->pointer_state.focused_surface;
    if (*value == 0) {
        window = NULL;
        return true;
    }
    struct wlr_surface *root = surface ? wlr_surface_get_root_surface(surface) : NULL;
    if (time - latest > 250) window = NULL;
    latest = time;
    if (!window) window = root;
    if (window != root) return false;
    pid_t pid = 0;
    wl_client_get_credentials(client, &pid, NULL, NULL);
    if (surface != last || pid != owner) toolkit = hm_toolkit(pid);
    last = surface;
    owner = pid;
    switch (toolkit) {
    case HM_CHROMIUM: *value /= 12; break;
    case HM_FIREFOX: *value /= 4; break;
    /* GtkScrolledWindow: a tenth of the visible height to the power of 2/3. */
    case HM_GTK3: if (surface) *value *= 10 / pow(fmax(100, surface->current.height), 2.0 / 3); break;
    case HM_GTK4: *value /= 2.5; break;
    case HM_QT: *value /= 6; break;
    /* Xwayland counts ten pixels as a click of a wheel. */
    case HM_X11: *value /= 6; break;
    default: break;
    }
    return true;
}
