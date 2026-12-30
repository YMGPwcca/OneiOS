// SPDX-License-Identifier: MIT
// The includer provides a small read-only plist interface: MovieValue, mvGet,
// mvMapCount/mvArrayCount (-1 for wrong type), mvAt, mvString, mvInt, mvBool.
// No CameraUI enum or capability is inferred from a still's dimensions or an
// inactive constituent's graph-only stream format.
enum MovieEvidence { MovieUnknown, MovieAbsent, MoviePresent };
struct MovieSides { enum MovieEvidence back, front; };
static unsigned movieDeviceIndex(MovieValue name)
{
    static const char *const names[] = {"Back Camera", "Back Ultra Wide Camera",
        "Back Telephoto Camera", "Back Dual Camera", "Back Dual Wide Camera",
        "Back Triple Camera", "Front Camera"};
    for (unsigned i = 0; i < 7; ++i) if (mvString(name, names[i])) return i;
    return 7;
}

static bool mvHasMode(MovieValue modes, bool *hasUHD60)
{
    static const char *const known[] = {"720p24","720p30","720p60","1080p24",
        "1080p30","1080p60","2160p24","2160p30","2160p60"};
    int n = mvArrayCount(modes);
    if (n <= 0 || n > 9) return false;
    unsigned seen = 0;
    for (int i = 0; i < n; ++i) {
        unsigned j = 0;
        while (j != 9 && !mvString(mvAt(modes, i), known[j])) ++j;
        if (j == 9 || (seen & (1u << j))) return false;
        seen |= 1u << j;
    }
    *hasUHD60 = (seen & (1u << 8)) != 0;
    return (seen & (1u << 4)) != 0; // positively corroborate a common HD30 fallback, never guess one
}

static bool mvExactMovieGraphRow(MovieValue fmts,MovieValue streams,
                            const char *mode,int w,int h,int rate)
{
    MovieValue f=mvGet(fmts,mode), s=mvGet(streams,mode);
    return mvString(mvGet(f,"CaptureStreamFormat"),mode) &&
        mvInt(mvGet(f,"Width"),w) && mvInt(mvGet(f,"Height"),h) &&
        mvInt(mvGet(f,"MinFrameRate"),rate) && mvInt(mvGet(f,"MaxFrameRate"),rate) &&
        mvInt(mvGet(f,"MaxFrameRateOverride"),rate) &&
        mvInt(mvGet(s,"SensorWidth"),w) && mvInt(mvGet(s,"SensorHeight"),h) &&
        mvInt(mvGet(s,"MaxFrameRate"),rate);
}

static bool mvExactMovieRow(MovieValue fmts,MovieValue streams,MovieValue presets,
                            const char *mode,const char *preset,int w,int h,int rate)
{
    MovieValue p=mvGet(presets,preset);
    return mvExactMovieGraphRow(fmts,streams,mode,w,h,rate) &&
        mvString(mvGet(p,"DeviceFormat"),mode) &&
        mvInt(mvGet(p,"MinFrameRate"),rate) && mvInt(mvGet(p,"MaxFrameRate"),rate);
}

