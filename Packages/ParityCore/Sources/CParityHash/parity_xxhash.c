#include "CParityHash.h"
#include <string.h>

static const uint64_t P1 = 11400714785074694791ULL;
static const uint64_t P2 = 14029467366897019727ULL;
static const uint64_t P3 =  1609587929392839161ULL;
static const uint64_t P4 =  9650029242287828579ULL;
static const uint64_t P5 =  2870177450012600261ULL;

static inline uint64_t rotl64(uint64_t x, int r) {
    return (x << r) | (x >> (64 - r));
}

static inline uint64_t read_le64(const uint8_t *p) {
    uint64_t v;
    memcpy(&v, p, sizeof(v));
    return v;
}

static inline uint32_t read_le32(const uint8_t *p) {
    uint32_t v;
    memcpy(&v, p, sizeof(v));
    return v;
}

static inline uint64_t xxh64_round(uint64_t acc, uint64_t input) {
    acc += input * P2;
    acc = rotl64(acc, 31);
    acc *= P1;
    return acc;
}

static inline uint64_t xxh64_merge_round(uint64_t acc, uint64_t val) {
    val = xxh64_round(0, val);
    acc ^= val;
    acc = acc * P1 + P4;
    return acc;
}

void parity_xxh64_init(parity_xxh64_state_t *state, uint64_t seed) {
    state->v1 = seed + P1 + P2;
    state->v2 = seed + P2;
    state->v3 = seed;
    state->v4 = seed - P1;
    state->seed = seed;
    state->total_len = 0;
    state->memsize = 0;
    state->reserved = 0;
    memset(state->mem64, 0, sizeof(state->mem64));
}

void parity_xxh64_update(parity_xxh64_state_t *state, const void *input, size_t len) {
    if (input == NULL || len == 0) {
        return;
    }
    const uint8_t *p = (const uint8_t *)input;
    const uint8_t *const bEnd = p + len;

    state->total_len += (uint64_t)len;

    if (state->memsize + len < 32) {
        memcpy(state->mem64 + state->memsize, p, len);
        state->memsize += (uint32_t)len;
        return;
    }

    if (state->memsize > 0) {
        size_t fill = 32 - state->memsize;
        memcpy(state->mem64 + state->memsize, p, fill);
        state->v1 = xxh64_round(state->v1, read_le64(state->mem64 + 0));
        state->v2 = xxh64_round(state->v2, read_le64(state->mem64 + 8));
        state->v3 = xxh64_round(state->v3, read_le64(state->mem64 + 16));
        state->v4 = xxh64_round(state->v4, read_le64(state->mem64 + 24));
        p += fill;
        state->memsize = 0;
    }

    if (p + 32 <= bEnd) {
        const uint8_t *const limit = bEnd - 32;
        uint64_t v1 = state->v1;
        uint64_t v2 = state->v2;
        uint64_t v3 = state->v3;
        uint64_t v4 = state->v4;

        do {
            v1 = xxh64_round(v1, read_le64(p + 0));
            v2 = xxh64_round(v2, read_le64(p + 8));
            v3 = xxh64_round(v3, read_le64(p + 16));
            v4 = xxh64_round(v4, read_le64(p + 24));
            p += 32;
        } while (p <= limit);

        state->v1 = v1;
        state->v2 = v2;
        state->v3 = v3;
        state->v4 = v4;
    }

    if (p < bEnd) {
        size_t rest = (size_t)(bEnd - p);
        memcpy(state->mem64, p, rest);
        state->memsize = (uint32_t)rest;
    }
}

uint64_t parity_xxh64_digest(const parity_xxh64_state_t *state) {
    uint64_t h64;
    if (state->total_len >= 32) {
        uint64_t v1 = state->v1;
        uint64_t v2 = state->v2;
        uint64_t v3 = state->v3;
        uint64_t v4 = state->v4;
        h64 = rotl64(v1, 1) + rotl64(v2, 7) + rotl64(v3, 12) + rotl64(v4, 18);
        h64 = xxh64_merge_round(h64, v1);
        h64 = xxh64_merge_round(h64, v2);
        h64 = xxh64_merge_round(h64, v3);
        h64 = xxh64_merge_round(h64, v4);
    } else {
        h64 = state->seed + P5;
    }

    h64 += state->total_len;

    const uint8_t *p = state->mem64;
    const uint8_t *const bEnd = p + state->memsize;

    while (p + 8 <= bEnd) {
        uint64_t k1 = xxh64_round(0, read_le64(p));
        h64 ^= k1;
        h64 = rotl64(h64, 27) * P1 + P4;
        p += 8;
    }

    if (p + 4 <= bEnd) {
        h64 ^= (uint64_t)read_le32(p) * P1;
        h64 = rotl64(h64, 23) * P2 + P3;
        p += 4;
    }

    while (p < bEnd) {
        h64 ^= (uint64_t)(*p) * P5;
        h64 = rotl64(h64, 11) * P1;
        p += 1;
    }

    h64 ^= h64 >> 33;
    h64 *= P2;
    h64 ^= h64 >> 29;
    h64 *= P3;
    h64 ^= h64 >> 32;
    return h64;
}
