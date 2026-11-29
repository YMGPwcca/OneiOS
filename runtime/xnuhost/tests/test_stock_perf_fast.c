// SPDX-License-Identifier: MIT
#include "tick_scale.h"
#include "stock_cpu_stat.h"
#include "stub_abi.h"
#include <stdio.h>
#include <stdlib.h>
static unsigned checks;
#define CHECK(x) do { ++checks; if (!(x)) { fprintf(stderr,"FAIL line %d: %s\n",__LINE__,#x); exit(1); } } while (0)
static uint64_t rng = UINT64_C(0x13a42fcdf1124);
static uint64_t next(void) { rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17; return rng; }
static uint64_t reference(uint64_t ticks,uint64_t hz) {
    return ticks/hz*UINT64_C(1000000000)+ticks%hz*UINT64_C(1000000000)/hz;
}
int main(void)
{
    const uint64_t hz[] = {19200000,24000000,1000000000,32768};
    for (unsigned i=0;i<sizeof(hz)/sizeof(*hz);i++) {
        for (unsigned n=0;n<25000;n++) {
            uint64_t t=next();
            if (n&1) t%=UINT64_C(20000000000);
            CHECK(xh_ticks_to_ns(t,hz[i])==reference(t,hz[i]));
        }
        const uint64_t edge[]={0,1,11,12,13,UINT64_MAX/625,UINT64_MAX/625+1,
            UINT64_MAX/UINT64_C(1000000000),UINT64_MAX/UINT64_C(1000000000)+1,UINT64_MAX};
        for(unsigned n=0;n<sizeof(edge)/sizeof(*edge);n++)
            CHECK(xh_ticks_to_ns(edge[n],hz[i])==reference(edge[n],hz[i]));
    }
    // The original mapping covers pages [10,18), backed by file pages [16,24).
    // Vary the second range on both sides (including gaps and supersets), and
    // check both insertion orders. Exact replacement is always allowed;
    // otherwise require touching ranges with unchanged translation/protection.
    const uint64_t page=4096, base=0x100000;
    for (unsigned start=0;start<=20;start++) for(unsigned size=1;size<=18;size++)
      for(unsigned offset=0;offset<=32;offset++) for(unsigned prot=1;prot<=3;prot++) {
        const struct xs_op pair[2]={
            {.op=XS_OP_MAP,.va=base+10*page,.size=8*page,.offset=16*page,.prot=3},
            {.op=XS_OP_MAP,.va=base+start*page,.size=size*page,.offset=offset*page,.prot=prot},
        };
        const int same=start==10&&size==8;
        const int compatible=start<=18&&start+size>=10&&offset==6+start&&prot==3;
        for(unsigned reverse=0;reverse<2;reverse++) {
            const struct xs_op *first=&pair[reverse], *second=&pair[1-reverse];
            struct xs_op a=*first;
            int merged=xs_queue_join(&a,second);
            CHECK(!!merged==!!(same||compatible));
            if (!merged) {
                CHECK(!memcmp(&a,first,sizeof a));
                continue;
            }
            if (same) CHECK(!memcmp(&a,second,sizeof a));
            CHECK(a.op==XS_OP_MAP && a.size && a.va>=base &&
                  a.va<base+40*page && a.size<=base+40*page-a.va);
            CHECK(a.va%page==0 && a.size%page==0 && a.offset%page==0);
            // Independent page oracle: apply the two MAP_FIXED operations in
            // order, then verify coverage, backing and protection of the union.
            for(unsigned p=0;p<40;p++) {
                uint64_t va=base+p*page;
                const struct xs_op *want=NULL;
                if (va>=first->va && va-first->va<first->size) want=first;
                if (va>=second->va && va-second->va<second->size) want=second;
                int mapped=va>=a.va && va-a.va<a.size;
                CHECK(mapped==(want!=NULL));
                if (mapped) {
                    CHECK(a.offset+(va-a.va)==want->offset+(va-want->va));
                    CHECK(a.prot==want->prot);
                }
            }
        }
      }
    struct xh_stock_cpu_stat s;
    CHECK(xh_stock_cpu_stat_parse("nr_periods 100\nnr_throttled 8\nthrottled_time 987654321\nnr_bursts 0\n",&s));
    CHECK(s.nr_periods==100 && s.nr_throttled==8 && s.throttled_time==987654321);
    CHECK(xh_stock_cpu_stat_parse("throttled_time 18446744073709551615\nnr_throttled\t0\nnr_periods 0",&s));
    CHECK(s.throttled_time==UINT64_MAX);
    CHECK(!xh_stock_cpu_stat_parse("nr_periods 1\nnr_throttled 0\n",&s));
    CHECK(!xh_stock_cpu_stat_parse("nr_periods 1\nnr_periods 2\nnr_throttled 0\nthrottled_time 0\n",&s));
    CHECK(!xh_stock_cpu_stat_parse("nr_periods -1\nnr_throttled 0\nthrottled_time 0\n",&s));
    CHECK(!xh_stock_cpu_stat_parse("nr_periods 1\nnr_throttled 0\nthrottled_time 18446744073709551616\n",&s));
    CHECK(!xh_stock_cpu_stat_parse("nr_periods 1x\nnr_throttled 0\nthrottled_time 0\n",&s));
    printf("STOCK_PERF_FAST_OFFLINE=PASS checks=%u DEVICE_ACCESS=NONE\n",checks);
    return 0;
}