static unsigned mvPrivateModeMask(MovieValue list) {
    static const char *const modes[]={"1080p30","1080p60","2160p30","2160p60"};
    unsigned mask=0;int n=mvArrayCount(list);
    if (n<1 || n>4) return 0;
    for(int i=0;i<n;++i) {
        unsigned j=0;while(j<4&&!mvString(mvAt(list,i),modes[j]))++j;
        if(j==4 || (mask&(1u<<j)))return 0;
        mask|=1u<<j;
    }
    return mask;
}
static bool mvNoGraphPreset(const char *key,MovieValue row,MovieValue mode) {
    (void)key;
    const char *name=mvText(mode);
    return name && !mvString(mvGet(row,"DeviceFormat"),name);
}
static int mvPrivateStandbyMarks(MovieValue dev,unsigned privateModes,const char *mode) {
    MovieValue standby=mvGet(dev,"iDroidStandbyVideoModes");
    int n=standby?mvArrayCount(standby):0,marks=0;
    unsigned seen=0;
    static const char *const names[]={"1080p30","1080p60","2160p24","2160p30","2160p60"};
    if(n<0 || n>5)return -1;
    for(int i=0;i<n;++i){
        unsigned j=0;while(j<5&&!mvString(mvAt(standby,i),names[j]))++j;
        if(j==5 || (seen&(1u<<j)) || (j<2 && !(privateModes&(1u<<j))))return -1;
        seen|=1u<<j; marks+=!strcmp(names[j],mode);
    }
    return marks;
}
static bool mvExactPrivateBacking(MovieValue dev,MovieValue fmts,MovieValue streams,MovieValue presets,
                                const char *mode,const char *preset,int w,int h,int rate)
{
    (void)dev;
    return mvExactMovieGraphRow(fmts,streams,mode,w,h,rate) && !mvGet(presets,preset) &&
        mvEveryRow(presets,mvNoGraphPreset,mvGet(mvGet(fmts,mode),"CaptureStreamFormat"));
}
// Validate the complete group, including a matching underlying AV *and* Fig
// format on every constituent. A dormant member's backing row has no physical
// preset and is not native support. The role table stays independent.
static unsigned readPrivateGraphModes(MovieValue profile) {
    const char *key="iDroidExperimentalPrivateLogicalVideoModes";
    // New profiles separate verified inventory from legacy picker settings.
    // Keep old opt-in profile compatibility during staged-runtime migrations.
    if(!mvBool(mvGet(profile,"iDroidS26UltraMovieInventory"),true) &&
       !(mvBool(mvGet(profile,"iDroidMoviePALSupported"),false) &&
         mvBool(mvGet(profile,"iDroidNormalMovie30And60Only"),true))) return 0;
    unsigned modes=mvPrivateModeMask(mvGet(profile,key));
    if(!modes)return 0;
    MovieValue devices=mvGet(profile,"AVCaptureDevices");
    int count=mvArrayCount(devices);unsigned seen=0;
    if(count<4||count>8)return false;
    for(int i=0;i<count;++i){
        MovieValue dev=mvAt(devices,i);unsigned index=movieDeviceIndex(mvGet(dev,"uniqueName"));
        MovieValue local=mvGet(dev,key);
        if(index<=2 || index==5){
            unsigned bit=1u<<index;
            if((seen&bit) || mvPrivateModeMask(local)!=modes)return false;
            seen|=bit;
            MovieValue ms=mvGet(dev,"MultiStream"), fmts=mvGet(ms,"AVCaptureDeviceFormats");
            MovieValue streams=mvGet(ms,"FigCaptureStreamFormats"),presets=mvGet(ms,"AVCaptureSessionPresets");
            static const char *const names[]={"1080p30","1080p60","2160p30","2160p60"};
            static const char *const presetNames[]={"AVCaptureSessionPreset1080p30","AVCaptureSessionPreset1080p60",
                "AVCaptureSessionPreset2160p30","AVCaptureSessionPreset2160p60"};
            for(unsigned j=0;j<4;++j)if(modes&(1u<<j)){
                int w=j<2?1920:3840,h=j<2?1080:2160,rate=(j&1)?60:30;
                if(index==5){
                    if(!mvExactMovieRow(fmts,streams,presets,names[j],presetNames[j],w,h,rate))return 0;
                    continue;
                }
                static const unsigned masks[]={2,8,48};
                static const char *const roleKeys[]={"","1","2","3","4","5"};
                MovieValue table=mvGet(dev,"iDroidVideoModesByRole");bool native=true;
                for(unsigned role=1;role<=5;++role)if(masks[index]&(1u<<role)){
                    MovieValue row=mvGet(table,roleKeys[role]), list=mvGet(row,"formats");bool uhd=false,found=false;
                    if(!mvString(mvGet(row,"inventoryState"),"enumerated") || !mvHasMode(list,&uhd))return 0;
                    for(int n=0;n<mvArrayCount(list);++n)found|=mvString(mvAt(list,n),names[j]);
                    native &= found;
                }
                int marks=mvPrivateStandbyMarks(dev,modes,names[j]);
                if(marks!=!native)return 0;
                if(native ? !mvExactMovieRow(fmts,streams,presets,names[j],presetNames[j],w,h,rate) :
                    !mvExactPrivateBacking(dev,fmts,streams,presets,names[j],presetNames[j],w,h,rate))return 0;
            }
        }else if(local)return false;
    }
    return seen==39?modes:0; // Wide, Ultra, Tele and Triple only
}
static inline bool readPrivateTripleUHD60(MovieValue profile) { return (readPrivateGraphModes(profile)&8)!=0; }

