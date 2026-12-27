// SPDX-License-Identifier: MIT
// Normal Video's UHD choices. Keep the private configuration enums opaque:
// consult typed, named capabilities, never guess an enum or persist a fallback.
// In particular, 1080p60 and UHD60 do not share a generic "60 FPS" veto.
typedef int64_t (*MovieMaxFPSFn)(id, SEL);
static _Atomic(UHDDeviceFn) modeOriginal120;
static _Atomic(MoviePALGetter) modeOriginalBack120;
static _Atomic(MovieMaxFPSFn) modeOriginalMax[2];
static atomic_uint mode120Sides, modeMax[2];
static atomic_bool modeLogged[5];

static void modeReceipt(unsigned slot) {
    if (!atomic_exchange_explicit(&modeLogged[slot],true,memory_order_relaxed))
        noteMovieModeVeto(slot);
}

// Protect originals across nested delegation: evaluating an unknown device may
// ask the process-wide camera getters. A cap for this handset's ordinary rear
// or front camera must never substitute for that independent native answer.
static BOOL modeDevice120(id r, SEL s, int64_t device) {
    UHDDeviceFn orig=atomic_load_explicit(&modeOriginal120,memory_order_acquire);
    if (stockOnlyUHD) return orig(r,s,device);
    BOOL stock=NO;
    stockOnlyUHD=true;
#ifdef __OBJC__
    @try { stock=orig(r,s,device); } @finally { stockOnlyUHD=false; }
#else
    stock=orig(r,s,device); stockOnlyUHD=false;
#endif
    unsigned mask=atomic_load_explicit(&mode120Sides,memory_order_acquire);
    if (!stock) return stock;
    enum UHDRoute route=uhdVetoForDevice(device,(mask&1u)!=0,(mask&2u)!=0);
    if (route==UHDStock) return stock;
    modeReceipt(route==UHDPhysical?4:0); return NO;
}
static BOOL modeBack120(id r, SEL s) {
    if (!stockOnlyUHD && (atomic_load_explicit(&mode120Sides,memory_order_acquire)&1u)) {
        modeReceipt(1); return NO;
    }
    return atomic_load_explicit(&modeOriginalBack120,memory_order_acquire)(r,s);
}
static int64_t modeSideMax(unsigned side,id r,SEL s) {
    MovieMaxFPSFn orig=atomic_load_explicit(&modeOriginalMax[side],memory_order_acquire);
    if (stockOnlyUHD) return orig(r,s);
    int64_t stock=0;
    stockOnlyUHD=true;
#ifdef __OBJC__
    @try { stock=orig(r,s); } @finally { stockOnlyUHD=false; }
#else
    stock=orig(r,s); stockOnlyUHD=false;
#endif
    unsigned limit=atomic_load_explicit(&modeMax[side],memory_order_acquire);
    // This adjustment is for the two ordinary high rates actually decoded.
    // Leave private sentinels, future values, 0 and lower native answers alone.
    if ((limit==24 || limit==30) && (stock==60 || stock==120)) {
        modeReceipt(2+side); return (int64_t)limit;
    }
    return stock;
}
static int64_t modeBackMax(id r,SEL s) { return modeSideMax(0,r,s); }
static int64_t modeFrontMax(id r,SEL s) { return modeSideMax(1,r,s); }

static Method uhdGetterTyped(Class cls,const char *name,const char *resultType) {
    if (!cls || !palCameraUIImage(class_getImageName(cls))) return NULL;
    SEL s=sel_registerName(name);
    Method m=class_getInstanceMethod(cls,s);
    Class parent=class_getSuperclass(cls);
    if (!m || (parent && m==class_getInstanceMethod(parent,s)) ||
        !method_getImplementation(m) || !palCameraUIImage(palImplementationImage(method_getImplementation(m))) ||
        method_getNumberOfArguments(m)!=2) return NULL;
    char ret[16]={0},receiver[16]={0},cmd[16]={0};
    method_getReturnType(m,ret,sizeof(ret)); method_getArgumentType(m,0,receiver,sizeof(receiver));
    method_getArgumentType(m,1,cmd,sizeof(cmd));
    return !strcmp(ret,resultType) && !strcmp(receiver,"@") && !strcmp(cmd,":") ? m : NULL;
}

// Called with installLock held. Validate the complete 120 pair before publishing
// the aggregate; otherwise unknown/external queries could observe the side hook.
// Optional numeric max getters are independently guarded; no setter is touched.
static unsigned installMovieModes(struct MovieSides hfr120,const int maxFPS[2]) {
    unsigned sides=(hfr120.back==MovieAbsent?1u:0u)|(hfr120.front==MovieAbsent?2u:0u);
    if (!sides) return 0;
    Class cls=objc_lookUpClass("CAMCaptureCapabilities");
    Method generic=NULL,back=NULL;
    if (!atomic_load_explicit(&modeOriginal120,memory_order_acquire)) {
        generic=uhdOneIntegerMethod(cls,sel_registerName("is4K120VideoSupportedForDevice:"),false,"B");
        if (!generic || !method_getImplementation(generic) ||
            method_getImplementation(generic)==(IMP)modeDevice120 || !prepareUHDDeviceConversion()) return 0;
    }
    if ((sides&1u) && !atomic_load_explicit(&modeOriginalBack120,memory_order_acquire)) {
        back=uhdGetterTyped(cls,"isBack4k120VideoSupported","B");
        if (!back || method_getImplementation(back)==(IMP)modeBack120) return 0;
    }

    unsigned installed=0;
    if (generic) {
        atomic_store_explicit(&modeOriginal120,(UHDDeviceFn)method_getImplementation(generic),memory_order_release);
        method_setImplementation(generic,(IMP)modeDevice120); installed|=1u;
    }
    if (back) {
        atomic_store_explicit(&modeOriginalBack120,(MoviePALGetter)method_getImplementation(back),memory_order_release);
        method_setImplementation(back,(IMP)modeBack120); installed|=2u;
    }
    atomic_store_explicit(&mode120Sides,sides,memory_order_release);
    static const char *const names[]={"back4kMaxFPS","front4kMaxFPS"};
    static const MovieMaxFPSFn hooks[]={modeBackMax,modeFrontMax};
    for (unsigned side=0;side<2;++side) {
        if (!(sides&(1u<<side)) || (maxFPS[side]!=24 && maxFPS[side]!=30) ||
            !atomic_load_explicit(&originalSideUHD[side],memory_order_acquire) ||
            atomic_load_explicit(&modeOriginalMax[side],memory_order_acquire)) continue;
        Method m=uhdGetterTyped(cls,names[side],"q");
        if (!m || method_getImplementation(m)==(IMP)hooks[side]) continue;
        atomic_store_explicit(&modeOriginalMax[side],(MovieMaxFPSFn)method_getImplementation(m),memory_order_release);
        atomic_store_explicit(&modeMax[side],(unsigned)maxFPS[side],memory_order_release);
        method_setImplementation(m,(IMP)hooks[side]); installed|=4u<<side;
    }
    return installed;
}
