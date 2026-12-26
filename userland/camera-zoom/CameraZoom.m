/* SPDX-License-Identifier: MIT */
#import <Foundation/Foundation.h>
#import <dispatch/dispatch.h>
#import <objc/runtime.h>
#import <mach-o/dyld.h>
#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

#include "camera_zoom_mapping.h"

typedef id (*ZoomPointsIMP)(id, SEL, id, id, id);
static _Atomic(ZoomPointsIMP) originalZoomPoints;
static atomic_flag installLock = ATOMIC_FLAG_INIT;
static atomic_flag featureHookLock = ATOMIC_FLAG_INIT;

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

// This optional shim is installed only for the previously qualified V54 Photo
// layout. Source zoom points from the same generated camera profile as Fig;
// the provider/host never depend on CameraUI, and no video device is rewritten.
static BOOL hasProfileZoomTable;
static BOOL qualifiedLegacyPhoto;
static struct OneIOSPhotoZoomPoints profilePoints;

static void readProfileZoomPoints(void)
{
    NSData *data = [NSData dataWithContentsOfFile:@"/System/Library/PrivateFrameworks/CMCapture.framework/V54/AVCaptureSession.plist"];
    id profile = data ? [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListImmutable
                                                                    format:NULL error:NULL] : nil;
    if (![profile isKindOfClass:NSDictionary.class]) return;
    id devices = profile[@"AVCaptureDevices"];
    if (![devices isKindOfClass:NSArray.class]) return;
    unsigned legacyRoles = 0;
    for (id d in devices) {
        if (![d isKindOfClass:NSDictionary.class]) continue;
        id roleValue = d[@"iDroidCameraRole"];
        if ([roleValue isKindOfClass:NSNumber.class]) {
            int r = [roleValue intValue];
            if (r >= 1 && r <= 5) legacyRoles |= 1u << r;
            if (r == 4 && [d[@"iDroidTele5LensProperties"] isKindOfClass:NSDictionary.class]) legacyRoles |= 1u << 5;
        }
        id routes = d[@"iDroidVideoModesByRole"];
        if (!routes) continue;
        hasProfileZoomTable = YES; // partial/malformed/inapplicable inventory: leave Apple layout alone
        if (![routes isKindOfClass:NSDictionary.class]) continue;
        id bases = d[@"synchronizedStreamsClientBaseZoomFactorsByPortType"];
        if (![bases isKindOfClass:NSDictionary.class] || !bases[@"PortTypeBackSuperWide"] ||
            !bases[@"PortTypeBackTelephoto"]) continue;
        NSArray<NSString *> *roles = @[@"3", @"1", @"4", @"5"];
        double stops[4], groupWide;
        BOOL complete = YES;
        for (unsigned i = 0; i < 4; ++i) {
            id row = routes[roles[i]];
            // Recent profiles label their physical detent separately from HAL/EXIF
            // optics. Legacy profiles have only their calibrated field to display.
            if (![row isKindOfClass:NSDictionary.class]
                || !numericValue(row[@"displayZoomFactor"] ?: row[@"zoomFactor"], &stops[i])) {
                complete = NO;
                break;
            }
        }
        if (complete && numericValue(bases[@"PortTypeBack"], &groupWide)) {
            profilePoints = (struct OneIOSPhotoZoomPoints){stops[0], stops[1], stops[2], stops[3], groupWide};
            return;
        }
    }
    const unsigned fourRear = (1u<<1) | (1u<<3) | (1u<<4) | (1u<<5);
    qualifiedLegacyPhoto = (legacyRoles & fourRear) == fourRear;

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
    BOOL mapped = hasProfileZoomTable
        ? oneios_camera_zoom_from_profile(inputFactors, 6, inputDisplays, 6, &profilePoints, outputFactors, outputDisplays)
        : qualifiedLegacyPhoto && oneios_camera_zoom_map_rear_photo(inputFactors, 6, inputDisplays, 6, outputFactors, outputDisplays);
    if (!mapped) return NO;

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
    ZoomPointsIMP original = atomic_load_explicit(&originalZoomPoints, memory_order_acquire);
    NSArray *mappedFactors = nil;
    NSArray *mappedDisplayFactors = nil;
    BOOL mapped = mapRearPhotoArrays(factors, displayFactors, &mappedFactors, &mappedDisplayFactors);
    return original(self, cmd,
                              mapped ? mappedFactors : factors,
                              mapped ? mappedDisplayFactors : displayFactors,
                              customLensGroup);
}

static BOOL hasFactoryEncoding(Method method)
{
    const char *encoding = method ? method_getTypeEncoding(method) : NULL;
    return encoding && strcmp(encoding, "@40@0:8@16@24@32") == 0;
}

static BOOL returnNO(id self, SEL cmd)
{
    (void)self;
    (void)cmd;
    return NO;
}

static void ignoreBoolSetter(id self, SEL cmd, BOOL value)
{
    (void)self;
    (void)cmd;
    (void)value;
}


