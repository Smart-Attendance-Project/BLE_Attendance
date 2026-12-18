import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:camera/camera.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:google_mlkit_face_detection/google_mlkit_face_detection.dart';
import 'package:image/image.dart' as img;
import 'package:tflite_flutter/tflite_flutter.dart';

import 'camera_lighting_tuner.dart';

/// Status states for real-time passive stream liveness detection.
enum LivenessStreamStatus {
  initialising,
  noFace,
  multipleFaces,
  tooDark,
  tooBright,
  tooFar,
  tooClose,
  lookStraight,
  tiltHead,
  offCenter,
  faceReady,
  blinkInProgress,
  passed,
}

/// Real-time feedback emitted on each camera stream frame.
class LivenessStreamFeedback {
  final LivenessStreamStatus status;
  final String message;
  final double progress; // 0.0 to 1.0
  final bool isLive;

  /// True when the face is stable enough to attempt the primary UIDAI
  /// full-frame passive check. The still-image check makes the final call.
  final bool passiveReady;

  final Face? face;
  final double? faceAreaRatio;
  final double? leftEyeOpen;
  final double? rightEyeOpen;

  const LivenessStreamFeedback({
    required this.status,
    required this.message,
    required this.progress,
    required this.isLive,
    this.passiveReady = false,
    this.face,
    this.faceAreaRatio,
    this.leftEyeOpen,
    this.rightEyeOpen,
  });

  @override
  String toString() =>
      'LivenessStreamFeedback(status=$status, progress=${progress.toStringAsFixed(2)}, '
      'isLive=$isLive, passiveReady=$passiveReady)';
}

/// Result of a single still-frame liveness check (for backwards compatibility
/// and secondary still-image texture verification).
class LivenessResult {
  final bool isLive;
  final double liveScore;
  final double spoofPrintScore;
  final double spoofReplayScore;

  /// Optional SilentFace live probability (when `silentface.tflite` ran).
  final double? nnLiveScore;

  /// Human-readable reason when [isLive] is false.
  final String? failureReason;

  /// True when the UIDAI full-frame model was actually invoked.
  final bool uidaiAttempted;

  const LivenessResult({
    required this.isLive,
    required this.liveScore,
    required this.spoofPrintScore,
    required this.spoofReplayScore,
    this.nnLiveScore,
    this.failureReason,
    this.uidaiAttempted = false,
  });

  String get spoofType {
    if (isLive) return 'live';
    return failureReason ??
        (spoofPrintScore > spoofReplayScore
            ? 'print-attack'
            : 'replay-attack');
  }

  @override
  String toString() =>
      'LivenessResult(isLive=$isLive, live=${liveScore.toStringAsFixed(3)}, '
      'print=${spoofPrintScore.toStringAsFixed(3)}, '
      'replay=${spoofReplayScore.toStringAsFixed(3)}'
      '${failureReason != null ? ', reason=$failureReason' : ''})';
}

/// Passive face liveness & anti-spoofing engine based on the UIDAI / Pehchaan
/// Face RD architecture.
///
/// Primary check: UIDAI's `faceliveness_v5.0.0` TFLite model on the **full
/// camera frame** resized to 224×224 (RGB/255). The model emits a spoof logit;
/// `sigmoid(logit) < 0.10` is live, and the detected face should occupy
/// roughly 5%–17.5% of the frame.
///
/// Fallbacks:
/// 1. Environmental luminance check (low light / glare).
/// 2. Geometry & scale gate (frontal yaw within [-22°, +22°], centered).
/// 3. Multi-frame blink state machine (when the passive model is disabled or
///    unavailable).
/// 4. Legacy 3-class silentface model on an 80×80 face crop plus still-image
///    texture analysis.
class LivenessDetector {
  static const String _uidaiAsset = 'assets/c88fc349.bin';
  static const double uidaiSpoofThreshold = 0.10;
  static const int uidaiInputSize = 224;
  static const double uidaiMinFaceArea = 5.0;
  static const double uidaiMaxFaceArea = 17.5;

  final double liveThreshold;

  // Primary UIDAI full-frame passive model (224x224x3 -> single spoof logit).
  Interpreter? _uidaiInterpreter;

  // Legacy fallback model (silentface.tflite / MiniFASNet, 80x80 face crop).
  Interpreter? _interpreter;

  /// When false, the stream skips the passive trigger and uses the blink flow.
  bool passiveEnabled = true;

  // Blink state machine variables
  int _blinkState = 0; // 0: wait open, 1: wait close, 2: wait reopen, 3: passed
  int _openEyeFrames = 0;
  int _reopenFrames = 0;
  int _passiveReadyFrames = 0;
  DateTime? _lastStateChange;

  LivenessDetector({this.liveThreshold = 0.45});

  bool get hasUidaiModel => _uidaiInterpreter != null;

  Future<void> init() async {
    resetStreamState();
    passiveEnabled = true;
    final loaded = await Future.wait([
      _loadInterpreter(
        _uidaiAsset,
        '[LivenessDetector] Loaded UIDAI passive liveness model',
        'Could not load UIDAI liveness model',
        'blink fallback active',
      ),
      _loadInterpreter(
        'assets/silentface.tflite',
        '[LivenessDetector] Loaded silentface.tflite fallback model',
        'Could not load silentface.tflite',
        'using multi-signal fallback',
      ),
    ]);
    _uidaiInterpreter = loaded[0];
    _interpreter = loaded[1];
  }

  Future<Interpreter?> _loadInterpreter(
    String assetPath,
    String successLog,
    String failureSubject,
    String fallbackNote,
  ) async {
    try {
      final interpreter = await Interpreter.fromAsset(assetPath);
      if (kDebugMode) debugPrint(successLog);
      return interpreter;
    } catch (e) {
      if (kDebugMode) {
        debugPrint('[LivenessDetector] $failureSubject: $e ($fallbackNote)');
      }
      return null;
    }
  }

  void dispose() {
    resetStreamState();
    _uidaiInterpreter?.close();
    _uidaiInterpreter = null;
    _interpreter?.close();
    _interpreter = null;
  }

  /// Reset the streaming state machine (e.g. when dialog opens or retry begins).
  void resetStreamState() {
    _blinkState = 0;
    _openEyeFrames = 0;
    _reopenFrames = 0;
    _passiveReadyFrames = 0;
    _lastStateChange = DateTime.now();
  }

  // ---------------------------------------------------------------------------
  // Camera Frame Processing & Real-time Stream Liveness Gate
  // ---------------------------------------------------------------------------

