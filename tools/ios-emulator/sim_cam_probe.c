#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>

extern void *dlopen(const char *path, int mode);
typedef void *id;
typedef void *Class;
typedef void *SEL;
extern Class objc_getClass(const char *name);
extern SEL sel_registerName(const char *str);
extern void objc_msgSend(void);
extern void *objc_autoreleasePoolPush(void);
extern void objc_autoreleasePoolPop(void *pool);

typedef long NSInteger;

static id msg0(id o, const char *s) {
    return ((id (*)(id, SEL))objc_msgSend)(o, sel_registerName(s));
}
static id msg1_id(id o, const char *s, id a) {
    return ((id (*)(id, SEL, id))objc_msgSend)(o, sel_registerName(s), a);
}
static bool msg1_bool_i(id o, const char *s, NSInteger a) {
    return ((bool (*)(id, SEL, NSInteger))objc_msgSend)(o, sel_registerName(s), a);
}
static bool msg0_bool(id o, const char *s) {
    return ((bool (*)(id, SEL))objc_msgSend)(o, sel_registerName(s));
}
static float msg0_flt(id o, const char *s) {
    return ((float (*)(id, SEL))objc_msgSend)(o, sel_registerName(s));
}
static double msg0_dbl(id o, const char *s) {
    return ((double (*)(id, SEL))objc_msgSend)(o, sel_registerName(s));
}
static NSInteger msg0_int(id o, const char *s) {
    return ((NSInteger (*)(id, SEL))objc_msgSend)(o, sel_registerName(s));
}

static id nsstr(const char *s) {
    Class NSString = objc_getClass("NSString");
    return ((id (*)(id, SEL, const char *))objc_msgSend)((id)NSString, sel_registerName("stringWithUTF8String:"), s);
}

static const char *cstr(id nss) {
    if (!nss) return "(null)";
    return ((const char *(*)(id, SEL))objc_msgSend)(nss, sel_registerName("UTF8String"));
}

