// SPDX-License-Identifier: GPL-3.0-or-later
enum OneIOSMovieOutputMask {
  OneIOSPrimary = 1, OneIOSSecondary = 2, OneIOSIntermediate = 4, OneIOSStill = 8, OneIOSSidecar = 16, OneIOSMalformed = 32
};

// stream_outputs returns at most one binding for each of its four supported
// outputs. If Primary is enabled and *all* enabled realtime bindings exist,
// StillImage alone can be late. Never treat a missing video output as a photo.
static bool oneios_movie_realtime_ready(unsigned mask, size_t bound, bool hasStill) {
  if (!(mask & (OneIOSPrimary | OneIOSSecondary | OneIOSIntermediate)) || (hasStill && !(mask & OneIOSStill)) ||
      (mask & ~(OneIOSPrimary | OneIOSSecondary | OneIOSIntermediate | OneIOSStill | OneIOSSidecar))) return false;
  size_t required = !!(mask & OneIOSPrimary) + !!(mask & OneIOSSecondary) + !!(mask & OneIOSIntermediate) + !!hasStill;
  return bound == required;
}

static bool oneios_movie_missing_only_still(unsigned mask, size_t bound, bool hasStill) {
  // A graph that failed normal startup can take this exception only if we
  // recognize its complete output list. Do not reinterpret a new guest port.
  return !(mask & OneIOSSidecar) && (mask & (OneIOSPrimary | OneIOSStill)) == (OneIOSPrimary | OneIOSStill) && !hasStill &&
         oneios_movie_realtime_ready(mask, bound, false);
}

#ifdef __OBJC__
static unsigned oneios_movie_output_mask(id enabled) {
  if (![enabled isKindOfClass:[NSDictionary class]]) return OneIOSMalformed;
  unsigned mask = 0;
  for (id name in enabled) {
    if (![name isKindOfClass:[NSString class]]) return OneIOSMalformed;
    id on = enabled[name];
    if (![on respondsToSelector:@selector(boolValue)]) return OneIOSMalformed;
    if (![on boolValue]) continue;
    if ([@"PrimaryScaler" isEqual:name]) mask |= OneIOSPrimary;
    else if ([@"SecondaryScaler" isEqual:name]) mask |= OneIOSSecondary;
    else if ([@"IntermediateTap" isEqual:name]) mask |= OneIOSIntermediate;
    else if ([@"StillImage" isEqual:name]) mask |= OneIOSStill;
    // Depth/RAW/other sidecars never receive our NV12 callback. On the
    // existing strict path a well-formed sidecar should not hide known
    // realtime bindings or veto a graph the provider already accepted.
    else mask |= OneIOSSidecar;
  }
  return mask;
}

static bool oneios_initial_graph_locked(struct StreamState *state, bool *hasStill, bool *lateStill,
                                       bool rechecking) {
  *lateStill = false;
  NSUInteger strict = stream_outputs(state->properties, hasStill, true).count;
  if (!oneios_profiled_movie_locked(state))
    return !rechecking && strict != 0; // Photo/legacy: keep the existing startup contract.
  unsigned mask = oneios_movie_output_mask(state->properties[@"VideoOutputsEnabled"]);
  // If StillImage acquired its pool while open() released the lock, do not let
  // it hide a newly unbound realtime port in this already-deferred session.
  if (strict) return oneios_movie_realtime_ready(mask, strict, *hasStill);
  if ((mask & (OneIOSPrimary | OneIOSStill)) != (OneIOSPrimary | OneIOSStill)) return false;
  // Check the actual current handler+pool pairs using the same allowlist that
  // delivers samples. No placeholder buffers, alternate ports, or stale maps.
  NSUInteger bound = stream_outputs(state->properties, hasStill, false).count;
  *lateStill = oneios_movie_missing_only_still(mask, bound, *hasStill);
  return *lateStill;
}
#endif
