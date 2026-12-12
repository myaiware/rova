#pragma once

#include "metal_setup.hpp"
#include "options.hpp"
#include "session.hpp"

namespace rova {

struct App {
    Options options;
    MetalContext metal;
    MetalRenderer renderer;
    Session session;
};

App& app();

}  // namespace rova
