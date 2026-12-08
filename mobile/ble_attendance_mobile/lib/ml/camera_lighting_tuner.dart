import 'dart:ui';

import 'package:camera/camera.dart';
import 'package:flutter/foundation.dart';

/// Luminance and clipping diagnostics sampled from a camera stream frame.
class FaceLuminanceMetrics {
  final double frameLuma;
  final double faceLuma;
  final double highlightClipRatio;
  final double shadowRatio;
  final bool hasFace;

  const FaceLuminanceMetrics({
    required this.frameLuma,
    required this.faceLuma,
    required this.highlightClipRatio,
    required this.shadowRatio,
    required this.hasFace,
  });

  /// True when the face region is too bright or blowing out highlights.
  bool get isHighLight => faceLuma > 158.0 || highlightClipRatio >= 0.08;

  /// True when highlights are severely clipped (harsh sun/glare).
  bool get isSevereOverexposure =>
      faceLuma > 195.0 || highlightClipRatio >= 0.16;

  /// True when the face region is underexposed or crushed in shadow.
  bool get isLowLight => faceLuma < 102.0 || shadowRatio >= 0.25;

  /// True when exposure sits in the ideal dynamic range for face matching.
  bool get isInSweetSpot =>
      faceLuma >= 102.0 && faceLuma <= 158.0 && highlightClipRatio < 0.08;

  @override
  String toString() =>
      'FaceLuminanceMetrics(frame=${frameLuma.toStringAsFixed(1)}, '
      'face=${faceLuma.toStringAsFixed(1)}, '
      'clip=${(highlightClipRatio * 100).toStringAsFixed(1)}%, '
      'shadow=${(shadowRatio * 100).toStringAsFixed(1)}%)';
}

