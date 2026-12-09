import 'dart:convert';
import 'dart:io';

import 'package:camera/camera.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:google_mlkit_face_detection/google_mlkit_face_detection.dart';
import 'package:image/image.dart' as img;

import 'ml/camera_lighting_tuner.dart';
import 'ml/face_capture_overlay.dart';
import 'ml/face_recognizer.dart';
import 'ml/liveness_detector.dart';

/// Callback signature for uploading the embedding to the server.
/// Returns `true` if the server accepted it, `false` or throws on failure.
typedef EmbeddingUploader = Future<bool> Function(List<double> embedding);

/// Full-screen page for registering a student's face using passive neural
/// liveness + randomized screen-flash reflection detection.
class FaceRegistrationPage extends StatefulWidget {
  const FaceRegistrationPage({
    super.key,
    required this.onUpload,
    this.overwriteExisting = true,
    this.onDiagnostics,
  });

  final EmbeddingUploader onUpload;
  final bool overwriteExisting;
  final void Function(Map<String, dynamic> diagnostics)? onDiagnostics;

  @override
  State<FaceRegistrationPage> createState() => _FaceRegistrationPageState();
}

class _FaceRegistrationPageState extends State<FaceRegistrationPage> {
  CameraController? _cameraController;
  final FaceDetector _faceDetector = FaceDetector(
    options: FaceDetectorOptions(
      performanceMode: FaceDetectorMode.fast,
      enableClassification: true,
      enableLandmarks: true,
      minFaceSize: 0.25,
    ),
  );
  final FaceRecognizer _recognizer = FaceRecognizer();
  final LivenessDetector _livenessDetector = LivenessDetector();
  final CameraLightingTuner _lightingTuner = CameraLightingTuner();
  final FlutterSecureStorage _storage = const FlutterSecureStorage();

  bool _initialising = true;
  bool _processing = false;
  String _statusText = 'Position your face in the oval';
  bool _success = false;

  // Stream & screen-flash state (natural-light still checked first, then flash)
  bool _isStreamActive = false;
  bool _isProcessingFrame = false;
  bool _isCapturingStill = false;
  bool _needsFlashBboxRefresh = false;
  LivenessStreamFeedback? _streamFeedback;
  FaceLuminanceMetrics? _lastLuminanceMetrics;
  ScreenFlashCoordinator? _flashCoordinator;
  FlashColor? _activeFlashColor;
  Rect? _lastFaceBbox;
  LivenessResult? _pendingStillLiveness;
  List<double>? _pendingEmbedding;

  @override
  void initState() {
    super.initState();
    _flashCoordinator = ScreenFlashCoordinator(
      onPhaseColorChanged: (color, index, total) {
        if (!mounted || _isCapturingStill || _success) return;
        setState(() {
          _activeFlashColor = color;
          if (color != null) {
            _statusText = 'Light check (${index + 1}/$total) — Hold still…';
          }
        });
      },
      onCompleted: (flashResult) {
        if (!mounted || _success) return;
        _finalizeRegistrationAfterFlash(flashResult);
      },
    );
    _init();
  }

