// The SDK fuzz framework's custom mutator calls libFuzzer's LLVMFuzzerMutate. The -standalone
// reproducers link no libFuzzer runtime and never mutate, so this identity stand-in only resolves
// the symbol.
#include <stddef.h>
#include <stdint.h>
size_t LLVMFuzzerMutate(uint8_t *data, size_t size, size_t max_size) {
    (void) data;
    (void) max_size;
    return size;
}
