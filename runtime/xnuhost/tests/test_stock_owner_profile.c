/* SPDX-License-Identifier: MIT */
#include "stock_owner_profile.h"
#include <assert.h>
#include <stdio.h>
int main(void)
{
    unsigned n = 0;
    const uint64_t durations[] = {0, 1, 179999999999ULL, 180000000000ULL, 180000000001ULL, 600000000000ULL};
    for(unsigned mask=0; mask<64; ++mask){
        bool startup=mask&1, off=mask&2, on=mask&4, dur=mask&8, prime=mask&16, frame=mask&32;
        for(unsigned i=0;i<sizeof durations/sizeof durations[0];++i){
            bool expected=(off&&!on) || (!off&&on&&!startup&&dur&&prime&&frame&&durations[i]>0&&durations[i]<=180000000000ULL);
            assert(xh_stock_own_presence_allowed(startup,off,on,dur,prime,frame,durations[i])==expected);
            ++n;
        }
    }
    printf("STOCK_OWNER_GUEST_CPU_PROFILE=PASS cases=%u\n",n);
    return 0;
}
