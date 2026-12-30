// SPDX-License-Identifier: MIT
// Exercise CameraUI capability entry points through their installed IMPs.
// Device numbers belong to this fixture only. A wide-angle type alone cannot
// distinguish a rear device from selfie; an external device can ask a side getter.
#include <assert.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdatomic.h>
#include <stdio.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

typedef const char *id;
typedef const char *SEL;
typedef int BOOL;
enum { NO=0 };
typedef void (*IMP)(void);
typedef BOOL (*DeviceBool)(id,SEL,int64_t);
typedef int64_t (*RateGetter)(id,SEL);
enum MovieEvidence { MovieUnknown, MovieAbsent, MoviePresent };
struct MovieSides { enum MovieEvidence back,front; };
struct MethodDef { SEL name; const char *ret, *arg; unsigned argc; IMP imp; };
typedef struct MethodDef *Method;
struct ClassDef { const char *name,*image; struct MethodDef *methods; };
typedef struct ClassDef *Class;
static const char owner[]="/System/Library/PrivateFrameworks/CameraUI.framework/CameraUI";
static const char *palImplementationImage(IMP imp) { return imp ? owner : NULL; }
static const struct MovieSides absent={MovieAbsent,MovieAbsent};
static unsigned writes,conversions;
static int64_t stockRates[2]={120,120};
static bool rateDelegates;
enum TestDevice { T_VIRTUAL=307, T_BACK_WIDE=41, T_ULTRA=88, T_TELE=7, T_FRONT_WIDE=203,
                  T_EXTERNAL=3151, T_UNKNOWN=811, T_STOCK_NO=281 };
static const char s60[]="is4k60VideoSupportedForDevice:", s120[]="is4K120VideoSupportedForDevice:";
static const char b60[]="isBack4k60VideoSupported", f60[]="isFront4k60VideoSupported";
static const char b120[]="isBack4k120VideoSupported", backRate[]="back4kMaxFPS", frontRate[]="front4kMaxFPS";
static BOOL yes(id r, SEL s) { (void)r;(void)s;return 1; }
static BOOL yesDevice(id r, SEL s,int64_t d) { (void)r;(void)s;(void)d;return 1; }
static const char d24[]="is4k24VideoSupportedForDevice:",hd24[]="is1080p24VideoSupportedForDevice:",
    hd120[]="is1080p120VideoSupportedForDevice:",b24[]="isBack4k24VideoSupported",
    f24[]="isFront4k24VideoSupported",bHD120[]="isBack1080p120VideoSupported";
static BOOL device(id,SEL,int64_t);
static BOOL ordinaryStock(id,SEL,int64_t);
static BOOL readSide(SEL s);
static int64_t stockRate(id r,SEL s) {
    (void)r;bool front=!strcmp(s,frontRate);
    if (rateDelegates && !readSide(front?f60:b60)) return 0;
    return stockRates[front];
}
static id convert(id r,SEL s,int64_t d) {
    (void)r;(void)s;++conversions;
    switch(d) {
    case T_VIRTUAL: return "triple";
    case T_BACK_WIDE: case T_FRONT_WIDE: return "wide";
    case T_ULTRA: return "ultra"; case T_TELE: return "tele";
    case T_EXTERNAL: return "external";
    default: return NULL;
    }
}
#define BOO(s) {s,"B",NULL,2,(IMP)yes}
#define ONE(s,f) {s,"B","q",3,(IMP)f}
static struct MethodDef cm[]={BOO(b60),BOO(f60),BOO(b120),ONE(s60,device),ONE(s120,device),
    {backRate,"q",NULL,2,(IMP)stockRate},{frontRate,"q",NULL,2,(IMP)stockRate},
    ONE(d24,ordinaryStock),BOO(b24),BOO(f24),
    ONE(hd24,yesDevice),ONE(hd120,yesDevice),BOO(bHD120),
    ONE("is4k30VideoSupportedForDevice:",yesDevice),ONE("is1080p60VideoSupportedForDevice:",yesDevice),
    ONE("isSlowMotionSupportedForDevice:",yesDevice),
    {0}};
