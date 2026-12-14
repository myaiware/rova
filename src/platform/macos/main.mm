#import <Cocoa/Cocoa.h>

#include "app_delegate.hpp"
#include "app_state.hpp"
#include "headless.hpp"

#include <cstdio>
#include <cstdlib>
#include <cstring>

namespace rova {

App& app() {
    static App instance;
    return instance;
}

}  // namespace rova

static bool match(const char* arg, const char* name) { return strcmp(arg, name) == 0; }

static bool parse_size(const char* text, float* w, float* h) {
    char* end = nullptr;
    double width = strtod(text, &end);
    if (end == text || (*end != 'x' && *end != 'X')) {
        return false;
    }
    char* tail = nullptr;
    double height = strtod(end + 1, &tail);
    if (tail == end + 1 || *tail != '\0') {
        return false;
    }
    // Written as negated ranges so NaN fails too.
    if (!(width >= 64 && width <= 16384) || !(height >= 64 && height <= 16384)) {
        return false;
    }
    *w = static_cast<float>(width);
    *h = static_cast<float>(height);
    return true;
}

static bool parse_export_size(const char* text, rova::ErImageSize* size) {
    static const struct {
        const char* name;
        rova::ErImageSize size;
    } sizes[] = {{"200", rova::ErImageSize::Double},
                 {"100", rova::ErImageSize::Full},
                 {"50", rova::ErImageSize::Half},
                 {"25", rova::ErImageSize::Quarter},
                 {"largest", rova::ErImageSize::Largest}};
    for (const auto& s : sizes) {
        if (match(text, s.name)) {
            *size = s.size;
            return true;
        }
    }
    return false;
}

static void parse_arguments(int argc, char** argv, rova::Options& o) {
    for (int i = 1; i < argc; i++) {
        const char* arg = argv[i];
        const char* value = i + 1 < argc ? argv[i + 1] : nullptr;
        if (strncmp(arg, "-psn_", 5) == 0) {
            continue;
        }
        if (strncmp(arg, "-NS", 3) == 0 || strncmp(arg, "-Apple", 6) == 0) {
            i++;
            continue;
        }
        if (arg[0] != '-') {
            if (!o.path) {
                o.path = arg;
            }
        } else if (match(arg, "--table") && value) {
            o.table = argv[++i];
        } else if (match(arg, "--snapshot") && value) {
            o.snapshot = argv[++i];
        } else if (match(arg, "--size") && value) {
            if (!parse_size(argv[++i], &o.width, &o.height)) {
                fprintf(stderr, "rova: ignoring invalid --size '%s'\n", argv[i]);
            }
        } else if (match(arg, "--scale") && value) {
            float scale = strtof(argv[++i], nullptr);
            if (scale >= 1 && scale <= 4) {
                o.scale = scale;
            }
        } else if (match(arg, "--scroll-row") && value) {
            o.scroll_row = strtoll(argv[++i], nullptr, 10);
        } else if (match(arg, "--cursor") && value) {
            o.cursor_row = strtoll(argv[++i], nullptr, 10);
        } else if (match(arg, "--bench-frames") && value) {
            o.bench_frames = strtoll(argv[++i], nullptr, 10);
        } else if (match(arg, "--autoscroll") && value) {
            o.autoscroll_seconds = strtod(argv[++i], nullptr);
        } else if (match(arg, "--exit-after") && value) {
            o.exit_after_seconds = strtod(argv[++i], nullptr);
        } else if (match(arg, "--print-window-id")) {
            o.print_window_id = true;
        } else if (match(arg, "--drawables") && value) {
            long n = strtol(argv[++i], nullptr, 10);
            o.drawables = n >= 3 ? 3 : 2;
        } else if (match(arg, "--no-trim")) {
            o.no_trim = true;
        } else if (match(arg, "--pg") && value) {
            o.pg_conninfo = argv[++i];
        } else if (match(arg, "--mysql") && value) {
            o.mysql_url = argv[++i];
        } else if (match(arg, "--connection") && value) {
            o.connection = argv[++i];
        } else if (match(arg, "--sql") && value) {
            o.sql = argv[++i];
        } else if (match(arg, "--diagram") && value) {
            o.diagram = argv[++i];
        } else if (match(arg, "--export") && value) {
            o.export_path = argv[++i];
        } else if (match(arg, "--export-size") && value) {
            if (!parse_export_size(argv[++i], &o.export_size)) {
                fprintf(stderr, "rova: ignoring invalid --export-size '%s'\n", argv[i]);
            } else {
                o.export_size_set = true;
            }
        } else if (match(arg, "--export-theme") && value) {
            const char* theme = argv[++i];
            if (match(theme, "dark") || match(theme, "light")) {
                o.export_theme = match(theme, "light") ? rova::ErTheme::Light : rova::ErTheme::Dark;
            } else {
                fprintf(stderr, "rova: ignoring invalid --export-theme '%s'\n", theme);
            }
        }
    }
}

int main(int argc, char** argv) {
    rova::Options& options = rova::app().options;
    parse_arguments(argc, argv, options);
    if ((options.pg_conninfo != nullptr) + (options.mysql_url != nullptr) + (options.connection != nullptr) > 1) {
        fprintf(stderr, "rova: use only one of --pg, --mysql and --connection\n");
        return 2;
    }
    if (options.connection && options.path) {
        fprintf(stderr, "rova: use either a database file or --connection, not both\n");
        return 2;
    }
    if ((options.pg_conninfo || options.mysql_url) && !options.sql) {
        fprintf(stderr, "rova: --pg and --mysql need --sql\n");
        return 2;
    }
    if (options.diagram && !options.path && !options.pg_conninfo && !options.mysql_url && !options.connection) {
        fprintf(stderr, "rova: --diagram needs a database\n");
        return 2;
    }

    if (options.export_path && !options.diagram) {
        fprintf(stderr, "rova: --export needs --diagram\n");
        return 2;
    }
    if (options.export_path && options.snapshot) {
        fprintf(stderr, "rova: use either --export or --snapshot\n");
        return 2;
    }

    if (options.export_path) {
        return rova::run_export(options);
    }
    if (options.snapshot) {
        return rova::run_snapshot(options);
    }
    if (options.bench_frames > 0) {
        return rova::run_bench(options);
    }

    @autoreleasepool {
        NSApplication* application = [NSApplication sharedApplication];
        RovaAppDelegate* delegate = [[RovaAppDelegate alloc] init];
        application.delegate = delegate;
        [application run];
    }
    return 0;
}
