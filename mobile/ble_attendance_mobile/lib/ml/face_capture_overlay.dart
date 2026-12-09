import 'dart:async';
import 'dart:math';

import 'package:camera/camera.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:google_mlkit_face_detection/google_mlkit_face_detection.dart';

import 'camera_lighting_tuner.dart';
import 'liveness_detector.dart';

/// Temporarily maximizes window brightness and locks camera auto-exposure
/// during the Stage 2 Red/Cyan reflection check, then restores both.
class ScreenFlashBrightnessController {
  static const MethodChannel _channel = MethodChannel(
    'ble_attendance_mobile/screen_brightness',
  );

  /// Boosts app window brightness to 100% and locks camera AE via [tuner] (or
  /// directly on [camera]) so exposure stays fixed across Red and Cyan phases.
  static Future<void> beginFlashEnvironment({
    CameraController? camera,
    CameraLightingTuner? tuner,
  }) async {
    await boostToMax();
    if (tuner != null) {
      await tuner.lockExposureForFlash();
    } else if (camera != null && camera.value.isInitialized) {
      try {
        await camera.setExposureMode(ExposureMode.locked);
      } catch (_) {}
    }
  }

  /// Restores user window brightness and returns camera AE to auto mode.
  static Future<void> endFlashEnvironment({
    CameraController? camera,
    CameraLightingTuner? tuner,
  }) async {
    await restore();
    if (tuner != null) {
      await tuner.unlockExposureAfterFlash();
    } else if (camera != null && camera.value.isInitialized) {
      try {
        await camera.setExposureMode(ExposureMode.auto);
      } catch (_) {}
    }
  }

  /// Requests native max window brightness without requiring system settings permission.
  static Future<void> boostToMax() async {
    try {
      await _channel.invokeMethod<void>('boostMax');
    } on MissingPluginException {
      // Safe no-op in widget/unit tests and unsupported platforms.
    } catch (_) {}
  }

  /// Restores the window brightness saved before [boostToMax].
  static Future<void> restore() async {
    try {
      await _channel.invokeMethod<void>('restore');
    } on MissingPluginException {
      // Safe no-op in widget/unit tests and unsupported platforms.
    } catch (_) {}
  }
}

/// Combined result of one live stream frame: ML Kit detection, face-aware
/// luminance diagnostics, and auto-exposure tuning status.
class StreamFrameEvaluation {
  const StreamFrameEvaluation({
    required this.feedback,
    required this.luminanceMetrics,
    required this.exposureSettling,
  });

  final LivenessStreamFeedback feedback;
  final FaceLuminanceMetrics luminanceMetrics;
  final bool exposureSettling;
}

/// Runs ML Kit face detection, face-region luminance sampling, closed-loop
/// camera AE/AF tuning, and liveness stream gating in a single shared pass.
Future<StreamFrameEvaluation?> evaluateStreamFrameWithTuning({
  required CameraImage image,
  required CameraController controller,
  required FaceDetector faceDetector,
  required LivenessDetector livenessDetector,
  required CameraLightingTuner lightingTuner,
}) async {
  final inputImage = LivenessDetector.inputImageFromCameraImage(
    image: image,
    camera: controller.description,
  );
  if (inputImage == null) return null;

  final faces = await faceDetector.processImage(inputImage);
  final sensorOrientation = controller.description.sensorOrientation;
  final normalizedRot = ((sensorOrientation % 360) + 360) % 360;
  final swapAxes = normalizedRot == 90 || normalizedRot == 270;
  final uprightW = swapAxes ? image.height : image.width;
  final uprightH = swapAxes ? image.width : image.height;
  final singleBbox = faces.length == 1 ? faces.first.boundingBox : null;

  final metrics = LivenessDetector.analyzeStreamLuminance(
    image,
    uprightBbox: singleBbox,
    sensorOrientation: sensorOrientation,
  );

  final tuningTriggered = await lightingTuner.tuneFromFrame(
    metrics,
    uprightBbox: singleBbox,
    uprightW: uprightW,
    uprightH: uprightH,
  );

  final feedback = livenessDetector.processStreamFrame(
    faces: faces,
    imageWidth: image.width,
    imageHeight: image.height,
    luminance: metrics.frameLuma,
    faceLuminance: metrics.hasFace ? metrics.faceLuma : null,
  );

  return StreamFrameEvaluation(
    feedback: feedback,
    luminanceMetrics: metrics,
    exposureSettling: tuningTriggered || lightingTuner.isSettling,
  );
}

