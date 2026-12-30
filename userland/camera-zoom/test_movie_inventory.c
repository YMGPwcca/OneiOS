// SPDX-License-Identifier: MIT
// Tiny typed read-only plist fixture. No platform frameworks or real profile.
#include <assert.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
typedef struct Value *MovieValue;
struct Value { enum { MAP=1, LIST, STR, INT, BOOL } t; int n; const char *text;
    MovieValue values[16]; const char *keys[16]; };
static struct Value arena[2500];
static unsigned used=0;
static MovieValue val(int t) { assert(used<2500); MovieValue p=&arena[used++]; p->t=t; return p; }
static MovieValue str(const char *s) { MovieValue p=val(STR); p->text=s; return p; }
static MovieValue num(int n) { MovieValue p=val(INT); p->n=n; return p; }
static MovieValue flag(bool b) { MovieValue p=val(BOOL); p->n=b; return p; }
static void put(MovieValue v,const char*k,MovieValue x) {
    assert(v&&v->t==MAP); for(int i=0;i<v->n;i++)if(!strcmp(k,v->keys[i])){v->values[i]=x;return;}
    assert(v->n<16);v->keys[v->n]=k;v->values[v->n++]=x;
}
static void add(MovieValue v,MovieValue x){assert(v->t==LIST&&v->n<16);v->values[v->n++]=x;}
static void removeKey(MovieValue v,const char *k){
    assert(v&&v->t==MAP);
    for(int i=0;i<v->n;i++)if(!strcmp(v->keys[i],k)){
        --v->n; v->keys[i]=v->keys[v->n]; v->values[i]=v->values[v->n];return;
    }
}
static MovieValue mvGet(MovieValue v,const char*k){if(v&&v->t==MAP)for(int i=0;i<v->n;i++)if(!strcmp(k,v->keys[i]))return v->values[i];return NULL;}
static MovieValue mvAt(MovieValue v,int i){return v->values[i];}
static int mvMapCount(MovieValue v){return v&&v->t==MAP?v->n:-1;}
static int mvArrayCount(MovieValue v){return v&&v->t==LIST?v->n:-1;}
static bool mvString(MovieValue v,const char*s){return v&&v->t==STR&&!strcmp(s,v->text);}
static bool mvBool(MovieValue v,bool b){return v&&v->t==BOOL&&v->n==b;}
static bool mvInt(MovieValue v,int n){return v&&v->t==INT&&v->n==n;}
static const char *mvText(MovieValue v){return v&&v->t==STR?v->text:NULL;}
static bool mvEveryRow(MovieValue map,bool (*check)(const char *,MovieValue,MovieValue),MovieValue context){
    if(mvMapCount(map)<=0)return false;
    for(int i=0;i<map->n;++i)
        if(!map->keys[i] || !check(map->keys[i],map->values[i],context))return false;
    return true;
}
#include "movie_inventory.inc"
static const char* dk[]={"Back Camera","Back Ultra Wide Camera","Back Telephoto Camera","Back Dual Camera","Back Dual Wide Camera","Back Triple Camera","Front Camera"};
static const char* rk[]={"","1","2","3","4","5"};
static const unsigned req[]={2,8,48,50,10,58,4};
static MovieValue prof(void) {
    memset(arena,0,sizeof arena);used=0;
    MovieValue p=val(MAP),d=val(LIST);put(p,"AVCaptureDevices",d);put(p,"iDroidMoviePALSupported",flag(false));
    for(unsigned i=0;i<7;i++) {
        MovieValue v=val(MAP),t=val(MAP),m=val(MAP),f=val(MAP),st=val(MAP),pre=val(MAP);add(d,v);
        put(v,"uniqueName",str(dk[i]));put(v,"mediaType",str("vide"));if(i<3||i==6)put(v,"iDroidSeparateVideoTransport",flag(true));
        put(v,"iDroidVideoModesByRole",t);put(v,"MultiStream",m);
        put(m,"AVCaptureDeviceFormats",f);put(m,"FigCaptureStreamFormats",st);put(m,"AVCaptureSessionPresets",pre);
        MovieValue fmt=val(MAP),stream=val(MAP),preset=val(MAP);
        put(f,"1080p30",fmt);put(st,"1080p30",stream);put(pre,"AVCaptureSessionPreset1080p30",preset);
        put(fmt,"Width",num(1920));put(fmt,"Height",num(1080));put(fmt,"CaptureStreamFormat",str("1080p30"));
        put(fmt,"MaxFrameRate",num(30));put(fmt,"MaxFrameRateOverride",num(30));put(fmt,"MinFrameRate",num(30));
        put(stream,"SensorWidth",num(1920));put(stream,"SensorHeight",num(1080));put(stream,"MaxFrameRate",num(30));
        put(preset,"DeviceFormat",str("1080p30"));put(preset,"MinFrameRate",num(30));put(preset,"MaxFrameRate",num(30));
        for(unsigned r=1;r<=5;r++)if(req[i]&(1u<<r)){MovieValue row=val(MAP),modes=val(LIST);put(t,rk[r],row);
          put(row,"inventoryState",str("enumerated"));put(row,"formats",modes);add(modes,str("1080p30"));add(modes,str("1080p60"));}
    }
    return p;
}
static MovieValue dev(MovieValue p,int i){return mvAt(mvGet(p,"AVCaptureDevices"),i);}
static MovieValue row(MovieValue p,int i,int r){return mvGet(mvGet(dev(p,i),"iDroidVideoModesByRole"),rk[r]);}
static void supportUHD60(MovieValue p,unsigned index){
    MovieValue m=mvGet(dev(p,index),"MultiStream"),f=val(MAP),s=val(MAP),v=val(MAP);
    put(mvGet(m,"AVCaptureDeviceFormats"),"2160p60",f);put(mvGet(m,"FigCaptureStreamFormats"),"2160p60",s);
    put(mvGet(m,"AVCaptureSessionPresets"),"AVCaptureSessionPreset2160p60",v);
    put(f,"CaptureStreamFormat",str("2160p60"));put(f,"Width",num(3840));put(f,"Height",num(2160));
    put(f,"MinFrameRate",num(60));put(f,"MaxFrameRate",num(60));put(f,"MaxFrameRateOverride",num(60));
    put(s,"SensorWidth",num(3840));put(s,"SensorHeight",num(2160));put(s,"MaxFrameRate",num(60));
    put(v,"DeviceFormat",str("2160p60"));put(v,"MinFrameRate",num(60));put(v,"MaxFrameRate",num(60));
    for(unsigned r=1;r<=5;r++)if(req[index]&(1u<<r))add(mvGet(row(p,index,r),"formats"),str("2160p60"));
}
static void privateBackingUHD60(MovieValue p,unsigned index,bool triple) {
    supportUHD60(p,index);
    for(unsigned r=1;r<=5;r++)if(req[index]&(1u<<r))mvGet(row(p,index,r),"formats")->n--;
    if(!triple){
        MovieValue ms=mvGet(dev(p,index),"MultiStream");
        removeKey(mvGet(ms,"AVCaptureSessionPresets"),"AVCaptureSessionPreset2160p60");
        MovieValue standby=val(LIST);add(standby,str("2160p60"));put(dev(p,index),"iDroidStandbyVideoModes",standby);
    }
}
int main(void){
    MovieValue p=prof();
    assert(!readPrivateTripleUHD60(p));
    const char *key="iDroidExperimentalPrivateLogicalVideoModes";
    MovieValue exact=val(LIST);add(exact,str("1080p30"));add(exact,str("2160p60"));
    put(p,"iDroidNormalMovie30And60Only",flag(true));put(p,key,exact);
    for(unsigned i=0;i<3;i++)put(dev(p,i),key,exact);
    put(dev(p,5),key,exact);
    assert(!readPrivateTripleUHD60(p)); // marker alone is not a mode
    privateBackingUHD60(p,5,true);
    assert(!readPrivateTripleUHD60(p)); // virtual AV row without underlying AV formats is the regression
    for(unsigned i=0;i<3;i++)privateBackingUHD60(p,i,false);
    assert(readPrivateTripleUHD60(p)); // old installed explicit opt-out profile
    removeKey(p,"iDroidMoviePALSupported");
    removeKey(p,"iDroidNormalMovie30And60Only");
    assert(!readPrivateTripleUHD60(p)); // missing authority is not a promotion
    put(p,"iDroidS26UltraMovieInventory",num(1));
    assert(!readPrivateTripleUHD60(p)); // strict plist Boolean, not integer
    put(p,"iDroidS26UltraMovieInventory",flag(true));
    assert(readPrivateTripleUHD60(p)); // new inventory without picker opt-out
    // Tool-only upgrade: admit the same exact graph with v27.5's two
    // compatibility gates still present. They never alter the new picker.
    put(p,"iDroidMoviePALSupported",flag(false));
    put(p,"iDroidNormalMovie30And60Only",flag(true));
    assert(readPrivateTripleUHD60(p));
    MovieValue telems=mvGet(dev(p,2),"MultiStream"),telefmts=mvGet(telems,"AVCaptureDeviceFormats");
    MovieValue backing=mvGet(telefmts,"2160p60");
    removeKey(telefmts,"2160p60");assert(!readPrivateTripleUHD60(p)); // original shape-only failure
    put(telefmts,"2160p60",backing);assert(readPrivateTripleUHD60(p));
    MovieValue telepresets=mvGet(telems,"AVCaptureSessionPresets");
    MovieValue aliasPreset=val(MAP);put(aliasPreset,"DeviceFormat",str("2160p60"));
    put(telepresets,"AVCaptureSessionPresetHigh",aliasPreset);assert(!readPrivateTripleUHD60(p));
    removeKey(telepresets,"AVCaptureSessionPresetHigh");assert(readPrivateTripleUHD60(p));
    // A real native wide mode may coexist with graph-only Ultra/Tele rows.
    removeKey(dev(p,0),"iDroidStandbyVideoModes");supportUHD60(p,0);
    assert(readPrivateTripleUHD60(p));
    assert(!mvGet(telepresets,"AVCaptureSessionPreset2160p60"));
    MovieValue mismatched=val(LIST);add(mismatched,str("1080p30"));
    put(dev(p,1),key,mismatched);assert(!readPrivateTripleUHD60(p));
    put(dev(p,1),key,exact);assert(readPrivateTripleUHD60(p));
    put(dev(p,6),key,exact);assert(!readPrivateTripleUHD60(p));
    return 0;
}