  /// Process a single frame from the camera stream using detected [faces]
  /// and the camera frame dimensions.
  ///
  /// When [faceLuminance] is provided (sampled inside the detected face box),
  /// it takes precedence over full-frame [luminance] so bright windows behind
  /// the student do not falsely trigger `tooBright`.
  LivenessStreamFeedback processStreamFrame({
    required List<Face> faces,
    required int imageWidth,
    required int imageHeight,
    double? luminance,
    double? faceLuminance,
  }) {
    // Check if intermediate blink state has timed out (e.g. user walked away)
    if (_blinkState > 0 && _lastStateChange != null) {
      if (DateTime.now().difference(_lastStateChange!).inSeconds > 5) {
        _blinkState = 0;
        _openEyeFrames = 0;
        _reopenFrames = 0;
        _lastStateChange = DateTime.now();
      }
    }

    // 1. Environmental Luminance Gate
    final effectiveLuminance = faceLuminance ?? luminance;
    if (effectiveLuminance != null) {
      if (effectiveLuminance < 40.0) {
        _blinkState = 0;
        _passiveReadyFrames = 0;
        return const LivenessStreamFeedback(
          status: LivenessStreamStatus.tooDark,
          message: 'Too dark. Move to a better-lit area.',
          progress: 0.1,
          isLive: false,
        );
      }
      if (effectiveLuminance > 230.0) {
        _blinkState = 0;
        _passiveReadyFrames = 0;
        return const LivenessStreamFeedback(
          status: LivenessStreamStatus.tooBright,
          message: 'Too bright. Avoid direct light or glare.',
          progress: 0.1,
          isLive: false,
        );
      }
    }

    // 2. Face Presence Check
    if (faces.isEmpty) {
      _blinkState = 0;
      _openEyeFrames = 0;
      _passiveReadyFrames = 0;
      return const LivenessStreamFeedback(
        status: LivenessStreamStatus.noFace,
        message: 'Position your face inside the oval',
        progress: 0.0,
        isLive: false,
      );
    }

    if (faces.length > 1) {
      _blinkState = 0;
      _openEyeFrames = 0;
      _passiveReadyFrames = 0;
      return const LivenessStreamFeedback(
        status: LivenessStreamStatus.multipleFaces,
        message: 'Multiple faces detected. Only 1 person allowed.',
        progress: 0.0,
        isLive: false,
      );
    }

    final face = faces.first;
    final bbox = face.boundingBox;

    // 3. Face Distance & Area Ratio Gate
    final frameArea = imageWidth * imageHeight;
    final faceArea = bbox.width * bbox.height;
    final areaRatio = frameArea > 0 ? (faceArea / frameArea) * 100.0 : 0.0;
    final passiveModelActive = _uidaiInterpreter != null && passiveEnabled;
    final minFaceArea = passiveModelActive ? uidaiMinFaceArea : 4.5;
    final maxFaceArea = passiveModelActive ? uidaiMaxFaceArea : 26.0;

    if (areaRatio < minFaceArea) {
      _blinkState = 0;
      _openEyeFrames = 0;
      _passiveReadyFrames = 0;
      return LivenessStreamFeedback(
        status: LivenessStreamStatus.tooFar,
        message: 'Move closer to the camera',
        progress: 0.2,
        isLive: false,
        face: face,
        faceAreaRatio: areaRatio,
      );
    }

    if (areaRatio > maxFaceArea) {
      _blinkState = 0;
      _openEyeFrames = 0;
      _passiveReadyFrames = 0;
      return LivenessStreamFeedback(
        status: LivenessStreamStatus.tooClose,
        message: 'Move back slightly',
        progress: 0.2,
        isLive: false,
        face: face,
        faceAreaRatio: areaRatio,
      );
    }

    // 4. Face Pose (Euler Yaw & Roll) Gate
    final yaw = face.headEulerAngleY ?? 0.0;
    final roll = face.headEulerAngleZ ?? 0.0;

    if (yaw.abs() > 22.0) {
      _blinkState = 0;
      _openEyeFrames = 0;
      _passiveReadyFrames = 0;
      return LivenessStreamFeedback(
        status: LivenessStreamStatus.lookStraight,
        message: 'Look straight at the camera',
        progress: 0.3,
        isLive: false,
        face: face,
        faceAreaRatio: areaRatio,
      );
    }

    if (roll.abs() > 20.0) {
      _blinkState = 0;
      _openEyeFrames = 0;
      _passiveReadyFrames = 0;
      return LivenessStreamFeedback(
        status: LivenessStreamStatus.tiltHead,
        message: 'Hold the phone upright',
        progress: 0.3,
        isLive: false,
        face: face,
        faceAreaRatio: areaRatio,
      );
    }

    // 5. Centering Gate
    final cx = bbox.center.dx;
    final cy = bbox.center.dy;
    final normDistX = (cx - imageWidth / 2.0).abs() / imageWidth;
    final normDistY = (cy - imageHeight / 2.0).abs() / imageHeight;

    if (normDistX > 0.25 || normDistY > 0.28) {
      _blinkState = 0;
      _openEyeFrames = 0;
      _passiveReadyFrames = 0;
      return LivenessStreamFeedback(
        status: LivenessStreamStatus.offCenter,
        message: 'Center your face in the oval',
        progress: 0.3,
        isLive: false,
        face: face,
        faceAreaRatio: areaRatio,
      );
    }

    final leftEye = face.leftEyeOpenProbability ?? 0.5;
    final rightEye = face.rightEyeOpenProbability ?? 0.5;

    // 6. Primary passive check. Once the face has been stable in the quality
    // gates for two consecutive frames, ask the caller to capture a still and
    // run the UIDAI full-frame model on it. The still check is the final call.
    if (passiveModelActive) {
      _passiveReadyFrames++;
      if (_passiveReadyFrames >= 2) {
        return LivenessStreamFeedback(
          status: LivenessStreamStatus.faceReady,
          message: 'Hold still — checking liveness…',
          progress: 0.7,
          isLive: false,
          passiveReady: true,
          face: face,
          faceAreaRatio: areaRatio,
          leftEyeOpen: leftEye,
          rightEyeOpen: rightEye,
        );
      }
      return LivenessStreamFeedback(
        status: LivenessStreamStatus.faceReady,
        message: 'Hold still…',
        progress: 0.6,
        isLive: false,
        face: face,
        faceAreaRatio: areaRatio,
        leftEyeOpen: leftEye,
        rightEyeOpen: rightEye,
      );
    }

    _passiveReadyFrames = 0;

    // 7. Fallback: multi-frame automatic blink state machine.
    const eyeOpenThreshold = 0.70;
    const eyeClosedThreshold = 0.35;

    switch (_blinkState) {
      case 0:
        // Waiting for initial open eyes
        if (leftEye >= eyeOpenThreshold && rightEye >= eyeOpenThreshold) {
          _openEyeFrames++;
          if (_openEyeFrames >= 2) {
            _blinkState = 1; // Advanced to waiting for blink
            _lastStateChange = DateTime.now();
          }
        } else {
          _openEyeFrames = 0;
        }

        return LivenessStreamFeedback(
          status: LivenessStreamStatus.faceReady,
          message: '👁️ Please BLINK your eyes now',
          progress: 0.5,
          isLive: false,
          face: face,
          faceAreaRatio: areaRatio,
          leftEyeOpen: leftEye,
          rightEyeOpen: rightEye,
        );

      case 1:
        // Waiting for eyes to close (blink onset)
        if (leftEye <= eyeClosedThreshold && rightEye <= eyeClosedThreshold) {
          _blinkState = 2; // Eyes shut! Now wait for reopening
          _reopenFrames = 0;
          _lastStateChange = DateTime.now();

          return LivenessStreamFeedback(
            status: LivenessStreamStatus.blinkInProgress,
            message: '✨ Blink detected! Reopening…',
            progress: 0.8,
            isLive: false,
            face: face,
            faceAreaRatio: areaRatio,
            leftEyeOpen: leftEye,
            rightEyeOpen: rightEye,
          );
        }

        // If eyes remain open, keep prompting naturally
        return LivenessStreamFeedback(
          status: LivenessStreamStatus.faceReady,
          message: '👁️ Please BLINK your eyes now',
          progress: 0.6,
          isLive: false,
          face: face,
          faceAreaRatio: areaRatio,
          leftEyeOpen: leftEye,
          rightEyeOpen: rightEye,
        );

      case 2:
        // Waiting for eyes to reopen within 1-6 stream frames (typical blink: 150-400ms)
        _reopenFrames++;

        if (leftEye >= eyeOpenThreshold && rightEye >= eyeOpenThreshold) {
          // NATURAL BLINK COMPLETE! LIVENESS PASSED!
          _blinkState = 3;
          _lastStateChange = DateTime.now();

          if (kDebugMode) {
            debugPrint(
              '[LivenessDetector] ✅ Blink state machine succeeded in $_reopenFrames frames',
            );
          }

          return LivenessStreamFeedback(
            status: LivenessStreamStatus.passed,
            message: '✅ Liveness verified!',
            progress: 1.0,
            isLive: true,
            face: face,
            faceAreaRatio: areaRatio,
            leftEyeOpen: leftEye,
            rightEyeOpen: rightEye,
          );
        }

        if (_reopenFrames > 6) {
          // Eyes stayed closed too long (e.g. squinting or prolonged shut eyes)
          _blinkState = 0;
          _openEyeFrames = 0;
          return LivenessStreamFeedback(
            status: LivenessStreamStatus.faceReady,
            message: 'Open your eyes & look at the camera',
            progress: 0.4,
            isLive: false,
            face: face,
            faceAreaRatio: areaRatio,
            leftEyeOpen: leftEye,
            rightEyeOpen: rightEye,
          );
        }

        return LivenessStreamFeedback(
          status: LivenessStreamStatus.blinkInProgress,
          message: 'Blink detected…',
          progress: 0.85,
          isLive: false,
          face: face,
          faceAreaRatio: areaRatio,
          leftEyeOpen: leftEye,
          rightEyeOpen: rightEye,
        );

      case 3:
      default:
        // Already passed
        return LivenessStreamFeedback(
          status: LivenessStreamStatus.passed,
          message: '✅ Liveness verified!',
          progress: 1.0,
          isLive: true,
          face: face,
          faceAreaRatio: areaRatio,
          leftEyeOpen: leftEye,
          rightEyeOpen: rightEye,
        );
    }
  }

