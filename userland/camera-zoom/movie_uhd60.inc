// SPDX-License-Identifier: MIT
// Eligibility veto only. Never invent a format, force a replacement enum or
// write settings. An unavailable stock sanitizer must not be emulated.
typedef BOOL (*UHDDeviceFn)(id,SEL,int64_t);
typedef id (*CameraTypeFn)(id,SEL,int64_t);
static _Atomic(MoviePALGetter) originalSideUHD[2];
static _Atomic(UHDDeviceFn) originalDeviceUHD;
static CameraTypeFn convertUHDDevice;
static Class converterUHDClass;
static SEL converterUHDSelector;
static atomic_bool loggedUHD[4];
static atomic_bool vetoRearVirtual;
static atomic_bool vetoFrontUHD60;
static atomic_bool enablePrivateTriple;
// A per-device getter may delegate to the back/front getters. Preserve its
// native answer for unclassified and external devices on this thread.
static _Thread_local bool stockOnlyUHD;

static void observedUHD(unsigned i) {
    if (!atomic_exchange_explicit(&loggedUHD[i],true,memory_order_relaxed)) noteMovieUHDVeto(i);
}
static BOOL answerSideUHD(unsigned i, id r, SEL s) {
    if (stockOnlyUHD) return atomic_load_explicit(&originalSideUHD[i],memory_order_acquire)(r,s);
    observedUHD(i); return NO;
}
static BOOL noBackUHD(id r,SEL s) { return answerSideUHD(0,r,s); }
static BOOL noFrontUHD(id r,SEL s) { return answerSideUHD(1,r,s); }

// Classify the device using Apple's converter and AVFoundation's published
// type objects. BuiltInWideAngle in particular can be either front or back.
// Never reject that physical path for evidence about only one of those sides.
enum UHDRoute { UHDStock, UHDVirtual, UHDPhysical };
static enum UHDRoute uhdVetoForDevice(int64_t device, bool rear, bool front) {
    if (!rear || !convertUHDDevice) return UHDStock;
    id type = (id)0;
    bool saved = stockOnlyUHD;
    stockOnlyUHD = true;
#ifdef __OBJC__
    @try { type=convertUHDDevice((id)converterUHDClass,converterUHDSelector,device); }
    @catch (NSException *exception) { (void)exception; return UHDStock; }
    @finally { stockOnlyUHD=saved; }
#else
    type=convertUHDDevice((id)converterUHDClass,converterUHDSelector,device); stockOnlyUHD=saved;
#endif
    if (isRearUHDVirtualType(type)) return UHDVirtual;
    return front && isKnownUHDPhysicalType(type) ? UHDPhysical : UHDStock;
}

static bool privateTripleForDevice(int64_t device) {
    if (!atomic_load_explicit(&enablePrivateTriple,memory_order_acquire) || !convertUHDDevice)return false;
    id type=(id)0;bool saved=stockOnlyUHD;stockOnlyUHD=true;
#ifdef __OBJC__
    @try { type=convertUHDDevice((id)converterUHDClass,converterUHDSelector,device); }
    @catch (NSException *exception) { (void)exception; return false; }
    @finally { stockOnlyUHD=saved; }
#else
    type=convertUHDDevice((id)converterUHDClass,converterUHDSelector,device);stockOnlyUHD=saved;
#endif
    return isPrivateUHDTripleType(type);
}
static BOOL guardedDeviceUHD(id r, SEL s, int64_t device) {
    UHDDeviceFn orig = atomic_load_explicit(&originalDeviceUHD,memory_order_acquire);
    if (stockOnlyUHD) return orig(r,s,device);
    if (privateTripleForDevice(device)) return (BOOL)1;
    BOOL stock = NO;
    stockOnlyUHD = true;
#ifdef __OBJC__
    @try { stock=orig(r,s,device); } @finally { stockOnlyUHD=false; }
#else
    stock=orig(r,s,device); stockOnlyUHD=false;
#endif
    if (!stock) return stock;
    enum UHDRoute route=uhdVetoForDevice(device,
            atomic_load_explicit(&vetoRearVirtual,memory_order_acquire),
            atomic_load_explicit(&vetoFrontUHD60,memory_order_acquire));
    if (route==UHDStock) return stock;
    observedUHD(route==UHDPhysical?3:2); return NO;
}
static Method uhdOneIntegerMethod(Class cls, SEL selector, bool classMethod, const char *resultType) {
    if (!cls || !palCameraUIImage(class_getImageName(cls))) return NULL;
    Class parent = class_getSuperclass(cls);
    Method m = classMethod ? class_getClassMethod(cls,selector) : class_getInstanceMethod(cls,selector);
    Method inherited = !parent ? NULL :
        classMethod ? class_getClassMethod(parent,selector) : class_getInstanceMethod(parent,selector);
    if (!m || m == inherited || !palCameraUIImage(palImplementationImage(method_getImplementation(m))) ||
        method_getNumberOfArguments(m) != 3) return NULL;
    char ret[16]={0},receiver[16]={0},cmd[16]={0},arg[16]={0};
    method_getReturnType(m,ret,sizeof(ret));
    method_getArgumentType(m,0,receiver,sizeof(receiver));
    method_getArgumentType(m,1,cmd,sizeof(cmd));
    method_getArgumentType(m,2,arg,sizeof(arg));
    return !strcmp(ret,resultType) && !strcmp(receiver,"@") && !strcmp(cmd,":") && !strcmp(arg,"q") ? m : NULL;
}

