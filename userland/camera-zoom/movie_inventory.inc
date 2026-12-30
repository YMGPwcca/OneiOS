// SPDX-License-Identifier: MIT
// The includer provides a small read-only plist interface: MovieValue, mvGet,
// mvMapCount/mvArrayCount (-1 for wrong type), mvAt, mvString, mvInt, mvBool.
// No CameraUI enum or capability is inferred from a still's dimensions or an
// inactive constituent's graph-only stream format.
static unsigned movieDeviceIndex(MovieValue name)
{
    static const char *const names[] = {"Back Camera", "Back Ultra Wide Camera",
        "Back Telephoto Camera", "Back Dual Camera", "Back Dual Wide Camera",
        "Back Triple Camera", "Front Camera"};
    for (unsigned i = 0; i < 7; ++i) if (mvString(name, names[i])) return i;
    return 7;
}

static bool mvOrdinaryInventory(MovieValue modes)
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
static bool mvExactPrivateBacking(MovieValue fmts,MovieValue streams,MovieValue presets,
                                const char *mode,const char *preset,int w,int h,int rate)
{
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
                    MovieValue row=mvGet(table,roleKeys[role]), list=mvGet(row,"formats");bool found=false;
                    if(!mvString(mvGet(row,"inventoryState"),"enumerated") || !mvOrdinaryInventory(list))return 0;
                    for(int n=0;n<mvArrayCount(list);++n)found|=mvString(mvAt(list,n),names[j]);
                    native &= found;
                }
                int marks=mvPrivateStandbyMarks(dev,modes,names[j]);
                if(marks!=!native)return 0;
                if(native ? !mvExactMovieRow(fmts,streams,presets,names[j],presetNames[j],w,h,rate) :
                    !mvExactPrivateBacking(fmts,streams,presets,names[j],presetNames[j],w,h,rate))return 0;
            }
        }else if(local)return false;
    }
    return seen==39?modes:0; // Wide, Ultra, Tele and Triple only
}
static inline bool readPrivateTripleUHD60(MovieValue profile) { return (readPrivateGraphModes(profile)&8)!=0; }