  // ---------------------------------------------------------------------------
  // CameraImage to InputImage & Luminance Converters
  // ---------------------------------------------------------------------------

  /// Convert a [CameraImage] from `startImageStream` into ML Kit's [InputImage].
  static InputImage? inputImageFromCameraImage({
    required CameraImage image,
    required CameraDescription camera,
  }) {
    try {
      final sensorOrientation = camera.sensorOrientation;
      InputImageRotation? rotation =
          InputImageRotationValue.fromRawValue(sensorOrientation);
      rotation ??= InputImageRotation.rotation0deg;

      final format = InputImageFormatValue.fromRawValue(image.format.raw);
      final inputFormat = format ??
          (Platform.isAndroid
              ? InputImageFormat.nv21
              : InputImageFormat.bgra8888);

      final plane = image.planes.first;

      Uint8List bytes;
      if (image.planes.length == 1) {
        bytes = plane.bytes;
      } else {
        final builder = BytesBuilder(copy: false);
        for (final p in image.planes) {
          builder.add(p.bytes);
        }
        bytes = builder.takeBytes();
      }

      return InputImage.fromBytes(
        bytes: bytes,
        metadata: InputImageMetadata(
          size: Size(image.width.toDouble(), image.height.toDouble()),
          rotation: rotation,
          format: inputFormat,
          bytesPerRow: plane.bytesPerRow,
        ),
      );
    } catch (e) {
      debugPrint('[LivenessDetector] Error converting CameraImage: $e');
      return null;
    }
  }

  /// Fast luminance estimation directly from the camera frame.
  static double calculateLuminance(CameraImage image) {
    return analyzeStreamLuminance(image).frameLuma;
  }

  /// Samples full-frame and optional face-region luminance + highlight clipping
  /// from a live [CameraImage] so auto-exposure can target the face specifically.
  static FaceLuminanceMetrics analyzeStreamLuminance(
    CameraImage image, {
    Rect? uprightBbox,
    int sensorOrientation = 0,
  }) {
    final planes = image.planes
        .map(
          (p) => RawImagePlane(
            bytes: p.bytes,
            bytesPerRow: p.bytesPerRow,
            bytesPerPixel: p.bytesPerPixel,
          ),
        )
        .toList();
    return analyzeStreamLuminanceFromPlanes(
      planes: planes,
      imageWidth: image.width,
      imageHeight: image.height,
      isBgra: image.format.group == ImageFormatGroup.bgra8888,
      uprightBbox: uprightBbox,
      sensorOrientation: sensorOrientation,
    );
  }

  /// Plane-level luminance & clipping sampler (testable without hardware).
  static FaceLuminanceMetrics analyzeStreamLuminanceFromPlanes({
    required List<RawImagePlane> planes,
    required int imageWidth,
    required int imageHeight,
    required bool isBgra,
    Rect? uprightBbox,
    int sensorOrientation = 0,
  }) {
    if (planes.isEmpty || imageWidth <= 0 || imageHeight <= 0) {
      return const FaceLuminanceMetrics(
        frameLuma: 128.0,
        faceLuma: 128.0,
        highlightClipRatio: 0.0,
        shadowRatio: 0.0,
        hasFace: false,
      );
    }

    final p0 = planes[0];
    if (p0.bytes.isEmpty) {
      return const FaceLuminanceMetrics(
        frameLuma: 128.0,
        faceLuma: 128.0,
        highlightClipRatio: 0.0,
        shadowRatio: 0.0,
        hasFace: false,
      );
    }

    double frameSum = 0.0;
    int frameCount = 0;
    int frameClip = 0;
    int frameShadow = 0;

    if (isBgra) {
      final bpp = p0.bytesPerPixel ?? 4;
      final stepBytes = bpp * 16;
      for (int i = 0; i + 2 < p0.bytes.length; i += stepBytes) {
        final b = p0.bytes[i].toDouble();
        final g = p0.bytes[i + 1].toDouble();
        final r = p0.bytes[i + 2].toDouble();
        final luma = 0.299 * r + 0.587 * g + 0.114 * b;
        frameSum += luma;
        if (luma >= 238.0) frameClip++;
        if (luma <= 40.0) frameShadow++;
        frameCount++;
      }
    } else {
      final yLimit = min(p0.bytes.length, imageHeight * p0.bytesPerRow);
      const step = 16;
      for (int i = 0; i < yLimit; i += step) {
        final luma = p0.bytes[i].toDouble();
        frameSum += luma;
        if (luma >= 238.0) frameClip++;
        if (luma <= 40.0) frameShadow++;
        frameCount++;
      }
    }

    final frameLuma = frameCount > 0 ? frameSum / frameCount : 128.0;
    final frameClipRatio = frameCount > 0 ? frameClip / frameCount : 0.0;
    final frameShadowRatio = frameCount > 0 ? frameShadow / frameCount : 0.0;

    if (uprightBbox == null ||
        uprightBbox.width < 20 ||
        uprightBbox.height < 20) {
      return FaceLuminanceMetrics(
        frameLuma: frameLuma,
        faceLuma: frameLuma,
        highlightClipRatio: frameClipRatio,
        shadowRatio: frameShadowRatio,
        hasFace: false,
      );
    }

    final normalizedRot = ((sensorOrientation % 360) + 360) % 360;
    final swapAxes = normalizedRot == 90 || normalizedRot == 270;
    final uprightW = swapAxes ? imageHeight : imageWidth;
    final uprightH = swapAxes ? imageWidth : imageHeight;

    const grid = 12;
    double faceSum = 0.0;
    int faceCount = 0;
    int faceClip = 0;
    int faceShadow = 0;

    for (int gy = 0; gy < grid; gy++) {
      final fy = 0.10 + 0.80 * ((gy + 0.5) / grid);
      final uy = (uprightBbox.top + fy * uprightBbox.height).round().clamp(
        0,
        uprightH - 1,
      );
      for (int gx = 0; gx < grid; gx++) {
        final fx = 0.15 + 0.70 * ((gx + 0.5) / grid);
        final ux = (uprightBbox.left + fx * uprightBbox.width).round().clamp(
          0,
          uprightW - 1,
        );

        final (rx, ry) = ScreenFlashAnalyzer.mapUprightToRawSensor(
          ux: ux,
          uy: uy,
          imageWidth: imageWidth,
          imageHeight: imageHeight,
          sensorRot: normalizedRot,
        );

        final double? luma;
        if (isBgra) {
          final bpp = p0.bytesPerPixel ?? 4;
          final idx = ry * p0.bytesPerRow + rx * bpp;
          if (idx + 2 >= p0.bytes.length) {
            luma = null;
          } else {
            final b = p0.bytes[idx].toDouble();
            final g = p0.bytes[idx + 1].toDouble();
            final r = p0.bytes[idx + 2].toDouble();
            luma = 0.299 * r + 0.587 * g + 0.114 * b;
          }
        } else {
          final idx = ry * p0.bytesPerRow + rx * (p0.bytesPerPixel ?? 1);
          luma = idx < p0.bytes.length ? p0.bytes[idx].toDouble() : null;
        }

        if (luma != null) {
          faceSum += luma;
          if (luma >= 238.0) faceClip++;
          if (luma <= 40.0) faceShadow++;
          faceCount++;
        }
      }
    }

    if (faceCount == 0) {
      return FaceLuminanceMetrics(
        frameLuma: frameLuma,
        faceLuma: frameLuma,
        highlightClipRatio: frameClipRatio,
        shadowRatio: frameShadowRatio,
        hasFace: false,
      );
    }

    return FaceLuminanceMetrics(
      frameLuma: frameLuma,
      faceLuma: faceSum / faceCount,
      highlightClipRatio: faceClip / faceCount,
      shadowRatio: faceShadow / faceCount,
      hasFace: true,
    );
  }