// Called under the single installer lock. Publish the immutable converter once;
// an older or newer selector family may become available on a later callback.
static bool prepareUHDDeviceConversion(void) {
    if (convertUHDDevice) return true;
    Class conv=objc_lookUpClass("CAMCaptureConversions");
    SEL sel=sel_registerName("AVCaptureDeviceTypeForCAMCaptureDevice:");
    Method m=uhdOneIntegerMethod(conv,sel,true,"@");
    if (!m || !hasUHDVirtualTypeConstants()) return false;
    converterUHDClass=conv; converterUHDSelector=sel;
    convertUHDDevice=(CameraTypeFn)method_getImplementation(m);
    return convertUHDDevice != NULL;
}

// Only called under the adapter's install lock. Each hook has its own
// ownership latch. Never recapture our own or a later wrapper as "original".
static unsigned installMovieUHDGetters(struct MovieSides sides) {
    static const char *const selectors[] = {"isBack4k60VideoSupported","isFront4k60VideoSupported"};
    static const MoviePALGetter hooks[] = {noBackUHD,noFrontUHD};
    unsigned installed = 0;
    Method pending[2] = { NULL, NULL };
    for (unsigned i=0;i<2;++i) {
        if ((i?sides.front:sides.back) != MovieAbsent ||
            atomic_load_explicit(&originalSideUHD[i],memory_order_acquire)) continue;
        pending[i] = moviePALGetter("CAMCaptureCapabilities",selectors[i]);
        if (!pending[i] || !method_getImplementation(pending[i]) ||
            method_getImplementation(pending[i]) == (IMP)hooks[i]) return 0;
    }
    if (!pending[0] && !pending[1]) return 0;
    // A stock generic query may internally consult either aggregate. If we
    // cannot protect that delegation, do not install even a single side hook.
    if (!atomic_load_explicit(&originalDeviceUHD,memory_order_acquire)) {
        Class cls=objc_lookUpClass("CAMCaptureCapabilities");
        Method m=uhdOneIntegerMethod(cls,sel_registerName("is4k60VideoSupportedForDevice:"),false,"B");
        if (!m || !method_getImplementation(m) || method_getImplementation(m)==(IMP)guardedDeviceUHD ||
            !prepareUHDDeviceConversion()) return 0;
        atomic_store_explicit(&originalDeviceUHD,(UHDDeviceFn)method_getImplementation(m),memory_order_release);
        method_setImplementation(m,(IMP)guardedDeviceUHD);
        installed |= 4u;
    }
    for (unsigned i=0;i<2;++i) {
        if (!pending[i]) continue;
        atomic_store_explicit(&originalSideUHD[i],(MoviePALGetter)method_getImplementation(pending[i]),memory_order_release);
        method_setImplementation(pending[i],(IMP)hooks[i]); installed |= 1u<<i;
    }
    if (pending[1]) atomic_store_explicit(&vetoFrontUHD60,true,memory_order_release);
    if (pending[0]) atomic_store_explicit(&vetoRearVirtual,true,memory_order_release);
    return installed;
}


// Existing generic installer may have hooked it to preserve front veto
// delegation. Otherwise install only the typed generic capability, no side getter.
static unsigned installPrivateMovieUHD60(bool enabled) {
    if(!enabled || atomic_load_explicit(&enablePrivateTriple,memory_order_acquire))return 0;
    if (!atomic_load_explicit(&originalDeviceUHD,memory_order_acquire)) {
        Class cls=objc_lookUpClass("CAMCaptureCapabilities");
        Method m=uhdOneIntegerMethod(cls,sel_registerName("is4k60VideoSupportedForDevice:"),false,"B");
        if(!m || !method_getImplementation(m) || method_getImplementation(m)==(IMP)guardedDeviceUHD ||
           !prepareUHDDeviceConversion())return 0;
        atomic_store_explicit(&originalDeviceUHD,(UHDDeviceFn)method_getImplementation(m),memory_order_release);
        method_setImplementation(m,(IMP)guardedDeviceUHD);
    }
    atomic_store_explicit(&enablePrivateTriple,true,memory_order_release);
    return 1;
}