/// Resolves the user-facing stream status message, surfacing active camera
/// lighting calibration instead of premature failure hints while EV settles.
String resolveStreamStatusMessage(StreamFrameEvaluation eval) {
  final feedback = eval.feedback;
  if (eval.exposureSettling &&
      (feedback.status == LivenessStreamStatus.tooBright ||
          feedback.status == LivenessStreamStatus.tooDark ||
          feedback.passiveReady ||
          feedback.status == LivenessStreamStatus.passed)) {
    return eval.luminanceMetrics.isHighLight
        ? 'Adjusting camera for bright light…'
        : 'Adjusting camera lighting…';
  }
  return feedback.message;
}

/// Resolves oval guide border color consistently across face registration and
/// attendance verification screens.
Color resolveLivenessOverlayColor(
  LivenessStreamFeedback? feedback, {
  bool success = false,
  bool failed = false,
  FlashColor? activeFlash,
}) {
  if (success) return const Color(0xFF16A34A);
  if (failed) return Colors.red;
  if (activeFlash != null) return activeFlash.screenColor;
  if (feedback == null) return Colors.white54;

  switch (feedback.status) {
    case LivenessStreamStatus.passed:
      return const Color(0xFF16A34A);
    case LivenessStreamStatus.blinkInProgress:
      return Colors.cyanAccent;
    case LivenessStreamStatus.faceReady:
      return Colors.lightBlueAccent;
    case LivenessStreamStatus.tooFar:
    case LivenessStreamStatus.tooClose:
    case LivenessStreamStatus.lookStraight:
    case LivenessStreamStatus.tiltHead:
    case LivenessStreamStatus.offCenter:
      return Colors.amber;
    case LivenessStreamStatus.noFace:
      return Colors.white54;
    case LivenessStreamStatus.multipleFaces:
    case LivenessStreamStatus.tooDark:
    case LivenessStreamStatus.tooBright:
      return Colors.redAccent;
    case LivenessStreamStatus.initialising:
      return Colors.white54;
  }
}

/// Coordinates the 2-phase randomized Red-Orange/Cyan screen-flash
/// reflection sequence over an active [CameraController] image stream.
class ScreenFlashCoordinator {
  ScreenFlashCoordinator({
    required this.onPhaseColorChanged,
    required this.onCompleted,
    this.warmupMs = 380,
    this.minPhaseMs = 850,
    this.maxPhaseMs = 1400,
    this.targetSamplesPerPhase = 5,
  });

  final void Function(FlashColor? color, int phaseIndex, int totalPhases)
      onPhaseColorChanged;
  final void Function(ScreenFlashResult result) onCompleted;

  final int warmupMs;
  final int minPhaseMs;
  final int maxPhaseMs;
  final int targetSamplesPerPhase;

  ScreenFlashAnalyzer? _analyzer;
  Timer? _phaseTimer;
  DateTime? _phaseStartedAt;
  int _phaseIndex = 0;
  bool _active = false;

  bool get isActive => _active;
  FlashColor? get currentColor =>
      (_active && _analyzer != null && _phaseIndex < _analyzer!.sequence.length)
          ? _analyzer!.sequence[_phaseIndex]
          : null;