  // ---------------------------------------------------------------------------
  // Secondary Still-Image Texture Analysis (For Final Capture Validation)
  // ---------------------------------------------------------------------------

  /// Run the multi-signal anti-spoofing analysis on the captured still image.
  ///
  /// When both models are loaded, runs UIDAI full-frame passive detection AND
  /// SilentFace (`silentface.tflite`) 3-class `[print, live, replay]` checks
  /// together so neither photo prints nor video screen replays slip through.
  LivenessResult check(
    img.Image fullImage, {
    required int bboxX,
    required int bboxY,
    required int bboxW,
    required int bboxH,
    double? leftEyeOpenProbability,
    double? rightEyeOpenProbability,
    double? headEulerAngleY,
    double? headEulerAngleZ,
  }) {
    final frameArea = fullImage.width * fullImage.height;
    final faceArea = bboxW * bboxH;
    final areaRatio = frameArea > 0 ? (faceArea / frameArea) * 100.0 : 0.0;

    final faceStats = computeFaceLuminanceStats(
      fullImage,
      bboxX: bboxX,
      bboxY: bboxY,
      bboxW: bboxW,
      bboxH: bboxH,
    );
    final toneGamma = computeToneMappingGamma(
      avgFaceLuma: faceStats.$1,
      highlightRatio: faceStats.$2,
      shadowRatio: faceStats.$3,
    );

    final uidaiScore = _runUidaiLiveness(fullImage, toneGamma: toneGamma);
    final nnScores = _runSilentFace(
      fullImage,
      bboxX: bboxX,
      bboxY: bboxY,
      bboxW: bboxW,
      bboxH: bboxH,
      toneGamma: toneGamma,
    );
    final nnPrintScore = nnScores?.$1;
    final nnLiveScore = nnScores?.$2;
    final nnReplayScore = nnScores?.$3;

    if (uidaiScore != null) {
      final areaOk =
          areaRatio >= uidaiMinFaceArea && areaRatio <= uidaiMaxFaceArea;
      final uidaiLive = areaOk && uidaiScore < uidaiSpoofThreshold;

      // Secondary hard-veto from SilentFace when strongly confident of screen
      // replay or print attack even if a sharp OLED screen slipped past UIDAI.
      final strongReplay =
          nnReplayScore != null &&
          nnLiveScore != null &&
          nnLiveScore < 0.10 &&
          nnReplayScore > 0.80;
      final strongPrint =
          nnPrintScore != null &&
          nnLiveScore != null &&
          nnLiveScore < 0.10 &&
          nnPrintScore > 0.80;

      final isLive = uidaiLive && !strongReplay && !strongPrint;
      String? failureReason;
      if (!isLive) {
        if (!areaOk) {
          failureReason = 'face too far or too close';
        } else if (strongReplay) {
          failureReason = 'screen replay detected';
        } else if (strongPrint) {
          failureReason = 'print attack detected';
        } else {
          failureReason = 'spoof detected';
        }
      }

      if (kDebugMode) {
        debugPrint(
          '[LivenessDetector] UIDAI passive score='
          '${uidaiScore.toStringAsFixed(4)} '
          'area=${areaRatio.toStringAsFixed(1)}% '
          'silentFace=${nnScores != null ? 'live=${nnLiveScore!.toStringAsFixed(3)}/replay=${nnReplayScore!.toStringAsFixed(3)}' : 'n/a'} '
          'isLive=$isLive',
        );
      }

      return LivenessResult(
        isLive: isLive,
        liveScore: (1.0 - uidaiScore).clamp(0.0, 1.0).toDouble(),
        spoofPrintScore: nnPrintScore ?? uidaiScore,
        spoofReplayScore: nnReplayScore ?? 0.0,
        nnLiveScore: nnLiveScore,
        failureReason: failureReason,
        uidaiAttempted: true,
      );
    }

    // Fallback: legacy silentface + texture analysis when the UIDAI model is
    // unavailable or its inference failed.
    final padX = (bboxW * 0.10).round();
    final padY = (bboxH * 0.10).round();
    final cropX = (bboxX - padX).clamp(0, fullImage.width - 1);
    final cropY = (bboxY - padY).clamp(0, fullImage.height - 1);
    final cropW = (bboxW + 2 * padX).clamp(1, fullImage.width - cropX);
    final cropH = (bboxH + 2 * padY).clamp(1, fullImage.height - cropY);

    final faceCrop = img.copyCrop(
      fullImage,
      x: cropX,
      y: cropY,
      width: cropW,
      height: cropH,
    );

    const analysisSize = 100;
    final resized = img.copyResize(
      faceCrop,
      width: analysisSize,
      height: analysisSize,
      interpolation: img.Interpolation.linear,
    );

    double totalWeight = 0.0;
    double weightedScore = 0.0;

    // Signal 1: Sharpness (Laplacian variance)
    {
      const w = 0.25;
      totalWeight += w;
      final sharpness = _laplacianVariance(resized);
      final s = ((sharpness - 30.0) / 220.0).clamp(0.0, 1.0);
      weightedScore += w * s;
    }

    // Signal 2: Colour distribution
    {
      const w = 0.25;
      totalWeight += w;
      final colorScore = _colorDistributionScore(resized);
      weightedScore += w * colorScore;
    }

    // Signal 3: Edge density
    {
      const w = 0.15;
      totalWeight += w;
      final edgeScore = _edgeDensityScore(resized);
      weightedScore += w * edgeScore;
    }

    // Signal 4: Eye openness
    if (leftEyeOpenProbability != null && rightEyeOpenProbability != null) {
      const w = 0.20;
      totalWeight += w;
      final eyeAvg =
          ((leftEyeOpenProbability + rightEyeOpenProbability) / 2.0)
              .clamp(0.0, 1.0);
      weightedScore += w * eyeAvg;
    }

    // Signal 5: Head pose
    if (headEulerAngleY != null) {
      const w = 0.15;
      totalWeight += w;
      final poseScore =
          (1.0 - (headEulerAngleY.abs() / 45.0)).clamp(0.0, 1.0);
      weightedScore += w * poseScore;
    }

    final textureLiveScore = totalWeight > 0 ? weightedScore / totalWeight : 0.0;

    double liveScore;
    double spoofPrintScore;
    double spoofReplayScore;

    if (nnLiveScore != null) {
      // Blend Deep Learning score (60%) with Multi-Signal Texture score (40%)
      liveScore = 0.60 * nnLiveScore + 0.40 * textureLiveScore;
      spoofPrintScore = nnPrintScore ?? ((1.0 - liveScore) * 0.5);
      spoofReplayScore = nnReplayScore ?? ((1.0 - liveScore) * 0.5);
    } else {
      liveScore = textureLiveScore;
      final spoofTotal = (1.0 - liveScore);
      spoofPrintScore = spoofTotal * 0.5;
      spoofReplayScore = spoofTotal * 0.5;
    }

    final isLive = liveScore >= liveThreshold;

    return LivenessResult(
      isLive: isLive,
      liveScore: liveScore,
      spoofPrintScore: spoofPrintScore,
      spoofReplayScore: spoofReplayScore,
      nnLiveScore: nnLiveScore,
    );
  }

