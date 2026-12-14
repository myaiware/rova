#pragma once

#include "render/er_export.hpp"

#include <cstdint>

namespace rova {

struct Options {
    const char* path = nullptr;
    const char* table = nullptr;
    const char* snapshot = nullptr;
    const char* pg_conninfo = nullptr;
    const char* mysql_url = nullptr;
    const char* connection = nullptr;
    const char* sql = nullptr;
    const char* diagram = nullptr;
    const char* export_path = nullptr;
    // Unset picks the size the export sheet starts with.
    bool export_size_set = false;
    ErImageSize export_size = ErImageSize::Double;
    ErTheme export_theme = ErTheme::Dark;
    float width = 1280;
    float height = 800;
    float scale = 2;
    int64_t scroll_row = -1;
    int64_t cursor_row = -1;
    int64_t bench_frames = 0;
    double autoscroll_seconds = 0;
    double exit_after_seconds = 0;
    bool print_window_id = false;
    bool no_trim = false;
    uint32_t drawables = 2;
};

}  // namespace rova