static struct MethodDef cv[]={{"AVCaptureDeviceTypeForCAMCaptureDevice:","@","q",3,(IMP)convert},{0}};
static struct ClassDef capabilities={"CAMCaptureCapabilities",owner,cm}, converter={"CAMCaptureConversions",owner,cv};
static Method lookup(Class c, SEL s) {
    if (c) for (Method m=c->methods;m->name;++m) if (!strcmp(m->name,s)) return m;
    return NULL;
}
static BOOL readSide(SEL s) { Method m=lookup(&capabilities,s); assert(m);return ((BOOL(*)(id,SEL))m->imp)(NULL,s); }
static int64_t readRate(SEL s){ Method m=lookup(&capabilities,s); assert(m);return ((RateGetter)m->imp)(NULL,s); }
static BOOL query(SEL s,int64_t d){Method m=lookup(&capabilities,s);assert(m);return ((DeviceBool)m->imp)(NULL,s,d);}
static BOOL ordinaryStock(id r,SEL s,int64_t d) {
    (void)r;(void)s;
    return d != T_STOCK_NO && readSide(d==T_FRONT_WIDE?f24:b24);
}
static BOOL device(id r,SEL s,int64_t d) {
    (void)r;
    if (d==T_STOCK_NO) return NO;
    bool front=d==T_FRONT_WIDE, hfr=!strcmp(s,s120);
    // A plausible native dispatch: require both nominal and numeric evidence.
    // External/unknown must see original values at *each* nested getter.
    return readSide(hfr ? b120 : front ? f60 : b60) &&
        readRate(front ? frontRate : backRate) >= (hfr?120:60);
}
static Class objc_lookUpClass(const char *s) {
    return !strcmp(s,capabilities.name)?&capabilities:!strcmp(s,converter.name)?&converter:NULL;
}
static SEL sel_registerName(const char *s){return s;}
static const char *class_getImageName(Class c){return c->image;}
static Class class_getSuperclass(Class c){(void)c;return NULL;}
static Method class_getInstanceMethod(Class c,SEL s){return c==&capabilities?lookup(c,s):NULL;}
static Method class_getClassMethod(Class c,SEL s){return c==&converter?lookup(c,s):NULL;}
static IMP method_getImplementation(Method m){return m->imp;}
static void method_setImplementation(Method m,IMP imp){++writes;m->imp=imp;}
static unsigned method_getNumberOfArguments(Method m){return m->argc;}
static void method_getReturnType(Method m,char *b,size_t n){snprintf(b,n,"%s",m->ret);}
static void method_getArgumentType(Method m,unsigned i,char *b,size_t n){snprintf(b,n,"%s",i==0?"@":i==1?":":m->arg);}
static void logMoviePALQuery(unsigned i){(void)i;}
#include "pal_picker.inc"
static bool hasUHDVirtualTypeConstants(void){return true;}
static bool isPrivateUHDTripleType(id type){return type&&!strcmp(type,"triple");}
static bool isRearUHDVirtualType(id t){return t&&!strcmp(t,"triple");}
static bool isKnownUHDPhysicalType(id t){return t&&(!strcmp(t,"wide")||!strcmp(t,"ultra")||!strcmp(t,"tele"));}
static void noteMovieUHDVeto(unsigned i){(void)i;}
static void noteMovieModeVeto(unsigned i){(void)i;}
static unsigned normalReceipts;
static void noteNormalMovieVeto(const char *family){assert(family);++normalReceipts;}
#include "movie_uhd60.inc"
#include "movie_modes.inc"

