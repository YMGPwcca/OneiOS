/* SPDX-License-Identifier: MIT */
#ifndef ONEIOS_AHB_PRESENT_H
#define ONEIOS_AHB_PRESENT_H
#include <android/native_window.h>
#include <stdbool.h>
#include <stdint.h>
struct xhd_ahb;
struct xhd_rect;
struct xhd_ahb *xhd_ahb_open(ANativeWindow *window, uint32_t w, uint32_t h, int format, int dataspace, int hz, const char **why);
int xhd_ahb_lock(struct xhd_ahb *a, ANativeWindow_Buffer *buffer, ARect *dirty);
int xhd_ahb_post(struct xhd_ahb *a, bool valid, const struct xhd_rect *changed);
int xhd_ahb_park(struct xhd_ahb *a);
/* Detaches the child. False means the caller must stop, not reuse the
 * parent window underneath an orphaned visible child. */
bool xhd_ahb_close(struct xhd_ahb *a);
#endif
