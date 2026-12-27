// SPDX-License-Identifier: MIT
#include <assert.h>
#include <stdbool.h>
#include <stdatomic.h>
#include <stdio.h>
#include <string.h>

#define NO false
typedef bool BOOL;
typedef void *id;
typedef const char *SEL;
typedef BOOL (*IMP)(id, SEL);
typedef struct Getter { SEL sel; const char *ret, *receiver, *cmd; unsigned args; IMP imp; } *Method;
typedef struct Owner { const char *name, *image; Method getter; struct Owner *parent; } *Class;
static const char framework[] = "/System/Library/PrivateFrameworks/CameraUI.framework/CameraUI";
static BOOL stock(id obj, SEL name) { (void)obj; (void)name; return true; }
static BOOL foreign(id obj, SEL name) { (void)obj; (void)name; return true; }
static const char *palImplementationImage(IMP i) { return i == stock ? framework : NULL; }
static struct Owner caps = {.name="CAMCaptureCapabilities", .image=framework};
static struct Owner prefs = {.name="CAMUserPreferences", .image=framework};
static Class objc_lookUpClass(const char *n) { return !strcmp(n, caps.name) ? &caps : !strcmp(n, prefs.name) ? &prefs : NULL; }
static const char *class_getImageName(Class c) { return c->image; }
static SEL sel_registerName(const char *n) { return n; }
static Class class_getSuperclass(Class c) { return c->parent; }
static Method class_getInstanceMethod(Class c, SEL s) {
    if (!c) return NULL;
    if (c->getter && !strcmp(c->getter->sel, s)) return c->getter;
    return class_getInstanceMethod(c->parent, s);
}
static unsigned method_getNumberOfArguments(Method m) { return m->args; }
static void method_getReturnType(Method m, char *p, size_t l) { snprintf(p, l, "%s", m->ret); }
static void method_getArgumentType(Method m, unsigned n, char *p, size_t l) { snprintf(p, l, "%s", n ? m->cmd : m->receiver); }
static IMP method_getImplementation(Method m) { return m->imp; }
static int writes;
static void method_setImplementation(Method m, IMP imp) {
    m->imp = imp; ++writes;
    // Concurrent getter during installation must see original semantics until both hooks are ready.
    assert(caps.getter->imp(NULL, caps.getter->sel));
    assert(prefs.getter->imp(NULL, prefs.getter->sel));
}
static int receipts[2];
static void logMoviePALQuery(unsigned slot) { receipts[slot]++; }
#include "pal_picker.inc"

static void untouched(void) {
    assert(!installMoviePALGetters(true));
    assert(!writes);
}

int main(void) {
    struct Getter cap = {"isPALVideoSupported", "B", "@", ":", 2, stock};
    struct Getter pref = {"isPALVideoEnabled", "B", "@", ":", 2, stock};
    caps.getter = &cap;
    untouched(); // One recognized selector alone is not enough.
    prefs.getter = &pref;
    assert(!installMoviePALGetters(false) && !writes);
    prefs.image = "/tmp/NotCameraUI.framework/CameraUI";
    untouched();
    prefs.image = framework;
    pref.imp = foreign;
    untouched();
    pref.imp = stock;
    pref.ret = "c";
    untouched();
    pref.ret = "B";
    pref.args = 3;
    untouched();
    pref.args = 2;
    pref.receiver = "#";
    untouched();
    pref.receiver = "@";
    pref.cmd = "@";
    untouched();
    pref.cmd = ":";
    struct Owner base = {.getter = &pref};
    prefs.getter = NULL;
    prefs.parent = &base;
    untouched(); // inherited (would mutate all subclasses)
    prefs.getter = &pref;
    prefs.parent = NULL;
    cap.ret = "q";
    untouched(); // check BOTH method types, not just the preference getter
    cap.ret = "B";
    assert(installMoviePALGetters(true));
    assert(receipts[0] == 0 && receipts[1] == 0); // installation is not consumption
    for (unsigned i = 0; i < 8; ++i)
        assert(!cap.imp(NULL, cap.sel) && !pref.imp(NULL, pref.sel) && writes == 2);
    assert(receipts[0] == 1 && receipts[1] == 1);
    assert(!installMoviePALGetters(true) && writes == 2); // later image callback
    return 0;
}
