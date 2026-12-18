#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>

extern void *dlopen(const char *path, int mode);
typedef void *id;
typedef void *Class;
typedef void *SEL;
typedef void *Method;
typedef void *IMP;
typedef long NSInteger;
typedef struct { double x; double y; } CGPoint;

extern Class objc_getClass(const char *name);
extern Class class_getSuperclass(Class cls);
extern Method class_getInstanceMethod(Class cls, SEL name);
extern SEL sel_registerName(const char *str);
extern IMP method_getImplementation(Method m);
extern IMP method_setImplementation(Method m, IMP imp);
extern void objc_msgSend(void);

static bool call_bool0(id self, const char *selname) {
    SEL s = sel_registerName(selname);
    if (!((bool (*)(id, SEL, SEL))objc_msgSend)(self, sel_registerName("respondsToSelector:"), s))
        return false;
    return ((bool (*)(id, SEL))objc_msgSend)(self, s);
}

static bool call_bool_int(id self, const char *selname, NSInteger v) {
    SEL s = sel_registerName(selname);
    if (!((bool (*)(id, SEL, SEL))objc_msgSend)(self, sel_registerName("respondsToSelector:"), s))
        return false;
    return ((bool (*)(id, SEL, NSInteger))objc_msgSend)(self, s, v);
}

static float call_flt0(id self, const char *selname) {
    return ((float (*)(id, SEL))objc_msgSend)(self, sel_registerName(selname));
}

static double call_dbl0(id self, const char *selname) {
    return ((double (*)(id, SEL))objc_msgSend)(self, sel_registerName(selname));
}

// Original IMPs for AVCaptureFigVideoDevice
static void (*orig_setExposureMode)(id, SEL, NSInteger);
static void (*orig_setFocusMode)(id, SEL, NSInteger);
static void (*orig_setFlashMode)(id, SEL, NSInteger);
static void (*orig_setTorchMode)(id, SEL, NSInteger);
static bool (*orig_setTorchLevel)(id, SEL, float, id *);
static void (*orig_setExposurePoint)(id, SEL, CGPoint);
static void (*orig_setFocusPoint)(id, SEL, CGPoint);
static void (*orig_setExposureBias)(id, SEL, float, id);
static void (*orig_setVideoZoom)(id, SEL, double);
static void (*orig_setAutoFocusRange)(id, SEL, NSInteger);
static void (*orig_setSmoothAutoFocus)(id, SEL, bool);
static void (*orig_setAutoHDR)(id, SEL, bool);

static void safe_setExposureMode(id self, SEL _cmd, NSInteger mode) {
    if (call_bool_int(self, "isExposureModeSupported:", mode)) {
        if (orig_setExposureMode) orig_setExposureMode(self, _cmd, mode);
    }
}

static void safe_setFocusMode(id self, SEL _cmd, NSInteger mode) {
    if (call_bool_int(self, "isFocusModeSupported:", mode)) {
        if (orig_setFocusMode) orig_setFocusMode(self, _cmd, mode);
    }
}

static void safe_setFlashMode(id self, SEL _cmd, NSInteger mode) {
    if (call_bool0(self, "hasFlash") && call_bool_int(self, "isFlashModeSupported:", mode)) {
        if (orig_setFlashMode) orig_setFlashMode(self, _cmd, mode);
    }
}

static void safe_setTorchMode(id self, SEL _cmd, NSInteger mode) {
    if (call_bool0(self, "hasTorch") && call_bool_int(self, "isTorchModeSupported:", mode)) {
        if (orig_setTorchMode) orig_setTorchMode(self, _cmd, mode);
    }
}

static bool safe_setTorchLevel(id self, SEL _cmd, float level, id *err) {
    if (call_bool0(self, "hasTorch") && call_bool_int(self, "isTorchModeSupported:", 1)) {
        if (orig_setTorchLevel) return orig_setTorchLevel(self, _cmd, level, err);
    }
    return false;
}

static void safe_setExposurePoint(id self, SEL _cmd, CGPoint pt) {
    if (call_bool0(self, "isExposurePointOfInterestSupported")) {
        if (orig_setExposurePoint) orig_setExposurePoint(self, _cmd, pt);
    }
}

static void safe_setFocusPoint(id self, SEL _cmd, CGPoint pt) {
    if (call_bool0(self, "isFocusPointOfInterestSupported")) {
        if (orig_setFocusPoint) orig_setFocusPoint(self, _cmd, pt);
    }
}

static void safe_setExposureBias(id self, SEL _cmd, float bias, id handler) {
    float mn = call_flt0(self, "minExposureTargetBias");
    float mx = call_flt0(self, "maxExposureTargetBias");
    if (mx <= mn) {
        return;
    }
    if (bias < mn) bias = mn;
    if (bias > mx) bias = mx;
    if (orig_setExposureBias) orig_setExposureBias(self, _cmd, bias, handler);
}

static void safe_setVideoZoom(id self, SEL _cmd, double factor) {
    double mn = call_dbl0(self, "minAvailableVideoZoomFactor");
    double mx = call_dbl0(self, "maxAvailableVideoZoomFactor");
    if (mx < mn || mn <= 0.0) return;
    if (factor < mn) factor = mn;
    if (factor > mx) factor = mx;
    if (orig_setVideoZoom) orig_setVideoZoom(self, _cmd, factor);
}