static bool mvCoherentUHDAlternate(MovieValue dev, MovieValue fmts, MovieValue streams, MovieValue presets,
                                   const char *mode, const char *preset, int rate,unsigned privateModes) {
    int marks=mvPrivateStandbyMarks(dev,privateModes,mode);
    if(marks<0)return false;
    MovieValue stream=mvGet(streams,mode);
    unsigned bit=rate==30?4:rate==60?8:0;
    if(marks==1 && (bit&privateModes) && mvGet(dev,"iDroidExperimentalPrivateLogicalVideoModes"))
        return mvExactPrivateBacking(dev,fmts,streams,presets,mode,preset,3840,2160,rate);
    if (mvGet(fmts,mode) || mvGet(presets,preset))
        return !marks && mvExactMovieRow(fmts,streams,presets,mode,preset,3840,2160,rate);
    if (!stream) return !marks;
    // Graph-only standby is valid, but is never evidence for a selectable mode.
    return marks == 1 && mvInt(mvGet(stream,"SensorWidth"),3840) &&
        mvInt(mvGet(stream,"SensorHeight"),2160) && mvInt(mvGet(stream,"MaxFrameRate"),rate);
}

static bool mvHasAmbiguousUHD(MovieValue fmts);
static bool mvAmbiguousRow(MovieValue key, MovieValue row) {
    if (mvMapCount(row) < 0) return true;
    if (mvString(key,"Common")) return mvMapCount(row) != 0;
    MovieValue w=mvGet(row,"Width"), h=mvGet(row,"Height");
    if (!mvPositiveDimension(w) || !mvPositiveDimension(h)) return true;
    const char *names[]={"2160p24","2160p30","2160p60"}; const int rates[]={24,30,60};
    for (unsigned i=0;i<3;++i) if (mvString(key,names[i])) {
        return !mvInt(w,3840) || !mvInt(h,2160) || !mvString(mvGet(row,"CaptureStreamFormat"),names[i]) ||
               !mvInt(mvGet(row,"MinFrameRate"),rates[i]) || !mvInt(mvGet(row,"MaxFrameRate"),rates[i]) ||
               !mvInt(mvGet(row,"MaxFrameRateOverride"),rates[i]);
    }
    return mvInt(w,3840) && mvInt(h,2160); // unknown UHD alias; native selection wins
}

