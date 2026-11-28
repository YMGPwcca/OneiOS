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
    for (unsigned start=0;start<8;start++) for(unsigned size=1;size<=8;size++)
      for(unsigned offset=0;offset<16;offset++) for(unsigned prot=1;prot<=3;prot++) {
        const uint64_t page=4096;
        struct xs_op a={.op=XS_OP_MAP,.va=0x100000,.size=8*page,.offset=8*page,.prot=3};
        struct xs_op b={.op=XS_OP_MAP,.va=a.va+start*page,.size=size*page,.offset=offset*page,.prot=prot};
        struct xs_op old=a;
        int same=start==0&&size==8;
        int contained=start+size<=8&&offset==8+start&&prot==3;
        int merged=xs_queue_join(&a,&b);
        CHECK(!!merged==!!(same||contained));
        if (same) CHECK(!memcmp(&a,&b,sizeof a));
        else CHECK(!memcmp(&a,&old,sizeof a));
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