  void start({ScreenFlashAnalyzer? customAnalyzer}) {
    cancel();
    _analyzer = customAnalyzer ?? ScreenFlashAnalyzer();
    _phaseIndex = 0;
    _active = true;
    _beginPhase(0);
  }

  void cancel() {
    _phaseTimer?.cancel();
    _phaseTimer = null;
    _active = false;
    _phaseStartedAt = null;
  }

  void dispose() {
    cancel();
  }

  void _beginPhase(int index) {
    final analyzer = _analyzer;
    if (!_active || analyzer == null || index >= analyzer.sequence.length) {
      _finish();
      return;
    }
    _phaseIndex = index;
    _phaseStartedAt = DateTime.now();
    onPhaseColorChanged(
      analyzer.sequence[index],
      index,
      analyzer.sequence.length,
    );

    _phaseTimer?.cancel();
    _phaseTimer = Timer(Duration(milliseconds: maxPhaseMs), () {
      if (_active && _phaseIndex == index) {
        _advancePhase();
      }
    });
  }

  void _advancePhase() {
    final analyzer = _analyzer;
    if (!_active || analyzer == null) return;
    final nextIndex = _phaseIndex + 1;
    if (nextIndex >= analyzer.sequence.length) {
      _finish();
    } else {
      _beginPhase(nextIndex);
    }
  }

  void _finish() {
    if (!_active) return;
    _phaseTimer?.cancel();
    _phaseTimer = null;
    _active = false;
    _phaseStartedAt = null;
    onPhaseColorChanged(null, 0, 2);
    final result = (_analyzer ?? ScreenFlashAnalyzer()).evaluate();
    onCompleted(result);
  }

  /// Processes one camera stream frame during an active flash phase.
  void handleStreamFrame(
    CameraImage image, {
    required Rect lastFaceBbox,
    required int sensorOrientation,
  }) {
    final analyzer = _analyzer;
    final startedAt = _phaseStartedAt;
    final color = currentColor;
    if (!_active || analyzer == null || startedAt == null || color == null) {
      return;
    }

    final elapsedMs = DateTime.now().difference(startedAt).inMilliseconds;
    if (elapsedMs < warmupMs) return;

    final sample = ScreenFlashAnalyzer.sampleSkinFromCameraImage(
      image,
      uprightBbox: lastFaceBbox,
      sensorOrientation: sensorOrientation,
    );
    if (sample != null) {
      analyzer.addSample(color, sample);
    }

    final count =
        color == FlashColor.red ? analyzer.redCount : analyzer.blueCount;
    if (elapsedMs >= minPhaseMs && count >= targetSamplesPerPhase) {
      _advancePhase();
    }
  }
}

