// SPDX-License-Identifier: MIT
#include "drm_mailbox.h"
#include <assert.h>
int main(void) {
  struct xh_drm_mailbox m = {.front=0,.flip=-1,.ready=-1};
  assert(xh_drm_writable(&m)==1);
  assert(xh_drm_publish(&m,1));
  uint64_t seq=xh_drm_submit(&m);
  assert(seq==1 && m.flip==1 && m.front==0);
  assert(xh_drm_writable(&m)==2);
  assert(xh_drm_publish(&m,2) && xh_drm_writable(&m)==2);
  assert(!xh_drm_publish(&m,0) && !xh_drm_publish(&m,1));
  assert(!xh_drm_submit(&m));
  assert(xh_drm_complete(&m,seq) && m.front==1);
  seq=xh_drm_submit(&m);
  assert(seq==2 && m.flip==2 && xh_drm_writable(&m)==0);
  assert(!xh_drm_complete(&m,1) && m.fault);
  assert(xh_drm_writable(&m)==-1 && !xh_drm_submit(&m));
  return 0;
}
