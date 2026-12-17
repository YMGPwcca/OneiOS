/* SPDX-License-Identifier: MIT */
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <mach-o/dyld.h>
#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

#include "camera_zoom_mapping.h"

typedef id (*ZoomPointsIMP)(id, SEL, id, id, id);
static ZoomPointsIMP originalZoomPoints;
static atomic_flag installLock = ATOMIC_FLAG_INIT;

static BOOL supportedCameraProcess(void)
{
    return [NSBundle.mainBundle.bundleIdentifier isEqualToString:@"com.apple.camera"]
        && [NSProcessInfo.processInfo.processName isEqualToString:@"Camera"];
}

static BOOL numericValue(id item, double *value)
{
    if ([item isKindOfClass:NSNumber.class]) {
        *value = [item doubleValue];
        return isfinite(*value);
    }
    if (![item isKindOfClass:NSString.class]) return NO;
    const char *text = [(NSString *)item UTF8String];
    if (!text || !*text) return NO;
    char *end = NULL;
    double parsed = strtod(text, &end);
    if (end == text || *end != '\0' || !isfinite(parsed)) return NO;
    *value = parsed;
    return YES;
}

static id numericObject(double value, id prototype)
{
    if ([prototype isKindOfClass:NSString.class]) return [NSString stringWithFormat:@"%.15g", value];
    return @(value);
}

static BOOL mapRearPhotoArrays(id factors, id displayFactors, NSArray **mappedFactors, NSArray **mappedDisplayFactors)
{
    if (![factors isKindOfClass:NSArray.class] || ![displayFactors isKindOfClass:NSArray.class]
        || [(NSArray *)factors count] != 6 || [(NSArray *)displayFactors count] != 6) return NO;

    double inputFactors[6], inputDisplays[6], outputFactors[6], outputDisplays[6];
    for (NSUInteger i = 0; i < 6; ++i) {
        id factor = ((NSArray *)factors)[i];
        id display = ((NSArray *)displayFactors)[i];
        if (!numericValue(factor, &inputFactors[i]) || !numericValue(display, &inputDisplays[i])) return NO;
    }
    if (!oneios_camera_zoom_map_rear_photo(inputFactors, 6, inputDisplays, 6, outputFactors, outputDisplays)) {
        return NO;
    }

    NSMutableArray *factorArray = [NSMutableArray arrayWithCapacity:6];
    NSMutableArray *displayArray = [NSMutableArray arrayWithCapacity:6];
    for (NSUInteger i = 0; i < 6; ++i) {
        [factorArray addObject:numericObject(outputFactors[i], ((NSArray *)factors)[i])];
        [displayArray addObject:numericObject(outputDisplays[i], ((NSArray *)displayFactors)[i])];
    }
    *mappedFactors = factorArray;
    *mappedDisplayFactors = displayArray;
    return YES;
}

static id hookedZoomPoints(id self, SEL cmd, id factors, id displayFactors, id customLensGroup)
{
    NSArray *mappedFactors = nil;
    NSArray *mappedDisplayFactors = nil;
    BOOL mapped = mapRearPhotoArrays(factors, displayFactors, &mappedFactors, &mappedDisplayFactors);
    return originalZoomPoints(self, cmd,
                              mapped ? mappedFactors : factors,
                              mapped ? mappedDisplayFactors : displayFactors,
                              customLensGroup);
}

static BOOL hasFactoryEncoding(Method method)
{
    const char *encoding = method ? method_getTypeEncoding(method) : NULL;
    return encoding && strcmp(encoding, "@40@0:8@16@24@32") == 0;
}

static void installCameraZoomFactory(const struct mach_header *header, intptr_t slide)
{
    (void)header;
    (void)slide;
    if (!supportedCameraProcess() || atomic_flag_test_and_set_explicit(&installLock, memory_order_acquire)) return;

    Class pointClass = NSClassFromString(@"CAMZoomPoint");
    SEL selector = sel_registerName("zoomPointsWithFactors:displayZoomFactors:customLensGroup:");
    Method method = pointClass ? class_getClassMethod(pointClass, selector) : NULL;
    if (hasFactoryEncoding(method) && method_getImplementation(method) != (IMP)hookedZoomPoints) {
        originalZoomPoints = (ZoomPointsIMP)method_setImplementation(method, (IMP)hookedZoomPoints);
    }
    atomic_flag_clear_explicit(&installLock, memory_order_release);
}

__attribute__((constructor))
static void initializeCameraZoom(void)
{
    if (supportedCameraProcess()) _dyld_register_func_for_add_image(installCameraZoomFactory);
}