static struct MovieSides readMovieInventory(MovieValue profile)
{
    struct MovieSides sides = { MovieUnknown, MovieUnknown };
    // fwprep only sets this exact Boolean on the S26 Ultra native movie
    // profile. A stock, partial or future unsupported contract stays stock.
    if (!mvBool(mvGet(profile, "iDroidS26UltraMovieInventory"), true) &&
        !mvBool(mvGet(profile, "iDroidMoviePALSupported"), false)) return sides;
    MovieValue devices = mvGet(profile, "AVCaptureDevices");
    int count = mvArrayCount(devices);
    if (count < 1 || count > 8) return sides;
    unsigned seen = 0, bad = 0, usable = 0, declared = 0, rolePositive = 0, roleNegative = 0;
    unsigned privateModes=readPrivateGraphModes(profile);
    static const unsigned roles[] = {2,8,48,50,10,58,4}; // OneiOS wire role bits, NOT CameraUI devices
    static const char *const roleKeys[] = {"","1","2","3","4","5"};
    for (int i = 0; i < count; ++i) {
        MovieValue device = mvAt(devices, i), name = mvGet(device,"uniqueName");
        // fwprep retains the original Microphone, whose mediaType may be absent.
        if (mvString(name,"Microphone") && (!mvGet(device,"mediaType") ||
            mvString(mvGet(device,"mediaType"),"soun"))) continue;
        unsigned index = movieDeviceIndex(name);
        if (index >= 7) return sides; // can't establish the side of an unknown camera
        unsigned bit = 1u << index;
        if (seen & bit) bad |= bit;
        seen |= bit;
        MovieValue table = mvGet(device,"iDroidVideoModesByRole");
        bool valid = mvString(mvGet(device,"mediaType"),"vide");
        if (index < 3 || index == 6) valid &= mvBool(mvGet(device,"iDroidSeparateVideoTransport"),true);
        unsigned roleCount = 0;
        for (unsigned r = 1; r <= 5; ++r) {
            if (!(roles[index] & (1u << r))) continue;
            ++roleCount;
            MovieValue row = mvGet(table,roleKeys[r]);
            bool supports = false;
            if (!mvString(mvGet(row,"inventoryState"),"enumerated") ||
                !mvHasMode(mvGet(row,"formats"), &supports)) { valid = false; continue; }
            if (supports) rolePositive |= 1u << r;
            else roleNegative |= 1u << r;
        }
        if (mvMapCount(table) != (int)roleCount) valid = false;
        MovieValue multi = mvGet(device,"MultiStream"), fmts = mvGet(multi,"AVCaptureDeviceFormats");
        MovieValue streams = mvGet(multi,"FigCaptureStreamFormats"), presets = mvGet(multi,"AVCaptureSessionPresets");
        if (!mvExactMovieRow(fmts,streams,presets,"1080p30","AVCaptureSessionPreset1080p30",1920,1080,30) ||
            mvHasAmbiguousUHD(fmts) ||
            !mvCoherentUHDAlternate(device,fmts,streams,presets,"2160p24","AVCaptureSessionPreset2160p24",24,privateModes) ||
            !mvCoherentUHDAlternate(device,fmts,streams,presets,"2160p30","AVCaptureSessionPreset2160p30",30,privateModes) ||
            !mvCoherentUHDAlternate(device,fmts,streams,presets,"2160p60","AVCaptureSessionPreset2160p60",60,privateModes))
            valid = false;
        const char *mode = "2160p60";
        MovieValue f = mvGet(fmts,mode), s = mvGet(streams,mode);
        MovieValue p = mvGet(presets,"AVCaptureSessionPreset2160p60");
        bool privateGraphOnly=(privateModes&8) && (index==5 ||
            (index<3 && mvPrivateStandbyMarks(device,privateModes,mode)==1));
        if (privateGraphOnly) {
            // The validated opt-in Triple graph and its exact underlying
            // backing rows cannot count as a native physical UHD60 mode.
        } else if (f || p) {
            declared |= bit;
            if (mvExactMovieRow(fmts,streams,presets,mode,"AVCaptureSessionPreset2160p60",3840,2160,60)) usable |= bit;
            else valid = false;
        } else if (s) {
            // Graph-only geometry may not be consulted as AV support. Even if
            // the rest of this profile looks valid, keep stock for that side.
            valid = false;
        }
        if (!valid) bad |= bit;
    }
    for (unsigned side = 0; side < 2; ++side) {
        unsigned devicesOnSide = side ? 64u : 63u, rolesOnSide = side ? 4u : 58u;
        if ((seen & devicesOnSide) != devicesOnSide || (bad & devicesOnSide) ||
            (rolePositive & roleNegative & rolesOnSide)) continue;
        enum MovieEvidence e = MovieUnknown;
        if ((usable & devicesOnSide) && (rolePositive & rolesOnSide)) e = MoviePresent;
        if (!(declared & devicesOnSide) && !(rolePositive & rolesOnSide)) e = MovieAbsent;
        if (side) sides.front = e; else sides.back = e;
    }
    return sides;
}

