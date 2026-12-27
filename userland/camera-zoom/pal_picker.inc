// SPDX-License-Identifier: MIT
// Included by the Camera.app adapter and its host mock of the ObjC runtime.
// Both are instance BOOL getters in CameraUI on iOS 27.3. Do not hook the
// related class method isPALVideoConfiguration: (a classifier, not a switch).
typedef BOOL (*MoviePALGetter)(id, SEL);
static _Atomic(MoviePALGetter) moviePALOriginal[2];
static atomic_bool moviePALActive;
static atomic_bool moviePALRead[2];

static void noteMoviePALQuery(unsigned slot)
{
    if (!atomic_load_explicit(&moviePALRead[slot], memory_order_relaxed) &&
        !atomic_exchange_explicit(&moviePALRead[slot], true, memory_order_relaxed))
        logMoviePALQuery(slot);
}

static BOOL moviePALSupported(id receiver, SEL selector)
{
    if (atomic_load_explicit(&moviePALActive, memory_order_acquire)) {
        noteMoviePALQuery(0);
        return NO;
    }
    return atomic_load_explicit(&moviePALOriginal[0], memory_order_acquire)(receiver, selector);
}

static BOOL moviePALEnabled(id receiver, SEL selector)
{
    if (atomic_load_explicit(&moviePALActive, memory_order_acquire)) {
        noteMoviePALQuery(1);
        return NO;
    }
    return atomic_load_explicit(&moviePALOriginal[1], memory_order_acquire)(receiver, selector);
}

static bool palCameraUIImage(const char *image)
{
    static const char path[] = "/CameraUI.framework/CameraUI";
    size_t len = image ? strlen(image) : 0;
    return len >= sizeof(path)-1 && strcmp(image + len - (sizeof(path)-1), path) == 0;
}

static Method moviePALGetter(const char *className, const char *name)
{
    Class cls = objc_lookUpClass(className);
    if (!cls || !palCameraUIImage(class_getImageName(cls))) return NULL;
    SEL selector = sel_registerName(name);
    Method m = class_getInstanceMethod(cls, selector);
    Class parent = class_getSuperclass(cls);
    if (!m || (parent && m == class_getInstanceMethod(parent, selector)) ||
        method_getNumberOfArguments(m) != 2 || !palCameraUIImage(palImplementationImage(method_getImplementation(m))))
        return NULL;
    char ret[16] = {0}, receiver[16] = {0}, cmd[16] = {0};
    method_getReturnType(m, ret, sizeof(ret));
    method_getArgumentType(m, 0, receiver, sizeof(receiver));
    method_getArgumentType(m, 1, cmd, sizeof(cmd));
    // B, not a byte-shaped C integer nor id. No offsets or full type-string equality.
    return !strcmp(ret, "B") && !strcmp(receiver, "@") && !strcmp(cmd, ":") ? m : NULL;
}

// Caller holds installLock. If either method/owner/ABI is not present, change
// neither. During the short interval between the two replacements, the first
// one still calls its original. Never write user defaults or call a setter.
static bool installMoviePALGetters(bool optOut)
{
    if (!optOut || atomic_load_explicit(&moviePALActive, memory_order_acquire)) return false;
    Method capabilities = moviePALGetter("CAMCaptureCapabilities", "isPALVideoSupported");
    Method preferences = moviePALGetter("CAMUserPreferences", "isPALVideoEnabled");
    if (!capabilities || !preferences) return false;
    atomic_store_explicit(&moviePALOriginal[0], (MoviePALGetter)method_getImplementation(capabilities), memory_order_release);
    atomic_store_explicit(&moviePALOriginal[1], (MoviePALGetter)method_getImplementation(preferences), memory_order_release);
    method_setImplementation(capabilities, (IMP)moviePALSupported);
    method_setImplementation(preferences, (IMP)moviePALEnabled);
    atomic_store_explicit(&moviePALActive, true, memory_order_release);
    return true;
}
