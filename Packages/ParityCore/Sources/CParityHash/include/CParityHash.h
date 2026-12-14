#ifndef CPARITY_HASH_H
#define CPARITY_HASH_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    uint64_t v1;
    uint64_t v2;
    uint64_t v3;
    uint64_t v4;
    uint64_t seed;
    uint64_t total_len;
    uint32_t memsize;
    uint32_t reserved;
    uint8_t mem64[32];
} parity_xxh64_state_t;

void parity_xxh64_init(parity_xxh64_state_t *state, uint64_t seed);
void parity_xxh64_update(parity_xxh64_state_t *state, const void *input, size_t len);
uint64_t parity_xxh64_digest(const parity_xxh64_state_t *state);

#ifdef __cplusplus
}
#endif

#endif /* CPARITY_HASH_H */