  /// Samples `(avgLuma, highlightRatio, shadowRatio)` inside the face box of a
  /// decoded still image so neural liveness models only tone-map extreme scenes.
  static (double, double, double) computeFaceLuminanceStats(
    img.Image fullImage, {
    required int bboxX,
    required int bboxY,
    required int bboxW,
    required int bboxH,
  }) {
    if (fullImage.width <= 0 || fullImage.height <= 0 || bboxW <= 0 || bboxH <= 0) {
      return (128.0, 0.0, 0.0);
    }
    final x0 = bboxX.clamp(0, fullImage.width - 1);
    final y0 = bboxY.clamp(0, fullImage.height - 1);
    final x1 = (bboxX + bboxW).clamp(x0 + 1, fullImage.width);
    final y1 = (bboxY + bboxH).clamp(y0 + 1, fullImage.height);
    final step = max(1, min(x1 - x0, y1 - y0) ~/ 24);

    double sum = 0.0;
    int count = 0;
    int highlights = 0;
    int shadows = 0;
    for (int y = y0; y < y1; y += step) {
      for (int x = x0; x < x1; x += step) {
        final p = fullImage.getPixel(x, y);
        final lum = 0.299 * p.r.toDouble() +
            0.587 * p.g.toDouble() +
            0.114 * p.b.toDouble();
        sum += lum;
        if (lum >= 220.0) highlights++;
        if (lum <= 45.0) shadows++;
        count++;
      }
    }
    if (count == 0) return (128.0, 0.0, 0.0);
    return (sum / count, highlights / count, shadows / count);
  }

  /// Returns an adaptive gamma exponent for extreme sunlight/shadow scenes, or
  /// `null` when lighting is already in normal dynamic range.
  static double? computeToneMappingGamma({
    required double avgFaceLuma,
    required double highlightRatio,
    double shadowRatio = 0.0,
  }) {
    if (avgFaceLuma >= 70.0 &&
        avgFaceLuma <= 165.0 &&
        highlightRatio < 0.12 &&
        shadowRatio < 0.25) {
      return null;
    }
    final avgNorm = (avgFaceLuma / 255.0).clamp(0.18, 0.88);
    return (log(0.48) / log(avgNorm)).clamp(0.72, 1.60);
  }

  /// Applies hue-preserving highlight rolloff and gamma adjustment to one RGB
  /// pixel while keeping sharp high-frequency texture intact for anti-spoofing.
  static (double, double, double) toneMapRgbPixel(
    double r,
    double g,
    double b,
    double gamma,
  ) {
    final oldY = 0.299 * r + 0.587 * g + 0.114 * b;
    if (oldY < 0.5) return (r, g, b);
    final compressedY = oldY <= 190.0
        ? oldY
        : 190.0 + (oldY - 190.0) / (1.0 + (oldY - 190.0) / 100.0);
    final gammaY = 255.0 * pow((compressedY / 255.0).clamp(0.0, 1.0), gamma);
    final scale = (gammaY / oldY).clamp(0.45, 2.0);
    return (
      (r * scale).clamp(0.0, 255.0),
      (g * scale).clamp(0.0, 255.0),
      (b * scale).clamp(0.0, 255.0),
    );
  }

  /// Runs SilentFace (`silentface.tflite`) on an 80x80 expanded face crop and
  /// returns `(printProb, liveProb, replayProb)`, normalized via softmax if the
  /// raw model output is unnormalized logits.
  ///
  /// MiniFASNet expects raw BGR pixel floats in `[0.0 .. 255.0]` (matching
  /// `Silent-Face-Anti-Spoofing`'s `to_tensor` without `/ 255.0` scaling).
  (double, double, double)? _runSilentFace(
    img.Image fullImage, {
    required int bboxX,
    required int bboxY,
    required int bboxW,
    required int bboxH,
    double? toneGamma,
  }) {
    final interpreter = _interpreter;
    if (interpreter == null) return null;

    try {
      const double cropScale = 2.7;
      final cx = bboxX + bboxW / 2.0;
      final cy = bboxY + bboxH / 2.0;
      final halfW = (bboxW * cropScale / 2.0).ceil();
      final halfH = (bboxH * cropScale / 2.0).ceil();

      final x = (cx - halfW).round().clamp(0, fullImage.width - 1);
      final y = (cy - halfH).round().clamp(0, fullImage.height - 1);
      final w = (cx + halfW).round().clamp(x + 1, fullImage.width) - x;
      final h = (cy + halfH).round().clamp(y + 1, fullImage.height) - y;

      final nnCrop = img.copyCrop(fullImage, x: x, y: y, width: w, height: h);
      final nnResized = img.copyResize(
        nnCrop,
        width: 80,
        height: 80,
        interpolation: img.Interpolation.linear,
      );

      final input = Float32List(1 * 3 * 80 * 80);
      for (int row = 0; row < 80; row++) {
        for (int col = 0; col < 80; col++) {
          final p = nnResized.getPixel(col, row);
          var r = p.r.toDouble();
          var g = p.g.toDouble();
          var b = p.b.toDouble();
          if (toneGamma != null) {
            (r, g, b) = toneMapRgbPixel(r, g, b, toneGamma);
          }

          final base = row * 80 + col;
          input[0 * 80 * 80 + base] = b; // B
          input[1 * 80 * 80 + base] = g; // G
          input[2 * 80 * 80 + base] = r; // R
        }
      }

      final inputTensor = input.reshape([1, 3, 80, 80]);
      final output = List.filled(1 * 3, 0.0).reshape([1, 3]);
      interpreter.run(inputTensor, output);

      var scores = List<double>.from(output[0] as List);
      final sum = scores[0] + scores[1] + scores[2];
      final hasNegative = scores.any((s) => s < 0.0);
      if (hasNegative || (sum - 1.0).abs() > 0.05) {
        final maxVal = scores.reduce(max);
        final exps = scores.map((s) => exp(s - maxVal)).toList();
        final expSum = exps[0] + exps[1] + exps[2];
        scores = exps.map((e) => e / expSum).toList();
      }

      if (kDebugMode) {
        debugPrint(
          '[LivenessDetector] TFLite NN scores: print=${scores[0].toStringAsFixed(4)}, '
          'live=${scores[1].toStringAsFixed(4)}, replay=${scores[2].toStringAsFixed(4)}',
        );
      }
      return (scores[0], scores[1], scores[2]);
    } catch (e) {
      if (kDebugMode) {
        debugPrint('[LivenessDetector] TFLite NN inference error: $e');
      }
      return null;
    }
  }

