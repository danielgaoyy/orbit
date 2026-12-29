#include "orbit_engine.h"

// Anchor translation unit so SwiftPM compiles `OrbitEngineCFFI` cleanly while actual symbols
// link from `OrbitCoreFFI.xcframework` (`liborbit_ffi_uniffi.a` / `liborbit_ffi_c.a`).
int orbit_engine_cffi_tu_anchor(void) {
    return (int)ORBIT_RECORD_STRIDE;
}