// Retain stock eligibility for a future HFR route even if the 60-FPS tuple is
// missing. This is a separate proof about ordinary Movie, not the sensor or
// SloMo. In particular, the factory's AV inventory, role evidence and preset
// targets must all agree; a stray alias is reason to decline the override.
static const struct MovieTuple { const char *mode; int width,height,fps; } sdrTuples[] = {
    {"720p24",1280,720,24},{"720p30",1280,720,30},{"720p60",1280,720,60},
    {"1080p24",1920,1080,24},{"1080p30",1920,1080,30},{"1080p60",1920,1080,60},
    {"2160p24",3840,2160,24},{"2160p30",3840,2160,30},{"2160p60",3840,2160,60}
};
static const struct MovieTuple *mvSDRTuple(const char *name)
{
    if (name) for (unsigned i=0;i<sizeof(sdrTuples)/sizeof(sdrTuples[0]);++i)
        if (!strcmp(name,sdrTuples[i].mode)) return &sdrTuples[i];
    return NULL;
}
static bool mvGeometryName(const char *name,int *w,int *h)
{
    if (!name) return false;
    for (int field=0;field<2;++field) {
        if (*name<'1' || *name>'9') return false;
        int n=0;
        do { n=n*10+(*name++-'0'); if (n>65535) return false; } while (*name>='0' && *name<='9');
        if (!field) { *w=n; if (*name++!='x') return false; }
        else *h=n;
    }
    return !*name;
}
static bool mvCheckSDRRole(const char *key,MovieValue row,MovieValue unused)
{
    (void)key; (void)unused;
    MovieValue modes=mvGet(row,"formats");
    int n=mvArrayCount(modes);
    if (n<1 || n>9 || !mvString(mvGet(row,"inventoryState"),"enumerated")) return false;
    for (int i=0;i<n;++i) if (!mvSDRTuple(mvText(mvAt(modes,i)))) return false;
    return true;
}
static bool mvCheckSDRStream(const char *key,MovieValue row,MovieValue unused)
{
    (void)unused;
    if (mvMapCount(row)<0) return false;
    int w=0,h=0,rate=30;
    const struct MovieTuple *t=mvSDRTuple(key);
    if (t) { w=t->width; h=t->height; rate=t->fps; }
    else if (!mvGeometryName(key,&w,&h)) return false;
    return mvInt(mvGet(row,"SensorWidth"),w) && mvInt(mvGet(row,"SensorHeight"),h) &&
           mvInt(mvGet(row,"MaxFrameRate"),rate);
}
static bool mvCheckSDRFormat(const char *key,MovieValue row,MovieValue streams)
{
    if (!strcmp(key,"Common")) return mvMapCount(row)==0;
    const char *stream=mvText(mvGet(row,"CaptureStreamFormat"));
    if (!stream || !mvGet(streams,stream)) return false;
    const struct MovieTuple *t=mvSDRTuple(key);
    if (t) return !strcmp(key,stream) && mvInt(mvGet(row,"Width"),t->width) &&
        mvInt(mvGet(row,"Height"),t->height) && mvInt(mvGet(row,"MinFrameRate"),t->fps) &&
        mvInt(mvGet(row,"MaxFrameRate"),t->fps) && mvInt(mvGet(row,"MaxFrameRateOverride"),t->fps);
    int w=0,h=0,sw=0,sh=0;
    return mvGeometryName(key,&w,&h) && mvGeometryName(stream,&sw,&sh) && mvInt(mvGet(row,"Width"),w) &&
        mvInt(mvGet(row,"Height"),h) && mvInt(mvGet(row,"MaxFrameRateOverride"),30) &&
        !mvGet(row,"MinFrameRate") && !mvGet(row,"MaxFrameRate");
}
static bool mvCheckSDRPreset(const char *key,MovieValue row,MovieValue formats)
{
    if (!strcmp(key,"Common")) {
        // This system preset is inherited by all rows, not an alternate
        // recording mode. The observed V54 common row contains only the
        // 24..30 bound and codec/keyframe metadata. Never ignore a new bound.
        int n=mvMapCount(row);
        if (!n) return true;
        if (n!=2 && n!=4) return false;
        if (n==4 && (!mvGet(row,"VideoCodec") ||
            mvMapCount(mvGet(row,"VideoCompressionProperties"))!=1 ||
            !mvGet(mvGet(row,"VideoCompressionProperties"),"MaxKeyFrameIntervalDuration"))) return false;
        return mvInt(mvGet(row,"MinFrameRate"),24) && mvInt(mvGet(row,"MaxFrameRate"),30);
    }
    const char prefix[]="AVCaptureSessionPreset";
    if (strncmp(key,prefix,sizeof(prefix)-1)) return false;
    const char *name=key+sizeof(prefix)-1, *target=mvText(mvGet(row,"DeviceFormat"));
    int w=0,h=0;
    if (!target || !mvGet(formats,target)) return false;
    if (!strncmp(name,"Photo",5) && (!name[5] || mvGeometryName(name+5,&w,&h)))
        return mvGeometryName(target,&w,&h) && !mvGet(row,"MinFrameRate") && !mvGet(row,"MaxFrameRate");
    if (!strcmp(name,"640x480") && !strcmp(target,"640x480"))
        return mvInt(mvGet(row,"MinFrameRate"),15) && mvInt(mvGet(row,"MaxFrameRate"),30);
    const struct MovieTuple *t=mvSDRTuple(target);
    if (!t || !mvInt(mvGet(row,"MinFrameRate"),t->fps) || !mvInt(mvGet(row,"MaxFrameRate"),t->fps)) return false;
    if (mvSDRTuple(name)) return !strcmp(target,name);
    if (mvGeometryName(name,&w,&h)) return (w==t->width && h==t->height) ||
        ((w==352 && h==288) && t->height==720);
    if (!strcmp(name,"High60")) return t->fps==60;
    if (!strcmp(name,"iFrame1280x720")) return t->width==1280 && t->height==720;
    const char *const neutral[]={"High","Medium","Low","InputPriority"};
    for (unsigned i=0;i<sizeof(neutral)/sizeof(neutral[0]);++i) if (!strcmp(name,neutral[i])) return true;
    return false;
}
static struct MovieSides readMovie120Inventory(MovieValue profile)
{
    // Reuse the complete 7-device/role/standby validation, not the 60 verdict.
    // Either a PRESENT or ABSENT 60 side can independently EXCLUDE normal UHD120.
    struct MovieSides checked=readMovieInventory(profile);
    struct MovieSides result={checked.back==MovieUnknown?MovieUnknown:MovieAbsent,
                              checked.front==MovieUnknown?MovieUnknown:MovieAbsent};
    MovieValue devices=mvGet(profile,"AVCaptureDevices");
    int n=mvArrayCount(devices);
    if (n>8) return (struct MovieSides){MovieUnknown,MovieUnknown};
    for (int i=0;i<n;++i) {
        MovieValue dev=mvAt(devices,i);
        unsigned index=movieDeviceIndex(mvGet(dev,"uniqueName"));
        if (index>=7) continue; // Unknown names were already rejected by readMovieInventory.
        enum MovieEvidence *side=index==6?&result.front:&result.back;
        if (*side==MovieUnknown) continue;
        MovieValue m=mvGet(dev,"MultiStream"), streams=mvGet(m,"FigCaptureStreamFormats");
        MovieValue fmts=mvGet(m,"AVCaptureDeviceFormats");
        if (!mvEveryRow(mvGet(dev,"iDroidVideoModesByRole"),mvCheckSDRRole,NULL) ||
            !mvEveryRow(streams,mvCheckSDRStream,NULL) || !mvEveryRow(fmts,mvCheckSDRFormat,streams) ||
            !mvEveryRow(mvGet(m,"AVCaptureSessionPresets"),mvCheckSDRPreset,fmts)) *side=MovieUnknown;
    }
    return result;
}

