import 'dart:ui';

import 'package:ble_attendance_mobile/ml/liveness_detector.dart';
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
}
