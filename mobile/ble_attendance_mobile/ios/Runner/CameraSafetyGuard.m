#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <Foundation/Foundation.h>
#import <objc/runtime.h>

/// Guards AVCaptureDevice configuration setters against unsupported modes on
/// iOS simulators (e.g. virtual cameras whose FigCaptureSource lacks AE/AF
/// capability flags) and restricted hardware cameras.
///
/// camera_avfoundation invokes setters such as -[AVCaptureDevice setExposureMode:]
/// without catching Objective-C NSInvalidArgumentException, which terminates the
/// process before Dart error handling runs. Installing these checks at +load
/// turns unsupported mode/point calls into safe no-ops and clamps out-of-range
/// bias or zoom values.
@interface BLECameraSafetyGuard : NSObject
@end

typedef void (*SetExposureModeIMP)(id, SEL, AVCaptureExposureMode);
typedef void (*SetFocusModeIMP)(id, SEL, AVCaptureFocusMode);
typedef void (*SetFlashModeIMP)(id, SEL, AVCaptureFlashMode);
typedef void (*SetTorchModeIMP)(id, SEL, AVCaptureTorchMode);
typedef BOOL (*SetTorchLevelIMP)(id, SEL, float, NSError *__autoreleasing *);
typedef void (*SetPointIMP)(id, SEL, CGPoint);
typedef void (*SetExposureBiasIMP)(id, SEL, float, void (^)(CMTime));
typedef void (*SetVideoZoomIMP)(id, SEL, CGFloat);
typedef void (*SetAutoFocusRangeIMP)(id, SEL, AVCaptureAutoFocusRangeRestriction);
typedef void (*SetBoolIMP)(id, SEL, BOOL);

typedef struct {
  SetExposureModeIMP setExposureMode;
  SetFocusModeIMP setFocusMode;
  SetFlashModeIMP setFlashMode;
  SetTorchModeIMP setTorchMode;
  SetTorchLevelIMP setTorchModeOnWithLevel;
  SetPointIMP setExposurePointOfInterest;
  SetPointIMP setFocusPointOfInterest;
  SetExposureBiasIMP setExposureTargetBias;
  SetVideoZoomIMP setVideoZoomFactor;
  SetAutoFocusRangeIMP setAutoFocusRangeRestriction;
  SetBoolIMP setSmoothAutoFocusEnabled;
  SetBoolIMP setAutomaticallyAdjustsVideoHDREnabled;
} BLECameraOrigImps;

static BLECameraOrigImps gBaseImps;
static BLECameraOrigImps gFigImps;

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

