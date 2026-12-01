#include "buffer_lease.h"
#include <assert.h>
#include <stdio.h>
int main(void)
{
    struct xh_buffer_lease l={0};
    assert(xhl_begin(&l,1,1));
    assert(!xhl_begin(&l,1,2));
    assert(!xhl_step(&l,1,1,XHL_WRITING,XHL_FREE));
    assert(xhl_step(&l,1,1,XHL_WRITING,XHL_READY));
    assert(xhl_step(&l,1,1,XHL_READY,XHL_PRESENTED));
    assert(!xhl_release(&l,1,1,true));
    assert(xhl_step(&l,1,1,XHL_PRESENTED,XHL_RELEASING));
    assert(!xhl_release(&l,1,1,false));
    assert(!xhl_release(&l,2,1,true));
    assert(!xhl_begin(&l,2,2));
    assert(xhl_release(&l,1,1,true));
    assert(!xhl_begin(&l,1,1));
    assert(xhl_begin(&l,2,1));
    assert(!xhl_step(&l,1,1,XHL_WRITING,XHL_READY));
    puts("BUFFER_LEASE_PROTOTYPE=PASS DEVICE_ACCESS=NONE");
    return 0;
}