/// Automatically tunes camera metering, focus, and exposure compensation (EV)
/// during live face capture to prevent highlight clipping in high-luminous
/// environments and underexposure in backlit/dim rooms.
///
/// All hardware calls fail gracefully on devices or emulators that do not
/// support manual AE/AF controls.
class CameraLightingTuner {
  CameraLightingTuner({
    this.evCooldownMs = 450,
    this.meteringCooldownMs = 900,
    this.maxSettleWaitMs = 1400,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  static const double targetLuma = 130.0;
  static const double minSweetLuma = 102.0;
  static const double maxSweetLuma = 158.0;
  static const double maxAcceptableClipRatio = 0.08;

  final int evCooldownMs;
  final int meteringCooldownMs;
  final int maxSettleWaitMs;
  final DateTime Function() _clock;

  CameraController? _controller;
  double _minEv = 0.0;
  double _maxEv = 0.0;
  double _stepSize = 0.0;
  double _currentEv = 0.0;
  bool _supportsEv = false;
  bool _isTuningEv = false;
  bool _isUpdatingPoint = false;

  Offset? _lastMeteringPoint;
  DateTime? _lastEvAdjustedAt;
  DateTime? _lastPointUpdatedAt;
  DateTime? _settlingStartedAt;

  double get currentEv => _currentEv;
  double get minEv => _minEv;
  double get maxEv => _maxEv;
  bool get supportsExposureOffset => _supportsEv;

  /// True when the camera is actively stepping EV to recover from over/under
  /// exposure and has not exceeded [maxSettleWaitMs].
  bool get isSettling {
    if (!_supportsEv) return false;
    final started = _settlingStartedAt;
    final adjusted = _lastEvAdjustedAt;
    if (started == null || adjusted == null) return false;
    final now = _clock();
    if (now.difference(started).inMilliseconds >= maxSettleWaitMs) {
      return false;
    }
    return now.difference(adjusted).inMilliseconds < evCooldownMs;
  }

  /// Queries hardware exposure bounds and initializes AE/AF on the oval guide.
  Future<void> init(CameraController controller) async {
    _controller = controller;
    _currentEv = 0.0;
    _lastEvAdjustedAt = null;
    _lastPointUpdatedAt = null;
    _settlingStartedAt = null;
    _lastMeteringPoint = null;

    try {
      await controller.setFlashMode(FlashMode.off);
    } catch (_) {}

    try {
      await controller.setExposureMode(ExposureMode.auto);
    } catch (_) {}

    try {
      await controller.setFocusMode(FocusMode.auto);
    } catch (_) {}

    try {
      _minEv = await controller.getMinExposureOffset();
      _maxEv = await controller.getMaxExposureOffset();
      _stepSize = await controller.getExposureOffsetStepSize();
      _supportsEv = _maxEv > _minEv && (_maxEv - _minEv) >= 0.1;
      if (_supportsEv) {
        _currentEv = 0.0.clamp(_minEv, _maxEv).toDouble();
        await controller.setExposureOffset(_currentEv);
      }
    } catch (e) {
      debugPrint('[CameraLightingTuner] EV capability query failed: $e');
      _supportsEv = false;
      _minEv = 0.0;
      _maxEv = 0.0;
      _stepSize = 0.0;
    }

    await _applyMeteringPoint(controller, const Offset(0.5, 0.42));
  }

  void dispose() {
    _controller = null;
  }

  /// Computes normalized preview-space metering coordinates from an upright
  /// face bounding box, mirroring X for front cameras to match PreviewView.
  static Offset computeMeteringPoint({
    required Rect uprightBbox,
    required int uprightW,
    required int uprightH,
    required CameraLensDirection lensDirection,
  }) {
    if (uprightW <= 0 || uprightH <= 0) {
      return const Offset(0.5, 0.42);
    }
    double nx = (uprightBbox.center.dx / uprightW).clamp(0.15, 0.85);
    final ny = (uprightBbox.center.dy / uprightH).clamp(0.15, 0.85);
    if (lensDirection == CameraLensDirection.front) {
      nx = 1.0 - nx;
    }
    return Offset(nx, ny);
  }

  /// Computes the next quantized EV offset for [metrics] using damped closed-loop
  /// feedback so the camera reduces highlight glare without oscillating.
  static double computeNextExposureOffset({
    required FaceLuminanceMetrics metrics,
    required double currentEv,
    required double minEv,
    required double maxEv,
    double stepSize = 0.0,
  }) {
    if (maxEv <= minEv) return currentEv;

    double delta = 0.0;
    if (metrics.highlightClipRatio >= 0.16 || metrics.faceLuma > 200.0) {
      // Strong glare / direct light: pull exposure down decisively.
      delta = -0.60;
    } else if (metrics.highlightClipRatio >= maxAcceptableClipRatio ||
        metrics.faceLuma > maxSweetLuma) {
      final excess = ((metrics.faceLuma - targetLuma) / 80.0).clamp(0.25, 0.50);
      delta = -excess;
    } else if (metrics.faceLuma < 75.0) {
      // Strong backlight or dim room: lift exposure decisively.
      delta = 0.55;
    } else if (metrics.faceLuma < minSweetLuma || metrics.shadowRatio >= 0.25) {
      final deficit = ((targetLuma - metrics.faceLuma) / 80.0).clamp(0.25, 0.45);
      delta = deficit;
    } else {
      return currentEv;
    }

    final rawTarget = (currentEv + delta).clamp(minEv, maxEv).toDouble();
    if (stepSize <= 0.0) {
      return rawTarget;
    }

    double snapped = ((rawTarget / stepSize).round() * stepSize)
        .clamp(minEv, maxEv)
        .toDouble();

    // Ensure coarse step sizes still advance by 1 step when not at a bound.
    if ((snapped - currentEv).abs() < 1e-6) {
      final oneStep = (currentEv + delta.sign * stepSize)
          .clamp(minEv, maxEv)
          .toDouble();
      snapped = oneStep;
    }
    return snapped;
  }

  /// Tunes focus/metering point onto the face and adjusts EV from [metrics].
  /// Returns `true` if a new EV step was issued and the caller should allow a
  /// brief settle window before capturing a still photo.
  Future<bool> tuneFromFrame(
    FaceLuminanceMetrics metrics, {
    Rect? uprightBbox,
    int? uprightW,
    int? uprightH,
  }) async {
    final controller = _controller;
    if (controller == null || !controller.value.isInitialized) {
      return false;
    }

    final now = _clock();

    // 1. Keep AE/AF anchored on the face rather than bright windows/lights.
    if (uprightBbox != null &&
        uprightW != null &&
        uprightH != null &&
        !_isUpdatingPoint) {
      final canMovePoint =
          _lastPointUpdatedAt == null ||
          now.difference(_lastPointUpdatedAt!).inMilliseconds >=
              meteringCooldownMs;
      if (canMovePoint) {
        final targetPoint = computeMeteringPoint(
          uprightBbox: uprightBbox,
          uprightW: uprightW,
          uprightH: uprightH,
          lensDirection: controller.description.lensDirection,
        );
        final prev = _lastMeteringPoint;
        final movedEnough =
            prev == null ||
            (targetPoint.dx - prev.dx).abs() >= 0.08 ||
            (targetPoint.dy - prev.dy).abs() >= 0.08;
        if (movedEnough) {
          _isUpdatingPoint = true;
          try {
            await _applyMeteringPoint(controller, targetPoint);
            _lastPointUpdatedAt = _clock();
          } finally {
            _isUpdatingPoint = false;
          }
        }
      }
    }

    // 2. Closed-loop EV adjustment toward the target face luminance window.
    if (metrics.isInSweetSpot) {
      _settlingStartedAt = null;
      return false;
    }

    if (!_supportsEv || _isTuningEv) {
      return false;
    }

    if (_lastEvAdjustedAt != null &&
        now.difference(_lastEvAdjustedAt!).inMilliseconds < evCooldownMs) {
      return isSettling;
    }

    final nextEv = computeNextExposureOffset(
      metrics: metrics,
      currentEv: _currentEv,
      minEv: _minEv,
      maxEv: _maxEv,
      stepSize: _stepSize,
    );

    if ((nextEv - _currentEv).abs() < 0.05) {
      // Already at hardware EV limit or within quantization tolerance.
      return false;
    }

    _isTuningEv = true;
    try {
      final applied = await controller.setExposureOffset(nextEv);
      _currentEv = applied;
      _lastEvAdjustedAt = _clock();
      _settlingStartedAt ??= _lastEvAdjustedAt;
      debugPrint(
        '[CameraLightingTuner] EV -> ${applied.toStringAsFixed(2)} '
        'for $metrics',
      );
      return isSettling;
    } catch (e) {
      debugPrint('[CameraLightingTuner] setExposureOffset failed: $e');
      _supportsEv = false;
      return false;
    } finally {
      _isTuningEv = false;
    }
  }

  /// Locks auto-exposure right before the screen-flash sequence so camera AE
  /// does not cancel out the Red/Cyan skin reflection signal.
  Future<void> lockExposureForFlash() async {
    final controller = _controller;
    if (controller == null || !controller.value.isInitialized) return;
    try {
      await controller.setExposureMode(ExposureMode.locked);
    } catch (_) {}
  }

  /// Restores auto-exposure after the screen-flash check completes or resets.
  Future<void> unlockExposureAfterFlash() async {
    final controller = _controller;
    if (controller == null || !controller.value.isInitialized) return;
    try {
      await controller.setExposureMode(ExposureMode.auto);
    } catch (_) {}
    _settlingStartedAt = null;
  }

  Future<void> _applyMeteringPoint(
    CameraController controller,
    Offset point,
  ) async {
    _lastMeteringPoint = point;
    try {
      await controller.setExposurePoint(point);
    } catch (_) {}
    try {
      await controller.setFocusPoint(point);
    } catch (_) {}
  }
}
