import 'package:ble_attendance_mobile/ml/camera_lighting_tuner.dart';
import 'package:ble_attendance_mobile/ml/face_capture_overlay.dart';
import 'package:camera/camera.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakeCameraController extends CameraController {
  _FakeCameraController({
    CameraLensDirection lensDirection = CameraLensDirection.front,
    this.throwOnFlash = false,
    this.throwOnExposureMode = false,
    this.throwOnFocusMode = false,
    this.throwOnExposurePoint = false,
    this.throwOnFocusPoint = false,
    this.throwOnEvQuery = false,
    this.throwOnSetEv = false,
    this.minEv = -2.0,
    this.maxEv = 2.0,
    this.stepSize = 0.5,
  }) : super(
         CameraDescription(
           name: 'sim-front',
           lensDirection: lensDirection,
           sensorOrientation: 90,
         ),
         ResolutionPreset.medium,
         enableAudio: false,
       );

  final bool throwOnFlash;
  final bool throwOnExposureMode;
  final bool throwOnFocusMode;
  final bool throwOnExposurePoint;
  final bool throwOnFocusPoint;
  final bool throwOnEvQuery;
  final bool throwOnSetEv;
  final double minEv;
  final double maxEv;
  final double stepSize;

  final List<String> calls = <String>[];
  final List<ExposureMode> exposureModes = <ExposureMode>[];
  final List<double> setEvValues = <double>[];
  Offset? lastExposurePoint;
  Offset? lastFocusPoint;

  @override
  CameraValue get value => super.value.copyWith(
    isInitialized: true,
    previewSize: const Size(640, 480),
  );

  @override
  Future<void> setFlashMode(FlashMode mode) async {
    calls.add('setFlashMode:$mode');
    if (throwOnFlash) {
      throw PlatformException(code: 'FLASH_UNSUPPORTED');
    }
  }

  @override
  Future<void> setExposureMode(ExposureMode mode) async {
    calls.add('setExposureMode:$mode');
    exposureModes.add(mode);
    if (throwOnExposureMode) {
      throw PlatformException(code: 'EXPOSURE_MODE_UNSUPPORTED');
    }
  }

  @override
  Future<void> setFocusMode(FocusMode mode) async {
    calls.add('setFocusMode:$mode');
    if (throwOnFocusMode) {
      throw PlatformException(code: 'FOCUS_MODE_UNSUPPORTED');
    }
  }

  @override
  Future<void> setExposurePoint(Offset? point) async {
    calls.add('setExposurePoint:$point');
    lastExposurePoint = point;
    if (throwOnExposurePoint) {
      throw PlatformException(code: 'EXPOSURE_POINT_UNSUPPORTED');
    }
  }

  @override
  Future<void> setFocusPoint(Offset? point) async {
    calls.add('setFocusPoint:$point');
    lastFocusPoint = point;
    if (throwOnFocusPoint) {
      throw PlatformException(code: 'FOCUS_POINT_UNSUPPORTED');
    }
  }

  @override
  Future<double> getMinExposureOffset() async {
    if (throwOnEvQuery) throw PlatformException(code: 'EV_UNSUPPORTED');
    return minEv;
  }

  @override
  Future<double> getMaxExposureOffset() async {
    if (throwOnEvQuery) throw PlatformException(code: 'EV_UNSUPPORTED');
    return maxEv;
  }

  @override
  Future<double> getExposureOffsetStepSize() async {
    if (throwOnEvQuery) throw PlatformException(code: 'EV_UNSUPPORTED');
    return stepSize;
  }

  @override
  Future<double> setExposureOffset(double offset) async {
    calls.add('setExposureOffset:$offset');
    if (throwOnSetEv) throw PlatformException(code: 'SET_EV_FAILED');
    setEvValues.add(offset);
    return offset;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('CameraLightingTuner simulator & hardware resilience', () {
    test(
      'init succeeds gracefully when all simulator hardware controls throw',
      () async {
        final fake = _FakeCameraController(
          throwOnFlash: true,
          throwOnExposureMode: true,
          throwOnFocusMode: true,
          throwOnExposurePoint: true,
          throwOnFocusPoint: true,
          throwOnEvQuery: true,
        );
        final tuner = CameraLightingTuner();

        await tuner.init(fake);

        expect(tuner.supportsExposureOffset, isFalse);
        expect(fake.calls, contains('setFlashMode:FlashMode.off'));
        expect(fake.calls, contains('setExposureMode:ExposureMode.auto'));
        expect(fake.calls, contains('setFocusMode:FocusMode.auto'));
        expect(
          fake.calls,
          contains('setExposurePoint:Offset(0.5, 0.4)'),
        );
        expect(fake.calls, contains('setFocusPoint:Offset(0.5, 0.4)'));
      },
    );

    test(
      'init applies clamped initial EV when simulator supports bias range without AE/AF modes',
      () async {
        final fake = _FakeCameraController(
          throwOnFlash: true,
          throwOnExposureMode: true,
          throwOnFocusMode: true,
          throwOnExposurePoint: true,
          throwOnFocusPoint: true,
          minEv: -8.0,
          maxEv: 8.0,
          stepSize: 0.0,
        );
        final tuner = CameraLightingTuner();

        await tuner.init(fake);

        expect(tuner.supportsExposureOffset, isTrue);
        expect(tuner.minEv, -8.0);
        expect(tuner.maxEv, 8.0);
        expect(fake.setEvValues, [0.0]);
      },
    );

    test(
      'tuneFromFrame mirrors front-camera metering X and steps EV for extreme light',
      () async {
        var now = DateTime(2026, 12, 18, 12, 0, 0);
        final fake = _FakeCameraController(
          minEv: -4.0,
          maxEv: 4.0,
          stepSize: 0.25,
        );
        final tuner = CameraLightingTuner(
          evCooldownMs: 400,
          meteringCooldownMs: 800,
          clock: () => now,
        );

        await tuner.init(fake);
        fake.calls.clear();
        fake.setEvValues.clear();

        const highLight = FaceLuminanceMetrics(
          frameLuma: 210,
          faceLuma: 205,
          highlightClipRatio: 0.20,
          shadowRatio: 0.0,
          hasFace: true,
        );
        final changed = await tuner.tuneFromFrame(
          highLight,
          uprightBbox: const Rect.fromLTWH(300, 100, 120, 120),
          uprightW: 480,
          uprightH: 640,
        );

        expect(changed, isTrue);
        expect(tuner.currentEv, lessThan(0.0));
        expect(fake.setEvValues.last, equals(tuner.currentEv));
        expect(fake.lastExposurePoint, isNotNull);
        expect(fake.lastExposurePoint!.dx, closeTo(1.0 - 360.0 / 480.0, 1e-6));
        expect(fake.lastFocusPoint, equals(fake.lastExposurePoint));

        now = now.add(const Duration(milliseconds: 200));
        final dark = const FaceLuminanceMetrics(
          frameLuma: 50,
          faceLuma: 55,
          highlightClipRatio: 0.0,
          shadowRatio: 0.6,
          hasFace: true,
        );
        final throttled = await tuner.tuneFromFrame(dark);
        expect(throttled, isTrue);
        expect(fake.setEvValues, hasLength(1));

        now = now.add(const Duration(milliseconds: 500));
        const sweetSpot = FaceLuminanceMetrics(
          frameLuma: 125,
          faceLuma: 124,
          highlightClipRatio: 0.01,
          shadowRatio: 0.02,
          hasFace: true,
        );
        final settled = await tuner.tuneFromFrame(sweetSpot);
        expect(settled, isFalse);
      },
    );

    test(
      'tuneFromFrame disables EV tuning cleanly if setExposureOffset throws',
      () async {
        final fake = _FakeCameraController(
          minEv: -4.0,
          maxEv: 4.0,
          throwOnSetEv: true,
        );
        final tuner = CameraLightingTuner();
        await tuner.init(fake);
        expect(tuner.supportsExposureOffset, isFalse);

        const highLight = FaceLuminanceMetrics(
          frameLuma: 210,
          faceLuma: 205,
          highlightClipRatio: 0.20,
          shadowRatio: 0.0,
          hasFace: true,
        );
        expect(await tuner.tuneFromFrame(highLight), isFalse);
      },
    );

    test(
      'ScreenFlashBrightnessController invokes native channel and survives missing plugin',
      () async {
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        const channel = MethodChannel('ble_attendance_mobile/screen_brightness');
        final invoked = <String>[];
        messenger.setMockMethodCallHandler(channel, (call) async {
          invoked.add(call.method);
          return null;
        });
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

        final fake = _FakeCameraController(throwOnExposureMode: true);
        final tuner = CameraLightingTuner();
        await tuner.init(fake);

        await ScreenFlashBrightnessController.beginFlashEnvironment(
          camera: fake,
          tuner: tuner,
        );
        await ScreenFlashBrightnessController.endFlashEnvironment(
          camera: fake,
          tuner: tuner,
        );

        expect(invoked, ['boostMax', 'restore']);
        expect(
          fake.exposureModes,
          [ExposureMode.auto, ExposureMode.locked, ExposureMode.auto],
        );

        messenger.setMockMethodCallHandler(channel, null);
        await expectLater(
          ScreenFlashBrightnessController.beginFlashEnvironment(camera: fake),
          completes,
        );
        await expectLater(
          ScreenFlashBrightnessController.endFlashEnvironment(camera: fake),
          completes,
        );
      },
    );
  });
}
