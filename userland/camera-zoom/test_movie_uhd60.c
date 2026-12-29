// SPDX-License-Identifier: MIT
// ABI checks and typed-hook dispatch against a tiny ObjC runtime double.
#include <assert.h>
#include <stdbool.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
typedef const char *id;
typedef const char *SEL;
typedef int BOOL;
enum { NO=0 };
typedef void (*IMP)(void);
typedef BOOL (*MoviePALGetter)(id,SEL);
enum MovieEvidence { MovieUnknown,MovieAbsent,MoviePresent };
struct MovieSides{ enum MovieEvidence back,front; };
typedef struct Meth{SEL sel;const char *ret,*arg;unsigned n;IMP imp;} *Method;
typedef struct Cl{const char *name;const char *image;struct Cl *parent;struct Meth methods[4];} *Class;
static unsigned calls,converted,writes,receipt[4];
static BOOL stock(id r,SEL s){(void)r;(void)s;calls++;return 1;}
static BOOL stockDevice(id r,SEL s,int64_t i);
static id stockConvert(id r,SEL s,int64_t i){(void)r;(void)s;converted++;return i==1?"triple":i==2?"wide":"external";}
static struct Cl caps={"CAMCaptureCapabilities","CameraUI",NULL,
 {{"isBack4k60VideoSupported","B",NULL,2,(IMP)stock},{"isFront4k60VideoSupported","B",NULL,2,(IMP)stock},
  {"is4k60VideoSupportedForDevice:","B","q",3,(IMP)stockDevice}}};
static BOOL stockDevice(id r,SEL s,int64_t i){
    (void)s;calls++;
    // A stock selector may ask a nominal back capability for a new or
    // external device. Our side hook must not poison this pass-through.
    unsigned side = i==2 || i==98;
    return i!=3 && ((MoviePALGetter)caps.methods[side].imp)(r,caps.methods[side].sel);
}
static struct Cl conv={"CAMCaptureConversions","CameraUI",NULL,
 {{"AVCaptureDeviceTypeForCAMCaptureDevice:","@","q",3,(IMP)stockConvert}}};
static Class objc_lookUpClass(const char*s){return !strcmp(s,caps.name)?&caps:!strcmp(s,conv.name)?&conv:NULL;}
static SEL sel_registerName(const char*s){return s;}
static const char *class_getImageName(Class c){return c->image;}
static Class class_getSuperclass(Class c){return c->parent;}
static Method class_getInstanceMethod(Class c,SEL s){if(!c||c==&conv)return NULL;
 for(unsigned i=0;i<4&&c->methods[i].sel;i++)if(!strcmp(c->methods[i].sel,s))return &c->methods[i];
 return class_getInstanceMethod(c->parent,s);}
static Method class_getClassMethod(Class c,SEL s){return c==&conv&&!strcmp(c->methods[0].sel,s)?&c->methods[0]:NULL;}
static IMP method_getImplementation(Method m){return m->imp;}
static void method_setImplementation(Method m,IMP imp){writes++;m->imp=imp;}
static bool palCameraUIImage(const char*s){return s&&!strcmp(s,"CameraUI");}
static const char* palImplementationImage(IMP imp){return imp?"CameraUI":NULL;}
static unsigned method_getNumberOfArguments(Method m){return m->n;}
static void method_getReturnType(Method m,char*b,size_t n){snprintf(b,n,"%s",m->ret);}
static void method_getArgumentType(Method m,unsigned i,char*b,size_t n){snprintf(b,n,"%s",i==0?"@":i==1?":":m->arg);}
static Method moviePALGetter(const char*name,const char*sel){Class c=objc_lookUpClass(name);
 Method m=class_getInstanceMethod(c,sel);return m&&palCameraUIImage(c->image)&&!strcmp(m->ret,"B")&&m->n==2?m:NULL;}
static bool constants=true;
static bool hasUHDVirtualTypeConstants(void){return constants;}
static bool isPrivateUHDTripleType(id type){return type&&!strcmp(type,"triple");}
static bool isRearUHDVirtualType(id type){return type&&!strcmp(type,"triple");}
static bool isKnownUHDPhysicalType(id type){return type&&!strcmp(type,"wide");}
static void noteMovieUHDVeto(unsigned i){receipt[i]++;}
#include "movie_uhd60.inc"
int main(void){
 struct MovieSides no={MovieAbsent,MovieAbsent},unknown={MovieUnknown,MoviePresent},front={MoviePresent,MovieAbsent};
 assert(!installMovieUHDGetters(unknown)&&!writes);
 caps.image="ThirdParty";assert(!installMovieUHDGetters(no)&&!writes);caps.image="CameraUI";
 conv.methods[0].arg="i";assert(!installMovieUHDGetters(no)&&!writes);
 assert(((UHDDeviceFn)caps.methods[2].imp)(NULL,NULL,99)); // broken conversion must not affect the aggregate
 conv.methods[0].arg="q";caps.methods[2].ret="c";assert(!installMovieUHDGetters(no)&&!writes);
 caps.methods[2].ret="B";constants=false;assert(!installMovieUHDGetters(front)&&!writes);
 assert(((UHDDeviceFn)caps.methods[2].imp)(NULL,NULL,98));constants=true;
 assert(installMovieUHDGetters(front)==6&&writes==2);
 UHDDeviceFn f=(UHDDeviceFn)caps.methods[2].imp;
 assert(f(NULL,NULL,1)&&f(NULL,NULL,2)&&f(NULL,NULL,98)&&f(NULL,NULL,99));
 assert(!((MoviePALGetter)caps.methods[1].imp)(NULL,NULL));assert(receipt[1]==1);
 assert(!installMovieUHDGetters(front)&&writes==2);
 assert(installMovieUHDGetters(no)==1&&writes==3);
 assert(!((MoviePALGetter)caps.methods[0].imp)(NULL,NULL)&&receipt[0]==1);
 assert(!f(NULL,NULL,1)&&receipt[2]==1);assert(!f(NULL,NULL,1)&&receipt[2]==1);
 assert(!f(NULL,NULL,2)&&receipt[3]==1&&f(NULL,NULL,99));unsigned n=converted;
 assert(!f(NULL,NULL,3)&&converted==n); // stock NO: never manufacture availability
 assert(!installMovieUHDGetters(no)&&writes==3&&calls>0);
 assert(!installPrivateMovieUHD60(false));
 assert(installPrivateMovieUHD60(true)==1 && writes==3);
 assert(f(NULL,NULL,1) && !f(NULL,NULL,2) && f(NULL,NULL,99) && !f(NULL,NULL,3));
 assert(!((MoviePALGetter)caps.methods[0].imp)(NULL,NULL)); // no broad back promotion
 assert(!installPrivateMovieUHD60(true));
 return 0;
}
