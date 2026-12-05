import 'dart:convert';
import 'dart:io';

import 'package:camera/camera.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:google_mlkit_face_detection/google_mlkit_face_detection.dart';
import 'package:image/image.dart' as img;

import 'ml/face_capture_overlay.dart';
import 'ml/face_recognizer.dart';
import 'ml/liveness_detector.dart';

/// Callback signature for uploading the embedding to the server.
/// Returns `true` if the server accepted it, `false` or throws on failure.
typedef EmbeddingUploader = Future<bool> Function(List<double> embedding);

/// Full-screen page for registering a student's face using passive neural
/// liveness + randomized screen-flash reflection detection.
class FaceRegistrationPage extends StatefulWidget {
  const FaceRegistrationPage({super.key, required this.onUpload});

  final EmbeddingUploader onUpload;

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
  final FlutterSecureStorage _storage = const FlutterSecureStorage();

  bool _initialising = true;
  bool _processing = false;
  String _statusText = 'Position your face in the oval';
  bool _success = false;

  // Stream & screen-flash state
  bool _isStreamActive = false;
  bool _isProcessingFrame = false;
  bool _isCapturingStill = false;
  LivenessStreamFeedback? _streamFeedback;
  ScreenFlashCoordinator? _flashCoordinator;
  FlashColor? _activeFlashColor;
  Rect? _lastFaceBbox;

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
        _captureAfterFlash(flashResult);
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
            _lastFaceBbox != null &&
            _cameraController != null) {
          flashCoord.handleStreamFrame(
            image,
            lastFaceBbox: _lastFaceBbox!,
            sensorOrientation: _cameraController!.description.sensorOrientation,
          );
          return;
        }
        if (_isProcessingFrame) return;
        _isProcessingFrame = true;

        try {
          final inputImage = LivenessDetector.inputImageFromCameraImage(
            image: image,
            camera: _cameraController!.description,
          );
          if (inputImage == null) return;

          final luminance = LivenessDetector.calculateLuminance(image);
          final faces = await _faceDetector.processImage(inputImage);

          final feedback = _livenessDetector.processStreamFrame(
            faces: faces,
            imageWidth: image.width,
            imageHeight: image.height,
            luminance: luminance,
          );

          if (mounted &&
              !_isCapturingStill &&
              !_success &&
              !(flashCoord?.isActive ?? false)) {
            _lastFaceBbox = feedback.face?.boundingBox;
            setState(() {
              _streamFeedback = feedback;
              _statusText = feedback.message;
            });

            if (!_processing &&
                _lastFaceBbox != null &&
                (feedback.passiveReady ||
                    feedback.status == LivenessStreamStatus.passed)) {
              _startFlashCheck();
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
  // Screen-Flash & Registration Capture Flow
  // -----------------------------------------------------------------------

  void _startFlashCheck() {
    if (_processing || _isCapturingStill || _success) return;
    final coord = _flashCoordinator;
    if (coord == null || coord.isActive || _lastFaceBbox == null) return;
    coord.start();
  }

  Future<void> _captureAfterFlash(ScreenFlashResult flashResult) async {
    if (_processing || _isCapturingStill || _success) return;
    if (!mounted ||
        _cameraController == null ||
        !_cameraController!.value.isInitialized) {
      return;
    }

    _isCapturingStill = true;
    setState(() {
      _processing = true;
      _activeFlashColor = null;
      _statusText = 'Checking liveness & capturing profile…';
    });

    await _stopImageStream();
    await Future.delayed(const Duration(milliseconds: 140));

    if (!mounted ||
        _cameraController == null ||
        !_cameraController!.value.isInitialized) {
      _processing = false;
      _isCapturingStill = false;
      return;
    }

    try {
      final xFile = await _cameraController!.takePicture();
      await _processRegistrationPicture(xFile, flashResult: flashResult);
    } catch (e) {
      setState(() {
        _statusText = 'Capture error: ${_shortError(e)}';
        _processing = false;
      });
      _resumeStreamDelayed();
    } finally {
      _isCapturingStill = false;
    }
  }

  void _manualCapture() {
    if (_processing ||
        _isCapturingStill ||
        _success ||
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
    _startFlashCheck();
  }

  Future<void> _processRegistrationPicture(
    XFile xFile, {
    required ScreenFlashResult flashResult,
  }) async {
    try {
      final bytes = await xFile.readAsBytes();
      final inputImage = InputImage.fromFilePath(xFile.path);
      final faces = await _faceDetector.processImage(inputImage);

      if (faces.isEmpty) {
        setState(() {
          _statusText = 'No face detected. Try again.';
          _processing = false;
        });
        _resumeStreamDelayed();
        return;
      }
      if (faces.length > 1) {
        setState(() {
          _statusText = 'Multiple faces detected. Only one face allowed.';
          _processing = false;
        });
        _resumeStreamDelayed();
        return;
      }

      final rawImage = img.decodeImage(bytes);
      if (rawImage == null) {
        setState(() {
          _statusText = 'Failed to process image. Try again.';
          _processing = false;
        });
        _resumeStreamDelayed();
        return;
      }
      final fullImage = img.bakeOrientation(rawImage);
      final face = faces.first;
      final rect = face.boundingBox;

      // Crop with 20% padding for robust embeddings
      final cropped = FaceRecognizer.cropFace(
        fullImage,
        bboxX: rect.left.toInt(),
        bboxY: rect.top.toInt(),
        bboxW: rect.width.toInt(),
        bboxH: rect.height.toInt(),
        padding: 0.2,
      );

      // Analyze face lighting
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

      // Secondary anti-spoofing check: enforce UIDAI + SilentFace AND
      // randomized screen-flash reflection without any blink bypass.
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

      final livenessFailure =
          evaluateCombinedLiveness(stillLiveness, flashResult);
      if (livenessFailure != null) {
        setState(() {
          _statusText = livenessFailure;
          _processing = false;
          _activeFlashColor = null;
          _lastFaceBbox = null;
        });
        _resumeStreamDelayed();
        return;
      }

      // Generate embedding
      setState(() => _statusText = 'Generating biometric embedding…');
      final embedding = _recognizer.getEmbedding(cropped);

      // Upload to server
      setState(() => _statusText = 'Uploading to server…');
      try {
        final ok = await widget.onUpload(embedding);
        if (!ok) {
          setState(() {
            _statusText = 'Server rejected the registration. Try again.';
            _processing = false;
          });
          _resumeStreamDelayed();
          return;
        }
      } catch (e) {
        setState(() {
          _statusText = 'Upload failed: ${_shortError(e)}';
          _processing = false;
        });
        _resumeStreamDelayed();
        return;
      }

      // Save locally
      setState(() => _statusText = 'Saving face profile locally…');
      final embStr = await _storage.read(key: 'face_embedding');
      List<List<double>> embeddingsList = [];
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

      embeddingsList.add(embedding);
      await _storage.write(
        key: 'face_embedding',
        value: jsonEncode(embeddingsList),
      );
      await _storage.write(key: 'face_registered', value: 'true');

      setState(() {
        _success = true;
        _statusText = '✅ Face registered successfully!';
        _processing = false;
      });

      await Future.delayed(const Duration(seconds: 2));
      if (mounted) Navigator.of(context).pop(true);
    } catch (e) {
      setState(() {
        _statusText = 'Error: ${_shortError(e)}';
        _processing = false;
      });
      _resumeStreamDelayed();
    } finally {
      try {
        await File(xFile.path).delete();
      } catch (_) {}
    }
  }

  void _resumeStreamDelayed() {
    Future.delayed(const Duration(milliseconds: 1200), () {
      if (mounted && !_success && !_processing) {
        _startImageStream();
      }
    });
  }

  String _shortError(Object e) {
    if (e is DioException) {
      final data = e.response?.data;
      if (data is Map && data['detail'] != null) {
        return data['detail'].toString();
      }
      return 'Server error (${e.response?.statusCode ?? '-'})';
    }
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

                          // Top guidance banner
                          Positioned(
                            top: 24,
                            left: 24,
                            right: 24,
                            child: LivenessGuidanceBanner(
                              activeFlash: _activeFlashColor,
                              title: 'Live Face Check',
                              subtitle:
                                  'Align face in oval — captures automatically.',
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
                            (_flashCoordinator?.isActive ?? false)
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
