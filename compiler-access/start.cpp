// Lilu plugin entry: lets MTLCompilerService load the Gen12 compiler adapter
// from /Library/GPUBundles (sandbox exception adapted from WhateverXe).
#include "access.hpp"
#include <Headers/kern_api.hpp>
#include <Headers/plugin_start.hpp>

static const char *bootargDebug = "-ngcadbg";

PluginConfiguration ADDPR(config) {
    xStringify(PRODUCT_NAME),
    parseModuleVersion(xStringify(MODULE_VERSION)),
    LiluAPI::AllowNormal | LiluAPI::AllowSafeMode,
    nullptr, 0,
    &bootargDebug, 1,
    nullptr, 0,
    KernelVersion::Sonoma,
    KernelVersion::Tahoe,
    []() {
        XeDataAccess::init();
        lilu.onPatcherLoadForce([](void *, KernelPatcher &p) { XeDataAccess::processKernel(p); });
        lilu.onKextLoadForce(nullptr, 0,
            [](void *, KernelPatcher &p, size_t index, mach_vm_address_t address, size_t size) {
                XeDataAccess::processKext(p, index, address, size);
            });
    },
};
