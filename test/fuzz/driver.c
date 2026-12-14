/*
 * Unified libFuzzer driver for all Odin fuzz harnesses.
 * Compiled once per target with -DFUZZ_ENTRY=stury_fuzz_<name>.
 */
#include <stddef.h>
#include <stdint.h>

#ifndef FUZZ_ENTRY
#error "Define FUZZ_ENTRY to the exported Odin harness symbol (e.g. -DFUZZ_ENTRY=stury_fuzz_json)"
#endif

extern void FUZZ_ENTRY(const uint8_t *data, size_t size);

int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size) {
    FUZZ_ENTRY(data, size);
    return 0;
}