static void safe_setAutoFocusRange(id self, SEL _cmd, NSInteger mode) {
    if (call_bool0(self, "isAutoFocusRangeRestrictionSupported")) {
        if (orig_setAutoFocusRange) orig_setAutoFocusRange(self, _cmd, mode);
    }
}

static void safe_setSmoothAutoFocus(id self, SEL _cmd, bool enabled) {
    if (call_bool0(self, "isSmoothAutoFocusSupported")) {
        if (orig_setSmoothAutoFocus) orig_setSmoothAutoFocus(self, _cmd, enabled);
    }
}

static void safe_setAutoHDR(id self, SEL _cmd, bool enabled) {
    id activeFmt = ((id (*)(id, SEL))objc_msgSend)(self, sel_registerName("activeFormat"));
    bool sup = activeFmt ? call_bool0(activeFmt, "isVideoHDRSupported") : false;
    if (sup && orig_setAutoHDR) orig_setAutoHDR(self, _cmd, enabled);
}

static void hook_method(Class cls, const char *selname, IMP replacement, void **out_orig) {
    if (!cls) return;
    SEL s = sel_registerName(selname);
    Method m = class_getInstanceMethod(cls, s);
    if (!m) return;
    IMP old = method_setImplementation(m, replacement);
    if (out_orig && !*out_orig) *out_orig = (void *)old;
}

__attribute__((constructor))
static void cam_safety_init(void) {
    dlopen("/System/Library/Frameworks/AVFoundation.framework/AVFoundation", 2);
    Class figCls = objc_getClass("AVCaptureFigVideoDevice");
    Class baseCls = objc_getClass("AVCaptureDevice");
    hook_method(figCls, "setExposureMode:", (IMP)safe_setExposureMode, (void **)&orig_setExposureMode);
    hook_method(figCls, "setFocusMode:", (IMP)safe_setFocusMode, (void **)&orig_setFocusMode);
    hook_method(figCls, "setFlashMode:", (IMP)safe_setFlashMode, (void **)&orig_setFlashMode);
    hook_method(figCls, "setTorchMode:", (IMP)safe_setTorchMode, (void **)&orig_setTorchMode);
    hook_method(figCls, "setTorchModeOnWithLevel:error:", (IMP)safe_setTorchLevel, (void **)&orig_setTorchLevel);
    hook_method(figCls, "setExposurePointOfInterest:", (IMP)safe_setExposurePoint, (void **)&orig_setExposurePoint);
    hook_method(figCls, "setFocusPointOfInterest:", (IMP)safe_setFocusPoint, (void **)&orig_setFocusPoint);
    hook_method(figCls, "setExposureTargetBias:completionHandler:", (IMP)safe_setExposureBias, (void **)&orig_setExposureBias);
    hook_method(figCls, "setVideoZoomFactor:", (IMP)safe_setVideoZoom, (void **)&orig_setVideoZoom);
    hook_method(figCls, "setAutoFocusRangeRestriction:", (IMP)safe_setAutoFocusRange, (void **)&orig_setAutoFocusRange);
    hook_method(figCls, "setSmoothAutoFocusEnabled:", (IMP)safe_setSmoothAutoFocus, (void **)&orig_setSmoothAutoFocus);
    hook_method(figCls, "setAutomaticallyAdjustsVideoHDREnabled:", (IMP)safe_setAutoHDR, (void **)&orig_setAutoHDR);
    if (baseCls && baseCls != figCls) {
        hook_method(baseCls, "setExposureMode:", (IMP)safe_setExposureMode, NULL);
        hook_method(baseCls, "setFocusMode:", (IMP)safe_setFocusMode, NULL);
        hook_method(baseCls, "setFlashMode:", (IMP)safe_setFlashMode, NULL);
        hook_method(baseCls, "setTorchMode:", (IMP)safe_setTorchMode, NULL);
        hook_method(baseCls, "setTorchModeOnWithLevel:error:", (IMP)safe_setTorchLevel, NULL);
        hook_method(baseCls, "setExposurePointOfInterest:", (IMP)safe_setExposurePoint, NULL);
        hook_method(baseCls, "setFocusPointOfInterest:", (IMP)safe_setFocusPoint, NULL);
        hook_method(baseCls, "setExposureTargetBias:completionHandler:", (IMP)safe_setExposureBias, NULL);
        hook_method(baseCls, "setVideoZoomFactor:", (IMP)safe_setVideoZoom, NULL);
        hook_method(baseCls, "setAutoFocusRangeRestriction:", (IMP)safe_setAutoFocusRange, NULL);
        hook_method(baseCls, "setSmoothAutoFocusEnabled:", (IMP)safe_setSmoothAutoFocus, NULL);
        hook_method(baseCls, "setAutomaticallyAdjustsVideoHDREnabled:", (IMP)safe_setAutoHDR, NULL);
    }
    fprintf(stderr, "cam_safety_shim: installed hooks on fig=%p base=%p\n", (void *)figCls, (void *)baseCls);
}
