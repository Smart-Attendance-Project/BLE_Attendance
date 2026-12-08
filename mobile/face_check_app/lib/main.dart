import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:permission_handler/permission_handler.dart';

import 'face_registration_page.dart';
import 'face_verification_dialog.dart';
import 'ml/face_recognizer.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const FaceCheckApp());
}

class FaceCheckApp extends StatelessWidget {
  const FaceCheckApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Face Check',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFF0F294A),
          brightness: Brightness.light,
        ),
        useMaterial3: true,
      ),
      home: const FaceCheckHomePage(),
    );
  }
}

class FaceCheckHomePage extends StatefulWidget {
  const FaceCheckHomePage({super.key});

  @override
  State<FaceCheckHomePage> createState() => _FaceCheckHomePageState();
}

class _FaceCheckHomePageState extends State<FaceCheckHomePage> {
  final FlutterSecureStorage _storage = const FlutterSecureStorage();
  final FaceRecognizer _distanceHelper = FaceRecognizer();

  bool _loading = true;
  bool _registered = false;
  List<List<double>> _embeddings = [];
  String? _lastStatus;
  bool? _lastSuccess;
  Map<String, dynamic>? _lastDiagnostics;

  @override
  void initState() {
    super.initState();
    _loadProfile();
  }

  Future<void> _loadProfile() async {
    try {
      final reg = await _storage.read(key: 'face_registered');
      final embStr = await _storage.read(key: 'face_embedding');
      final parsed = <List<double>>[];
      if (embStr != null) {
        final decoded = jsonDecode(embStr);
        if (decoded is List && decoded.isNotEmpty) {
          if (decoded[0] is List) {
            for (final item in decoded) {
              parsed.add(
                (item as List).map((e) => (e as num).toDouble()).toList(),
              );
            }
          } else {
            parsed.add(decoded.map((e) => (e as num).toDouble()).toList());
          }
        }
      }
      if (!mounted) return;
      setState(() {
        _embeddings = parsed;
        _registered = reg == 'true' && parsed.isNotEmpty;
        _loading = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _loading = false);
    }
  }

  Future<bool> _ensureCameraPermission() async {
    final status = await Permission.camera.request();
    if (status.isGranted) return true;
    if (!mounted) return false;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('Camera permission is required for face capture.'),
      ),
    );
    return false;
  }

  Future<void> _registerFace({required bool overwrite}) async {
    if (!await _ensureCameraPermission() || !mounted) return;

    Map<String, dynamic>? capturedDiag;
    final ok = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => FaceRegistrationPage(
          overwriteExisting: overwrite,
          onDiagnostics: (diag) => capturedDiag = diag,
          onUpload: (embedding) async {
            if (!overwrite && _embeddings.isNotEmpty) {
              final primary = _embeddings.first;
              if (primary.length != embedding.length) {
                throw StateError('Embedding length mismatch');
              }
              final dist = _distanceHelper.distance(primary, embedding);
              if (dist >= FaceRecognizer.defaultThreshold) {
                throw StateError(
                  'Face does not match original profile (dist: ${dist.toStringAsFixed(2)})',
                );
              }
            }
            return true;
          },
        ),
      ),
    );

    await _loadProfile();
    if (!mounted) return;

    if (ok == true) {
      setState(() {
        _lastSuccess = true;
        _lastStatus = overwrite
            ? 'Face registered (${_embeddings.length} sample stored)'
            : 'Additional face sample added (total: ${_embeddings.length})';
        _lastDiagnostics = capturedDiag;
      });
    }
  }

  Future<void> _verifyFace() async {
    if (!_registered) return;
    if (!await _ensureCameraPermission() || !mounted) return;

    Map<String, dynamic>? capturedDiag;
    final verified = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => FaceVerificationDialog(
          onDiagnostics: (diag) => capturedDiag = diag,
        ),
      ),
    );

    if (!mounted) return;
    if (verified == true) {
      final dist = capturedDiag?['distance'] as double?;
      setState(() {
        _lastSuccess = true;
        _lastStatus = dist != null
            ? 'Verified match (distance: ${dist.toStringAsFixed(3)})'
            : 'Face verified successfully';
        _lastDiagnostics = capturedDiag;
      });
    } else if (verified == false) {
      setState(() {
        _lastSuccess = false;
        _lastStatus = 'Verification failed or cancelled';
        _lastDiagnostics = null;
      });
    }
  }

  Future<void> _clearProfile() async {
    await _storage.delete(key: 'face_embedding');
    await _storage.write(key: 'face_registered', value: 'false');
    await _loadProfile();
    if (!mounted) return;
    setState(() {
      _lastSuccess = null;
      _lastStatus = 'Local face profile cleared.';
      _lastDiagnostics = null;
    });
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return Scaffold(
      appBar: AppBar(
        title: const Text(
          'Face Check',
          style: TextStyle(fontWeight: FontWeight.w700),
        ),
        backgroundColor: const Color(0xFF0F294A),
        foregroundColor: Colors.white,
        actions: [
          if (_registered)
            IconButton(
              tooltip: 'Clear Profile',
              onPressed: _clearProfile,
              icon: const Icon(Icons.delete_outline_rounded),
            ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.all(20),
              children: [
                Card(
                  elevation: 0,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(16),
                    side: BorderSide(
                      color: _registered
                          ? const Color(0xFF16A34A).withAlpha(110)
                          : colorScheme.outlineVariant,
                    ),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.all(18),
                    child: Row(
                      children: [
                        CircleAvatar(
                          radius: 26,
                          backgroundColor: _registered
                              ? const Color(0xFFDCFCE7)
                              : const Color(0xFFF1F5F9),
                          child: Icon(
                            _registered
                                ? Icons.verified_user_rounded
                                : Icons.face_retouching_natural_rounded,
                            color: _registered
                                ? const Color(0xFF16A34A)
                                : const Color(0xFF475569),
                            size: 28,
                          ),
                        ),
                        const SizedBox(width: 14),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                _registered
                                    ? 'Face Profile Registered'
                                    : 'No Face Registered',
                                style: const TextStyle(
                                  fontSize: 16,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                              const SizedBox(height: 4),
                              Text(
                                _registered
                                    ? '${_embeddings.length} embedding sample${_embeddings.length == 1 ? '' : 's'} stored locally (threshold < ${FaceRecognizer.defaultThreshold})'
                                    : 'Register your face first to test verification and auto-lighting.',
                                style: TextStyle(
                                  fontSize: 13,
                                  color: colorScheme.onSurfaceVariant,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 18),
                FilledButton.icon(
                  onPressed: () => _registerFace(overwrite: true),
                  icon: const Icon(Icons.camera_front_rounded),
                  label: Text(
                    _registered ? 'Re-register Face (Overwrite)' : 'Register Face',
                  ),
                  style: FilledButton.styleFrom(
                    backgroundColor: const Color(0xFF0F294A),
                    padding: const EdgeInsets.symmetric(vertical: 15),
                    textStyle: const TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                FilledButton.icon(
                  onPressed: _registered ? _verifyFace : null,
                  icon: const Icon(Icons.face_rounded),
                  label: const Text('Verify Face'),
                  style: FilledButton.styleFrom(
                    backgroundColor: const Color(0xFF16A34A),
                    padding: const EdgeInsets.symmetric(vertical: 15),
                    textStyle: const TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                if (_registered) ...[
                  const SizedBox(height: 12),
                  OutlinedButton.icon(
                    onPressed: () => _registerFace(overwrite: false),
                    icon: const Icon(Icons.add_a_photo_rounded),
                    label: const Text('Add Sample (Matches Primary < 0.85)'),
                    style: OutlinedButton.styleFrom(
                      padding: const EdgeInsets.symmetric(vertical: 14),
                    ),
                  ),
                ],
                if (_lastStatus != null) ...[
                  const SizedBox(height: 22),
                  Container(
                    padding: const EdgeInsets.all(14),
                    decoration: BoxDecoration(
                      color: _lastSuccess == true
                          ? const Color(0xFFF0FDF4)
                          : _lastSuccess == false
                              ? const Color(0xFFFEF2F2)
                              : const Color(0xFFF8FAFC),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(
                        color: _lastSuccess == true
                            ? const Color(0xFF86EFAC)
                            : _lastSuccess == false
                                ? const Color(0xFFFCA5A5)
                                : colorScheme.outlineVariant,
                      ),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Icon(
                              _lastSuccess == true
                                  ? Icons.check_circle_rounded
                                  : _lastSuccess == false
                                      ? Icons.error_rounded
                                      : Icons.info_outline_rounded,
                              size: 20,
                              color: _lastSuccess == true
                                  ? const Color(0xFF16A34A)
                                  : _lastSuccess == false
                                      ? const Color(0xFFDC2626)
                                      : colorScheme.primary,
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                _lastStatus!,
                                style: const TextStyle(
                                  fontWeight: FontWeight.w600,
                                  fontSize: 14,
                                ),
                              ),
                            ),
                          ],
                        ),
                        if (_lastDiagnostics != null) ...[
                          const SizedBox(height: 10),
                          const Divider(height: 1),
                          const SizedBox(height: 10),
                          _DiagnosticGrid(diagnostics: _lastDiagnostics!),
                        ],
                      ],
                    ),
                  ),
                ],
              ],
            ),
    );
  }
}

class _DiagnosticGrid extends StatelessWidget {
  const _DiagnosticGrid({required this.diagnostics});

  final Map<String, dynamic> diagnostics;

  String _fmt(dynamic val, [int digits = 3]) {
    if (val is num) return val.toStringAsFixed(digits);
    return val?.toString() ?? 'n/a';
  }

  @override
  Widget build(BuildContext context) {
    final rows = <(String, String)>[
      if (diagnostics.containsKey('distance'))
        ('L2 Distance', '${_fmt(diagnostics['distance'])} (< 0.85)'),
      ('UIDAI Live Score', _fmt(diagnostics['uidai_score'])),
      ('SilentFace Live', _fmt(diagnostics['silentface_live'])),
      ('Flash deltaRB', _fmt(diagnostics['flash_delta_rb'], 2)),
      ('Flash Avg Luma', _fmt(diagnostics['flash_luma'], 1)),
      ('Tuned Camera EV', _fmt(diagnostics['camera_ev'], 2)),
    ];

    return Column(
      children: [
        for (final (label, value) in rows)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 2),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(
                  label,
                  style: TextStyle(
                    fontSize: 12.5,
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                ),
                Text(
                  value,
                  style: const TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    fontFeatures: [FontFeature.tabularFigures()],
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }
}
