#pragma once

#include "options.hpp"

namespace rova {

int run_snapshot(const Options& options);
int run_bench(const Options& options);
// Writes the diagram of --diagram to the --export file: 0 written, 1 failed, 2 a file type it cannot write.
int run_export(const Options& options);

}  // namespace rova
