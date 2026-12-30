// SPDX-License-Identifier: MIT
// Keep CameraUI's native PAL, rate, maximum and per-side answers. Only the
// exact, verified PRIVATE group may add a positive per-device UHD60 answer.
typedef BOOL (*UHDDeviceFn)(id,SEL,int64_t);
typedef id (*CameraTypeFn)(id,SEL,int64_t);
static _Atomic(UHDDeviceFn) originalDeviceUHD;
static CameraTypeFn convertUHDDevice;
static Class converterUHDClass;
static SEL converterUHDSelector;
static _Thread_local bool queryingUHD;

static bool cameraUIImage(const char *image) {
    static const char path[]="/CameraUI.framework/CameraUI";
    size_t n=image?strlen(image):0;
    return n>=sizeof(path)-1 && !strcmp(image+n-(sizeof(path)-1),path);
}
static BOOL guardedDeviceUHD(id receiver,SEL selector,int64_t device) {
    UHDDeviceFn original=atomic_load_explicit(&originalDeviceUHD,memory_order_acquire);
    if (queryingUHD) return original(receiver,selector,device);
    queryingUHD=true;
    bool triple=false;
#ifdef __OBJC__
    @try {
        @try { triple=isPrivateUHDTripleType(convertUHDDevice((id)converterUHDClass,converterUHDSelector,device)); }
        @catch (NSException *exception) { (void)exception; } // unknown -> original
        return triple ? (BOOL)1 : original(receiver,selector,device);
    } @finally { queryingUHD=false; }
#else
    triple=isPrivateUHDTripleType(convertUHDDevice((id)converterUHDClass,converterUHDSelector,device));
    BOOL result=triple ? (BOOL)1 : original(receiver,selector,device);
    queryingUHD=false;
    return result;
#endif
}

static Method uhdOneIntegerMethod(Class cls, SEL selector, bool classMethod, const char *resultType) {
    if (!cls || !cameraUIImage(class_getImageName(cls))) return NULL;
    Class parent = class_getSuperclass(cls);
    Method m = classMethod ? class_getClassMethod(cls,selector) : class_getInstanceMethod(cls,selector);
    Method inherited = !parent ? NULL :
        classMethod ? class_getClassMethod(parent,selector) : class_getInstanceMethod(parent,selector);
    if (!m || m == inherited || !cameraUIImage(cameraImplementationImage(method_getImplementation(m))) ||
        method_getNumberOfArguments(m) != 3) return NULL;
    char ret[16]={0},receiver[16]={0},cmd[16]={0},arg[16]={0};
    method_getReturnType(m,ret,sizeof(ret));
    method_getArgumentType(m,0,receiver,sizeof(receiver));
    method_getArgumentType(m,1,cmd,sizeof(cmd));
    method_getArgumentType(m,2,arg,sizeof(arg));
    return !strcmp(ret,resultType) && !strcmp(receiver,"@") && !strcmp(cmd,":") && !strcmp(arg,"q") ? m : NULL;
}

// Called under the adapter's install lock. Validate both complete ABIs and
// image ownership before touching any IMP. Failed installs can be retried.
static bool installPrivateMovieUHD60(bool enabled) {
    if (!enabled || atomic_load_explicit(&originalDeviceUHD,memory_order_acquire)) return false;
    Class caps=objc_lookUpClass("CAMCaptureCapabilities"),conv=objc_lookUpClass("CAMCaptureConversions");
    SEL s=sel_registerName("AVCaptureDeviceTypeForCAMCaptureDevice:");
    Method c=uhdOneIntegerMethod(conv,s,true,"@");
    Method m=uhdOneIntegerMethod(caps,sel_registerName("is4k60VideoSupportedForDevice:"),false,"B");
    if (!c || !m || !method_getImplementation(c) || !method_getImplementation(m) ||
        method_getImplementation(m)==(IMP)guardedDeviceUHD || !resolvePrivateTripleType()) return false;
    converterUHDClass=conv; converterUHDSelector=s;
    convertUHDDevice=(CameraTypeFn)method_getImplementation(c);
    atomic_store_explicit(&originalDeviceUHD,(UHDDeviceFn)method_getImplementation(m),memory_order_release);
    method_setImplementation(m,(IMP)guardedDeviceUHD);
    return true;
}