#define DEFINE_GUARD_SET(PREFIX, IMPS)                                                      \
  static void PREFIX##_setExposureMode(AVCaptureDevice *self, SEL _cmd,                     \
                                       AVCaptureExposureMode mode) {                        \
    if ([self isExposureModeSupported:mode] && IMPS.setExposureMode) {                      \
      IMPS.setExposureMode(self, _cmd, mode);                                               \
    }                                                                                       \
  }                                                                                         \
  static void PREFIX##_setFocusMode(AVCaptureDevice *self, SEL _cmd,                        \
                                    AVCaptureFocusMode mode) {                              \
    if ([self isFocusModeSupported:mode] && IMPS.setFocusMode) {                            \
      IMPS.setFocusMode(self, _cmd, mode);                                                  \
    }                                                                                       \
  }                                                                                         \
  static void PREFIX##_setFlashMode(AVCaptureDevice *self, SEL _cmd,                        \
                                    AVCaptureFlashMode mode) {                              \
    if ([self hasFlash] && [self isFlashModeSupported:mode] && IMPS.setFlashMode) {         \
      IMPS.setFlashMode(self, _cmd, mode);                                                  \
    }                                                                                       \
  }                                                                                         \
  static void PREFIX##_setTorchMode(AVCaptureDevice *self, SEL _cmd,                        \
                                    AVCaptureTorchMode mode) {                              \
    if ([self hasTorch] && [self isTorchModeSupported:mode] && IMPS.setTorchMode) {         \
      IMPS.setTorchMode(self, _cmd, mode);                                                  \
    }                                                                                       \
  }                                                                                         \
  static BOOL PREFIX##_setTorchLevel(AVCaptureDevice *self, SEL _cmd, float level,          \
                                     NSError *__autoreleasing *outError) {                  \
    if ([self hasTorch] && [self isTorchModeSupported:AVCaptureTorchModeOn] &&              \
        IMPS.setTorchModeOnWithLevel) {                                                     \
      return IMPS.setTorchModeOnWithLevel(self, _cmd, level, outError);                     \
    }                                                                                       \
    if (outError) {                                                                         \
      *outError = [NSError errorWithDomain:AVFoundationErrorDomain                          \
                                      code:AVErrorUnknown                                  \
                                  userInfo:@{                                               \
                                    NSLocalizedDescriptionKey : @"Torch is not supported."  \
                                  }];                                                       \
    }                                                                                       \
    return NO;                                                                              \
  }                                                                                         \
  static void PREFIX##_setExposurePoint(AVCaptureDevice *self, SEL _cmd, CGPoint point) {   \
    if ([self isExposurePointOfInterestSupported] && IMPS.setExposurePointOfInterest) {     \
      IMPS.setExposurePointOfInterest(self, _cmd, point);                                   \
    }                                                                                       \
  }                                                                                         \
  static void PREFIX##_setFocusPoint(AVCaptureDevice *self, SEL _cmd, CGPoint point) {      \
    if ([self isFocusPointOfInterestSupported] && IMPS.setFocusPointOfInterest) {           \
      IMPS.setFocusPointOfInterest(self, _cmd, point);                                      \
    }                                                                                       \
  }                                                                                         \
  static void PREFIX##_setExposureBias(AVCaptureDevice *self, SEL _cmd, float bias,         \
                                       void (^handler)(CMTime syncTime)) {                  \
    float minBias = [self minExposureTargetBias];                                           \
    float maxBias = [self maxExposureTargetBias];                                           \
    if (maxBias <= minBias || !IMPS.setExposureTargetBias) {                                \
      if (handler) {                                                                        \
        handler(kCMTimeInvalid);                                                            \
      }                                                                                     \
      return;                                                                               \
    }                                                                                       \
    float clamped = bias < minBias ? minBias : (bias > maxBias ? maxBias : bias);           \
    @try {                                                                                  \
      IMPS.setExposureTargetBias(self, _cmd, clamped, handler);                             \
    } @catch (NSException *__unused exception) {                                            \
      if (handler) {                                                                        \
        handler(kCMTimeInvalid);                                                            \
      }                                                                                     \
    }                                                                                       \
  }                                                                                         \
  static void PREFIX##_setVideoZoom(AVCaptureDevice *self, SEL _cmd, CGFloat factor) {      \
    CGFloat minZoom = [self minAvailableVideoZoomFactor];                                   \
    CGFloat maxZoom = [self maxAvailableVideoZoomFactor];                                   \
    if (maxZoom < minZoom || minZoom <= 0.0 || !IMPS.setVideoZoomFactor) {                  \
      return;                                                                               \
    }                                                                                       \
    CGFloat clamped = factor < minZoom ? minZoom : (factor > maxZoom ? maxZoom : factor);   \
    IMPS.setVideoZoomFactor(self, _cmd, clamped);                                           \
  }                                                                                         \
  static void PREFIX##_setAutoFocusRange(AVCaptureDevice *self, SEL _cmd,                   \
                                         AVCaptureAutoFocusRangeRestriction restriction) {  \
    if ([self isAutoFocusRangeRestrictionSupported] && IMPS.setAutoFocusRangeRestriction) { \
      IMPS.setAutoFocusRangeRestriction(self, _cmd, restriction);                           \
    }                                                                                       \
  }                                                                                         \
  static void PREFIX##_setSmoothAutoFocus(AVCaptureDevice *self, SEL _cmd, BOOL enabled) {  \
    if ([self isSmoothAutoFocusSupported] && IMPS.setSmoothAutoFocusEnabled) {              \
      IMPS.setSmoothAutoFocusEnabled(self, _cmd, enabled);                                  \
    }                                                                                       \
  }                                                                                         \
  static void PREFIX##_setAutoHDR(AVCaptureDevice *self, SEL _cmd, BOOL enabled) {          \
    if (!IMPS.setAutomaticallyAdjustsVideoHDREnabled) {                                     \
      return;                                                                               \
    }                                                                                       \
    if (enabled && ![self.activeFormat isVideoHDRSupported]) {                              \
      return;                                                                               \
    }                                                                                       \
    @try {                                                                                  \
      IMPS.setAutomaticallyAdjustsVideoHDREnabled(self, _cmd, enabled);                     \
    } @catch (NSException *__unused exception) {                                            \
    }                                                                                       \
  }

