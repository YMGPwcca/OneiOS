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

static bool mvExactMovieRow(MovieValue fmts,MovieValue streams,MovieValue presets,
                            const char *mode,const char *preset,int w,int h,int rate)
{
    MovieValue f=mvGet(fmts,mode), s=mvGet(streams,mode), p=mvGet(presets,preset);
    return mvString(mvGet(f,"CaptureStreamFormat"),mode) &&
        mvInt(mvGet(f,"Width"),w) && mvInt(mvGet(f,"Height"),h) &&
        mvInt(mvGet(f,"MinFrameRate"),rate) && mvInt(mvGet(f,"MaxFrameRate"),rate) &&
        mvInt(mvGet(f,"MaxFrameRateOverride"),rate) &&
        mvInt(mvGet(s,"SensorWidth"),w) && mvInt(mvGet(s,"SensorHeight"),h) &&
        mvInt(mvGet(s,"MaxFrameRate"),rate) && mvString(mvGet(p,"DeviceFormat"),mode) &&
        mvInt(mvGet(p,"MinFrameRate"),rate) && mvInt(mvGet(p,"MaxFrameRate"),rate);
}

static bool mvCoherentUHDAlternate(MovieValue dev, MovieValue fmts, MovieValue streams, MovieValue presets,
                                   const char *mode, const char *preset, int rate) {
    MovieValue standby = mvGet(dev,"iDroidStandbyVideoModes");
    int count = standby ? mvArrayCount(standby) : 0;
    if (count < 0 || count > 3) return false;
    unsigned marks=0;
    for (int i=0;i<count;++i) {
        MovieValue value=mvAt(standby,i);
        if (!mvString(value,"2160p24") && !mvString(value,"2160p30") && !mvString(value,"2160p60")) return false;
        marks += mvString(value,mode);
    }
    MovieValue stream=mvGet(streams,mode);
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
    if (!mvBool(mvGet(profile, "iDroidMoviePALSupported"), false)) return sides;
    MovieValue devices = mvGet(profile, "AVCaptureDevices");
    int count = mvArrayCount(devices);
    if (count < 1 || count > 8) return sides;
    unsigned seen = 0, bad = 0, usable = 0, declared = 0, rolePositive = 0, roleNegative = 0;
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
            !mvCoherentUHDAlternate(device,fmts,streams,presets,"2160p24","AVCaptureSessionPreset2160p24",24) ||
            !mvCoherentUHDAlternate(device,fmts,streams,presets,"2160p30","AVCaptureSessionPreset2160p30",30) ||
            !mvCoherentUHDAlternate(device,fmts,streams,presets,"2160p60","AVCaptureSessionPreset2160p60",60))
            valid = false;
        const char *mode = "2160p60";
        MovieValue f = mvGet(fmts,mode), s = mvGet(streams,mode);
        MovieValue p = mvGet(presets,"AVCaptureSessionPreset2160p60");
        if (f || p) {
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
