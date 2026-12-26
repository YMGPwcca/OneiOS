// SPDX-License-Identifier: GPL-3.0-or-later
// Trusted role numbers come from the camera-link wire contract, not CameraUI enums.
// Q: which physical optic can produce this exact output? Only roles that
// really have a stream are added. A legacy profile can keep its old modes.
struct OneIOSZoomInventory {
  float base[6];                // relative to rear wide (not to the app's current zoom group)
  uint16_t modes[6];            // verified ordinary video tuples; not high-speed session modes
  uint8_t present;
  bool hasModeTable;
};

static uint8_t oneios_role_bit(unsigned role) {
  return role > 0 && role < 6 ? (uint8_t)(1u << role) : 0;
}

static uint16_t oneios_video_tuple(int w, int h, int fps) {
  int s = w == 1280 && h == 720 ? 0 : w == 1920 && h == 1080 ? 1 : w == 3840 && h == 2160 ? 2 : -1;
  int r = fps == 24 ? 0 : fps == 30 ? 1 : fps == 60 ? 2 : fps == 120 ? 3 : -1;
  return s >= 0 && r >= 0 ? (uint16_t)(1u << (4*s+r)) : (uint16_t)0x8000;
}

static float oneios_optical_base(const struct OneIOSZoomInventory *routes, unsigned role) {
  return (routes->present & oneios_role_bit(role)) ? routes->base[role] : 0;
}

// No upper bound until a smaller optic can no longer deliver the requested field.
// Tiny fp tolerance only: a calibrated 4.7x lens really is usable from 4.7x.
static uint8_t oneios_choose_zoom_role(const struct OneIOSZoomInventory *routes,
                                       uint8_t members, uint16_t mode, float wanted) {
  if (!(wanted > 0) || !isfinite(wanted)) return 0;
  float bestBase = 0, minBase = 0;
  uint8_t best = 0, smallest = 0;
  for (uint8_t role = 1; role < 6; role++) {
    if (role == ONEIOS_ROLE_FRONT || !(members & oneios_role_bit(role))) continue;
    float base = oneios_optical_base(routes, role);
    if (!(base > 0)) continue;
    if (!smallest || base < minBase) { smallest = role; minBase = base; }
    if (mode && routes->hasModeTable && !(routes->modes[role] & mode)) continue;
    if (base <= wanted * 1.00001f && base > bestBase) { best = role; bestBase = base; }
  }
  if (best) return best;
  // Clamp below the physical lower end only if that lens itself can do the
  // requested mode. A tele-only tuple must not pretend to be a wider view.
  if (smallest && (!mode || !routes->hasModeTable || (routes->modes[smallest] & mode))) return smallest;
  return 0;
}