/// Enforces passive/neural anti-spoofing together with active Red-Orange/Cyan
/// screen reflection so blinking videos or printed photos cannot bypass check.
///
/// Combines EV-based sunlight awareness (`cameraEv <= -0.75`) with bright-indoor
/// positive reflection calibration and strong dual-neural verification.
///
/// Returns `null` when checks pass, or a user-facing failure reason with brief
/// diagnostics.
String? evaluateCombinedLiveness(
  LivenessResult stillLiveness,
  ScreenFlashResult? flashResult, {
  double cameraEv = 0.0,
}) {
  final uStr = stillLiveness.liveScore.toStringAsFixed(2);
  final sfStr = stillLiveness.nnLiveScore != null
      ? ', sf=${stillLiveness.nnLiveScore!.toStringAsFixed(2)}'
      : '';

  if (!stillLiveness.isLive) {
    return 'Liveness check failed (${stillLiveness.spoofType}; u=$uStr$sfStr). '
        'Hold a real live face steadily in the oval.';
  }

  if (flashResult == null || !flashResult.sufficientData) {
    return 'Light reflection check incomplete — keep steady in the oval.';
  }

  final dfStr = flashResult.deltaRB.toStringAsFixed(2);
  final lumaStr = flashResult.avgLuma.toStringAsFixed(0);
  final evStr = '${cameraEv >= 0 ? '+' : ''}${cameraEv.toStringAsFixed(2)}';

  if (flashResult.oppositeShift) {
    return 'Screen replay detected (df=$dfStr, luma=$lumaStr, ev=$evStr, u=$uStr$sfStr). Avoid screen playback.';
  }

  // Outdoor sunlight can either saturate luma (>= 190) OR force CameraLightingTuner
  // to pull EV significantly negative (<= -0.75 EV), lowering luma while ambient
  // sunlight still drowns out the phone screen flash.
  final isHighAmbientSunlight = flashResult.brightAmbient || cameraEv <= -0.75;
  if (isHighAmbientSunlight) {
    if (flashResult.deltaRB < -0.35) {
      return 'Unclear light reflection in glare (df=$dfStr, ev=$evStr, u=$uStr). Move slightly into shade and retry.';
    }
    if (stillLiveness.uidaiAttempted && stillLiveness.liveScore < 0.94) {
      return 'Unclear liveness in bright glare (u=$uStr). Move slightly into shade and retry.';
    }
    if (stillLiveness.nnLiveScore != null &&
        stillLiveness.nnLiveScore! < 0.45 &&
        stillLiveness.spoofReplayScore >= 0.40) {
      return 'Unclear liveness in bright glare (u=$uStr$sfStr). Move slightly into shade and retry.';
    }
    return null;
  }

  if (flashResult.passed) {
    return null;
  }

  // In high-intensity tubelight rooms where camera AE keeps avgLuma 155..189
  // around EV ~ 0 while dampening deltaRB, accept positive multi-zone shifts
  // when both neural anti-spoofing models independently agree live.
  final brightIndoorPositive =
      flashResult.avgLuma >= 155.0 &&
      flashResult.deltaRB >= 0.25 &&
      flashResult.positiveZones >= 1 &&
      stillLiveness.uidaiAttempted &&
      stillLiveness.liveScore >= 0.94 &&
      (stillLiveness.nnLiveScore == null ||
          (stillLiveness.nnLiveScore! >= 0.55 &&
              stillLiveness.spoofReplayScore < 0.25));

  if (brightIndoorPositive) {
    return null;
  }

  // Fallback near noise floor (-0.4 .. +0.45) when both neural models confirm
  // live with high margin.
  final dualNeuralStrong =
      flashResult.deltaRB >= -0.4 &&
      stillLiveness.uidaiAttempted &&
      stillLiveness.liveScore >= 0.96 &&
      (stillLiveness.nnLiveScore == null ||
          (stillLiveness.nnLiveScore! >= 0.65 &&
              stillLiveness.spoofReplayScore < 0.25));

  if (dualNeuralStrong) {
    return null;
  }

  return 'No live light reflection detected (df=$dfStr, luma=$lumaStr, ev=$evStr, z=${flashResult.positiveZones}/3, u=$uStr$sfStr). '
      'Hold steady and retry.';
}

/// Top guidance banner used on both registration and verification screens.
class LivenessGuidanceBanner extends StatelessWidget {
  const LivenessGuidanceBanner({
    super.key,
    required this.activeFlash,
    required this.title,
    required this.subtitle,
  });

  final FlashColor? activeFlash;
  final String title;
  final String subtitle;

