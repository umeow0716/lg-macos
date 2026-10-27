// Gen12 render fixes ported from WhateverXe (Copyright (c) 2026 b00t0x,
// BSD-3-Clause). Each patch checks the donor bytes first and is skipped
// (reported in the registry) when they don't match.
#include "render.hpp"
#include <Headers/kern_api.hpp>
#include <IOKit/IORegistryEntry.h>

extern "C" uintptr_t ngxeCCSPSResume;
uintptr_t ngxeCCSPSResume;

// Donor 8D056..8D06D in resolve_ccs. FAST_CLEAR_0 (resolve type 2) must set
// PS bit 8 (Fast Clear Enable); the donor emits it clear.
extern "C" __attribute__((naked, used)) void ngxeCCSPSBridge() {
    asm volatile(
        "shll $6, %eax\n orl $2, %eax\n"
        "pushfq\n pushq %rax\n cmpl $0x82, %eax\n jne 1f\n orl $0x100, %eax\n"
        "1:\n movw %ax, 0xa0(%r15)\n popq %rax\n popfq\n"
        "movw $0x1f80, 0xa2(%r15)\n jmpq *_ngxeCCSPSResume(%rip)\n");
}

namespace {
const char *paths[] {"/Library/Extensions/AppleIntelTGLGraphics.kext/Contents/MacOS/AppleIntelTGLGraphics"};
KernelPatcher::KextInfo tgl {"com.xxxxx.driver.AppleIntelTGLGraphics", paths, arrsize(paths), {}, {},
    KernelPatcher::KextInfo::Unloaded};

using SurfaceAux = void (*)(void *, void *, uint32_t *, uint32_t);
SurfaceAux orgSurfaceAux;

// CCS_E requires HALIGN16. Only single-level, single-layer 2D color surfaces
// whose level 0 layout doesn't change.
bool correctCCSAlignment(uint32_t *w) {
    const auto format = (w[0] >> 18) & 0x3FFU;
    if ((w[6] & 7U) != 5 || (w[0] >> 29) != 1 || ((w[0] >> 12) & 3U) != 3 ||
        ((w[0] >> 14) & 3U) != 1 || (format != 0xC0 && format != 0x80) ||
        (w[1] & 0x00F80000U) || (w[2] & 0x80000000U) ||
        (w[3] & 0xFFFC0000U) || w[4] || w[5] ||
        (((w[2] & 0x3FFFU) + 1) & 15U) || (((w[3] & 0x3FFFFU) + 1) & 127U)) return false;
    w[0] |= 0x8000U;
    return true;
}

void wrapSurfaceAux(void *resource, void *entry, uint32_t *surface, uint32_t intent) {
    orgSurfaceAux(resource, entry, surface, intent);
    correctCCSAlignment(surface);
}

bool bytesAt(mach_vm_address_t address, size_t offset, const uint8_t *bytes, size_t length) {
    return !memcmp(reinterpret_cast<const void *>(address + offset), bytes, length);
}

void report(const char *name, bool ok) {
    IORegistryEntry::getRegistryRoot()->setProperty(name, ok);
    SYSLOG("ngxe", "%s=%d", name, ok);
}
}

void XeRender::init() {
    lilu.onKextLoadForce(&tgl);
}

bool XeRender::processKext(KernelPatcher &p, size_t index, mach_vm_address_t address, size_t size) {
    if (index != tgl.loadIndex) return false;
    if (size <= 0x8D4E0) return true;

    // resolve_ccs places its state at cursor+4096-alignedSize but reserves only
    // two dwords, so after the init batch it overruns the 4 KiB buffer and
    // truncates binding pointers. Reserve the usable page instead.
    const uint8_t ccsFind[] {0xBE, 0x02, 0x00, 0x00, 0x00};
    const uint8_t ccsReplace[] {0xBE, 0xFE, 0x03, 0x00, 0x00};
    bool ccs = p.solveSymbol<mach_vm_address_t>(index,
        "__Z11resolve_ccsP25IOAccelCommandBufferPool2P14IGMappedBufferP22color_resolve_params_tbRK8IGVectorI11blit_rect_t25IGIOMallocAllocatorPolicyE",
        address, size) == address + 0x8CB2A && bytesAt(address, 0x8CB80, ccsFind, sizeof(ccsFind));
    p.clearError();
    if (ccs) {
        KernelPatcher::LookupPatch patch {&tgl, ccsFind, ccsReplace, sizeof(ccsFind), 1};
        p.applyLookupPatch(&patch, reinterpret_cast<uint8_t *>(address + 0x8CB80), sizeof(ccsFind) + 1);
        ccs = p.getError() == KernelPatcher::Error::NoError && bytesAt(address, 0x8CB80, ccsReplace, sizeof(ccsReplace));
        p.clearError();
    }
    report("NGXeCCSPageReservation", ccs);

    const uint8_t psBlock[] {0xC1, 0xE0, 0x06, 0x83, 0xC8, 0x02, 0x66, 0x41, 0x89, 0x87, 0xA0, 0, 0, 0,
        0x66, 0x41, 0xC7, 0x87, 0xA2, 0, 0, 0, 0x80, 0x1F};
    const uint8_t psType[] {0x8B, 0x42, 0x64, 0x83, 0xE0, 0x03};
    bool ps = ccs && bytesAt(address, 0x8D056, psBlock, sizeof(psBlock)) &&
        bytesAt(address, 0x8D02B, psType, sizeof(psType));
    if (ps) {
        ngxeCCSPSResume = address + 0x8D06E;
        uint8_t jump[14] {0xFF, 0x25, 0, 0, 0, 0};
        const auto target = reinterpret_cast<uintptr_t>(ngxeCCSPSBridge);
        memcpy(jump + 6, &target, sizeof(target));
        p.routeBlock(address + 0x8D056, jump, sizeof(jump));
        ps = p.getError() == KernelPatcher::Error::NoError && bytesAt(address, 0x8D056, jump, sizeof(jump));
        p.clearError();
    }
    report("NGXeCCSFastClear", ps);

    const char *auxState = "__ZN15IGAccelResource23fillSurfaceStateAuxInfoEPNS_17ResourceInfoEntryER22SGfxRenderSurfaceState6Intent";
    const uint8_t auxHead[] {0x55, 0x48, 0x89, 0xE5, 0xF6, 0x86, 0x91, 0, 0, 0, 0x02, 0x8B, 0x42, 0x18};
    bool aux = p.solveSymbol<mach_vm_address_t>(index, auxState, address, size) == address + 0x73FC2 &&
        bytesAt(address, 0x73FC2, auxHead, sizeof(auxHead));
    p.clearError();
    if (aux) {
        KernelPatcher::RouteRequest route {auxState, wrapSurfaceAux, orgSurfaceAux};
        aux = p.routeMultiple(index, &route, 1, address, size);
        p.clearError();
    }
    report("NGXeCCSAlignment", aux);
    return true;
}