extern char *getenv(const char *name);
int main(void) {
    void *pool = objc_autoreleasePoolPush();
    dlopen("/System/Library/PrivateFrameworks/CMCapture.framework/CMCapture", 2);
    void *avf = dlopen("/System/Library/Frameworks/AVFoundation.framework/AVFoundation", 2 /* RTLD_NOW */);
    const char *camdylib = getenv("X86SIM_CAMERA_DYLIB");
    void *simcam = camdylib ? dlopen(camdylib, 2) : NULL;
    printf("camdylib=%s -> %p\n", camdylib ? camdylib : "(null)", simcam);
    Class AVCaptureDevice = objc_getClass("AVCaptureDevice");
    Class AVCaptureDeviceDiscoverySession = objc_getClass("AVCaptureDeviceDiscoverySession");
    Class NSArray = objc_getClass("NSArray");
    printf("avf=%p AVCaptureDevice=%p Discovery=%p\n", avf, (void *)AVCaptureDevice, (void *)AVCaptureDeviceDiscoverySession);

    id builtInWide = nsstr("AVCaptureDeviceTypeBuiltInWideAngleCamera");
    id videoMedia = nsstr("vide");
    id types = msg1_id((id)NSArray, "arrayWithObject:", builtInWide);
    id sess = ((id (*)(id, SEL, id, id, NSInteger))objc_msgSend)(
        (id)AVCaptureDeviceDiscoverySession,
        sel_registerName("discoverySessionWithDeviceTypes:mediaType:position:"),
        types, videoMedia, 0 /* unspecified */
    );
    id devs = msg0(sess, "devices");
    unsigned long count = ((unsigned long (*)(id, SEL))objc_msgSend)(devs, sel_registerName("count"));
    printf("devices count=%lu\n", count);

    for (unsigned long i = 0; i < count; i++) {
        id d = ((id (*)(id, SEL, unsigned long))objc_msgSend)(devs, sel_registerName("objectAtIndex:"), i);
        printf("\n--- Device %lu: %s (uid=%s, pos=%ld, class=%s) ---\n",
            i, cstr(msg0(d, "localizedName")), cstr(msg0(d, "uniqueID")), msg0_int(d, "position"),
            cstr(msg0((id)((id (*)(id, SEL))objc_msgSend)(d, sel_registerName("class")), "description")));
        printf("hasFlash=%d hasTorch=%d\n", msg0_bool(d, "hasFlash"), msg0_bool(d, "hasTorch"));
        printf("flashMode=%ld: sup(0=%d, 1=%d, 2=%d)\n",
            msg0_int(d, "flashMode"),
            msg1_bool_i(d, "isFlashModeSupported:", 0),
            msg1_bool_i(d, "isFlashModeSupported:", 1),
            msg1_bool_i(d, "isFlashModeSupported:", 2));
        printf("torchMode=%ld: sup(0=%d, 1=%d, 2=%d)\n",
            msg0_int(d, "torchMode"),
            msg1_bool_i(d, "isTorchModeSupported:", 0),
            msg1_bool_i(d, "isTorchModeSupported:", 1),
            msg1_bool_i(d, "isTorchModeSupported:", 2));
        printf("exposureMode=%ld: sup(0=%d, 1=%d, 2=%d, 3=%d)\n",
            msg0_int(d, "exposureMode"),
            msg1_bool_i(d, "isExposureModeSupported:", 0),
            msg1_bool_i(d, "isExposureModeSupported:", 1),
            msg1_bool_i(d, "isExposureModeSupported:", 2),
            msg1_bool_i(d, "isExposureModeSupported:", 3));
        printf("focusMode=%ld: sup(0=%d, 1=%d, 2=%d)\n",
            msg0_int(d, "focusMode"),
            msg1_bool_i(d, "isFocusModeSupported:", 0),
            msg1_bool_i(d, "isFocusModeSupported:", 1),
            msg1_bool_i(d, "isFocusModeSupported:", 2));
        printf("exposurePointSupported=%d focusPointSupported=%d\n",
            msg0_bool(d, "isExposurePointOfInterestSupported"),
            msg0_bool(d, "isFocusPointOfInterestSupported"));
        printf("ev min=%.2f max=%.2f current=%.2f\n",
            msg0_flt(d, "minExposureTargetBias"),
            msg0_flt(d, "maxExposureTargetBias"),
            msg0_flt(d, "exposureTargetBias"));
        printf("zoom min=%.2f max=%.2f\n",
            msg0_dbl(d, "minAvailableVideoZoomFactor"),
            msg0_dbl(d, "maxAvailableVideoZoomFactor"));
        if (getenv("RUN_SETTERS")) {
            id err = NULL;
            bool locked = ((bool (*)(id, SEL, id *))objc_msgSend)(d, sel_registerName("lockForConfiguration:"), &err);
            printf("lockForConfiguration=%d err=%p\n", locked, err);
            if (locked) {
                ((void (*)(id, SEL, NSInteger))objc_msgSend)(d, sel_registerName("setExposureMode:"), 2);
                ((void (*)(id, SEL, NSInteger))objc_msgSend)(d, sel_registerName("setFocusMode:"), 2);
                ((void (*)(id, SEL, NSInteger))objc_msgSend)(d, sel_registerName("setFlashMode:"), 0);
                typedef struct { double x, y; } CGPoint;
                CGPoint pt = { 0.5, 0.42 };
                ((void (*)(id, SEL, CGPoint))objc_msgSend)(d, sel_registerName("setExposurePointOfInterest:"), pt);
                ((void (*)(id, SEL, CGPoint))objc_msgSend)(d, sel_registerName("setFocusPointOfInterest:"), pt);
                printf("survived mode/point setters! testing setExposureTargetBias...\n");
                ((void (*)(id, SEL, float, id))objc_msgSend)(d, sel_registerName("setExposureTargetBias:completionHandler:"), -0.25f, NULL);
                printf("survived setExposureTargetBias! bias=%.2f\n", msg0_flt(d, "exposureTargetBias"));
                ((void (*)(id, SEL))objc_msgSend)(d, sel_registerName("unlockForConfiguration"));
            }
        }
    }
    objc_autoreleasePoolPop(pool);
    return 0;
}
