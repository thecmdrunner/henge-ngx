/* Included in wlroots' seat. On the iPad, content moves as far as the
   fingers do. Programs multiply a trackpad's distance, each by its own
   amount, so this divides by the same first. */
#include <limits.h>
#include <math.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

enum hm_toolkit { HM_EXACT, HM_CHROMIUM, HM_FIREFOX, HM_GTK3 };

static enum hm_toolkit hm_toolkit(pid_t pid) {
    char path[PATH_MAX], file[PATH_MAX + 32];
    snprintf(file, sizeof file, "/proc/%d/exe", (int)pid);
    ssize_t n = readlink(file, path, sizeof path - 1);
    if (n > 0) {
        path[n] = 0;
        char *name = strrchr(path, '/');
        if (name && strncmp(name + 1, "firefox", 7) == 0) return HM_FIREFOX;
        if (name) *name = 0;
        /* Chrome, Chromium and every Electron app ship this next to them. */
        snprintf(file, sizeof file, "%s/chrome_100_percent.pak", path);
        if (access(file, F_OK) == 0) return HM_CHROMIUM;
    }
    snprintf(file, sizeof file, "/proc/%d/maps", (int)pid);
    FILE *maps = fopen(file, "re");
    enum hm_toolkit found = HM_EXACT;
    while (maps && found == HM_EXACT && fgets(file, sizeof file, maps))
        if (strstr(file, "/libgtk-3.so")) found = HM_GTK3;
    if (maps) fclose(maps);
    return found;
}

static double hm_finger_scroll(struct wlr_seat *seat, struct wl_client *client, double value) {
    /* A new surface can get a closed one's address. Both together with the same client number are the same window. */
    static struct wlr_surface *last;
    static pid_t owner;
    static enum hm_toolkit toolkit;
    struct wlr_surface *surface = seat->pointer_state.focused_surface;
    pid_t pid = 0;
    wl_client_get_credentials(client, &pid, NULL, NULL);
    if (surface != last || pid != owner) toolkit = hm_toolkit(pid);
    last = surface;
    owner = pid;
    switch (toolkit) {
    case HM_CHROMIUM: return value / 12;
    case HM_FIREFOX: return value / 4;
    /* GtkScrolledWindow: a tenth of the visible height to the power of 2/3. */
    case HM_GTK3: return surface ? value * 10 / pow(fmax(100, surface->current.height), 2.0 / 3) : value;
    default: return value;
    }
}