static void installFalseBoolMethod(Class cls, SEL selector)
{
    Method method = class_getInstanceMethod(cls, selector);
    const char *encoding = method ? method_getTypeEncoding(method) : NULL;
    if (method && method_getNumberOfArguments(method) == 2 && encoding &&
        (encoding[0] == 'B' || encoding[0] == 'c') &&
        method_getImplementation(method) != (IMP)returnNO) {
        method_setImplementation(method, (IMP)returnNO);
    }
}

static void installNoopSetter(Class cls, SEL selector)
{
    Method method = class_getInstanceMethod(cls, selector);
    const char *encoding = method ? method_getTypeEncoding(method) : NULL;
    char argument[16] = {0};
    if (method && method_getNumberOfArguments(method) == 3)
        method_getArgumentType(method, 2, argument, sizeof(argument));
    if (method && encoding && encoding[0] == 'v' &&
        (!strcmp(argument, "B") || !strcmp(argument, "c")) &&
        method_getImplementation(method) != (IMP)ignoreBoolSetter) {
        method_setImplementation(method, (IMP)ignoreBoolSetter);
    }
}


static void installCameraFeatureHooks(void)
{
    if (!NSClassFromString(@"CAMZoomPoint")) return;
    if (atomic_flag_test_and_set_explicit(&featureHookLock, memory_order_acquire)) return;
    static const char *const falseBoolSelectors[] = {
        "isAspectRatioCropSupported",
        "isSmartFramingSupported",
        "isSmartFramingAutoZoomSupported",
        "isSmartFramingAutoRotationSupported",
        "isCenterStageSupported",
        "centerStageSupported",
        "smartFramingAutoZoomEnabled",
        "smartFramingAutoRotationEnabled",
    };
    static const char *const noopSetters[] = {
        "setSmartFramingAutoZoomEnabled:",
        "setSmartFramingAutoRotationEnabled:",
    };
    int capacity = objc_getClassList(NULL, 0);
    if (capacity <= 0) {
        atomic_flag_clear_explicit(&featureHookLock, memory_order_release);
        return;
    }
    Class *classes = (Class *)malloc(sizeof(Class) * (size_t)capacity);
    if (!classes) {
        atomic_flag_clear_explicit(&featureHookLock, memory_order_release);
        return;
    }
    int count = objc_getClassList(classes, capacity);
    if (count > capacity) count = capacity;
    for (int i = 0; i < count; ++i) {
        Class cls = classes[i];
        for (size_t j = 0; j < sizeof(falseBoolSelectors) / sizeof(falseBoolSelectors[0]); ++j) {
            installFalseBoolMethod(cls, sel_registerName(falseBoolSelectors[j]));
        }
        for (size_t j = 0; j < sizeof(noopSetters) / sizeof(noopSetters[0]); ++j) {
            installNoopSetter(cls, sel_registerName(noopSetters[j]));
        }
    }
    free(classes);
}

static void installCameraZoomFactory(void)
{
    static dispatch_once_t profileOnce;
    dispatch_once(&profileOnce, ^{ readProfileZoomPoints(); });
    installCameraFeatureHooks();
    if (atomic_flag_test_and_set_explicit(&installLock, memory_order_acquire)) return;

    Class pointClass = NSClassFromString(@"CAMZoomPoint");
    SEL selector = sel_registerName("zoomPointsWithFactors:displayZoomFactors:customLensGroup:");
    Method method = pointClass ? class_getClassMethod(pointClass, selector) : NULL;
    if (hasFactoryEncoding(method) && method_getImplementation(method) != (IMP)hookedZoomPoints) {
        IMP original = method_getImplementation(method);
        if (original) {
            // Install is deferred, so Camera can already be calling the factory.
            // Publish the continuation before any caller can reach our replacement.
            atomic_store_explicit(&originalZoomPoints, (ZoomPointsIMP)original, memory_order_release);
            method_setImplementation(method, (IMP)hookedZoomPoints);
        }
    }
    atomic_flag_clear_explicit(&installLock, memory_order_release);
}

// dyld can invoke this callback under its loader lock, including for every
// already-loaded image at registration. Do not enumerate classes/read files there.
static atomic_bool installScheduled;

static void runCameraZoomInstall(void *context)
{
    (void)context;
    atomic_store_explicit(&installScheduled, false, memory_order_release);
    @autoreleasepool {
        if (supportedCameraProcess()) installCameraZoomFactory();
    }
}

static void scheduleCameraZoomInstall(const struct mach_header *header, intptr_t slide)
{
    (void)header;
    (void)slide;
    bool expected = false;
    if (atomic_compare_exchange_strong_explicit(&installScheduled, &expected, true,
                                                memory_order_acq_rel, memory_order_relaxed)) {
        dispatch_async_f(dispatch_get_main_queue(), NULL, runCameraZoomInstall);
    }
}

__attribute__((constructor))
static void initializeCameraZoom(void)
{
    _dyld_register_func_for_add_image(scheduleCameraZoomInstall);
}