  /// Runs the UIDAI 224x224 full-frame passive model and returns the spoof
  /// probability (sigmoid of the raw logit), or null if inference fails.
  double? _runUidaiLiveness(img.Image fullImage, {double? toneGamma}) {
    final interpreter = _uidaiInterpreter;
    if (interpreter == null) return null;

    try {
      final resized = img.copyResize(
        fullImage,
        width: uidaiInputSize,
        height: uidaiInputSize,
        interpolation: img.Interpolation.linear,
      );

      final input = Float32List(uidaiInputSize * uidaiInputSize * 3);
      var index = 0;
      for (var y = 0; y < uidaiInputSize; y++) {
        for (var x = 0; x < uidaiInputSize; x++) {
          final pixel = resized.getPixel(x, y);
          var r = pixel.r.toDouble();
          var g = pixel.g.toDouble();
          var b = pixel.b.toDouble();
          if (toneGamma != null) {
            (r, g, b) = toneMapRgbPixel(r, g, b, toneGamma);
          }
          input[index++] = r / 255.0;
          input[index++] = g / 255.0;
          input[index++] = b / 255.0;
        }
      }

      final inputTensor = input.reshape([1, uidaiInputSize, uidaiInputSize, 3]);
      final output = List.filled(1, 0.0).reshape([1, 1]);
      interpreter.run(inputTensor, output);

      final logit = ((output[0] as List)[0] as num).toDouble();
      return 1.0 / (1.0 + exp(-logit));
    } catch (e) {
      debugPrint('[LivenessDetector] UIDAI inference error: $e');
      return null;
    }
  }

  double _laplacianVariance(img.Image image) {
    final w = image.width;
    final h = image.height;
    if (w < 3 || h < 3) return 0.0;

    final gray = List<double>.filled(w * h, 0.0);
    for (int y = 0; y < h; y++) {
      for (int x = 0; x < w; x++) {
        final p = image.getPixel(x, y);
        gray[y * w + x] =
            0.299 * p.r.toDouble() +
            0.587 * p.g.toDouble() +
            0.114 * p.b.toDouble();
      }
    }

    double sum = 0.0;
    double sumSq = 0.0;
    int count = 0;

    for (int y = 1; y < h - 1; y++) {
      for (int x = 1; x < w - 1; x++) {
        final lap = gray[(y - 1) * w + x] +
            gray[(y + 1) * w + x] +
            gray[y * w + (x - 1)] +
            gray[y * w + (x + 1)] -
            4.0 * gray[y * w + x];
        sum += lap;
        sumSq += lap * lap;
        count++;
      }
    }

    if (count == 0) return 0.0;
    final mean = sum / count;
    return (sumSq / count) - (mean * mean);
  }

  double _colorDistributionScore(img.Image image) {
    final w = image.width;
    final h = image.height;

    double sumR = 0, sumG = 0, sumB = 0;
    double sumRSq = 0, sumGSq = 0, sumBSq = 0;
    int count = 0;

    for (int y = 0; y < h; y++) {
      for (int x = 0; x < w; x++) {
        final p = image.getPixel(x, y);
        final r = p.r.toDouble();
        final g = p.g.toDouble();
        final b = p.b.toDouble();
        sumR += r;
        sumG += g;
        sumB += b;
        sumRSq += r * r;
        sumGSq += g * g;
        sumBSq += b * b;
        count++;
      }
    }

    if (count == 0) return 0.0;

    final stdR = sqrt((sumRSq / count) - pow(sumR / count, 2)).clamp(0.0, 255.0);
    final stdG = sqrt((sumGSq / count) - pow(sumG / count, 2)).clamp(0.0, 255.0);
    final stdB = sqrt((sumBSq / count) - pow(sumB / count, 2)).clamp(0.0, 255.0);

    final avgStd = (stdR + stdG + stdB) / 3.0;
    return ((avgStd - 8.0) / 27.0).clamp(0.0, 1.0);
  }

  double _edgeDensityScore(img.Image image) {
    final w = image.width;
    final h = image.height;
    if (w < 3 || h < 3) return 0.5;

    int edgePixels = 0;
    int totalPixels = 0;

    for (int y = 1; y < h - 1; y++) {
      for (int x = 1; x < w - 1; x++) {
        final p = image.getPixel(x, y);
        final pR = image.getPixel(x + 1, y);
        final pD = image.getPixel(x, y + 1);

        final lum = 0.299 * p.r.toDouble() +
            0.587 * p.g.toDouble() +
            0.114 * p.b.toDouble();
        final lumR = 0.299 * pR.r.toDouble() +
            0.587 * pR.g.toDouble() +
            0.114 * pR.b.toDouble();
        final lumD = 0.299 * pD.r.toDouble() +
            0.587 * pD.g.toDouble() +
            0.114 * pD.b.toDouble();

        final gx = (lumR - lum).abs();
        final gy = (lumD - lum).abs();
        final gradient = gx + gy;

        if (gradient > 15.0) edgePixels++;
        totalPixels++;
      }
    }

    if (totalPixels == 0) return 0.5;

    final density = edgePixels / totalPixels;
    if (density < 0.05) {
      return (density / 0.05).clamp(0.0, 1.0);
    } else if (density > 0.55) {
      return (1.0 - (density - 0.55) / 0.20).clamp(0.0, 1.0);
    }
    return 1.0;
  }
}

// ---------------------------------------------------------------------------
// Active Screen-Flash Reflection Anti-Spoofing
// ---------------------------------------------------------------------------

/// Screen illumination colors emitted in randomized order during the brief
/// active reflection check.
enum FlashColor { red, blue }

extension FlashColorUi on FlashColor {
  /// High-output Red-Orange (`#FF4D00`, B=0) vs pure Cyan (`#00FFFF`, R=0)
  /// maximizes skin `(R - B)` swing and overall display irradiance.
  Color get screenColor => this == FlashColor.red
      ? const Color(0xFFFF4D00)
      : const Color(0xFF00FFFF);

  String get label => this == FlashColor.red ? 'Red' : 'Cyan';
}

/// Sampled mean RGB and diffuse skin zone `(R - B)` values from one camera
/// frame inside the detected face bounding box.
class SkinColorSample {
  final double meanR;
  final double meanG;
  final double meanB;
  final double meanLuma;
  final double foreheadRMinusB;
  final double leftCheekRMinusB;
  final double rightCheekRMinusB;

  const SkinColorSample({
    required this.meanR,
    required this.meanG,
    required this.meanB,
    required this.meanLuma,
    required this.foreheadRMinusB,
    required this.leftCheekRMinusB,
    required this.rightCheekRMinusB,
  });

  double get rMinusB => meanR - meanB;
}

/// Evaluation result of the randomized Red/Blue screen-flash reflection check.
class ScreenFlashResult {
  final bool passed;
  final bool sufficientData;
  final bool oppositeShift;
  final bool brightAmbient;
  final double deltaRB;
  final double normDeltaRB;
  final int positiveZones;
  final double avgLuma;
  final String? failureReason;

  const ScreenFlashResult({
    required this.passed,
    required this.sufficientData,
    required this.oppositeShift,
    required this.brightAmbient,
    required this.deltaRB,
    required this.normDeltaRB,
    required this.positiveZones,
    required this.avgLuma,
    this.failureReason,
  });

