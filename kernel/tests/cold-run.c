#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include "hosted_cold_run.h"

static unsigned checks;
#define CHECK(x) do { ++checks; if (!(x)) { \
    fprintf(stderr, "cold run failure line %d: %s\n", __LINE__, #x); exit(1); \
} } while (0)

int main(void)
{
    const uint64_t P = 16384;
    for (unsigned requested = 0; requested <= 8; requested++)
        for (unsigned i = 0; i < 32; i++)
            for (unsigned room = 0; room < 9; room++) {
                unsigned expected = 1;
                if ((requested == 2 || requested == 4) && room) {
                    expected = requested - i % requested;
                    if (expected > room) expected = room;
                }
                CHECK(hosted_cold_run_limit(requested, i * P, 32 * P, P,
                    (i + room) * P) == expected);
            }
    CHECK(hosted_cold_run_limit(4, 0, UINT64_MAX & ~(P-1), P, 8*P)==1);
    CHECK(hosted_cold_run_limit(4, 0, 0, 0, 8*P)==1);
    CHECK(hosted_cold_run_limit(4, 0, 0, 3, 8*P)==1);
    CHECK(hosted_cold_run_limit(4, 1, 0, P, 8*P)==1);
    CHECK(hosted_cold_run_limit(4, 0, 1, P, 8*P)==1);
    for (unsigned prot=0; prot<8; prot++)
        for (unsigned actual=0; actual<8; actual++)
            for (unsigned same=0; same<2; same++)
                for (unsigned ordinary=0; ordinary<2; ordinary++)
                    for (unsigned present=0; present<2; present++)
                        CHECK(hosted_cold_run_match(P, prot, same?P:2*P, actual,
                            ordinary, present)==(prot && actual==prot && same && ordinary && !present));

    /* Sequential cold ordinary data: one mapping per contiguous group.
     * Simulate an independent walk/permission/presence decision per page. */
    unsigned calls=0, demand=0, extra=0;
    while (demand<1024) {
        unsigned n=hosted_cold_run_limit(4, demand*P, demand*P, P, 1024*P);
        CHECK(n>=1 && n<=4);
        for (unsigned k=1; k<n; k++)
            CHECK(hosted_cold_run_match((demand+k)*P, 3, (demand+k)*P, 3, true, false));
        calls++; demand+=n; extra+=n-1;
    }
    CHECK(calls==256 && extra==768);
    printf("COLD_RUN_MODEL=PASS checks=%u sequential_pages=1024 baseline_calls=1024 range_calls=%u\n",
        checks, calls);
    return 0;
}