  @override
  Widget build(BuildContext context) {
    final borderColor = activeFlash != null
        ? activeFlash!.screenColor
        : Colors.lightBlueAccent.withAlpha(180);

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: Colors.black.withAlpha(195),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: borderColor, width: 1.4),
      ),
      child: Row(
        children: [
          Icon(
            activeFlash != null
                ? Icons.wb_incandescent_rounded
                : Icons.verified_user_rounded,
            color: activeFlash != null
                ? activeFlash!.screenColor
                : Colors.lightBlueAccent,
            size: 20,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  activeFlash != null ? 'Checking Live Light Reflection' : title,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 12,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                Text(
                  activeFlash != null
                      ? 'Keep face steady for a moment…'
                      : subtitle,
                  style: const TextStyle(
                    color: Colors.white70,
                    fontSize: 10,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// Draws the face alignment oval, progress arc, and full-screen bright
/// illumination surround during active screen-flash verification.
class FaceOvalOverlayPainter extends CustomPainter {
  FaceOvalOverlayPainter({
    required this.color,
    this.progress = 0.0,
    this.activeFlash,
  });

  final Color color;
  final double progress;
  final FlashColor? activeFlash;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final isFlashing = activeFlash != null;
    final ovalRect = Rect.fromCenter(
      center: Offset(size.width / 2, size.height * 0.42),
      width: size.width * (isFlashing ? 0.44 : 0.54),
      height: size.height * (isFlashing ? 0.35 : 0.43),
    );

    final bgPaint = Paint()
      ..color = isFlashing
          ? activeFlash!.screenColor
          : Colors.black.withAlpha(130);
    final ovalPath = Path()..addOval(ovalRect);
    final bgPath = Path()
      ..addRect(rect)
      ..addPath(ovalPath, Offset.zero);
    bgPath.fillType = PathFillType.evenOdd;
    canvas.drawPath(bgPath, bgPaint);

    // Strong colored wash over the oval interior boosts diffuse light output
    // during Stage 2 while keeping the silhouette faintly visible.
    if (isFlashing) {
      final washPaint = Paint()
        ..color = activeFlash!.screenColor.withAlpha(155);
      canvas.drawOval(ovalRect, washPaint);
    }

    final borderPaint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = isFlashing ? 5.0 : 3.5;
    canvas.drawOval(ovalRect, borderPaint);

    if (progress > 0.0 && progress < 1.0) {
      final progressPaint = Paint()
        ..color = Colors.white
        ..style = PaintingStyle.stroke
        ..strokeWidth = 4.5
        ..strokeCap = StrokeCap.round;

      final sweepAngle = 2 * pi * progress;
      canvas.drawArc(ovalRect, -pi / 2, sweepAngle, false, progressPaint);
    }
  }

  @override
  bool shouldRepaint(covariant FaceOvalOverlayPainter old) =>
      old.color != color ||
      old.progress != progress ||
      old.activeFlash != activeFlash;
}

/// Compact diagnostic chip displaying live camera auto-tuning & luminance metrics.
class LightingTelemetryChip extends StatelessWidget {
  const LightingTelemetryChip({
    super.key,
    required this.metrics,
    required this.evOffset,
    required this.supportsEv,
    required this.hasUidai,
  });

  final FaceLuminanceMetrics? metrics;
  final double evOffset;
  final bool supportsEv;
  final bool hasUidai;

  @override
  Widget build(BuildContext context) {
    final lumaStr =
        metrics != null ? metrics!.faceLuma.toStringAsFixed(0) : '--';
    final frameStr =
        metrics != null ? metrics!.frameLuma.toStringAsFixed(0) : '--';
    final clipPct = metrics != null
        ? '${(metrics!.highlightClipRatio * 100).toStringAsFixed(0)}%'
        : '--';
    final evStr = supportsEv
        ? '${evOffset >= 0 ? '+' : ''}${evOffset.toStringAsFixed(2)} EV'
        : 'EV n/a';

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: Colors.black.withAlpha(175),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: Colors.white24),
      ),
      child: Text(
        'Face: $lumaStr  •  Frame: $frameStr  •  Clip: $clipPct  •  $evStr  •  ${hasUidai ? 'UIDAI+SF' : 'Blink+SF'}',
        textAlign: TextAlign.center,
        style: const TextStyle(
          color: Colors.white70,
          fontSize: 10.5,
          fontFeatures: [FontFeature.tabularFigures()],
        ),
      ),
    );
  }
}