static void known(void) {
    int caps[2]={30,24};
    assert(!installMoviePALGetters(false));
    assert(installMovieUHDGetters(absent));
    assert(installMovieModes(absent,caps));
    const int64_t rear[]={T_VIRTUAL,T_BACK_WIDE,T_ULTRA,T_TELE};
    for (size_t i=0;i<sizeof(rear)/sizeof(rear[0]);++i) {
        assert(!query(s60,rear[i]));
        assert(!query(s120,rear[i]));
        assert(query("is4k24VideoSupportedForDevice:",rear[i]));
        assert(query("is4k30VideoSupportedForDevice:",rear[i]));
    }
    assert(!query(s60,T_FRONT_WIDE) && !query(s120,T_FRONT_WIDE));
    assert(readRate(backRate)==30 && readRate(frontRate)==24);
    // Stock NO before classification: never manufacture support.
    unsigned n=conversions;assert(!query(s120,T_STOCK_NO) && n==conversions);
    // Both capability layers reenter original side and numeric getters here.
    assert(query(s120,T_UNKNOWN) && query(s60,T_UNKNOWN));
    assert(query(s120,T_EXTERNAL) && query(s60,T_EXTERNAL));
    assert(!readSide(b60) && !readSide(f60) && !readSide(b120));
    rateDelegates=true; assert(readRate(backRate)==30 && readRate(frontRate)==24);
    stockRates[0]=47; assert(readRate(backRate)==47);  // unknown future value, no speculative cap
    stockRates[0]=24; assert(readRate(backRate)==24);
    stockRates[1]=-1; assert(readRate(frontRate)==-1);
    stockRates[0]=0; assert(readRate(backRate)==0);
    unsigned w=writes;
    installMovieUHDGetters(absent); installMovieModes(absent,caps); assert(writes==w);
}
static void unknown(void) {
    int caps[2]={0,0}; struct MovieSides untrusted={MovieUnknown,MoviePresent};
    assert(!installMovieUHDGetters(untrusted));
    assert(!installMovieModes(untrusted,caps));
    assert(!writes && query(s60,T_BACK_WIDE) && query(s120,T_ULTRA));
    assert(readRate(backRate)==120 && readRate(frontRate)==120);
}
static void oneSide(void) {
    struct MovieSides rearOnly={MovieAbsent,MovieUnknown};
    int caps[2]={30,0};
    installMovieUHDGetters(rearOnly);installMovieModes(rearOnly,caps);
    assert(!query(s60,T_VIRTUAL) && !query(s120,T_VIRTUAL));
    // Wide is shared, so a single side's negative cannot classify these.
    assert(query(s60,T_FRONT_WIDE) && query(s120,T_FRONT_WIDE));
    assert(query(s60,T_BACK_WIDE) && query(s120,T_BACK_WIDE));
    assert(query(s120,T_UNKNOWN) && query(s60,T_EXTERNAL));
    assert(readRate(frontRate)==120);
}
static void wrongMaxABI(void) {
    int caps[2]={30,24};
    lookup(&capabilities,backRate)->ret="i";
    installMovieUHDGetters(absent); installMovieModes(absent,caps);
    assert(lookup(&capabilities,backRate)->imp==(IMP)stockRate);
    assert(readRate(backRate)==120 && readRate(frontRate)==24);
}
static void wrong120ABI(void) {
    int caps[2]={30,24};
    lookup(&capabilities,s120)->arg="i";
    installMovieUHDGetters(absent);
    unsigned w=writes; assert(!installMovieModes(absent,caps) && writes==w);
    assert(lookup(&capabilities,b120)->imp==(IMP)yes);
    assert(lookup(&capabilities,backRate)->imp==(IMP)stockRate);
}
static void malformed(void) {
    // Future conversion ABI: all per-device paths and their delegated
    // aggregate answers must stay stock, including numeric maxima.
    cv[0].ret="q";
    int caps[2]={30,24};
    installMovieUHDGetters(absent); installMovieModes(absent,caps);
    assert(!writes && query(s60,T_ULTRA) && query(s120,T_EXTERNAL));
    assert(readRate(backRate)==120 && readRate(frontRate)==120);
}
static void normal(void) {
    int caps[2]={0,0};
    assert(!installNormalMovieRates(false) && !writes);
    assert(query(d24,T_BACK_WIDE) && query(hd120,T_ULTRA) && readSide(b24));
    assert(installNormalMovieRates(true)==7u);
    assert(installMovieModes(absent,caps));
    const int64_t builtIn[]={T_VIRTUAL,T_BACK_WIDE,T_ULTRA,T_TELE,T_FRONT_WIDE};
    for (unsigned i=0;i<sizeof(builtIn)/sizeof(builtIn[0]);i++) {
        int64_t d=builtIn[i];
        assert(!query(d24,d) && !query(hd24,d) && !query(hd120,d) && !query(s120,d));
        assert(query("is4k30VideoSupportedForDevice:",d) && query("is1080p60VideoSupportedForDevice:",d));
        assert(query(s60,d) && query("isSlowMotionSupportedForDevice:",d));
    }
    assert(!readSide(b24) && !readSide(f24) && !readSide(bHD120));
    assert(normalReceipts==3);
    assert(query(d24,T_EXTERNAL) && query(d24,T_UNKNOWN) && !query(d24,T_STOCK_NO));
    assert(query(hd120,T_EXTERNAL));
    unsigned n=writes; assert(!installNormalMovieRates(true) && n==writes);
}
static void unusableNormal(void) {
    lookup(&capabilities,d24)->arg="i";
    lookup(&capabilities,bHD120)->ret="q";
    assert(installNormalMovieRates(true)==6u);
    assert(query(d24,T_BACK_WIDE) && readSide(b24) && readSide(f24));
    assert(!query(hd120,T_BACK_WIDE) && lookup(&capabilities,bHD120)->imp==(IMP)yes);
    assert(!stockOnlyUHD);
}
static void stockPicker(void) {
    const int caps[2]={24,30};
    assert(!installMoviePicker(true,false,absent,absent,caps,true,true).privateUHD && !writes);
    for (unsigned i=0;i<sizeof(cm)/sizeof(cm[0])-1;++i) assert(cm[i].imp!=NULL);
    assert(readRate(backRate)==120 && readSide(b24) && query(hd120,T_ULTRA) && query(s60,T_VIRTUAL));
    assert(installMoviePicker(true,true,absent,absent,caps,true,true).privateUHD==1);
    assert(writes==1 && query(s60,T_VIRTUAL)); // only the exact triple getter can change
    assert(query(s120,T_FRONT_WIDE) && !query(s60,T_STOCK_NO));
}
int main(void) {
    assert(!installPrivateMovieUHD60(false));
    void (*cases[])(void)={stockPicker,known,unknown,oneSide,malformed,wrongMaxABI,wrong120ABI,normal,unusableNormal};
    for (size_t i=0;i<sizeof(cases)/sizeof(cases[0]);++i) {
        // A fresh adapter installation per fixture without a production reset.
        pid_t pid=fork();assert(pid>=0);
        if (!pid) { cases[i](); _exit(0); }
        int st=0;assert(waitpid(pid,&st,0)==pid && WIFEXITED(st) && !WEXITSTATUS(st));
    }
    return 0;
}
