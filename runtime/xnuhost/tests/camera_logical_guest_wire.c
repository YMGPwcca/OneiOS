// SPDX-License-Identifier: GPL-3.0-or-later
// Exercise the guest's production option and ACK validators against actual
// messages from xnuhost. This fixture doesn't need an iPhoneOS SDK.
#include <assert.h>
#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

enum { ONEIOS_ROLE_WIDE=1, ONEIOS_ROLE_FRONT=2, ONEIOS_ROLE_ULTRAWIDE=3,
       ONEIOS_ROLE_TELE3=4, ONEIOS_ROLE_TELE5=5, ONEIOS_OP_SELECT_ROLE=0x10,
       ONEIOS_OP_SET_SIZE=0x22, ONEIOS_OP_SET_FPS=0x25 };
#include "../../../userland/camera-zoom/startup_options.inc"
#include "../../../userland/camera-zoom/route_inventory.inc"

int main(int argc, char **argv) {
  if (argc == 8 && !strcmp(argv[1], "open")) {
    const int mode[3] = {atoi(argv[3]), atoi(argv[4]), atoi(argv[5])};
    const uint8_t role = (uint8_t)atoi(argv[6]);
    uint8_t out[32] = {0};
    size_t n = oneios_initial_options(out, true, role, mode);
    n = oneios_logical_offer_zoom(out, n, sizeof(out), atoi(argv[2]) != 0, (uint32_t)atoi(argv[7]));
    return fputc(5, stdout) == EOF || fwrite(out, 1, n, stdout) != n;
  }
  if (argc == 5 && !strcmp(argv[1], "zoom")) {
    const uint8_t ack[2] = {atoi(argv[2]), atoi(argv[3])};
    struct OneIOSZoomInventory routes = {.present=OneIOSLogicalRearRoles, .hasModeTable=true};
    const float display = strtof(argv[4], NULL);
    if (!oneios_logical_ack_valid(ack, true, false) ||
        !oneios_logical_zoom_allowed(&routes, routes.present, ack[0], display)) return 0;
    uint32_t milli = oneios_logical_milli(display);
    const uint8_t payload[] = {0x28,4,milli&255,(milli>>8)&255,(milli>>16)&255,milli>>24};
    return fwrite(payload, 1, sizeof(payload), stdout) != sizeof(payload);
  }
  return 2;
}
