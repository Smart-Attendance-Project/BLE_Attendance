import 'dart:typed_data';
import 'dart:ui';

import 'package:ble_attendance_mobile/ml/camera_lighting_tuner.dart';
import 'package:ble_attendance_mobile/ml/face_capture_overlay.dart';
import 'package:ble_attendance_mobile/ml/face_recognizer.dart';
import 'package:ble_attendance_mobile/ml/liveness_detector.dart';
import 'package:camera/camera.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_mlkit_face_detection/google_mlkit_face_detection.dart';
import 'package:image/image.dart' as img;

Face _makeFace({
  Rect boundingBox = const Rect.fromLTWH(200, 150, 200, 200),
  double? leftEye = 0.9,
  double? rightEye = 0.9,
  double? yaw = 0.0,
  double? roll = 0.0,
}) {
  return Face(
    boundingBox: boundingBox,
    landmarks: const {},
    contours: const {},
    headEulerAngleY: yaw,
    headEulerAngleZ: roll,
    leftEyeOpenProbability: leftEye,
    rightEyeOpenProbability: rightEye,
  );
}

void main() {
  group('LivenessDetector stream gates', () {
    test('rejects too-dark, too-bright, missing, and multiple faces', () {
      final detector = LivenessDetector();

      expect(
        detector
            .processStreamFrame(
              faces: [_makeFace()],
              imageWidth: 640,
              imageHeight: 480,
              luminance: 20,
            )
            .status,
        LivenessStreamStatus.tooDark,
      );

      expect(
        detector
            .processStreamFrame(
              faces: [_makeFace()],
              imageWidth: 640,
              imageHeight: 480,
              luminance: 245,
            )
            .status,
        LivenessStreamStatus.tooBright,
      );

      expect(
        detector
            .processStreamFrame(
              faces: const [],
              imageWidth: 640,
              imageHeight: 480,
              luminance: 120,
            )
            .status,
        LivenessStreamStatus.noFace,
      );

      expect(
        detector
            .processStreamFrame(
              faces: [_makeFace(), _makeFace()],
              imageWidth: 640,
              imageHeight: 480,
              luminance: 120,
            )
            .status,
        LivenessStreamStatus.multipleFaces,
      );
    });

    test('enforces distance, head pose, and centering gates', () {
      final detector = LivenessDetector();

      // Too far: 50x50 in 640x480 = 0.81% (< 4.5%)
      expect(
        detector
            .processStreamFrame(
              faces: [_makeFace(boundingBox: const Rect.fromLTWH(295, 215, 50, 50))],
              imageWidth: 640,
              imageHeight: 480,
              luminance: 120,
            )
            .status,
        LivenessStreamStatus.tooFar,
      );

      // Too close: 350x350 in 640x480 = 39.9% (> 26%)
      expect(
        detector
            .processStreamFrame(
              faces: [_makeFace(boundingBox: const Rect.fromLTWH(145, 65, 350, 350))],
              imageWidth: 640,
              imageHeight: 480,
              luminance: 120,
            )
            .status,
        LivenessStreamStatus.tooClose,
      );

      // Yaw out of range
      expect(
        detector
            .processStreamFrame(
              faces: [_makeFace(yaw: 30.0)],
              imageWidth: 640,
              imageHeight: 480,
              luminance: 120,
            )
            .status,
        LivenessStreamStatus.lookStraight,
      );

      // Roll out of range
      expect(
        detector
            .processStreamFrame(
              faces: [_makeFace(roll: -25.0)],
              imageWidth: 640,
              imageHeight: 480,
              luminance: 120,
            )
            .status,
        LivenessStreamStatus.tiltHead,
      );

      // Off-center horizontally
      expect(
        detector
            .processStreamFrame(
              faces: [_makeFace(boundingBox: const Rect.fromLTWH(0, 150, 180, 180))],
              imageWidth: 640,
              imageHeight: 480,
              luminance: 120,
            )
            .status,
        LivenessStreamStatus.offCenter,
      );
    });

    test('completes natural blink state machine across open -> closed -> open frames', () {
      final detector = LivenessDetector()..passiveEnabled = false;
      final openFace = _makeFace(leftEye: 0.92, rightEye: 0.90);
      final closedFace = _makeFace(leftEye: 0.10, rightEye: 0.12);

      // Frame 1 & 2: open eyes establish baseline
      final f1 = detector.processStreamFrame(
        faces: [openFace],
        imageWidth: 640,
        imageHeight: 480,
        luminance: 120,
      );
      expect(f1.isLive, isFalse);

      final f2 = detector.processStreamFrame(
        faces: [openFace],
        imageWidth: 640,
        imageHeight: 480,
        luminance: 120,
      );
      expect(f2.status, LivenessStreamStatus.faceReady);
      expect(f2.isLive, isFalse);

      // Frame 3: eyes close
      final f3 = detector.processStreamFrame(
        faces: [closedFace],
        imageWidth: 640,
        imageHeight: 480,
        luminance: 120,
      );
      expect(f3.status, LivenessStreamStatus.blinkInProgress);
      expect(f3.isLive, isFalse);

      // Frame 4: eyes reopen -> liveness passed
      final f4 = detector.processStreamFrame(
        faces: [openFace],
        imageWidth: 640,
        imageHeight: 480,
        luminance: 120,
      );
      expect(f4.status, LivenessStreamStatus.passed);
      expect(f4.isLive, isTrue);
      expect(f4.progress, 1.0);
    });
  });

  group('LivenessDetector still-image texture fallback', () {
    test('rejects completely flat image and accepts textured frontal open-eye image', () {
      final detector = LivenessDetector();

      // Flat uniform image: zero sharpness/color variance/edges
      final flat = img.Image(width: 200, height: 200);
      img.fill(flat, color: img.ColorRgb8(128, 128, 128));
      final flatResult = detector.check(
        flat,
        bboxX: 40,
        bboxY: 40,
        bboxW: 120,
        bboxH: 120,
      );
      expect(flatResult.isLive, isFalse);
      expect(flatResult.liveScore, lessThan(detector.liveThreshold));

      // High-contrast textured image with frontal open eyes
      final textured = img.Image(width: 200, height: 200);
      for (int y = 0; y < 200; y++) {
        for (int x = 0; x < 200; x++) {
          final v = ((x * 7 + y * 13) % 256);
          textured.setPixelRgb(x, y, v, (v * 2) % 256, (255 - v));
        }
      }
      final liveResult = detector.check(
        textured,
        bboxX: 40,
        bboxY: 40,
        bboxW: 120,
        bboxH: 120,
        leftEyeOpenProbability: 0.95,
        rightEyeOpenProbability: 0.95,
        headEulerAngleY: 0.0,
      );
      expect(liveResult.isLive, isTrue);
      expect(liveResult.spoofType, 'live');
    });
  });

  group('ScreenFlashAnalyzer & combined liveness enforcement', () {
    List<RawImagePlane> makeNv21Planes({
      required int width,
      required int height,
      required int r,
      required int g,
      required int b,
    }) {
      final yVal = (0.299 * r + 0.587 * g + 0.114 * b).round().clamp(0, 255);
      final uVal = (128 + 0.564 * (b - yVal)).round().clamp(0, 255);
      final vVal = (128 + 0.713 * (r - yVal)).round().clamp(0, 255);

      final bytes = Uint8List(width * height + (width * height) ~/ 2);
      bytes.fillRange(0, width * height, yVal);
      for (int i = width * height; i < bytes.length; i += 2) {
        bytes[i] = vVal;
        bytes[i + 1] = uVal;
      }
      return [
        RawImagePlane(bytes: bytes, bytesPerRow: width, bytesPerPixel: 1),
      ];
    }

    List<RawImagePlane> makeBgraPlanes({
      required int width,
      required int height,
      required int r,
      required int g,
      required int b,
    }) {
      final bytes = Uint8List(width * height * 4);
      for (int i = 0; i < bytes.length; i += 4) {
        bytes[i] = b;
        bytes[i + 1] = g;
        bytes[i + 2] = r;
        bytes[i + 3] = 255;
      }
      return [
        RawImagePlane(bytes: bytes, bytesPerRow: width * 4, bytesPerPixel: 4),
      ];
    }

    List<RawImagePlane> makeYuv420Planes({
      required int width,
      required int height,
      required int r,
      required int g,
      required int b,
    }) {
      final yVal = (0.299 * r + 0.587 * g + 0.114 * b).round().clamp(0, 255);
      final uVal = (128 + 0.564 * (b - yVal)).round().clamp(0, 255);
      final vVal = (128 + 0.713 * (r - yVal)).round().clamp(0, 255);

      final yBytes = Uint8List(width * height)..fillRange(0, width * height, yVal);
      final uvLen = (width ~/ 2) * (height ~/ 2);
      final uBytes = Uint8List(uvLen)..fillRange(0, uvLen, uVal);
      final vBytes = Uint8List(uvLen)..fillRange(0, uvLen, vVal);
      return [
        RawImagePlane(bytes: yBytes, bytesPerRow: width, bytesPerPixel: 1),
        RawImagePlane(bytes: uBytes, bytesPerRow: width ~/ 2, bytesPerPixel: 1),
        RawImagePlane(bytes: vBytes, bytesPerRow: width ~/ 2, bytesPerPixel: 1),
      ];
    }

    test('passes genuine skin Red/Blue reflection in both random sequences (NV21 270deg)', () {
      const uprightBox = Rect.fromLTWH(40, 60, 120, 160);
      final redSample = ScreenFlashAnalyzer.sampleSkinFromPlanes(
        planes: makeNv21Planes(width: 320, height: 240, r: 165, g: 120, b: 105),
        imageWidth: 320,
        imageHeight: 240,
        isBgra: false,
        uprightBbox: uprightBox,
        sensorOrientation: 270,
      )!;
      final blueSample = ScreenFlashAnalyzer.sampleSkinFromPlanes(
        planes: makeNv21Planes(width: 320, height: 240, r: 125, g: 120, b: 155),
        imageWidth: 320,
        imageHeight: 240,
        isBgra: false,
        uprightBbox: uprightBox,
        sensorOrientation: 270,
      )!;

      for (final order in const [
        [FlashColor.red, FlashColor.blue],
        [FlashColor.blue, FlashColor.red],
      ]) {
        final analyzer = ScreenFlashAnalyzer(sequence: order);
        analyzer.addSample(FlashColor.red, redSample);
        analyzer.addSample(FlashColor.blue, blueSample);

        final res = analyzer.evaluate();
        expect(res.passed, isTrue);
        expect(res.oppositeShift, isFalse);
        expect(res.positiveZones, 3);
        expect(res.deltaRB, greaterThan(20.0));
      }
    });

    test('maps upright bbox back to rotated 270deg sensor coordinates cleanly', () {
      // Raw 160x120 NV21 rotated 270deg -> upright 120x160.
      // Upright center x=60, y=100 maps to raw x = 160 - 1 - 100 = 59, y = 60.
      // Fill the rest with neutral gray and ONLY put Red face shift around raw x=[10..110], y=[20..100].
      const rawW = 160;
      const rawH = 120;
      final bytes = Uint8List(rawW * rawH + (rawW * rawH) ~/ 2);
      bytes.fillRange(0, rawW * rawH, 130);
      for (int i = rawW * rawH; i < bytes.length; i += 2) {
        bytes[i] = 128;
        bytes[i + 1] = 128;
      }
      for (int ry = 20; ry < 100; ry++) {
        for (int rx = 10; rx < 110; rx++) {
          final uvIdx = rawW * rawH + (ry >> 1) * rawW + (rx & ~1);
          bytes[uvIdx] = 160; // high V (Red)
          bytes[uvIdx + 1] = 105; // low U (less Blue)
        }
      }
      final planes = [RawImagePlane(bytes: bytes, bytesPerRow: rawW, bytesPerPixel: 1)];
      final sample = ScreenFlashAnalyzer.sampleSkinFromPlanes(
        planes: planes,
        imageWidth: rawW,
        imageHeight: rawH,
        isBgra: false,
        uprightBbox: const Rect.fromLTWH(20, 50, 80, 100),
        sensorOrientation: 270,
      );
      expect(sample, isNotNull);
      expect(sample!.rMinusB, greaterThan(30.0));
    });

    test('supports YUV420 3-plane and BGRA8888 1-plane skin sampling', () {
      const box = Rect.fromLTWH(20, 20, 80, 80);
      final yuvRed = ScreenFlashAnalyzer.sampleSkinFromPlanes(
        planes: makeYuv420Planes(width: 160, height: 160, r: 170, g: 120, b: 100),
        imageWidth: 160,
        imageHeight: 160,
        isBgra: false,
        uprightBbox: box,
        sensorOrientation: 90,
      )!;
      final bgraBlue = ScreenFlashAnalyzer.sampleSkinFromPlanes(
        planes: makeBgraPlanes(width: 160, height: 160, r: 100, g: 120, b: 170),
        imageWidth: 160,
        imageHeight: 160,
        isBgra: true,
        uprightBbox: box,
        sensorOrientation: 0,
      )!;

      expect(yuvRed.rMinusB, greaterThan(20.0));
      expect(bgraBlue.rMinusB, lessThan(-20.0));
    });

    test('rejects pre-recorded video with constant frames or inverted color shift', () {
      const box = Rect.fromLTWH(20, 20, 100, 100);
      final constantSample = ScreenFlashAnalyzer.sampleSkinFromPlanes(
        planes: makeNv21Planes(width: 160, height: 160, r: 135, g: 120, b: 118),
        imageWidth: 160,
        imageHeight: 160,
        isBgra: false,
        uprightBbox: box,
        sensorOrientation: 0,
      )!;

      // Case 1: video ignores Red/Blue flash (same pixel stream)
      final flatReplay = ScreenFlashAnalyzer(
        sequence: const [FlashColor.red, FlashColor.blue],
      );
      flatReplay.addSample(FlashColor.red, constantSample);
      flatReplay.addSample(FlashColor.blue, constantSample);
      final flatRes = flatReplay.evaluate();
      expect(flatRes.passed, isFalse);
      expect(flatRes.oppositeShift, isFalse);

      // Case 2: video shifts in the opposite direction of our randomized flash
      final shiftedBlueSample = ScreenFlashAnalyzer.sampleSkinFromPlanes(
        planes: makeNv21Planes(width: 160, height: 160, r: 110, g: 120, b: 160),
        imageWidth: 160,
        imageHeight: 160,
        isBgra: false,
        uprightBbox: box,
        sensorOrientation: 0,
      )!;
      final shiftedRedSample = ScreenFlashAnalyzer.sampleSkinFromPlanes(
        planes: makeNv21Planes(width: 160, height: 160, r: 160, g: 120, b: 110),
        imageWidth: 160,
        imageHeight: 160,
        isBgra: false,
        uprightBbox: box,
        sensorOrientation: 0,
      )!;
      final wrongOrderReplay = ScreenFlashAnalyzer(
        sequence: const [FlashColor.red, FlashColor.blue],
      );
      wrongOrderReplay.addSample(FlashColor.red, shiftedBlueSample);
      wrongOrderReplay.addSample(FlashColor.blue, shiftedRedSample);
      final wrongRes = wrongOrderReplay.evaluate();
      expect(wrongRes.passed, isFalse);
      expect(wrongRes.oppositeShift, isTrue);

      // Case 3: incomplete samples fail safely
      final incomplete = ScreenFlashAnalyzer(
        sequence: const [FlashColor.red, FlashColor.blue],
      );
      incomplete.addSample(FlashColor.red, shiftedRedSample);
      expect(incomplete.evaluate().passed, isFalse);
      expect(incomplete.evaluate().sufficientData, isFalse);
    });

    test('evaluateCombinedLiveness never bypasses spoof verdicts or replay failures', () {
      const liveStrongBoth = LivenessResult(
        isLive: true,
        liveScore: 0.98,
        spoofPrintScore: 0.01,
        spoofReplayScore: 0.02,
        nnLiveScore: 0.88,
        uidaiAttempted: true,
      );
      const liveBorderlineUidai = LivenessResult(
        isLive: true,
        liveScore: 0.92,
        spoofPrintScore: 0.08,
        spoofReplayScore: 0.12,
        nnLiveScore: 0.80,
        uidaiAttempted: true,
      );
      const liveLowSilentFace = LivenessResult(
        isLive: true,
        liveScore: 0.97,
        spoofPrintScore: 0.15,
        spoofReplayScore: 0.50,
        nnLiveScore: 0.35,
        uidaiAttempted: true,
      );
      const spoofPassive = LivenessResult(
        isLive: false,
        liveScore: 0.40,
        spoofPrintScore: 0.60,
        spoofReplayScore: 0.80,
        nnLiveScore: 0.10,
        failureReason: 'screen replay detected',
        uidaiAttempted: true,
      );
      const goodFlash = ScreenFlashResult(
        passed: true,
        sufficientData: true,
        oppositeShift: false,
        brightAmbient: false,
        deltaRB: 2.5,
        normDeltaRB: 0.02,
        positiveZones: 3,
        avgLuma: 120.0,
      );
      const weakAmbientFlash = ScreenFlashResult(
        passed: false,
        sufficientData: true,
        oppositeShift: false,
        brightAmbient: false,
        deltaRB: 0.2,
        normDeltaRB: 0.002,
        positiveZones: 0,
        avgLuma: 135.0,
        failureReason: 'No live light reflection detected.',
      );
      const negativeShiftFlash = ScreenFlashResult(
        passed: false,
        sufficientData: true,
        oppositeShift: false,
        brightAmbient: false,
        deltaRB: -0.6,
        normDeltaRB: -0.005,
        positiveZones: 0,
        avgLuma: 120.0,
      );
      const oppositeShiftFlash = ScreenFlashResult(
        passed: false,
        sufficientData: true,
        oppositeShift: true,
        brightAmbient: false,
        deltaRB: -2.0,
        normDeltaRB: -0.015,
        positiveZones: 0,
        avgLuma: 120.0,
      );

      // Spoof still image must fail even if flash looked ok
      expect(evaluateCombinedLiveness(spoofPassive, goodFlash), isNotNull);

      // Weak flash fails when either UIDAI or SilentFace is below high confidence
      expect(evaluateCombinedLiveness(liveBorderlineUidai, weakAmbientFlash), isNotNull);
      expect(evaluateCombinedLiveness(liveLowSilentFace, weakAmbientFlash), isNotNull);

      // Bright-room weak flash passes ONLY when both neural models strongly agree live
      expect(evaluateCombinedLiveness(liveStrongBoth, weakAmbientFlash), isNull);

      // Any negative shift or opposite shift rejects even with strong neural scores
      expect(evaluateCombinedLiveness(liveStrongBoth, negativeShiftFlash), isNotNull);
      expect(evaluateCombinedLiveness(liveStrongBoth, oppositeShiftFlash), isNotNull);

      // Missing flash result fails
      expect(evaluateCombinedLiveness(liveStrongBoth, null), isNotNull);

      // Both passing succeeds (including borderline UIDAI with strong flash)
      expect(evaluateCombinedLiveness(liveBorderlineUidai, goodFlash), isNull);

      // Outdoor bright sunlight requires high UIDAI live confidence
      const outdoorFlash = ScreenFlashResult(
        passed: true,
        sufficientData: true,
        oppositeShift: false,
        brightAmbient: true,
        deltaRB: 0.1,
        normDeltaRB: 0.001,
        positiveZones: 1,
        avgLuma: 205.0,
      );
      expect(evaluateCombinedLiveness(liveBorderlineUidai, outdoorFlash), isNotNull);
      expect(evaluateCombinedLiveness(liveStrongBoth, outdoorFlash), isNull);
    });

    test('handles bright indoor tubelight rooms safely without passing flat replays', () {
      const liveIndoor = LivenessResult(
        isLive: true,
        liveScore: 0.95,
        spoofPrintScore: 0.04,
        spoofReplayScore: 0.08,
        nnLiveScore: 0.58,
        uidaiAttempted: true,
      );
      const liveWeakNeural = LivenessResult(
        isLive: true,
        liveScore: 0.92,
        spoofPrintScore: 0.08,
        spoofReplayScore: 0.15,
        nnLiveScore: 0.45,
        uidaiAttempted: true,
      );
      const indoorPositiveFlash = ScreenFlashResult(
        passed: false,
        sufficientData: true,
        oppositeShift: false,
        brightAmbient: false,
        deltaRB: 0.30,
        normDeltaRB: 0.0018,
        positiveZones: 2,
        avgLuma: 165.0,
      );
      const indoorFlatReplay = ScreenFlashResult(
        passed: false,
        sufficientData: true,
        oppositeShift: false,
        brightAmbient: false,
        deltaRB: 0.02,
        normDeltaRB: 0.0001,
        positiveZones: 0,
        avgLuma: 165.0,
      );

      expect(evaluateCombinedLiveness(liveIndoor, indoorPositiveFlash), isNull);
      expect(evaluateCombinedLiveness(liveWeakNeural, indoorPositiveFlash), isNotNull);
      expect(evaluateCombinedLiveness(liveIndoor, indoorFlatReplay), isNotNull);
    });

    test('ScreenFlashBrightnessController handles missing platform plugin safely', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      await ScreenFlashBrightnessController.beginFlashEnvironment();
      await ScreenFlashBrightnessController.endFlashEnvironment();
      await ScreenFlashBrightnessController.boostToMax();
      await ScreenFlashBrightnessController.restore();
      expect(LivenessDetector.uidaiMaxFaceArea, 17.5);
      expect(FlashColor.red.screenColor.toARGB32(), 0xFFFF4D00);
      expect(FlashColor.blue.screenColor.toARGB32(), 0xFF00FFFF);
    });
  });

  group('CameraLightingTuner & face-aware luminance tuning', () {
    test('lowers EV on high luminous glare, lifts EV in dark backlight, and stays steady in sweet spot', () {
      const brightFace = FaceLuminanceMetrics(
        frameLuma: 150.0,
        faceLuma: 210.0,
        highlightClipRatio: 0.20,
        shadowRatio: 0.0,
        hasFace: true,
      );
      final steppedDown = CameraLightingTuner.computeNextExposureOffset(
        metrics: brightFace,
        currentEv: 0.0,
        minEv: -2.0,
        maxEv: 2.0,
        stepSize: 0.25,
      );
      expect(steppedDown, lessThan(0.0));
      expect(steppedDown, greaterThanOrEqualTo(-2.0));

      const dimBacklitFace = FaceLuminanceMetrics(
        frameLuma: 205.0,
        faceLuma: 65.0,
        highlightClipRatio: 0.0,
        shadowRatio: 0.40,
        hasFace: true,
      );
      final steppedUp = CameraLightingTuner.computeNextExposureOffset(
        metrics: dimBacklitFace,
        currentEv: 0.0,
        minEv: -2.0,
        maxEv: 2.0,
        stepSize: 0.25,
      );
      expect(steppedUp, greaterThan(0.0));
      expect(steppedUp, lessThanOrEqualTo(2.0));

      const idealFace = FaceLuminanceMetrics(
        frameLuma: 140.0,
        faceLuma: 132.0,
        highlightClipRatio: 0.01,
        shadowRatio: 0.02,
        hasFace: true,
      );
      final unchanged = CameraLightingTuner.computeNextExposureOffset(
        metrics: idealFace,
        currentEv: -0.5,
        minEv: -2.0,
        maxEv: 2.0,
        stepSize: 0.25,
      );
      expect(unchanged, -0.5);
    });

    test('advances by coarse stepSize and clamps to hardware EV bounds', () {
      const mildBright = FaceLuminanceMetrics(
        frameLuma: 170.0,
        faceLuma: 165.0,
        highlightClipRatio: 0.02,
        shadowRatio: 0.0,
        hasFace: true,
      );
      final coarse = CameraLightingTuner.computeNextExposureOffset(
        metrics: mildBright,
        currentEv: 0.0,
        minEv: -1.0,
        maxEv: 1.0,
        stepSize: 0.5,
      );
      expect(coarse, -0.5);

      final clamped = CameraLightingTuner.computeNextExposureOffset(
        metrics: mildBright,
        currentEv: -1.0,
        minEv: -1.0,
        maxEv: 1.0,
        stepSize: 0.5,
      );
      expect(clamped, -1.0);
    });

    test('mirrors X metering coordinate for front camera preview space', () {
      final frontPoint = CameraLightingTuner.computeMeteringPoint(
        uprightBbox: const Rect.fromLTWH(20, 40, 80, 100),
        uprightW: 400,
        uprightH: 400,
        lensDirection: CameraLensDirection.front,
      );
      expect(frontPoint.dx, closeTo(0.85, 1e-6));
      expect(frontPoint.dy, closeTo(90.0 / 400.0, 1e-6));
    });

    test('samples face luminance separately from bright background in NV21 and uses faceLuminance in gate', () {
      const w = 160;
      const h = 120;
      final bytes = Uint8List(w * h + (w * h) ~/ 2);
      bytes.fillRange(0, w * h, 242);
      for (int y = 20; y < 100; y++) {
        for (int x = 40; x < 120; x++) {
          bytes[y * w + x] = 130;
        }
      }
      final planes = [RawImagePlane(bytes: bytes, bytesPerRow: w, bytesPerPixel: 1)];
      final metrics = LivenessDetector.analyzeStreamLuminanceFromPlanes(
        planes: planes,
        imageWidth: w,
        imageHeight: h,
        isBgra: false,
        uprightBbox: const Rect.fromLTWH(40, 20, 80, 80),
        sensorOrientation: 0,
      );

      expect(metrics.hasFace, isTrue);
      expect(metrics.frameLuma, greaterThan(190.0));
      expect(metrics.faceLuma, closeTo(130.0, 1.0));
      expect(metrics.highlightClipRatio, closeTo(0.0, 1e-6));

      final detector = LivenessDetector()..passiveEnabled = false;
      final feedback = detector.processStreamFrame(
        faces: [_makeFace(boundingBox: const Rect.fromLTWH(40, 20, 40, 40))],
        imageWidth: w,
        imageHeight: h,
        luminance: metrics.frameLuma,
        faceLuminance: metrics.faceLuma,
      );
      expect(feedback.status, isNot(LivenessStreamStatus.tooBright));
    });

    test('FaceRecognizer.preprocessFace balances harsh side-lighting and sunlight glare', () {
      final sideLit = img.Image(width: 60, height: 60);
      for (int y = 0; y < 60; y++) {
        for (int x = 0; x < 60; x++) {
          final base = x < 30 ? 55 : 220;
          final tex = (x + y) % 10;
          sideLit.setPixelRgb(x, y, base + tex, base + tex, base + tex);
        }
      }
      final before = FaceRecognizer.analyzeFaceLighting(sideLit);
      expect(before['diff']!, greaterThan(100.0));

      final processed = FaceRecognizer.preprocessFace(sideLit);
      final after = FaceRecognizer.analyzeFaceLighting(processed);
      expect(after['diff']!, lessThan(before['diff']!));

      final sunlit = img.Image(width: 64, height: 64);
      for (int y = 0; y < 64; y++) {
        for (int x = 0; x < 64; x++) {
          final tex = (x * 3 + y * 5) % 20;
          sunlit.setPixelRgb(
            x,
            y,
            (225 + tex).clamp(0, 255),
            (195 + tex).clamp(0, 255),
            (145 + tex).clamp(0, 255),
          );
        }
      }
      final beforeStats = FaceRecognizer.analyzeFaceLighting(sunlit);
      expect(beforeStats['avg']!, greaterThan(185.0));

      final processedSun = FaceRecognizer.preprocessFace(sunlit);
      final afterStats = FaceRecognizer.analyzeFaceLighting(processedSun);
      expect(afterStats['avg']!, lessThan(beforeStats['avg']!));
      expect(afterStats['avg']!, inInclusiveRange(95.0, 165.0));

      double rSum = 0, bSum = 0;
      for (int y = 0; y < 64; y++) {
        for (int x = 0; x < 64; x++) {
          final p = processedSun.getPixel(x, y);
          rSum += p.r.toDouble();
          bSum += p.b.toDouble();
        }
      }
      final rbDiffAfter = (rSum - bSum).abs() / (64 * 64);
      expect(rbDiffAfter, lessThan(45.0));
    });

    test('LivenessDetector tone-mapping activates only on extreme scenes and preserves hue', () {
      expect(
        LivenessDetector.computeToneMappingGamma(
          avgFaceLuma: 128.0,
          highlightRatio: 0.02,
        ),
        isNull,
      );

      final sunGamma = LivenessDetector.computeToneMappingGamma(
        avgFaceLuma: 205.0,
        highlightRatio: 0.25,
      );
      expect(sunGamma, isNotNull);
      expect(sunGamma!, greaterThan(1.0));

      final mapped = LivenessDetector.toneMapRgbPixel(230.0, 184.0, 138.0, sunGamma);
      expect(mapped.$1, lessThan(230.0));
      expect(mapped.$1 / mapped.$3, closeTo(230.0 / 138.0, 0.02));
    });

    test('evaluateCombinedLiveness handles EV-compensated outdoor sunlight safely', () {
      const liveSunlight = LivenessResult(
        isLive: true,
        liveScore: 0.95,
        spoofPrintScore: 0.03,
        spoofReplayScore: 0.05,
        nnLiveScore: 0.60,
        uidaiAttempted: true,
      );
      const weakOutdoorFlashLoweredLuma = ScreenFlashResult(
        passed: false,
        sufficientData: true,
        oppositeShift: false,
        brightAmbient: false,
        deltaRB: 0.1,
        normDeltaRB: 0.001,
        positiveZones: 0,
        avgLuma: 145.0,
      );
      const oppositeShiftFlash = ScreenFlashResult(
        passed: false,
        sufficientData: true,
        oppositeShift: true,
        brightAmbient: false,
        deltaRB: -1.8,
        normDeltaRB: -0.012,
        positiveZones: 0,
        avgLuma: 145.0,
      );

      expect(
        evaluateCombinedLiveness(liveSunlight, weakOutdoorFlashLoweredLuma),
        isNotNull,
      );
      expect(
        evaluateCombinedLiveness(
          liveSunlight,
          weakOutdoorFlashLoweredLuma,
          cameraEv: -1.0,
        ),
        isNull,
      );
      expect(
        evaluateCombinedLiveness(
          liveSunlight,
          oppositeShiftFlash,
          cameraEv: -1.0,
        ),
        isNotNull,
      );
    });
  });
}