  Future<void> _init() async {
    try {
      await _recognizer.init();
      await _livenessDetector.init();
      _livenessDetector.passiveEnabled = true;
      final cameras = await availableCameras();
      if (cameras.isEmpty) {
        if (mounted) {
          setState(() {
            _initialising = false;
            _statusText = 'No camera found on this device.';
          });
        }
        return;
      }
      final front = cameras.firstWhere(
        (c) => c.lensDirection == CameraLensDirection.front,
        orElse: () => cameras.first,
      );
      _cameraController = CameraController(
        front,
        ResolutionPreset.medium,
        enableAudio: false,
        imageFormatGroup: Platform.isAndroid
            ? ImageFormatGroup.nv21
            : ImageFormatGroup.bgra8888,
      );
      await _cameraController!.initialize();
      await _lightingTuner.init(_cameraController!);

      if (mounted) {
        setState(() => _initialising = false);
        _startImageStream();
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _initialising = false;
          _statusText = 'Camera error: ${_shortError(e)}';
        });
      }
    }
  }

  @override
  void dispose() {
    _flashCoordinator?.dispose();
    _lightingTuner.dispose();
    _stopImageStream();
    _cameraController?.dispose();
    _faceDetector.close();
    _recognizer.dispose();
    _livenessDetector.dispose();
    super.dispose();
  }

  // -----------------------------------------------------------------------
  // Real-time Stream Liveness Engine
  // -----------------------------------------------------------------------

  Future<void> _startImageStream() async {
    if (_cameraController == null || !_cameraController!.value.isInitialized) {
      return;
    }
    if (_isStreamActive) return;
    _isStreamActive = true;
    _livenessDetector.resetStreamState();

    try {
      await _cameraController!.startImageStream((CameraImage image) async {
        if (!_isStreamActive || _isCapturingStill || _processing || _success) {
          return;
        }
        final flashCoord = _flashCoordinator;
        if (flashCoord != null &&
            flashCoord.isActive &&
            _cameraController != null) {
          if (_needsFlashBboxRefresh && !_isProcessingFrame) {
            _isProcessingFrame = true;
            try {
              final inputImage = LivenessDetector.inputImageFromCameraImage(
                image: image,
                camera: _cameraController!.description,
              );
              if (inputImage != null) {
                final faces = await _faceDetector.processImage(inputImage);
                if (faces.length == 1) {
                  _lastFaceBbox = faces.first.boundingBox;
                } else if (faces.length > 1) {
                  _resetToRetry(
                    'Multiple faces detected during light check.',
                  );
                  return;
                }
                _needsFlashBboxRefresh = false;
              }
            } catch (_) {
              _needsFlashBboxRefresh = false;
            } finally {
              _isProcessingFrame = false;
            }
          }
          if (_lastFaceBbox != null && flashCoord.isActive) {
            flashCoord.handleStreamFrame(
              image,
              lastFaceBbox: _lastFaceBbox!,
              sensorOrientation: _cameraController!.description.sensorOrientation,
            );
          }
          return;
        }
        if (_pendingStillLiveness != null || _isProcessingFrame) return;
        _isProcessingFrame = true;

        try {
          final eval = await evaluateStreamFrameWithTuning(
            image: image,
            controller: _cameraController!,
            faceDetector: _faceDetector,
            livenessDetector: _livenessDetector,
            lightingTuner: _lightingTuner,
          );
          if (eval == null) return;
          final feedback = eval.feedback;

          if (mounted &&
              !_isCapturingStill &&
              !_success &&
              _pendingStillLiveness == null &&
              !(flashCoord?.isActive ?? false)) {
            _lastFaceBbox = feedback.face?.boundingBox;
            setState(() {
              _streamFeedback = feedback;
              _lastLuminanceMetrics = eval.luminanceMetrics;
              _statusText = resolveStreamStatusMessage(eval);
            });

            if (!_processing &&
                !eval.exposureSettling &&
                _lastFaceBbox != null &&
                (feedback.passiveReady ||
                    feedback.status == LivenessStreamStatus.passed)) {
              _captureNeutralStillFirst();
            }
          }
        } catch (e) {
          debugPrint('[FaceRegistrationPage] Stream frame error: $e');
        } finally {
          _isProcessingFrame = false;
        }
      });
    } catch (e) {
      debugPrint('[FaceRegistrationPage] startImageStream error: $e');
      _isStreamActive = false;
    }
  }

  Future<void> _stopImageStream() async {
    if (!_isStreamActive) return;
    _isStreamActive = false;
    try {
      if (_cameraController != null &&
          _cameraController!.value.isInitialized) {
        await _cameraController!.stopImageStream();
      }
    } catch (e) {
      debugPrint('[FaceRegistrationPage] stopImageStream error: $e');
    }
  }

  // -----------------------------------------------------------------------
  // Neutral Still Check -> Post-Still Screen-Flash Registration Flow
  // -----------------------------------------------------------------------

  Future<void> _captureNeutralStillFirst() async {
    if (_processing ||
        _isCapturingStill ||
        _success ||
        _pendingStillLiveness != null) {
      return;
    }
    if (!mounted ||
        _cameraController == null ||
        !_cameraController!.value.isInitialized) {
      return;
    }

    _isCapturingStill = true;
    setState(() {
      _processing = true;
      _activeFlashColor = null;
      _statusText = 'Checking face & anti-spoofing…';
    });

    await _stopImageStream();
    await Future.delayed(const Duration(milliseconds: 120));

    if (!mounted ||
        _cameraController == null ||
        !_cameraController!.value.isInitialized) {
      _processing = false;
      _isCapturingStill = false;
      return;
    }

    try {
      final xFile = await _cameraController!.takePicture();
      await _processRegistrationPicture(xFile);
    } catch (e) {
      _resetToRetry('Capture error: ${_shortError(e)}');
    } finally {
      _isCapturingStill = false;
    }
  }

  void _manualCapture() {
    if (_processing ||
        _isCapturingStill ||
        _success ||
        _pendingStillLiveness != null ||
        _cameraController == null ||
        !_cameraController!.value.isInitialized) {
      return;
    }
    if (_flashCoordinator?.isActive ?? false) return;
    if (_lastFaceBbox == null) {
      setState(() {
        _statusText = 'Align your face inside the oval first.';
      });
      return;
    }
    _captureNeutralStillFirst();
  }

  Future<void> _processRegistrationPicture(XFile xFile) async {
    try {
      final bytes = await xFile.readAsBytes();
      final inputImage = InputImage.fromFilePath(xFile.path);
      final faces = await _faceDetector.processImage(inputImage);

      if (faces.isEmpty) {
        _resetToRetry('No face detected. Try again.');
        return;
      }
      if (faces.length > 1) {
        _resetToRetry('Multiple faces detected. Only one face allowed.');
        return;
      }

      final rawImage = img.decodeImage(bytes);
      if (rawImage == null) {
        _resetToRetry('Failed to process image. Try again.');
        return;
      }
      final fullImage = img.bakeOrientation(rawImage);
      final face = faces.first;
      final rect = face.boundingBox;

      final cropped = FaceRecognizer.cropFace(
        fullImage,
        bboxX: rect.left.toInt(),
        bboxY: rect.top.toInt(),
        bboxW: rect.width.toInt(),
        bboxH: rect.height.toInt(),
        padding: 0.2,
      );

      final faceOnly = FaceRecognizer.cropFace(
        fullImage,
        bboxX: rect.left.toInt(),
        bboxY: rect.top.toInt(),
        bboxW: rect.width.toInt(),
        bboxH: rect.height.toInt(),
        padding: 0.0,
      );

      final lighting = FaceRecognizer.analyzeFaceLighting(faceOnly);
      final avgBrightness = lighting['avg']!;

      if (avgBrightness < 80.0 && mounted) {
        await showDialog(
          context: context,
          barrierDismissible: false,
          builder: (ctx) => AlertDialog(
            title: const Text(
              'Low Light Warning',
              style: TextStyle(fontWeight: FontWeight.bold),
            ),
            content: const Text(
              'You are registering in low light. This may cause issues during attendance verification. Please keep your face well-lit.',
            ),
            actions: [
              FilledButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('OK'),
              ),
            ],
          ),
        );
      }

      // Check UIDAI + SilentFace on clean untinted photo first.
      final stillLiveness = _livenessDetector.check(
        fullImage,
        bboxX: rect.left.toInt(),
        bboxY: rect.top.toInt(),
        bboxW: rect.width.toInt(),
        bboxH: rect.height.toInt(),
        leftEyeOpenProbability: face.leftEyeOpenProbability,
        rightEyeOpenProbability: face.rightEyeOpenProbability,
        headEulerAngleY: face.headEulerAngleY,
        headEulerAngleZ: face.headEulerAngleZ,
      );

      if (!stillLiveness.isLive) {
        final uStr = stillLiveness.liveScore.toStringAsFixed(2);
        final sfStr = stillLiveness.nnLiveScore != null
            ? ', sf=${stillLiveness.nnLiveScore!.toStringAsFixed(2)}'
            : '';
        _resetToRetry(
          'Liveness check failed (${stillLiveness.spoofType}; u=$uStr$sfStr). '
          'Hold a real live face steadily in the oval.',
        );
        return;
      }

      final embedding = _recognizer.getEmbedding(cropped);
      if (!mounted || _success) return;

      _pendingStillLiveness = stillLiveness;
      _pendingEmbedding = embedding;
      _needsFlashBboxRefresh = true;
      setState(() {
        _processing = false;
        _isCapturingStill = false;
        _statusText = 'Face captured — starting live light check…';
      });

      await _startImageStream();
      if (!mounted || _success || !_isStreamActive) {
        _resetToRetry('Could not start light check stream. Try again.');
        return;
      }
      await _lightingTuner.lockExposureForFlash();
      _flashCoordinator?.start();
    } catch (e) {
      _resetToRetry('Error: ${_shortError(e)}');
    } finally {
      try {
        await File(xFile.path).delete();
      } catch (_) {}
    }
  }

  Future<void> _finalizeRegistrationAfterFlash(
    ScreenFlashResult flashResult,
  ) async {
    final pendingStill = _pendingStillLiveness;
    final embedding = _pendingEmbedding;
    _pendingStillLiveness = null;
    _pendingEmbedding = null;

    setState(() {
      _processing = true;
      _activeFlashColor = null;
      _statusText = 'Evaluating light reflection…';
    });

    await _stopImageStream();
    await _lightingTuner.unlockExposureAfterFlash();

    if (pendingStill == null || embedding == null) {
      _resetToRetry('Registration state reset. Please try again.');
      return;
    }

    final failure = evaluateCombinedLiveness(
      pendingStill,
      flashResult,
      cameraEv: _lightingTuner.currentEv,
    );
    if (failure != null) {
      _resetToRetry(failure);
      return;
    }

    try {
      setState(() => _statusText = 'Uploading to server…');
      final ok = await widget.onUpload(embedding);
      if (!ok) {
        _resetToRetry('Server rejected the registration. Try again.');
        return;
      }

      setState(() => _statusText = 'Saving face profile locally…');
      List<List<double>> embeddingsList = [];
      if (!widget.overwriteExisting) {
        final embStr = await _storage.read(key: 'face_embedding');
        if (embStr != null) {
          final decoded = jsonDecode(embStr);
          if (decoded is List) {
            if (decoded.isNotEmpty && decoded[0] is List) {
              embeddingsList = decoded
                  .map((item) => List<double>.from(item as List))
                  .toList();
            } else {
              embeddingsList = [List<double>.from(decoded)];
            }
          }
        }
      }

      embeddingsList.add(embedding);
      await _storage.write(
        key: 'face_embedding',
        value: jsonEncode(embeddingsList),
      );
      await _storage.write(key: 'face_registered', value: 'true');

      widget.onDiagnostics?.call({
        'mode': widget.overwriteExisting ? 'register' : 'add_sample',
        'samples': embeddingsList.length,
        'uidai_score': pendingStill.liveScore,
        'silentface_live': pendingStill.nnLiveScore,
        'flash_delta_rb': flashResult.deltaRB,
        'flash_luma': flashResult.avgLuma,
        'camera_ev': _lightingTuner.currentEv,
      });

      if (!mounted) return;
      setState(() {
        _success = true;
        _statusText = '✅ Face registered successfully!';
        _processing = false;
      });

      await Future.delayed(const Duration(seconds: 2));
      if (mounted) Navigator.of(context).pop(true);
    } catch (e) {
      _resetToRetry('Upload failed: ${_shortError(e)}');
    }
  }

  void _resetToRetry(String message) {
    _flashCoordinator?.cancel();
    _lightingTuner.unlockExposureAfterFlash();
    _pendingStillLiveness = null;
    _pendingEmbedding = null;
    _needsFlashBboxRefresh = false;
    if (!mounted) return;
    setState(() {
      _statusText = message;
      _processing = false;
      _activeFlashColor = null;
      _lastFaceBbox = null;
    });
    _resumeStreamDelayed();
  }

  void _resumeStreamDelayed() {
    Future.delayed(const Duration(milliseconds: 1200), () {
      if (mounted && !_success && !_processing) {
        _startImageStream();
      }
    });
  }

  String _shortError(Object e) {
    final s = e.toString();
    return s.length > 60 ? s.substring(0, 60) : s;
  }

  @override
  Widget build(BuildContext context) {
    final overlayColor = resolveLivenessOverlayColor(
      _streamFeedback,
      success: _success,
      activeFlash: _activeFlashColor,
    );
    final progress = _streamFeedback?.progress ?? 0.0;
    final scaffoldBg = _activeFlashColor?.screenColor ?? Colors.black;

    return Scaffold(
      backgroundColor: scaffoldBg,
      appBar: AppBar(
        backgroundColor: scaffoldBg,
        foregroundColor: Colors.white,
        title: const Text(
          'Register Face',
          style: TextStyle(fontWeight: FontWeight.w700),
        ),
      ),
      body: _initialising
          ? const Center(child: CircularProgressIndicator(color: Colors.white))
          : (_cameraController == null)
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Text(
                      _statusText,
                      textAlign: TextAlign.center,
                      style: const TextStyle(color: Colors.white, fontSize: 15),
                    ),
                  ),
                )
              : Column(
                  children: [
                    Expanded(
                      child: Stack(
                        alignment: Alignment.center,
                        children: [
                          ClipRRect(
                            borderRadius: BorderRadius.circular(16),
                            child: CameraPreview(_cameraController!),
                          ),
                          // Dynamic Oval Guide Overlay + screen flash surround
                          IgnorePointer(
                            child: CustomPaint(
                              size: Size.infinite,
                              painter: FaceOvalOverlayPainter(
                                color: overlayColor,
                                progress: progress,
                                activeFlash: _activeFlashColor,
                              ),
                            ),
                          ),

                          // Top guidance banner + live camera light telemetry
                          Positioned(
                            top: 24,
                            left: 24,
                            right: 24,
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                LivenessGuidanceBanner(
                                  activeFlash: _activeFlashColor,
                                  title: 'Live Face Check',
                                  subtitle:
                                      'Align face in oval — captures automatically.',
                                ),
                                const SizedBox(height: 8),
                                LightingTelemetryChip(
                                  metrics: _lastLuminanceMetrics,
                                  evOffset: _lightingTuner.currentEv,
                                  supportsEv:
                                      _lightingTuner.supportsExposureOffset,
                                  hasUidai: _livenessDetector.hasUidaiModel,
                                ),
                              ],
                            ),
                          ),

                          // Bottom status card with progress bar
                          Positioned(
                            bottom: 24,
                            left: 24,
                            right: 24,
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 16,
                                vertical: 12,
                              ),
                              decoration: BoxDecoration(
                                color: Colors.black.withAlpha(180),
                                borderRadius: BorderRadius.circular(14),
                                border: Border.all(
                                  color: overlayColor.withAlpha(120),
                                  width: 1.5,
                                ),
                              ),
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Text(
                                    _statusText,
                                    textAlign: TextAlign.center,
                                    style: const TextStyle(
                                      color: Colors.white,
                                      fontSize: 14,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                  if (!_success && progress > 0.0) ...[
                                    const SizedBox(height: 8),
                                    ClipRRect(
                                      borderRadius: BorderRadius.circular(4),
                                      child: LinearProgressIndicator(
                                        value: progress,
                                        backgroundColor: Colors.white24,
                                        valueColor: AlwaysStoppedAnimation<Color>(
                                          overlayColor,
                                        ),
                                        minHeight: 4,
                                      ),
                                    ),
                                  ],
                                ],
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),

                    // Manual trigger button (still runs Screen-Flash + full anti-spoof)
                    Padding(
                      padding: const EdgeInsets.all(24),
                      child: SizedBox(
                        width: double.infinity,
                        child: FilledButton.icon(
                          onPressed: _processing ||
                                  _success ||
                                  _pendingStillLiveness != null ||
                                  (_flashCoordinator?.isActive ?? false)
                              ? null
                              : _manualCapture,
                          icon: _processing
                              ? const SizedBox(
                                  width: 20,
                                  height: 20,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                    color: Colors.white,
                                  ),
                                )
                              : const Icon(Icons.camera_alt_rounded),
                          label: Text(
                            (_flashCoordinator?.isActive ?? false) ||
                                    _pendingStillLiveness != null
                                ? 'Checking Light…'
                                : (_processing
                                    ? 'Processing…'
                                    : 'Capture Face Manually'),
                          ),
                          style: FilledButton.styleFrom(
                            padding: const EdgeInsets.symmetric(vertical: 16),
                            textStyle: const TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
    );
  }
}
