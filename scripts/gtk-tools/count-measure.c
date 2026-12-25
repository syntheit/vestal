// LD_PRELOAD=count-measure.so vestal ...: counts vestal's calls of
// gtk_widget_measure and prints how many each burst made (one line on stderr
// once 200 ms pass without a call). A patch that needs layout is one burst.
#define _GNU_SOURCE
#include <dlfcn.h>
#include <glib.h>
#include <stdio.h>

static long calls, seen;

static gboolean quiet(gpointer data) {
    if (calls != seen) {
        seen = calls;
        return G_SOURCE_CONTINUE;
    }
    fprintf(stderr, "gtk_widget_measure: %ld calls\n", calls);
    calls = seen = 0;
    return G_SOURCE_REMOVE;
}

void gtk_widget_measure(void *widget, int orientation, int for_size, int *minimum, int *natural, int *minimum_baseline,
                        int *natural_baseline) {
    static __typeof__(gtk_widget_measure) *real;
    if (!real) real = dlsym(RTLD_NEXT, "gtk_widget_measure");
    if (calls++ == 0) g_timeout_add(200, quiet, NULL);
    real(widget, orientation, for_size, minimum, natural, minimum_baseline, natural_baseline);
}