// Caller applies a cap only with independent negative UHD60 AND UHD120 evidence.
// 0 is deliberately not a cap. Check the positive tuple of the requested device;
// an inactive constituent's standby shape alone cannot select an FPS.
static enum MovieEvidence mvNativeSDRTuple(MovieValue dev,const char *roleKey,int rate)
{
    const char *name=rate==30?"2160p30":"2160p24";
    const char *preset=rate==30?"AVCaptureSessionPreset2160p30":"AVCaptureSessionPreset2160p24";
    MovieValue row=mvGet(mvGet(dev,"iDroidVideoModesByRole"),roleKey);
    MovieValue modes=mvGet(row,"formats"), m=mvGet(dev,"MultiStream");
    if (!mvString(mvGet(row,"inventoryState"),"enumerated") || mvArrayCount(modes)<1 || mvArrayCount(modes)>9)
        return MovieUnknown;
    bool claimed=false;
    for (int k=0;k<mvArrayCount(modes);++k) if (mvString(mvAt(modes,k),name)) claimed=true;
    bool complete=mvExactMovieRow(mvGet(m,"AVCaptureDeviceFormats"),mvGet(m,"FigCaptureStreamFormats"),
                                  mvGet(m,"AVCaptureSessionPresets"),name,preset,3840,2160,rate);
    return claimed==complete ? (claimed?MoviePresent:MovieAbsent) : MovieUnknown;
}
static bool mvRoleExcludesUHD30(const char *key,MovieValue row,MovieValue unused)
{
    if (!mvCheckSDRRole(key,row,unused)) return false;
    MovieValue modes=mvGet(row,"formats");
    for (int k=0;k<mvArrayCount(modes);++k) if (mvString(mvAt(modes,k),"2160p30")) return false;
    return true;
}
static bool mvSideExcludesUHD30(MovieValue devices,bool front)
{
    unsigned seen=0,needed=front?64u:63u;
    for (int i=0;i<mvArrayCount(devices);++i) {
        MovieValue dev=mvAt(devices,i);
        unsigned index=movieDeviceIndex(mvGet(dev,"uniqueName"));
        if (index>=7 || !(needed&(1u<<index))) continue;
        if (seen&(1u<<index)) return false;
        seen|=1u<<index;
        MovieValue m=mvGet(dev,"MultiStream");
        if (!mvEveryRow(mvGet(dev,"iDroidVideoModesByRole"),mvRoleExcludesUHD30,NULL) ||
            mvGet(mvGet(m,"AVCaptureDeviceFormats"),"2160p30") ||
            mvGet(mvGet(m,"FigCaptureStreamFormats"),"2160p30") ||
            mvGet(mvGet(m,"AVCaptureSessionPresets"),"AVCaptureSessionPreset2160p30")) return false;
    }
    return seen==needed;
}
static int readMovieSDRUHDMaxFPS(MovieValue profile,unsigned index)
{
    if (index!=0 && index!=3 && index!=4 && index!=5 && index!=6) return 0;
    MovieValue devices=mvGet(profile,"AVCaptureDevices"),device=NULL,base=NULL;
    int count=mvArrayCount(devices);
    if (count<1 || count>8) return 0;
    for (int i=0;i<count;++i) {
        MovieValue dev=mvAt(devices,i);
        unsigned idx=movieDeviceIndex(mvGet(dev,"uniqueName"));
        if (idx==index) device=dev;
        if (idx==(index==6?6u:0u)) base=dev;
    }
    if (!base || !device) return 0;
    for (unsigned j=0;j<2;++j) {
        int rate=j?24:30;
        const char *roleKey=index==6?"2":"1";
        // Wide is the physical base route for group UHD. For a virtual camera
        // require the same tuple on both, not merely a higher FPS on Wide.
        enum MovieEvidence d=mvNativeSDRTuple(device,roleKey,rate), b=mvNativeSDRTuple(base,roleKey,rate);
        if (d==MovieUnknown || b==MovieUnknown || (d==MoviePresent && b!=MoviePresent)) return 0;
        if (d==MoviePresent) {
            // back4kMaxFPS/front4kMaxFPS are aggregate properties. A 24-only
            // Wide must not hide a positive or ambiguous UHD30 sibling route.
            return rate==30 || mvSideExcludesUHD30(devices,index==6) ? rate : 0;
        }
    }
    return 0;
}
