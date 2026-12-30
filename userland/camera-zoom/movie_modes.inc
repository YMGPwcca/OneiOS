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

// S26 Ultra's explicit normal-Video policy is a user choice, not a claim
// that the HAL cannot capture Pro rates. Match named CameraUI switches only;
// no private configuration enum, frame-rate relabeling or preference write.
// A missing selector leaves that native path alone; the guest profile also
// removes the exact stream/format/preset so it cannot be opened from there.
struct NormalMovieKey { const char *device, *back, *front; };
static const struct NormalMovieKey normalMovieKeys[] = {
    {"is4k24VideoSupportedForDevice:","isBack4k24VideoSupported","isFront4k24VideoSupported"},
    {"is1080p24VideoSupportedForDevice:","isBack1080p24VideoSupported","isFront1080p24VideoSupported"},
    {"is1080p120VideoSupportedForDevice:","isBack1080p120VideoSupported","isFront1080p120VideoSupported"},
};
enum { NormalMovieKeys = sizeof(normalMovieKeys)/sizeof(normalMovieKeys[0]) };
static _Atomic(UHDDeviceFn) normalMovieOrig[NormalMovieKeys];
static _Atomic(MoviePALGetter) normalMovieSideOrig[NormalMovieKeys][2];
static atomic_bool normalMovieObserved[NormalMovieKeys];
static void normalMovieReceipt(unsigned i) {
    if (!atomic_exchange_explicit(&normalMovieObserved[i],true,memory_order_relaxed))
        noteNormalMovieVeto(normalMovieKeys[i].device);
}

static BOOL normalMoviePerDevice(unsigned i,id r,SEL s,int64_t device) {
    UHDDeviceFn orig=atomic_load_explicit(&normalMovieOrig[i],memory_order_acquire);
    if (stockOnlyUHD) return orig(r,s,device);
    // Only native handset devices are in scope. Determine identity before
    // delegating so an unknown/external query and its nested side queries
    // still see the unmodified native answer.
    if (uhdVetoForDevice(device,true,true)!=UHDStock) { normalMovieReceipt(i); return NO; }
    BOOL stock=NO;
    stockOnlyUHD=true;
#ifdef __OBJC__
    @try { stock=orig(r,s,device); } @finally { stockOnlyUHD=false; }
#else
    stock=orig(r,s,device); stockOnlyUHD=false;
#endif
    return stock;
}
static BOOL normalMovieSide(unsigned i,unsigned side,id r,SEL s) {
    if (!stockOnlyUHD) { normalMovieReceipt(i); return NO; }
    return atomic_load_explicit(&normalMovieSideOrig[i][side],memory_order_acquire)(r,s);
}
#define NORMAL_MOVIE_HOOKS(I) \
    static BOOL normalMovieDevice##I(id r,SEL s,int64_t d){return normalMoviePerDevice(I,r,s,d);} \
    static BOOL normalMovieBack##I(id r,SEL s){return normalMovieSide(I,0,r,s);} \
    static BOOL normalMovieFront##I(id r,SEL s){return normalMovieSide(I,1,r,s);}
NORMAL_MOVIE_HOOKS(0)
NORMAL_MOVIE_HOOKS(1)
NORMAL_MOVIE_HOOKS(2)
#undef NORMAL_MOVIE_HOOKS

// Called under installLock. Never veto a generic 24/120 getter shared with
// Slo-mo/Photo, and never touch 30 or 60. UHD120 has its own validated family
// above; the two installers never wrap one another.
static unsigned installNormalMovieRates(bool enabled) {
    if (!enabled) return 0;
    Class cls=objc_lookUpClass("CAMCaptureCapabilities");
    if (!cls || !prepareUHDDeviceConversion()) return 0;
    static const UHDDeviceFn hooks[]={normalMovieDevice0,normalMovieDevice1,normalMovieDevice2};
    static const MoviePALGetter sh[][2]={{normalMovieBack0,normalMovieFront0},
        {normalMovieBack1,normalMovieFront1},{normalMovieBack2,normalMovieFront2}};
    unsigned installed=0;
    for (unsigned i=0;i<NormalMovieKeys;i++) {
        if (!atomic_load_explicit(&normalMovieOrig[i],memory_order_acquire)) {
            Method m=uhdOneIntegerMethod(cls,sel_registerName(normalMovieKeys[i].device),false,"B");
            if (!m || !method_getImplementation(m) || method_getImplementation(m)==(IMP)hooks[i]) continue;
            atomic_store_explicit(&normalMovieOrig[i],(UHDDeviceFn)method_getImplementation(m),memory_order_release);
            method_setImplementation(m,(IMP)hooks[i]); installed|=1u<<i;
        }
        const char *sideNames[]={normalMovieKeys[i].back,normalMovieKeys[i].front};
        for (unsigned side=0;side<2;side++) {
            if (atomic_load_explicit(&normalMovieSideOrig[i][side],memory_order_acquire)) continue;
            Method m=uhdGetterTyped(cls,sideNames[side],"B");
            if (!m || method_getImplementation(m)==(IMP)sh[i][side]) continue;
            atomic_store_explicit(&normalMovieSideOrig[i][side],(MoviePALGetter)method_getImplementation(m),memory_order_release);
            method_setImplementation(m,(IMP)sh[i][side]); installed|=1u<<i;
        }
    }
    return installed;
}

// A v27.6 stock-profile never replaces negative capability, PAL preference,
// or maximum-rate getters. Native capture still validates the exact tuple.
// The only positive override is the separately proven private Triple graph.
struct MoviePickerHooks { unsigned uhd,privateUHD,hfr,normal,pal; };
static struct MoviePickerHooks installMoviePicker(bool stock,bool privateTriple,struct MovieSides uhd,
        struct MovieSides hfr,const int maxFPS[2],bool normal,bool disablePAL) {
    struct MoviePickerHooks r={0};
    if (!stock) {
        r.uhd=installMovieUHDGetters(uhd);
        r.hfr=installMovieModes(normal?(struct MovieSides){MovieAbsent,MovieAbsent}:hfr,maxFPS);
        r.normal=installNormalMovieRates(normal);
        r.pal=installMoviePALGetters(disablePAL);
    }
    r.privateUHD=installPrivateMovieUHD60(privateTriple);
    return r;
}