DEFINE_GUARD_SET(base, gBaseImps)
DEFINE_GUARD_SET(fig, gFigImps)

#undef DEFINE_GUARD_SET

static void hookOwnMethod(Class cls, SEL selector, IMP replacement, void **outOriginal) {
  if (!cls || !selector || !replacement || !outOriginal) {
    return;
  }
  Method method = class_getInstanceMethod(cls, selector);
  if (!method) {
    return;
  }
  Class superCls = class_getSuperclass(cls);
  if (superCls && class_getInstanceMethod(superCls, selector) == method) {
    return;
  }
  IMP previous = method_setImplementation(method, replacement);
  if (!*outOriginal) {
    *outOriginal = (void *)previous;
  }
}

static void installGuardsOnClass(Class cls, BLECameraOrigImps *imps, BOOL isFig) {
  if (!cls || !imps) {
    return;
  }
  hookOwnMethod(cls, @selector(setExposureMode:),
                (IMP)(isFig ? fig_setExposureMode : base_setExposureMode),
                (void **)&imps->setExposureMode);
  hookOwnMethod(cls, @selector(setFocusMode:),
                (IMP)(isFig ? fig_setFocusMode : base_setFocusMode),
                (void **)&imps->setFocusMode);
  hookOwnMethod(cls, @selector(setFlashMode:),
                (IMP)(isFig ? fig_setFlashMode : base_setFlashMode),
                (void **)&imps->setFlashMode);
  hookOwnMethod(cls, @selector(setTorchMode:),
                (IMP)(isFig ? fig_setTorchMode : base_setTorchMode),
                (void **)&imps->setTorchMode);
  hookOwnMethod(cls, @selector(setTorchModeOnWithLevel:error:),
                (IMP)(isFig ? fig_setTorchLevel : base_setTorchLevel),
                (void **)&imps->setTorchModeOnWithLevel);
  hookOwnMethod(cls, @selector(setExposurePointOfInterest:),
                (IMP)(isFig ? fig_setExposurePoint : base_setExposurePoint),
                (void **)&imps->setExposurePointOfInterest);
  hookOwnMethod(cls, @selector(setFocusPointOfInterest:),
                (IMP)(isFig ? fig_setFocusPoint : base_setFocusPoint),
                (void **)&imps->setFocusPointOfInterest);
  hookOwnMethod(cls, @selector(setExposureTargetBias:completionHandler:),
                (IMP)(isFig ? fig_setExposureBias : base_setExposureBias),
                (void **)&imps->setExposureTargetBias);
  hookOwnMethod(cls, @selector(setVideoZoomFactor:),
                (IMP)(isFig ? fig_setVideoZoom : base_setVideoZoom),
                (void **)&imps->setVideoZoomFactor);
  hookOwnMethod(cls, @selector(setAutoFocusRangeRestriction:),
                (IMP)(isFig ? fig_setAutoFocusRange : base_setAutoFocusRange),
                (void **)&imps->setAutoFocusRangeRestriction);
  hookOwnMethod(cls, @selector(setSmoothAutoFocusEnabled:),
                (IMP)(isFig ? fig_setSmoothAutoFocus : base_setSmoothAutoFocus),
                (void **)&imps->setSmoothAutoFocusEnabled);
  hookOwnMethod(cls, @selector(setAutomaticallyAdjustsVideoHDREnabled:),
                (IMP)(isFig ? fig_setAutoHDR : base_setAutoHDR),
                (void **)&imps->setAutomaticallyAdjustsVideoHDREnabled);
}

#pragma clang diagnostic pop

@implementation BLECameraSafetyGuard

+ (void)load {
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    Class baseCls = [AVCaptureDevice class];
    Class figCls = NSClassFromString(@"AVCaptureFigVideoDevice");
    installGuardsOnClass(baseCls, &gBaseImps, NO);
    if (figCls && figCls != baseCls) {
      installGuardsOnClass(figCls, &gFigImps, YES);
    }
  });
}

@end
