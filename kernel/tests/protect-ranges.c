#include <stdint.h>
#include <stdbool.h>
#include <assert.h>
#include <stdio.h>
#include "hosted_protect_ranges.h"
#define N 256u
static uint32_t seed = 0x8ee38125;
static uint32_t rnd(void) { seed ^= seed << 13; seed ^= seed >> 17; seed ^= seed << 5; return seed; }
static bool covered(struct hosted_protect_ranges *r, unsigned i) {
    if (!r->n) return false;
    if (r->wide) return i >= r->lo && i < r->hi;
    for (unsigned k = 0; k < r->n; k++) if (i >= r->run[k].lo && i < r->run[k].hi) return true;
    return false;
}
int main(void) {
    struct hosted_protect_ranges r = {0};
    hosted_protect_add(&r, 1, 3); hosted_protect_add(&r, 3, 5);
    hosted_protect_add(&r, 10, 12);
    assert(r.n == 2 && covered(&r, 4) && !covered(&r, 5) && covered(&r, 11));
    hosted_protect_add(&r, 0, 1);
    assert(r.wide && r.lo == 0 && r.hi == 12);
    for (unsigned round = 0; round < 20000; round++) {
        struct hosted_protect_ranges v = {0};
        bool changed[N] = {0};
        for (unsigned i = 0; i < N; i++) if (rnd() % (2 + round % 23) == 0) {
            changed[i] = true; hosted_protect_add(&v, i, i + 1);
        }
        for (unsigned i = 0; i < N; i++) {
            if (changed[i]) assert(covered(&v, i));
            if (!v.wide) assert(changed[i] == covered(&v, i));
        }
    }
    puts("HOSTED_PROTECT_RANGES=PASS 20000 deterministic cases");
}