  @override
  String toString() =>
      'ScreenFlashResult(passed=$passed, deltaRB=${deltaRB.toStringAsFixed(2)}, '
      'norm=${normDeltaRB.toStringAsFixed(3)}, zones=$positiveZones/3, '
      'luma=${avgLuma.toStringAsFixed(1)}'
      '${failureReason != null ? ', reason=$failureReason' : ''})';
}

/// Plain plane descriptor so sampling helpers work with both `CameraImage`
/// streams and synthetic byte buffers in unit tests.
class RawImagePlane {
  final Uint8List bytes;
  final int bytesPerRow;
  final int? bytesPerPixel;

  const RawImagePlane({
    required this.bytes,
    required this.bytesPerRow,
    this.bytesPerPixel,
  });
}

/// Evaluates whether the face reflects randomized Red-Orange vs Cyan screen
/// light in real time (physics check that pre-recorded videos cannot fake).
class ScreenFlashAnalyzer {
  static const double minDeltaRB = 0.45;
  static const double minNormDeltaRB = 0.004;
  static const int minPositiveZones = 1;
  static const double brightAmbientThreshold = 190.0;

  late final List<FlashColor> sequence;
  final List<SkinColorSample> _redSamples = [];
  final List<SkinColorSample> _blueSamples = [];

  ScreenFlashAnalyzer({List<FlashColor>? sequence, Random? rng}) {
    if (sequence != null && sequence.length >= 2) {
      this.sequence = List<FlashColor>.unmodifiable(sequence);
    } else {
      final r = rng ?? Random.secure();
      this.sequence = r.nextBool()
          ? const [FlashColor.red, FlashColor.blue]
          : const [FlashColor.blue, FlashColor.red];
    }
  }

  int get redCount => _redSamples.length;
  int get blueCount => _blueSamples.length;

  void reset() {
    _redSamples.clear();
    _blueSamples.clear();
  }

  void addSample(FlashColor color, SkinColorSample sample) {
    if (color == FlashColor.red) {
      _redSamples.add(sample);
    } else {
      _blueSamples.add(sample);
    }
  }

  /// Evaluate collected samples across the two flash phases.
  ScreenFlashResult evaluate() {
    if (_redSamples.isEmpty || _blueSamples.isEmpty) {
      return const ScreenFlashResult(
        passed: false,
        sufficientData: false,
        oppositeShift: false,
        brightAmbient: false,
        deltaRB: 0.0,
        normDeltaRB: 0.0,
        positiveZones: 0,
        avgLuma: 0.0,
        failureReason: 'Light check incomplete — keep your face steady.',
      );
    }

    final redMean = _averageSamples(_redSamples);
    final blueMean = _averageSamples(_blueSamples);

    final deltaRB = redMean.rMinusB - blueMean.rMinusB;
    final avgLuma = 0.5 * (redMean.meanLuma + blueMean.meanLuma);
    final normDeltaRB = deltaRB / max(avgLuma, 30.0);

    final fhDiff = redMean.foreheadRMinusB - blueMean.foreheadRMinusB;
    final lcDiff = redMean.leftCheekRMinusB - blueMean.leftCheekRMinusB;
    final rcDiff = redMean.rightCheekRMinusB - blueMean.rightCheekRMinusB;
    final positiveZones =
        [fhDiff, lcDiff, rcDiff].where((d) => d > 0.25).length;

    // Color shifted in the opposite direction of our randomized flash order
    // — strong indicator of a playing video shifting colors independently.
    if (deltaRB < -1.0) {
      return ScreenFlashResult(
        passed: false,
        sufficientData: true,
        oppositeShift: true,
        brightAmbient: false,
        deltaRB: deltaRB,
        normDeltaRB: normDeltaRB,
        positiveZones: positiveZones,
        avgLuma: avgLuma,
        failureReason: 'Screen replay detected (light reflection mismatch).',
      );
    }

    // In direct bright sunlight, phone screen brightness is drowned out; defer
    // to strong neural passive models without blocking outdoor live faces.
    if (avgLuma >= brightAmbientThreshold) {
      return ScreenFlashResult(
        passed: deltaRB >= 0.0,
        sufficientData: true,
        oppositeShift: false,
        brightAmbient: true,
        deltaRB: deltaRB,
        normDeltaRB: normDeltaRB,
        positiveZones: positiveZones,
        avgLuma: avgLuma,
        failureReason:
            deltaRB >= 0.0 ? null : 'Light check failed in bright glare.',
      );
    }

    final passed =
        deltaRB >= minDeltaRB &&
        normDeltaRB >= minNormDeltaRB &&
        positiveZones >= minPositiveZones;

    return ScreenFlashResult(
      passed: passed,
      sufficientData: true,
      oppositeShift: false,
      brightAmbient: false,
      deltaRB: deltaRB,
      normDeltaRB: normDeltaRB,
      positiveZones: positiveZones,
      avgLuma: avgLuma,
      failureReason: passed
          ? null
          : 'No live light reflection detected — raise screen brightness slightly and avoid screen replay.',
    );
  }

  static SkinColorSample _averageSamples(List<SkinColorSample> samples) {
    double r = 0, g = 0, b = 0, y = 0, fh = 0, lc = 0, rc = 0;
    for (final s in samples) {
      r += s.meanR;
      g += s.meanG;
      b += s.meanB;
      y += s.meanLuma;
      fh += s.foreheadRMinusB;
      lc += s.leftCheekRMinusB;
      rc += s.rightCheekRMinusB;
    }
    final n = samples.length.toDouble();
    return SkinColorSample(
      meanR: r / n,
      meanG: g / n,
      meanB: b / n,
      meanLuma: y / n,
      foreheadRMinusB: fh / n,
      leftCheekRMinusB: lc / n,
      rightCheekRMinusB: rc / n,
    );
  }

  /// Convenience wrapper for [CameraImage] streams.
  static SkinColorSample? sampleSkinFromCameraImage(
    CameraImage image, {
    required Rect uprightBbox,
    required int sensorOrientation,
  }) {
    final planes = image.planes
        .map(
          (p) => RawImagePlane(
            bytes: p.bytes,
            bytesPerRow: p.bytesPerRow,
            bytesPerPixel: p.bytesPerPixel,
          ),
        )
        .toList();
    return sampleSkinFromPlanes(
      planes: planes,
      imageWidth: image.width,
      imageHeight: image.height,
      isBgra: image.format.group == ImageFormatGroup.bgra8888,
      uprightBbox: uprightBbox,
      sensorOrientation: sensorOrientation,
    );
  }

  /// Samples forehead, left cheek, and right cheek RGB/luma directly from raw
  /// camera image planes, mapping upright ML Kit [uprightBbox] coordinates back
  /// to raw sensor buffer coordinates for [sensorOrientation] (0/90/180/270).
  static SkinColorSample? sampleSkinFromPlanes({
    required List<RawImagePlane> planes,
    required int imageWidth,
    required int imageHeight,
    required bool isBgra,
    required Rect uprightBbox,
    required int sensorOrientation,
  }) {
    if (planes.isEmpty || imageWidth <= 0 || imageHeight <= 0) return null;
    if (uprightBbox.width < 20 || uprightBbox.height < 20) return null;

    final normalizedRot = ((sensorOrientation % 360) + 360) % 360;
    final swapAxes = normalizedRot == 90 || normalizedRot == 270;
    final uprightW = swapAxes ? imageHeight : imageWidth;
    final uprightH = swapAxes ? imageWidth : imageHeight;

    final fh = _sampleZone(
      planes: planes,
      imageWidth: imageWidth,
      imageHeight: imageHeight,
      uprightW: uprightW,
      uprightH: uprightH,
      isBgra: isBgra,
      sensorRot: normalizedRot,
      bbox: uprightBbox,
      fxMin: 0.34,
      fxMax: 0.66,
      fyMin: 0.14,
      fyMax: 0.28,
    );
    final lc = _sampleZone(
      planes: planes,
      imageWidth: imageWidth,
      imageHeight: imageHeight,
      uprightW: uprightW,
      uprightH: uprightH,
      isBgra: isBgra,
      sensorRot: normalizedRot,
      bbox: uprightBbox,
      fxMin: 0.18,
      fxMax: 0.36,
      fyMin: 0.50,
      fyMax: 0.68,
    );
    final rc = _sampleZone(
      planes: planes,
      imageWidth: imageWidth,
      imageHeight: imageHeight,
      uprightW: uprightW,
      uprightH: uprightH,
      isBgra: isBgra,
      sensorRot: normalizedRot,
      bbox: uprightBbox,
      fxMin: 0.64,
      fxMax: 0.82,
      fyMin: 0.50,
      fyMax: 0.68,
    );

    if (fh == null || lc == null || rc == null) return null;

    return SkinColorSample(
      meanR: (fh.$1 + lc.$1 + rc.$1) / 3.0,
      meanG: (fh.$2 + lc.$2 + rc.$2) / 3.0,
      meanB: (fh.$3 + lc.$3 + rc.$3) / 3.0,
      meanLuma: (fh.$4 + lc.$4 + rc.$4) / 3.0,
      foreheadRMinusB: fh.$1 - fh.$3,
      leftCheekRMinusB: lc.$1 - lc.$3,
      rightCheekRMinusB: rc.$1 - rc.$3,
    );
  }

  /// Maps upright ML Kit pixel coordinates `(ux, uy)` back to raw sensor
  /// coordinates `(rx, ry)` for [sensorRot] in `{0, 90, 180, 270}`.
  static (int, int) mapUprightToRawSensor({
    required int ux,
    required int uy,
    required int imageWidth,
    required int imageHeight,
    required int sensorRot,
  }) {
    switch (sensorRot) {
      case 90:
        return (
          uy.clamp(0, imageWidth - 1),
          (imageHeight - 1 - ux).clamp(0, imageHeight - 1),
        );
      case 180:
        return (
          (imageWidth - 1 - ux).clamp(0, imageWidth - 1),
          (imageHeight - 1 - uy).clamp(0, imageHeight - 1),
        );
      case 270:
        return (
          (imageWidth - 1 - uy).clamp(0, imageWidth - 1),
          ux.clamp(0, imageHeight - 1),
        );
      case 0:
      default:
        return (
          ux.clamp(0, imageWidth - 1),
          uy.clamp(0, imageHeight - 1),
        );
    }
  }

  /// Returns `(meanR, meanG, meanB, meanLuma)` for a normalized box inside [bbox].
  static (double, double, double, double)? _sampleZone({
    required List<RawImagePlane> planes,
    required int imageWidth,
    required int imageHeight,
    required int uprightW,
    required int uprightH,
    required bool isBgra,
    required int sensorRot,
    required Rect bbox,
    required double fxMin,
    required double fxMax,
    required double fyMin,
    required double fyMax,
  }) {
    const grid = 4;
    double sumR = 0, sumG = 0, sumB = 0, sumY = 0;
    int count = 0;

    for (int gy = 0; gy < grid; gy++) {
      final fy = fyMin + (fyMax - fyMin) * ((gy + 0.5) / grid);
      final uy = (bbox.top + fy * bbox.height).round().clamp(0, uprightH - 1);
      for (int gx = 0; gx < grid; gx++) {
        final fx = fxMin + (fxMax - fxMin) * ((gx + 0.5) / grid);
        final ux = (bbox.left + fx * bbox.width).round().clamp(0, uprightW - 1);

        final (rx, ry) = mapUprightToRawSensor(
          ux: ux,
          uy: uy,
          imageWidth: imageWidth,
          imageHeight: imageHeight,
          sensorRot: sensorRot,
        );

        final rgbY = _readPixelRgbY(
          planes: planes,
          width: imageWidth,
          height: imageHeight,
          isBgra: isBgra,
          x: rx,
          y: ry,
        );
        if (rgbY != null) {
          sumR += rgbY.$1;
          sumG += rgbY.$2;
          sumB += rgbY.$3;
          sumY += rgbY.$4;
          count++;
        }
      }
    }

    if (count == 0) return null;
    return (sumR / count, sumG / count, sumB / count, sumY / count);
  }

  static (double, double, double, double)? _readPixelRgbY({
    required List<RawImagePlane> planes,
    required int width,
    required int height,
    required bool isBgra,
    required int x,
    required int y,
  }) {
    if (isBgra && planes.length == 1) {
      final p = planes[0];
      final bpp = p.bytesPerPixel ?? 4;
      final idx = y * p.bytesPerRow + x * bpp;
      if (idx + 2 >= p.bytes.length) return null;
      final b = p.bytes[idx].toDouble();
      final g = p.bytes[idx + 1].toDouble();
      final r = p.bytes[idx + 2].toDouble();
      final luma = 0.299 * r + 0.587 * g + 0.114 * b;
      return (r, g, b, luma);
    }

    final yPlane = planes[0];
    final yIdx = y * yPlane.bytesPerRow + x * (yPlane.bytesPerPixel ?? 1);
    if (yIdx >= yPlane.bytes.length) return null;
    final yVal = yPlane.bytes[yIdx].toDouble();

    late final double uVal;
    late final double vVal;

    if (planes.length == 1) {
      // Packed single-plane NV21 (Y plane followed by interleaved V, U pairs).
      final yStride = yPlane.bytesPerRow;
      final uvIdx = height * yStride + (y >> 1) * yStride + (x & ~1);
      if (uvIdx + 1 >= yPlane.bytes.length) return null;
      vVal = yPlane.bytes[uvIdx].toDouble();
      uVal = yPlane.bytes[uvIdx + 1].toDouble();
    } else if (planes.length == 2) {
      // 2-plane NV21 (Y in plane 0, interleaved V, U in plane 1).
      final uvPlane = planes[1];
      final uvStride = uvPlane.bytesPerPixel ?? 2;
      final uvIdx = (y >> 1) * uvPlane.bytesPerRow + (x >> 1) * uvStride;
      if (uvIdx + 1 >= uvPlane.bytes.length) return null;
      vVal = uvPlane.bytes[uvIdx].toDouble();
      uVal = uvPlane.bytes[uvIdx + 1].toDouble();
    } else {
      // 3-plane YUV_420_888 (Y, U, V).
      final uPlane = planes[1];
      final vPlane = planes[2];
      final uIdx = (y >> 1) * uPlane.bytesPerRow + (x >> 1) * (uPlane.bytesPerPixel ?? 1);
      final vIdx = (y >> 1) * vPlane.bytesPerRow + (x >> 1) * (vPlane.bytesPerPixel ?? 1);
      if (uIdx >= uPlane.bytes.length || vIdx >= vPlane.bytes.length) return null;
      uVal = uPlane.bytes[uIdx].toDouble();
      vVal = vPlane.bytes[vIdx].toDouble();
    }

    final vf = vVal - 128.0;
    final uf = uVal - 128.0;
    final r = (yVal + 1.402 * vf).clamp(0.0, 255.0);
    final g = (yVal - 0.344136 * uf - 0.714136 * vf).clamp(0.0, 255.0);
    final b = (yVal + 1.772 * uf).clamp(0.0, 255.0);
    return (r, g, b, yVal);
  }
}
