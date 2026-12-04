import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:android_intent_plus/android_intent.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_ble_peripheral/flutter_ble_peripheral.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:flutter_reactive_ble/flutter_reactive_ble.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:permission_handler/permission_handler.dart';

import 'face_registration_page.dart';
import 'face_verification_dialog.dart';
import 'offline_attendance_page.dart';

// ---------------------------------------------------------------------------
// Constants
// ---------------------------------------------------------------------------

const String kTeacherServiceUuid = '0000180D-0000-1000-8000-00805F9B34FB';
const String kStudentServiceUuid = '0000181C-0000-1000-8000-00805F9B34FB';
const int kRssiThreshold = -150;
const double kPresenceThreshold = 0.75;
const Duration kTeacherDetectionBatchInterval = Duration(seconds: 30);
const Duration kTeacherPollInterval = Duration(seconds: 10);
const Duration kStudentSessionPollInterval = Duration(seconds: 15);
const Duration kProximityDebounceDuration = Duration(seconds: 3);
const int kManufacturerId = 0x004C;

/// Max-range BLE advertising settings (Android).
/// Uses highest TX power and low-latency mode for ~10 m+ visibility.
final AdvertiseSettings kMaxRangeAdvertiseSettings = AdvertiseSettings(
  advertiseMode: AdvertiseMode.advertiseModeLowLatency,
  txPowerLevel: AdvertiseTxPower.advertiseTxPowerHigh,
  connectable: false,
  timeout: 0,
);
const String kDefaultApiBaseUrl = String.fromEnvironment(
  'API_BASE_URL',
  defaultValue: 'https://ble-attendance.onrender.com',
);

// ---------------------------------------------------------------------------
// App entry point
// ---------------------------------------------------------------------------

void main() {
  runApp(const BleAttendanceApp());
}

class BleAttendanceApp extends StatelessWidget {
  const BleAttendanceApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'BLE Attendance',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFF4F46E5),
          brightness: Brightness.light,
        ),
        useMaterial3: true,
        inputDecorationTheme: InputDecorationTheme(
          filled: true,
          fillColor: const Color(0xFFF5F5F5),
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(12),
            borderSide: const BorderSide(color: Color(0xFFE0E0E0)),
          ),
          enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(12),
            borderSide: const BorderSide(color: Color(0xFFE0E0E0)),
          ),
          focusedBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(12),
            borderSide: const BorderSide(color: Color(0xFF4F46E5), width: 2),
          ),
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 16,
            vertical: 14,
          ),
        ),
        cardTheme: CardThemeData(
          elevation: 0,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
            side: const BorderSide(color: Color(0xFFE8E8E8)),
          ),
          color: Colors.white,
        ),
        filledButtonTheme: FilledButtonThemeData(
          style: FilledButton.styleFrom(
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12),
            ),
            padding: const EdgeInsets.symmetric(vertical: 14),
            textStyle: const TextStyle(
              fontSize: 15,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
      ),
      home: const LoginPage(),
    );
  }
}

enum AppRole { teacher, student }

// ===========================================================================
// LOGIN PAGE
// ===========================================================================

class LoginPage extends StatefulWidget {
  const LoginPage({super.key});

  @override
  State<LoginPage> createState() => _LoginPageState();
}

class _LoginPageState extends State<LoginPage> {
  final _identifierCtrl = TextEditingController();
  final _passwordCtrl = TextEditingController();
  final _nameCtrl = TextEditingController();
  final _serverUrlCtrl = TextEditingController();
  AppRole _role = AppRole.student;
  bool _isRegister = false;
  bool _loading = false;
  bool _ready = false;

  final _api = ApiClient();

  @override
  void initState() {
    super.initState();
    _bootstrap();
  }

  Future<void> _bootstrap() async {
    try {
      await _api.init();
      await _api.enablePersistentConnection();
      _serverUrlCtrl.text = _api.baseUrl;
      final token = await _api.readToken();
      if (token != null && token.isNotEmpty) {
        final roleName = await _api.readRole();
        if (!mounted) return;
        if (roleName == AppRole.teacher.name) {
          Navigator.of(context).pushReplacement(
            MaterialPageRoute(builder: (_) => TeacherPage(api: _api)),
          );
          return;
        }
        if (roleName == AppRole.student.name) {
          Navigator.of(context).pushReplacement(
            MaterialPageRoute(builder: (_) => StudentPage(api: _api)),
          );
          return;
        }
      }
    } catch (_) {
      // FlutterSecureStorage can fail on some devices (keystore issues).
      // Fall through to show the login form so the user is never stuck.
    }
    if (!mounted) return;
    setState(() => _ready = true);
  }

  @override
  void dispose() {
    _identifierCtrl.dispose();
    _passwordCtrl.dispose();
    _nameCtrl.dispose();
    _serverUrlCtrl.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    setState(() => _loading = true);
    try {
      await _api.setBaseUrl(_serverUrlCtrl.text);
      if (_isRegister) {
        await _api.register(
          fullName: _nameCtrl.text.trim(),
          identifier: _identifierCtrl.text.trim().toUpperCase(),
          password: _passwordCtrl.text,
          role: _role,
        );
      }
      final loginData = await _api.login(
        identifier: _identifierCtrl.text.trim().toUpperCase(),
        password: _passwordCtrl.text,
      );
      final token = loginData['access_token'] as String;
      await _api.saveToken(token);
      await _api.saveRole(_role.name);
      // Save identifier for BLE advertising (student) or display (teacher)
      await _api.saveIdentifier(_identifierCtrl.text.trim().toUpperCase());

      // Save student's division IDs if they are a student
      if (_role == AppRole.student) {
        final divIds = loginData['division_ids'] as List<dynamic>? ?? [];
        final divIdsStr = divIds.map((e) => e.toString()).join(',');
        final enrollments = loginData['enrollments'] as List<dynamic>? ?? [];
        const storage = FlutterSecureStorage();
        await storage.write(key: 'student_division_ids', value: divIdsStr);
        await storage.write(
          key: 'student_enrollments',
          value: jsonEncode(enrollments),
        );
      }
      if (!mounted) return;
      if (_role == AppRole.teacher) {
        Navigator.of(context).pushReplacement(
          MaterialPageRoute(builder: (_) => TeacherPage(api: _api)),
        );
      } else {
        // Sync face profile from server, then decide whether to prompt registration
        bool faceRegistered = false;
        try {
          final faceProfile = await _api.getFaceProfile();
          const storage = FlutterSecureStorage();
          if (faceProfile != null && faceProfile['embedding'] != null) {
            await storage.write(
              key: 'face_embedding',
              value: jsonEncode(faceProfile['embedding']),
            );
            await storage.write(key: 'face_registered', value: 'true');
            faceRegistered = true;
          } else {
            await storage.delete(key: 'face_embedding');
            await storage.write(key: 'face_registered', value: 'false');
          }
        } catch (_) {
          // Non-critical — face sync failure shouldn't block login
        }
        if (!mounted) return;
        Navigator.of(context).pushReplacement(
          MaterialPageRoute(
            builder: (_) =>
                StudentPage(api: _api, promptFaceSetup: !faceRegistered),
          ),
        );
      }
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(_friendlyError(error))));
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      backgroundColor: const Color(0xFFF0F0F5),
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                // Logo + title
                Container(
                  width: 64,
                  height: 64,
                  decoration: BoxDecoration(
                    color: cs.primary,
                    borderRadius: BorderRadius.circular(20),
                  ),
                  child: const Icon(
                    Icons.school_rounded,
                    color: Colors.white,
                    size: 34,
                  ),
                ),
                const SizedBox(height: 16),
                Text(
                  'BLE Attendance',
                  style: TextStyle(
                    fontSize: 26,
                    fontWeight: FontWeight.w800,
                    color: cs.onSurface,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  'Sign in to continue',
                  style: TextStyle(
                    fontSize: 14,
                    color: cs.onSurface.withAlpha(140),
                  ),
                ),
                const SizedBox(height: 32),

                // Card
                Container(
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(20),
                    boxShadow: [
                      BoxShadow(
                        color: Colors.black.withAlpha(15),
                        blurRadius: 20,
                        offset: const Offset(0, 4),
                      ),
                    ],
                  ),
                  padding: const EdgeInsets.all(24),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      // Role selector
                      SegmentedButton<AppRole>(
                        segments: const [
                          ButtonSegment(
                            value: AppRole.student,
                            label: Text('Student'),
                            icon: Icon(Icons.person_outline),
                          ),
                          ButtonSegment(
                            value: AppRole.teacher,
                            label: Text('Teacher'),
                            icon: Icon(Icons.cast_for_education_outlined),
                          ),
                        ],
                        selected: {_role},
                        onSelectionChanged: (set) =>
                            setState(() => _role = set.first),
                      ),
                      const SizedBox(height: 20),
                      if (_isRegister) ...[
                        TextField(
                          controller: _nameCtrl,
                          decoration: const InputDecoration(
                            labelText: 'Full name',
                            prefixIcon: Icon(Icons.badge_outlined),
                          ),
                        ),
                        const SizedBox(height: 12),
                      ],
                      TextField(
                        controller: _identifierCtrl,
                        textCapitalization: TextCapitalization.characters,
                        decoration: InputDecoration(
                          labelText: _role == AppRole.teacher
                              ? 'Teacher ID (e.g. T001)'
                              : 'Student ID (e.g. 25CE001)',
                          prefixIcon: const Icon(Icons.fingerprint),
                        ),
                      ),
                      const SizedBox(height: 12),
                      TextField(
                        controller: _passwordCtrl,
                        decoration: const InputDecoration(
                          labelText: 'Password',
                          prefixIcon: Icon(Icons.lock_outline),
                        ),
                        obscureText: true,
                      ),
                      const SizedBox(height: 8),
                      // Server URL (collapsed by default)
                      Material(
                        color: Colors.transparent,
                        child: ExpansionTile(
                          tilePadding: EdgeInsets.zero,
                          title: Text(
                            'Server URL',
                            style: TextStyle(
                              fontSize: 13,
                              color: cs.onSurface.withAlpha(160),
                            ),
                          ),
                          children: [
                            TextField(
                              controller: _serverUrlCtrl,
                              decoration: const InputDecoration(
                                labelText: 'API base URL',
                                prefixIcon: Icon(Icons.dns_outlined),
                              ),
                              keyboardType: TextInputType.url,
                            ),
                            const SizedBox(height: 8),
                          ],
                        ),
                      ),
                      const SizedBox(height: 8),
                      FilledButton(
                        onPressed: _loading || !_ready ? null : _submit,
                        child: _loading
                            ? const SizedBox(
                                height: 20,
                                width: 20,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  color: Colors.white,
                                ),
                              )
                            : Text(
                                _isRegister ? 'Register & Login' : 'Sign In',
                              ),
                      ),
                      const SizedBox(height: 4),
                      TextButton(
                        onPressed: _loading
                            ? null
                            : () => setState(() => _isRegister = !_isRegister),
                        child: Text(
                          _isRegister
                              ? 'Already have an account? Sign in'
                              : 'New user? Register',
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

// ===========================================================================
// TEACHER PAGE
// ===========================================================================

class TeacherPage extends StatefulWidget {
  const TeacherPage({super.key, required this.api});
  final ApiClient api;

  @override
  State<TeacherPage> createState() => _TeacherPageState();
}

class _TeacherPageState extends State<TeacherPage>
    with WidgetsBindingObserver {
  final FlutterBlePeripheral _blePeripheral = FlutterBlePeripheral();
  final FlutterReactiveBle _ble = FlutterReactiveBle();
  static const _storage = FlutterSecureStorage();

  String? _sessionId;
  bool _serverSessionCreated = false;
  int? _activeAssignmentId;
  Timer? _serverSyncTimer;
  int? _activeDivisionId;
  int? _activeBatchId;
  String? _activeDivisionStartStudentId;
  String? _activeDivisionEndStudentId;
  bool _loading = false;
  bool _isAdvertising = false;
  bool _finalizationOpen = false;
  bool _isScanning = false;
  String? _activeSubjectName;
  String? _activeSubjectCode;
  String? _activeSessionTag;
  String? _lastSessionTag;
  DateTime? _sessionStartedAt;
  List<String> _activeSubjectChunks = const [];
  int _activeSubjectChunkIndex = 0;
  int _advertiseTick = 0;

  Map<String, dynamic>? _summary;
  Map<String, String> _studentNames = {};
  Map<String, bool> _verifiedStudents = {};
  Timer? _scanRetryTimer;
  Timer? _refreshTimer;
  Timer? _sessionActiveTimer;
  Timer? _scanCycleTimer;
  Timer? _teacherAdvertiseTimer;
  int _globalTotalHits = 0;
  StreamSubscription<DiscoveredDevice>? _scanSub;

  // Today's schedule slots from server
  List<Map<String, dynamic>> _todaySlots = [];
  Map<String, dynamic>? _selectedSlot;
  // Track which calendar date we last fetched slots for, so we re-fetch on
  // a new day even if the app was left open overnight.
  String? _lastScheduleFetchDate; // "yyyy-MM-dd"

  // Local student detection tally
  final Map<String, _StudentTally> _studentTallies = {};

  // Pending (offline) attendance — populated when submit fails
  Map<String, dynamic>? _pendingAttendance; // {sessionId, subject, decisions, totalHits}
  List<Map<String, dynamic>> _pendingAttendances = [];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _initForegroundTask();
    _loadTodaySchedule();
    _loadActiveSession();
    _loadPendingAttendance();
    // Refresh schedule + active session every 30s (date-aware — see
    // _loadTodaySchedule for the day-change logic)
    _refreshTimer = Timer.periodic(const Duration(seconds: 30), (_) {
      _loadTodaySchedule();
      if (_sessionId == null) _loadActiveSession();
    });
    // Fast polling for active session student verifications
    _sessionActiveTimer = Timer.periodic(const Duration(seconds: 6), (_) {
      if (_sessionId != null) {
        _fetchStudentNames(_sessionId!);
      }
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Refresh schedule and session whenever the app comes back to foreground
    // (e.g. teacher switches away and returns, or phone was sleeping).
    if (state == AppLifecycleState.resumed) {
      _loadTodaySchedule();
      if (_sessionId == null) _loadActiveSession();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _blePeripheral.stop();
    _scanSub?.cancel();
    _scanRetryTimer?.cancel();
    _scanCycleTimer?.cancel();
    _refreshTimer?.cancel();
    _sessionActiveTimer?.cancel();
    _serverSyncTimer?.cancel();
    _teacherAdvertiseTimer?.cancel();
    FlutterForegroundTask.stopService();
    super.dispose();
  }

  Future<void> _loadTodaySchedule() async {
    // Always re-fetch on a new calendar day (catches overnight / next-morning
    // opens where the 30s timer has been ticking but the date has rolled over).
    final today =
        DateTime.now().toIso8601String().substring(0, 10); // "yyyy-MM-dd"
    if (_lastScheduleFetchDate != null && _lastScheduleFetchDate != today) {
      if (mounted) {
        setState(() {
          _todaySlots = [];
          _selectedSlot = null;
        });
      }
    }
    try {
      final slots = await widget.api.getTodaySlots();
      if (mounted) {
        setState(() {
          _todaySlots = slots;
          _lastScheduleFetchDate = today;
          if (_selectedSlot != null &&
              !slots.any(
                (s) => s['slot_id'] == _selectedSlot!['slot_id'],
              )) {
            _selectedSlot = null;
          }
        });
      }
      await _storage.write(
        key: 'cached_teacher_today_slots',
        value: jsonEncode(slots),
      );
      await _storage.write(
        key: 'cached_teacher_today_slots_date',
        value: today,
      );
    } catch (_) {
      if (_todaySlots.isEmpty) {
        try {
          final cachedDate = await _storage.read(
            key: 'cached_teacher_today_slots_date',
          );
          if (cachedDate == today) {
            final cachedStr =
                await _storage.read(key: 'cached_teacher_today_slots');
            if (cachedStr != null && cachedStr.isNotEmpty) {
              final decoded = jsonDecode(cachedStr) as List;
              final cachedSlots = decoded.cast<Map<String, dynamic>>();
              if (mounted) {
                setState(() {
                  _todaySlots = cachedSlots;
                  _lastScheduleFetchDate = today;
                });
              }
            }
          }
        } catch (_) {}
      }
    }
  }

  // ---------------------------------------------------------------------------
  // Offline / pending attendance helpers
  // ---------------------------------------------------------------------------

  static const _kPendingAttendanceKey = 'teacher_pending_attendance';
  static const _kPendingAttendancesKey = 'teacher_pending_attendances';

  Future<void> _loadPendingAttendance() async {
    try {
      List<Map<String, dynamic>> loaded = [];
      final rawList = await _storage.read(key: _kPendingAttendancesKey);
      if (rawList != null && rawList.trim().isNotEmpty) {
        final decoded = jsonDecode(rawList);
        if (decoded is List) {
          loaded = decoded
              .map((e) => Map<String, dynamic>.from(e as Map))
              .toList();
        }
      }
      if (loaded.isEmpty) {
        final rawSingle = await _storage.read(key: _kPendingAttendanceKey);
        if (rawSingle != null && rawSingle.trim().isNotEmpty) {
          final decoded = jsonDecode(rawSingle);
          if (decoded is Map) {
            loaded = [Map<String, dynamic>.from(decoded)];
          }
        }
      }
      if (mounted) {
        setState(() {
          _pendingAttendances = loaded;
          _pendingAttendance = loaded.isNotEmpty ? loaded.first : null;
        });
      }
    } catch (_) {}
  }

  Future<void> _savePendingAttendance({
    required String sessionId,
    int? assignmentId,
    required String subject,
    required List<Map<String, dynamic>> decisions,
    required int totalHits,
    DateTime? startedAt,
  }) async {
    final data = {
      'sessionId': sessionId,
      'assignmentId': assignmentId,
      'subject': subject,
      'decisions': decisions,
      'totalHits': totalHits,
      if (startedAt != null) 'startedAt': startedAt.toUtc().toIso8601String(),
      'savedAt': DateTime.now().toUtc().toIso8601String(),
    };

    final current = List<Map<String, dynamic>>.from(_pendingAttendances);
    current.removeWhere((item) => item['sessionId'] == sessionId);
    current.insert(0, data);

    await _storage.write(
      key: _kPendingAttendancesKey,
      value: jsonEncode(current),
    );
    await _storage.write(
      key: _kPendingAttendanceKey,
      value: jsonEncode(data),
    );
    if (mounted) {
      setState(() {
        _pendingAttendances = current;
        _pendingAttendance = data;
      });
    }
  }

  Future<void> _replacePendingSessionId({
    required String oldSessionId,
    required String newSessionId,
  }) async {
    final current = _pendingAttendances
        .map((e) => Map<String, dynamic>.from(e))
        .toList();
    for (final item in current) {
      if (item['sessionId'] == oldSessionId) {
        item['sessionId'] = newSessionId;
      }
    }
    await _storage.write(
      key: _kPendingAttendancesKey,
      value: jsonEncode(current),
    );
    if (current.isNotEmpty) {
      await _storage.write(
        key: _kPendingAttendanceKey,
        value: jsonEncode(current.first),
      );
    }
    if (mounted) {
      setState(() {
        _pendingAttendances = current;
        _pendingAttendance = current.isNotEmpty ? current.first : null;
      });
    }
  }

  Future<void> _discardSpecificPendingAttendance(String sessionId) async {
    final current = List<Map<String, dynamic>>.from(_pendingAttendances);
    current.removeWhere((item) => item['sessionId'] == sessionId);
    await _storage.write(
      key: _kPendingAttendancesKey,
      value: jsonEncode(current),
    );
    if (current.isEmpty) {
      await _storage.delete(key: _kPendingAttendanceKey);
      if (mounted) {
        setState(() {
          _pendingAttendances = [];
          _pendingAttendance = null;
        });
      }
    } else {
      await _storage.write(
        key: _kPendingAttendanceKey,
        value: jsonEncode(current.first),
      );
      if (mounted) {
        setState(() {
          _pendingAttendances = current;
          _pendingAttendance = current.first;
        });
      }
    }
  }

  Future<void> _uploadSpecificPendingAttendance(
      Map<String, dynamic> session) async {
    setState(() => _loading = true);
    try {
      var sessionId = session['sessionId'] as String;
      final assignmentId = session['assignmentId'] as int?;
      final subject = (session['subject'] as String?) ?? 'Lecture';
      final decisions =
          (session['decisions'] as List).cast<Map<String, dynamic>>();

      // If the session was started offline without a server session ID,
      // create the server session now that network is available.
      if (sessionId.startsWith('offline-') || sessionId.startsWith('local-')) {
        if (assignmentId != null) {
          final newSession = await widget.api.startSession(
            subject,
            assignmentId: assignmentId,
            startsAt: session['startedAt']?.toString(),
          );
          final createdId = newSession['id'] as String;
          await _replacePendingSessionId(
            oldSessionId: sessionId,
            newSessionId: createdId,
          );
          session['sessionId'] = createdId;
          sessionId = createdId;
        } else {
          throw Exception('Missing assignment ID to create server session.');
        }
      }

      await widget.api.batchSubmitAttendance(sessionId, decisions);
      // If submit succeeds, try to end the session too (it may already be
      // ended from a partial failure — 404 is fine).
      try {
        await widget.api.endSession(
          sessionId,
          endsAt: session['savedAt']?.toString(),
        );
      } on DioException catch (e) {
        if (e.response?.statusCode != 404) rethrow;
      }

      await _discardSpecificPendingAttendance(sessionId);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Attendance uploaded successfully ✓'),
          backgroundColor: Colors.green,
        ),
      );
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Upload failed: ${_friendlyError(error)}')),
      );
      rethrow;
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  String _formatPendingDateTime(String? raw) {
    if (raw == null || raw.isEmpty) return 'Date & Time: Unknown';
    if (raw.contains('T')) {
      final parts = raw.split('T');
      final date = parts[0];
      final time = parts[1].split('.').first;
      return 'Date: $date  •  Time: $time';
    }
    return 'Date/Time: $raw';
  }

  // ---------------------------------------------------------------------------

  Map<String, String> _generateStudentRoster(String? startId, String? endId) {
    if (startId == null || endId == null) return {};
    final matchStart = RegExp(r'^([A-Za-z0-9_-]+?)(\d+)$').firstMatch(startId);
    final matchEnd = RegExp(r'^([A-Za-z0-9_-]+?)(\d+)$').firstMatch(endId);
    if (matchStart == null || matchEnd == null) return {};
    final prefixStart = matchStart.group(1);
    final prefixEnd = matchEnd.group(1);
    if (prefixStart != prefixEnd) return {};
    final startNum = int.tryParse(matchStart.group(2)!);
    final endNum = int.tryParse(matchEnd.group(2)!);
    if (startNum == null || endNum == null || startNum > endNum) return {};
    final padLen = matchStart.group(2)!.length;
    final Map<String, String> roster = {};
    for (int i = startNum; i <= endNum; i++) {
      final id = '$prefixStart${i.toString().padLeft(padLen, '0')}';
      roster[id] = id;
    }
    return roster;
  }

  Map<String, String> _rosterFromSlot(Map<String, dynamic> slot) {
    final rawRoster = slot['roster'];
    if (rawRoster is List && rawRoster.isNotEmpty) {
      final Map<String, String> names = {};
      for (final entry in rawRoster) {
        if (entry is Map) {
          final sid = entry['student_id']?.toString();
          if (sid != null && sid.isNotEmpty) {
            names[sid] = entry['student_name']?.toString() ?? sid;
          }
        }
      }
      if (names.isNotEmpty) return names;
    }
    return _generateStudentRoster(
      slot['start_student_id'] as String?,
      slot['end_student_id'] as String?,
    );
  }

  String _generateSessionTag() {
    final rng = Random();
    String tag;
    do {
      tag = rng.nextInt(1296).toRadixString(36).padLeft(2, '0');
    } while (tag == _lastSessionTag || tag == _activeSessionTag);
    return tag;
  }

  Future<void> _startSession() async {
    if (_selectedSlot == null) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('Select a class first')));
      return;
    }
    setState(() => _loading = true);
    try {
      final permsOk = await _ensureBlePermissions();
      if (!permsOk) throw Exception('Bluetooth permissions are required.');
      await _ensureBluetoothEnabled();

      final subjectName = _selectedSlot!['subject_name'] as String;
      final assignmentId = _selectedSlot!['assignment_id'] as int;
      final divisionId = _selectedSlot!['division_id'] as int;
      final batchId = _selectedSlot!['batch_id'] as int?;
      final sessionTag = _generateSessionTag();

      // 1. Start the session locally immediately without waiting for server network response
      final tempSessionId = 'offline-${DateTime.now().millisecondsSinceEpoch}';
      _sessionId = tempSessionId;
      _serverSessionCreated = false;
      _activeAssignmentId = assignmentId;
      _activeDivisionId = divisionId;
      _activeBatchId = batchId;
      _activeDivisionStartStudentId =
          _selectedSlot!['start_student_id'] as String?;
      _activeDivisionEndStudentId = _selectedSlot!['end_student_id'] as String?;
      _finalizationOpen = false;
      _summary = null;

      _activeSessionTag = sessionTag;
      _sessionStartedAt = DateTime.now().toUtc();
      _advertiseTick = 0;
      _globalTotalHits = 0;
      _activeSubjectName = subjectName;
      _activeSubjectCode = _selectedSlot!['subject_code'] as String?;
      _activeSubjectChunks = buildSubjectChunksForBeacon(
        divisionId: divisionId,
        batchId: batchId,
        sessionTag: sessionTag,
        subject: subjectName,
      );
      _activeSubjectChunkIndex = 0;
      _studentTallies.clear();
      _verifiedStudents.clear();
      _studentNames = _rosterFromSlot(_selectedSlot!);
      _isAdvertising = true;

      // 2. Start local BLE scanning, foreground task, and advertising right away
      _startStudentScan();
      _startForegroundService('Teaching: $subjectName');
      _startTeacherAdvertising(subjectName);
      if (mounted) setState(() => _loading = false);

      // 3. Handshake with server in the background (retry every 5 seconds until session ID is received)
      _startBackgroundServerSync(subjectName, assignmentId);
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(_friendlyError(error))));
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  void _startBackgroundServerSync(String subjectName, int assignmentId) {
    _serverSyncTimer?.cancel();

    Future<void> attemptSync() async {
      if (_serverSessionCreated || _sessionId == null) {
        _serverSyncTimer?.cancel();
        _serverSyncTimer = null;
        return;
      }
      try {
        final session = await widget.api.startSession(
          subjectName,
          assignmentId: assignmentId,
          startsAt: _sessionStartedAt?.toIso8601String(),
        );
        if (!mounted || _sessionId == null) return;
        final serverId = session['id'] as String;
        _sessionId = serverId;
        _serverSessionCreated = true;
        _serverSyncTimer?.cancel();
        _serverSyncTimer = null;

        // If teacher opened finalization while offline, sync it to server now
        if (_finalizationOpen) {
          try {
            await widget.api.openFinalization(serverId);
          } catch (_) {}
        }

        // Fetch roster student names from server
        _fetchStudentNames(serverId);
        if (mounted) setState(() {});
      } catch (_) {
        // Offline / server unreachable; will retry every 5 seconds
      }
    }

    // Attempt immediately once
    attemptSync();
    // And repeat every 5 seconds while teaching until session ID is acquired from server
    _serverSyncTimer = Timer.periodic(const Duration(seconds: 5), (_) {
      attemptSync();
    });
  }

  Future<void> _startTeacherAdvertising(String subjectName) async {
    _teacherAdvertiseTimer?.cancel();
    await _updateTeacherAdvertisingPayload(subjectName);

    // Cycle subject chunks every 2 seconds while keeping hit increments on a
    // 4-second cadence (every 2nd tick) so full subject names reassemble quickly.
    _teacherAdvertiseTimer = Timer.periodic(const Duration(seconds: 2), (
      _,
    ) async {
      if (!mounted || !_isAdvertising || _sessionId == null) {
        _teacherAdvertiseTimer?.cancel();
        return;
      }
      _advertiseTick++;
      if (_advertiseTick.isEven && !_finalizationOpen) {
        setState(() {
          _globalTotalHits++;
        });
      }
      if (_activeSubjectChunks.isNotEmpty) {
        _activeSubjectChunkIndex =
            (_activeSubjectChunkIndex + 1) % _activeSubjectChunks.length;
      }
      await _updateTeacherAdvertisingPayload(subjectName);
    });
  }

  Future<void> _updateTeacherAdvertisingPayload(
    String subjectName, {
    bool ended = false,
  }) async {
    if (_activeDivisionId == null) return;
    try {
      final sessionTag = _activeSessionTag ?? '00';
      final chunks = _activeSubjectChunks.isNotEmpty
          ? _activeSubjectChunks
          : buildSubjectChunksForBeacon(
              divisionId: _activeDivisionId!,
              batchId: _activeBatchId,
              sessionTag: sessionTag,
              subject: subjectName,
            );
      final idx = ended
          ? 0
          : (_activeSubjectChunkIndex % chunks.length);
      final payloadBytes = encodeTeacherBeaconPayload(
        divisionId: _activeDivisionId!,
        batchId: _activeBatchId,
        sessionTag: sessionTag,
        seq: _globalTotalHits,
        finalizationOpen: _finalizationOpen,
        ended: ended,
        chunkIndex: idx,
        totalChunks: ended ? 1 : chunks.length,
        subjectChunk: ended ? '' : chunks[idx],
      );
      final data = AdvertiseData(
        serviceUuid: kTeacherServiceUuid,
        includeDeviceName: false,
        manufacturerId: kManufacturerId,
        manufacturerData: Uint8List.fromList(payloadBytes),
      );
      await _blePeripheral.stop();
      await _blePeripheral.start(
        advertiseData: data,
        advertiseSettings: kMaxRangeAdvertiseSettings,
      );
    } catch (_) {}
  }

  void _startStudentScan() {
    _scanSub?.cancel();
    _scanCycleTimer?.cancel();
    _isScanning = true;
    _scanSub = _ble
        .scanForDevices(
          withServices: [Uuid.parse(kStudentServiceUuid)],
          scanMode: ScanMode.lowLatency,
          requireLocationServicesEnabled: false,
        )
        .listen(
          (device) {
            final parsed = _extractStudentPayload(device);
            if (parsed == null || _sessionId == null) return;
            final studentId = parsed['student_id'] as String;
            final studentDivisionId = parsed['division_id'] as int?;
            final studentBatchId = parsed['batch_id'] as int?;
            final studentSessionTag = parsed['session_tag'] as String?;

            if (studentDivisionId != _activeDivisionId ||
                studentBatchId != _activeBatchId) {
              return;
            }
            // Reject stale advertisements belonging to a previous session
            if (studentSessionTag != null &&
                _activeSessionTag != null &&
                studentSessionTag != _activeSessionTag) {
              return;
            }

            // Filter out students who are outside of active division range
            if (_activeDivisionStartStudentId != null &&
                studentId.compareTo(_activeDivisionStartStudentId!) < 0) {
              return;
            }
            if (_activeDivisionEndStudentId != null &&
                studentId.compareTo(_activeDivisionEndStudentId!) > 0) {
              return;
            }

            final hits = parsed['hits'] as int;
            final verified = parsed['verified'] as bool;
            final rssi = device.rssi;
            final ok = rssi > kRssiThreshold;

            final tally = _studentTallies.putIfAbsent(
              studentId,
              () => _StudentTally(studentId: studentId),
            );
            // Track the maximum hits ever seen to prevent display fluctuation
            if (hits > tally.hits) tally.hits = hits;
            tally.total = _globalTotalHits;
            tally.latestRssi = rssi;
            tally.latestAt = DateTime.now();
            tally.inRange = ok;
            if (verified) tally.biometricVerified = true;
            if (mounted) setState(() {});
          },
          onError: (_) {
            if (mounted) setState(() => _isScanning = false);
            _scheduleStudentScanRetry();
          },
          onDone: () {
            if (mounted) setState(() => _isScanning = false);
            _scheduleStudentScanRetry();
          },
        );

    // Periodically restart the scan every 7 seconds to bypass Android/ColorOS advertisement deduplication
    // (Minimum 6-7 seconds is required to avoid triggering Android's scan throttle: max 5 starts per 30 seconds)
    _scanCycleTimer = Timer.periodic(const Duration(seconds: 7), (_) {
      if (mounted && _sessionId != null && _isScanning) {
        setState(() {
          _isScanning = false;
        });
        _startStudentScan();
      }
    });
  }

  void _scheduleStudentScanRetry() {
    _scanRetryTimer?.cancel();
    _scanRetryTimer = Timer(const Duration(seconds: 3), () {
      if (mounted && !_isScanning && _sessionId != null) _startStudentScan();
    });
  }

  Map<String, dynamic>? _extractStudentPayload(DiscoveredDevice device) =>
      extractStudentBeaconPayload(device);

  Future<void> _endSession() async {
    if (!mounted) return;

    // Find students who are present (>= 75% hits) but have NOT verified biometrics
    final unverifiedPresent = _studentTallies.values.where((t) {
      final ratio = _globalTotalHits > 0 ? t.hits / _globalTotalHits : 0.0;
      final isPresent = ratio >= 0.75;
      final verified =
          t.biometricVerified || (_verifiedStudents[t.studentId] == true);
      return isPresent && !verified;
    }).toList();

    if (unverifiedPresent.isNotEmpty) {
      // Show dialog with unverified student list
      final result = await showDialog<String>(
        context: context,
        barrierDismissible: false,
        builder: (ctx) => AlertDialog(
          title: const Text(
            'Students Not Verified',
            style: TextStyle(fontWeight: FontWeight.w700, color: Colors.orange),
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '${unverifiedPresent.length} student(s) are present but have not completed face verification:',
                style: const TextStyle(fontSize: 14),
              ),
              const SizedBox(height: 12),
              Container(
                constraints: const BoxConstraints(maxHeight: 200),
                child: SingleChildScrollView(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: unverifiedPresent.map((t) {
                      return Padding(
                        padding: const EdgeInsets.symmetric(vertical: 3),
                        child: Row(
                          children: [
                            const Icon(
                              Icons.warning_amber_rounded,
                              size: 16,
                              color: Colors.orange,
                            ),
                            const SizedBox(width: 8),
                            Flexible(
                              child: Text(
                                formatStudentLabel(
                                  t.studentId,
                                  _studentNames[t.studentId],
                                ),
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontWeight: FontWeight.w600,
                                  fontSize: 13,
                                ),
                              ),
                            ),
                          ],
                        ),
                      );
                    }).toList(),
                  ),
                ),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, 'cancel'),
              child: const Text('Cancel'),
            ),
            FilledButton(
              style: FilledButton.styleFrom(backgroundColor: Colors.red),
              onPressed: () => Navigator.pop(ctx, 'anyway'),
              child: const Text('End Session Anyway'),
            ),
          ],
        ),
      );
      if (result != 'anyway') return;
    } else {
      // All present students are verified — simple confirmation
      final confirm = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (ctx) => AlertDialog(
          title: const Text(
            'End Session',
            style: TextStyle(fontWeight: FontWeight.w700),
          ),
          content: const Text('Do you want to end the session?'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('End Session'),
            ),
          ],
        ),
      );
      if (confirm != true) return;
    }

    _serverSyncTimer?.cancel();
    _serverSyncTimer = null;
    _teacherAdvertiseTimer?.cancel();
    _scanCycleTimer?.cancel();
    _scanRetryTimer?.cancel();
    _scanSub?.cancel();
    _isAdvertising = false;
    _isScanning = false;

    // Broadcast a short session-ended (|E) beacon immediately so students reset
    // to "No Active Lecture" right away instead of waiting for the 20s timeout.
    await _updateTeacherAdvertisingPayload(
      _activeSubjectName ?? '',
      ended: true,
    );
    final endBeaconHold = Future.delayed(const Duration(milliseconds: 1500));
    final endedAt = DateTime.now().toUtc();

    var sessionId = _sessionId;
    final assignmentId = _activeAssignmentId;

    setState(() => _loading = true);
    try {
      // If still offline, try one last sync now that session is ending
      if (sessionId == null ||
          sessionId.startsWith('offline-') ||
          !_serverSessionCreated) {
        if (assignmentId != null) {
          try {
            final serverSession = await widget.api.startSession(
              _activeSubjectName ?? 'Lecture',
              assignmentId: assignmentId,
              startsAt: _sessionStartedAt?.toIso8601String(),
            );
            sessionId = serverSession['id'] as String;
            _sessionId = sessionId;
            _serverSessionCreated = true;
          } catch (_) {
            // Still offline
          }
        }
      }

      final resolvedSessionId =
          sessionId ?? 'offline-${DateTime.now().millisecondsSinceEpoch}';

      if (_studentNames.isEmpty) {
        _studentNames = _selectedSlot != null
            ? _rosterFromSlot(_selectedSlot!)
            : _generateStudentRoster(
                _activeDivisionStartStudentId,
                _activeDivisionEndStudentId,
              );
      }

      final decisions = _studentTallies.values.map((t) {
        final verified =
            t.biometricVerified || (_verifiedStudents[t.studentId] == true);
        final hasEnoughHits =
            t.hits > 0 &&
            _globalTotalHits > 0 &&
            (t.hits / _globalTotalHits) >= 0.75;
        return {
          'student_id': t.studentId,
          'student_name':
              sanitizeStudentName(
                t.studentId,
                _studentNames[t.studentId],
              ) ??
              t.studentId,
          'is_present': hasEnoughHits && verified,
          'hits': t.hits,
          'total': _globalTotalHits,
          'verified': verified,
        };
      }).toList();

      final talliedIds = _studentTallies.keys.toSet();
      for (final entry in _studentNames.entries) {
        if (!talliedIds.contains(entry.key)) {
          decisions.add({
            'student_id': entry.key,
            'student_name':
                sanitizeStudentName(entry.key, entry.value) ?? entry.key,
            'is_present': false,
            'hits': 0,
            'total': _globalTotalHits,
            'verified': false,
          });
        }
      }

      bool attendanceSubmitted = false;
      final bool isOfflineSession =
          !_serverSessionCreated || resolvedSessionId.startsWith('offline-');

      if (isOfflineSession) {
        // ALWAYS save offline session locally, even if decisions is empty!
        await _savePendingAttendance(
          sessionId: resolvedSessionId,
          assignmentId: assignmentId,
          subject: _activeSubjectName ?? 'Lecture',
          decisions: decisions,
          totalHits: _globalTotalHits,
          startedAt: _sessionStartedAt,
        );
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text(
                'Session ended offline. Attendance saved locally. '
                'Tap "Upload" when online.',
              ),
              duration: Duration(seconds: 5),
              backgroundColor: Colors.orange,
            ),
          );
        }
      } else if (decisions.isNotEmpty) {
        try {
          await widget.api.batchSubmitAttendance(resolvedSessionId, decisions);
          attendanceSubmitted = true;
        } catch (submitError) {
          // Network error while submitting — save locally
          await _savePendingAttendance(
            sessionId: resolvedSessionId,
            assignmentId: assignmentId,
            subject: _activeSubjectName ?? 'Lecture',
            decisions: decisions,
            totalHits: _globalTotalHits,
            startedAt: _sessionStartedAt,
          );
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(
                content: Text(
                  'Network error — attendance saved locally. '
                  'Tap "Upload" to retry when online.',
                ),
                duration: Duration(seconds: 5),
                backgroundColor: Colors.orange,
              ),
            );
          }
        }
      } else {
        attendanceSubmitted = true;
      }

      // Only end on server when attendance was submitted (if submit failed,
      // pending upload will finalize/end the session cleanly when back online).
      if (attendanceSubmitted &&
          _serverSessionCreated &&
          !resolvedSessionId.startsWith('offline-')) {
        try {
          await widget.api.endSession(
            resolvedSessionId,
            endsAt: endedAt.toIso8601String(),
          );
        } on DioException catch (e) {
          if (e.response?.statusCode != 404 && mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text(
                  'Attendance saved, but failed to close session on server: '
                  '${_friendlyError(e)}',
                ),
              ),
            );
          }
        }
      }

      if (attendanceSubmitted &&
          _serverSessionCreated &&
          !resolvedSessionId.startsWith('offline-')) {
        try {
          final summary = await widget.api.getAttendanceSummary(
            resolvedSessionId,
          );
          if (mounted) setState(() => _summary = summary);
        } catch (_) {}
      }
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(_friendlyError(error))));
      }
    } finally {
      await endBeaconHold;
      try {
        await _blePeripheral.stop();
      } catch (_) {}
      FlutterForegroundTask.stopService();

      if (mounted) {
        setState(() {
          _loading = false;
          _sessionId = null;
          _serverSessionCreated = false;
          _activeAssignmentId = null;
          _finalizationOpen = false;
          _activeSubjectName = null;
          _activeSubjectCode = null;
          _activeDivisionId = null;
          _activeBatchId = null;
          _lastSessionTag = _activeSessionTag;
          _activeSessionTag = null;
          _sessionStartedAt = null;
          _activeSubjectChunks = const [];
          _activeSubjectChunkIndex = 0;
          _advertiseTick = 0;
          _globalTotalHits = 0;
          _studentTallies.clear();
          _verifiedStudents.clear();
          _studentNames = {};
        });
      }
    }
  }

  Future<void> _loadActiveSession() async {
    try {
      final session = await widget.api.getActiveSession();
      if (!mounted) return;
      final activeId = session['id'] as String;
      final activeSubject = (session['subject'] as String?) ?? 'Lecture';
      final activeSubjectCode = session['subject_code'] as String?;
      final activeFinalization =
          (session['finalization_open'] as bool?) ?? false;
      final divisionId = session['division_id'] as int?;
      final batchId = session['batch_id'] as int?;
      final sessionTag = _activeSessionTag ?? _generateSessionTag();

      setState(() {
        _sessionId = activeId;
        _serverSessionCreated = true;
        _activeAssignmentId = session['assignment_id'] as int?;
        _finalizationOpen = activeFinalization;
        _activeSubjectName = activeSubject;
        _activeSubjectCode = activeSubjectCode;
        _activeDivisionId = divisionId;
        _activeBatchId = batchId;
        _activeDivisionStartStudentId = session['start_student_id'] as String?;
        _activeDivisionEndStudentId = session['end_student_id'] as String?;
        _activeSessionTag = sessionTag;
        _sessionStartedAt ??=
            DateTime.tryParse(session['starts_at']?.toString() ?? '') ??
            DateTime.now().toUtc();
        if (divisionId != null) {
          _activeSubjectChunks = buildSubjectChunksForBeacon(
            divisionId: divisionId,
            batchId: batchId,
            sessionTag: sessionTag,
            subject: activeSubject,
          );
          _activeSubjectChunkIndex = 0;
        }
      });

      // Automatically start BLE advertising and scanning when session is recovered
      if (!_isAdvertising && !activeFinalization) {
        try {
          final permsOk = await _ensureBlePermissions();
          if (permsOk) {
            await _ensureBluetoothEnabled();
            _isAdvertising = true;
            _startStudentScan();
            _startForegroundService('Teaching: $activeSubject');
            _startTeacherAdvertising(activeSubject);
            if (mounted) setState(() {});
          }
        } catch (_) {}
      }

      _fetchStudentNames(activeId);
    } catch (_) {}
  }

  Future<void> _fetchStudentNames(String sessionId) async {
    try {
      final summary = await widget.api.getAttendanceSummary(sessionId);
      if (!mounted) return;
      final Map<String, String> names = {};
      final Map<String, bool> verified = {};
      for (final record in (summary['records'] as List)) {
        if (record['student_id'] != null) {
          if (record['student_name'] != null) {
            names[record['student_id']] = record['student_name'];
          }
          verified[record['student_id']] = record['biometric_verified'] == true;
        }
      }
      setState(() {
        if (names.isNotEmpty) {
          _studentNames = names;
        }
        _verifiedStudents = verified;
        _summary = summary;
      });
    } catch (_) {}
  }

  Future<void> _openFinalization() async {
    final sessionId = _sessionId;
    if (sessionId == null) return;

    // Immediately open finalization locally so BLE payload broadcasts |F to students
    setState(() {
      _finalizationOpen = true;
    });

    final subjectName = _activeSubjectName ?? '';
    await _updateTeacherAdvertisingPayload(subjectName);

    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Finalization opened for students.')),
      );
    }

    // If server session is already linked, notify the server too
    if (_serverSessionCreated && !sessionId.startsWith('offline-')) {
      try {
        await widget.api.openFinalization(sessionId);
      } catch (_) {}
    }
  }

  Future<void> _logout() async {
    _serverSyncTimer?.cancel();
    _teacherAdvertiseTimer?.cancel();
    _scanCycleTimer?.cancel();
    _scanRetryTimer?.cancel();
    await _blePeripheral.stop();
    _scanSub?.cancel();
    FlutterForegroundTask.stopService();
    await widget.api.clearSession();
    if (!mounted) return;
    Navigator.of(context).pushAndRemoveUntil(
      MaterialPageRoute(builder: (_) => const LoginPage()),
      (route) => false,
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final sortedStudents = _studentTallies.values.toList()
      ..sort((a, b) => a.studentId.compareTo(b.studentId));

    return Scaffold(
      backgroundColor: const Color(0xFFF0F0F5),
      appBar: AppBar(
        backgroundColor: cs.primary,
        foregroundColor: Colors.white,
        elevation: 0,
        title: const Text(
          'Teacher Dashboard',
          style: TextStyle(fontWeight: FontWeight.w700),
        ),
        actions: [
          IconButton(
            onPressed: () {
              Navigator.push(
                context,
                MaterialPageRoute(
                  builder: (_) => OfflineAttendanceListPage(
                    sessions: _pendingAttendances,
                    onUpload: _uploadSpecificPendingAttendance,
                    onDiscard: _discardSpecificPendingAttendance,
                  ),
                ),
              );
            },
            icon: Stack(
              clipBehavior: Clip.none,
              children: [
                const Icon(Icons.cloud_off_rounded),
                if (_pendingAttendances.isNotEmpty)
                  Positioned(
                    right: -2,
                    top: -2,
                    child: Container(
                      width: 8,
                      height: 8,
                      decoration: const BoxDecoration(
                        color: Colors.amber,
                        shape: BoxShape.circle,
                      ),
                    ),
                  ),
              ],
            ),
            tooltip: 'Offline / Pending Attendance',
          ),
          IconButton(
            onPressed: () {
              _loadTodaySchedule();
              if (_sessionId == null) _loadActiveSession();
            },
            icon: const Icon(Icons.refresh_rounded),
            tooltip: 'Refresh',
          ),
          IconButton(
            onPressed: _logout,
            icon: const Icon(Icons.logout_rounded),
          ),
        ],
      ),
      body: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // ── Pending (offline) attendance banner ──
            if (_pendingAttendance != null)
              Card(
                margin: const EdgeInsets.only(bottom: 12),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(16),
                  side: BorderSide(color: Colors.orange.shade300),
                ),
                elevation: 0,
                color: Colors.white,
                child: Padding(
                  padding: const EdgeInsets.all(14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        children: [
                          Icon(Icons.cloud_off_rounded,
                              color: Colors.orange.shade800, size: 20),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              '${_pendingAttendance!['subject']} (${_pendingAttendance!['sessionId']})',
                              style: const TextStyle(
                                fontWeight: FontWeight.w700,
                                fontSize: 14,
                              ),
                            ),
                          ),
                          Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 6, vertical: 2),
                            decoration: BoxDecoration(
                              color: Colors.orange.shade100,
                              borderRadius: BorderRadius.circular(4),
                            ),
                            child: Text(
                              'Offline',
                              style: TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w700,
                                color: Colors.orange.shade900,
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 6),
                      Text(
                        _formatPendingDateTime(
                            _pendingAttendance!['savedAt']?.toString()),
                        style: TextStyle(
                          fontSize: 12,
                          color: Colors.grey.shade700,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                      const SizedBox(height: 8),
                      Container(
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: Colors.orange.shade50,
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(color: Colors.orange.shade200),
                        ),
                        child: Text(
                          'You can upload this attendance. Previously it was not stored on the server, but now that your phone is connected to the server, you can send it.',
                          style: TextStyle(
                            fontSize: 12,
                            color: Colors.orange.shade900,
                            height: 1.3,
                          ),
                        ),
                      ),
                      const SizedBox(height: 10),
                      Row(
                        children: [
                          Expanded(
                            child: OutlinedButton.icon(
                              onPressed: () {
                                Navigator.push(
                                  context,
                                  MaterialPageRoute(
                                    builder: (_) =>
                                        OfflineAttendanceDetailsPage(
                                      session: _pendingAttendance!,
                                      onUpload:
                                          _uploadSpecificPendingAttendance,
                                    ),
                                  ),
                                );
                              },
                              icon: const Icon(Icons.visibility_outlined,
                                  size: 16),
                              label: const Text('Show'),
                              style: OutlinedButton.styleFrom(
                                padding:
                                    const EdgeInsets.symmetric(vertical: 10),
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(8),
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: FilledButton.icon(
                              onPressed: _loading
                                  ? null
                                  : () => _uploadSpecificPendingAttendance(
                                      _pendingAttendance!),
                              icon: const Icon(Icons.cloud_upload_outlined,
                                  size: 16),
                              label: const Text('Upload'),
                              style: FilledButton.styleFrom(
                                padding:
                                    const EdgeInsets.symmetric(vertical: 10),
                                backgroundColor: Colors.orange.shade800,
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(8),
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            if (_sessionId == null) ...[
              // ── Class picker ──
              Text(
                'Select a class to start',
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: cs.onSurface.withAlpha(160),
                  letterSpacing: 0.5,
                ),
              ),
              const SizedBox(height: 10),
              if (_todaySlots.isEmpty)
                Container(
                  padding: const EdgeInsets.all(20),
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(color: const Color(0xFFE8E8E8)),
                  ),
                  child: Column(
                    children: [
                      Icon(
                        Icons.event_busy_rounded,
                        size: 36,
                        color: cs.onSurface.withAlpha(80),
                      ),
                      const SizedBox(height: 8),
                      Text(
                        'No classes scheduled today',
                        style: TextStyle(color: cs.onSurface.withAlpha(140)),
                      ),
                    ],
                  ),
                )
              else
                ...(_todaySlots.map((slot) {
                  final isSelected =
                      _selectedSlot?['slot_id'] == slot['slot_id'];
                  return Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: InkWell(
                      onTap: () => setState(() => _selectedSlot = slot),
                      borderRadius: BorderRadius.circular(16),
                      child: AnimatedContainer(
                        duration: const Duration(milliseconds: 200),
                        padding: const EdgeInsets.all(14),
                        decoration: BoxDecoration(
                          color: isSelected
                              ? cs.primaryContainer
                              : Colors.white,
                          borderRadius: BorderRadius.circular(16),
                          border: Border.all(
                            color: isSelected
                                ? cs.primary
                                : const Color(0xFFE8E8E8),
                            width: isSelected ? 2 : 1,
                          ),
                        ),
                        child: Row(
                          children: [
                            Container(
                              width: 42,
                              height: 42,
                              decoration: BoxDecoration(
                                color: isSelected
                                    ? cs.primary
                                    : cs.primaryContainer,
                                borderRadius: BorderRadius.circular(10),
                              ),
                              child: Icon(
                                Icons.menu_book_rounded,
                                color: isSelected ? Colors.white : cs.primary,
                                size: 20,
                              ),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    '${slot['subject_name']}',
                                    style: const TextStyle(
                                      fontWeight: FontWeight.w700,
                                      fontSize: 15,
                                    ),
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    '${slot['division_label']}${slot['batch_label'] != null ? ' · ${slot['batch_label']}' : ''}'
                                    '  ${slot['time_start']}–${slot['time_end']}'
                                    '${slot['room'] != null ? '  · ${slot['room']}' : ''}',
                                    style: TextStyle(
                                      fontSize: 12,
                                      color: cs.onSurface.withAlpha(160),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            if (isSelected)
                              Icon(
                                Icons.check_circle_rounded,
                                color: cs.primary,
                              ),
                          ],
                        ),
                      ),
                    ),
                  );
                })),
              const SizedBox(height: 12),
              FilledButton.icon(
                onPressed: _loading || _selectedSlot == null
                    ? null
                    : _startSession,
                icon: const Icon(Icons.play_arrow_rounded),
                label: const Text('Start Session + BLE Broadcast'),
              ),
            ] else ...[
              // ── Active session ──
              Container(
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    colors: [cs.primary, cs.primary.withAlpha(200)],
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                  ),
                  borderRadius: BorderRadius.circular(16),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        const Icon(
                          Icons.radio_button_checked,
                          color: Colors.white,
                          size: 16,
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              const Text(
                                'Active Session details:',
                                style: TextStyle(
                                  color: Colors.white,
                                  fontWeight: FontWeight.w700,
                                  fontSize: 14,
                                ),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                'Lecture Subject : ${_activeSubjectName ?? ""}',
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontWeight: FontWeight.w600,
                                  fontSize: 13,
                                ),
                              ),
                              Text(
                                'Subject Code : ${_activeSubjectCode ?? ""}',
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontWeight: FontWeight.w600,
                                  fontSize: 13,
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 8),
                        Builder(
                          builder: (_) {
                            final liveCounts = computeLiveAttendanceCounts(
                              bleVerifiedIds: _studentTallies.values
                                  .where((t) => t.biometricVerified)
                                  .map((t) => t.studentId),
                              serverVerified: _verifiedStudents,
                              summaryTotalStudents:
                                  (_summary?['total_students'] as num?)
                                      ?.toInt(),
                              localRosterCount: _studentNames.length,
                              detectedCount: _studentTallies.length,
                            );
                            if (_summary == null && liveCounts.total == 0) {
                              return const SizedBox.shrink();
                            }
                            return Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 4,
                              ),
                              decoration: BoxDecoration(
                                color: Colors.white.withAlpha(50),
                                borderRadius: BorderRadius.circular(20),
                              ),
                              child: Text(
                                '${liveCounts.present}/${liveCounts.total} present',
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            );
                          },
                        ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    Text(
                      'Total hits sent: $_globalTotalHits',
                      style: const TextStyle(
                        color: Colors.white70,
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 10),
              if (!_finalizationOpen)
                SizedBox(
                  width: double.infinity,
                  child: FilledButton.icon(
                    onPressed: _loading ? null : _openFinalization,
                    icon: const Icon(Icons.how_to_reg_rounded),
                    label: const Text('Open Finalization'),
                  ),
                )
              else
                SizedBox(
                  width: double.infinity,
                  child: FilledButton.icon(
                    style: FilledButton.styleFrom(backgroundColor: Colors.red),
                    onPressed: _loading ? null : _endSession,
                    icon: const Icon(Icons.stop_circle_outlined),
                    label: const Text('End Session'),
                  ),
                ),
              const SizedBox(height: 14),
              Row(
                children: [
                  Text(
                    'Detected students',
                    style: TextStyle(
                      fontWeight: FontWeight.w700,
                      color: cs.onSurface,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 2,
                    ),
                    decoration: BoxDecoration(
                      color: cs.primaryContainer,
                      borderRadius: BorderRadius.circular(20),
                    ),
                    child: Text(
                      '${sortedStudents.length}',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                        color: cs.primary,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Expanded(
                child: sortedStudents.isEmpty
                    ? Center(
                        child: Text(
                          'Waiting for students…',
                          style: TextStyle(color: cs.onSurface.withAlpha(120)),
                        ),
                      )
                    : ListView.separated(
                        itemCount: sortedStudents.length,
                        separatorBuilder: (_, index) =>
                            const SizedBox(height: 6),
                        itemBuilder: (context, index) {
                          final s = sortedStudents[index];
                          final ratio = _globalTotalHits > 0
                              ? s.hits / _globalTotalHits
                              : 0.0;
                          return Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 14,
                              vertical: 10,
                            ),
                            decoration: BoxDecoration(
                              color: Colors.white,
                              borderRadius: BorderRadius.circular(12),
                              border: Border.all(
                                color: s.inRange
                                    ? const Color(0xFFBBF7D0)
                                    : const Color(0xFFE8E8E8),
                              ),
                            ),
                            child: Row(
                              children: [
                                Container(
                                  width: 36,
                                  height: 36,
                                  decoration: BoxDecoration(
                                    color: s.inRange
                                        ? const Color(0xFFDCFCE7)
                                        : const Color(0xFFF5F5F5),
                                    borderRadius: BorderRadius.circular(10),
                                  ),
                                  child: Icon(
                                    Icons.person_rounded,
                                    color: s.inRange
                                        ? Colors.green.shade700
                                        : Colors.grey,
                                    size: 20,
                                  ),
                                ),
                                const SizedBox(width: 10),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Row(
                                        children: [
                                          Flexible(
                                            child: Text(
                                              formatStudentLabel(
                                                s.studentId,
                                                _studentNames[s.studentId],
                                              ),
                                              overflow: TextOverflow.ellipsis,
                                              style: const TextStyle(
                                                fontWeight: FontWeight.w700,
                                                fontSize: 14,
                                              ),
                                            ),
                                          ),
                                          // Status badge when finalization is open
                                          if (_finalizationOpen) ...[
                                            const SizedBox(width: 6),
                                            Builder(
                                              builder: (_) {
                                                final ratio =
                                                    _globalTotalHits > 0
                                                    ? s.hits / _globalTotalHits
                                                    : 0.0;
                                                // Use BLE flag first, fall back to server-polled status
                                                final bool verified =
                                                    s.biometricVerified ||
                                                    (_verifiedStudents[s
                                                            .studentId] ==
                                                        true);
                                                String label;
                                                Color textColor;
                                                Color bgColor;
                                                Color borderColor;
                                                if (verified) {
                                                  label = 'Verified';
                                                  textColor = Colors.blue;
                                                  bgColor = Colors.blue.shade50;
                                                  borderColor =
                                                      Colors.blue.shade200;
                                                } else if (ratio < 0.75) {
                                                  label = 'Not Eligible';
                                                  textColor = Colors.red;
                                                  bgColor = Colors.red.shade50;
                                                  borderColor =
                                                      Colors.red.shade200;
                                                } else {
                                                  label = 'Not verified';
                                                  textColor = Colors.orange;
                                                  bgColor =
                                                      Colors.orange.shade50;
                                                  borderColor =
                                                      Colors.orange.shade200;
                                                }
                                                return Container(
                                                  padding:
                                                      const EdgeInsets.symmetric(
                                                        horizontal: 6,
                                                        vertical: 2,
                                                      ),
                                                  decoration: BoxDecoration(
                                                    color: bgColor,
                                                    borderRadius:
                                                        BorderRadius.circular(
                                                          4,
                                                        ),
                                                    border: Border.all(
                                                      color: borderColor,
                                                    ),
                                                  ),
                                                  child: Text(
                                                    label,
                                                    style: TextStyle(
                                                      fontSize: 10,
                                                      color: textColor,
                                                      fontWeight:
                                                          FontWeight.w600,
                                                    ),
                                                  ),
                                                );
                                              },
                                            ),
                                          ],
                                        ],
                                      ),
                                      Text(
                                        '${s.hits}/$_globalTotalHits hits · RSSI ${s.latestRssi ?? '-'} · ${_timeAgo(s.latestAt)}',
                                        style: TextStyle(
                                          fontSize: 11,
                                          color: cs.onSurface.withAlpha(140),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                SizedBox(
                                  width: 36,
                                  child: CircularProgressIndicator(
                                    value: ratio,
                                    strokeWidth: 3,
                                    backgroundColor: const Color(0xFFE8E8E8),
                                    color: ratio >= 0.75
                                        ? Colors.green
                                        : Colors.orange,
                                  ),
                                ),
                              ],
                            ),
                          );
                        },
                      ),
              ),
            ],
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
  }

  String _timeAgo(DateTime? dt) {
    if (dt == null) return '-';
    final diff = DateTime.now().difference(dt);
    if (diff.inSeconds < 60) return '${diff.inSeconds}s ago';
    return '${diff.inMinutes}m ago';
  }
}

class _StudentTally {
  _StudentTally({required this.studentId});
  final String studentId;
  int hits = 0;
  int total = 0;
  int? latestRssi;
  DateTime? latestAt;
  bool inRange = false;
  bool biometricVerified = false;
}

class _EnrollmentScope {
  const _EnrollmentScope({required this.divisionId, this.batchId});

  final int divisionId;
  final int? batchId;

  bool matches(int divisionId, int? batchId) {
    if (this.divisionId != divisionId) return false;
    if (batchId == null) return true;
    return this.batchId == batchId;
  }
}

// ===========================================================================
// STUDENT PAGE
// ===========================================================================

class StudentPage extends StatefulWidget {
  const StudentPage({
    super.key,
    required this.api,
    this.promptFaceSetup = false,
  });
  final ApiClient api;
  final bool promptFaceSetup;

  @override
  State<StudentPage> createState() => _StudentPageState();
}

class _StudentPageState extends State<StudentPage>
    with WidgetsBindingObserver {
  final FlutterReactiveBle _ble = FlutterReactiveBle();
  final FlutterBlePeripheral _blePeripheral = FlutterBlePeripheral();

  StreamSubscription<DiscoveredDevice>? _scanSub;
  StreamSubscription<BleStatus>? _bleStatusSub;

  String? _subject;
  String? _teacherName;
  List<int> _studentDivisionIds = [];
  List<_EnrollmentScope> _studentEnrollments = [];
  String? _studentIdentifier;
  int? _currentClassDivisionId;
  int? _currentClassBatchId;
  bool _scanning = false;
  bool _advertising = false;
  bool _finalizationOpen = false;
  bool _blePermissionsGranted = true;
  String? _scanError;
  Timer? _scanRetryTimer;
  Timer? _scanCycleTimer;
  DateTime? _lastTeacherBeaconTime;
  BleStatus _bleStatus = BleStatus.unknown;

  bool _lectureDetected = false;
  String? _activeSessionTag;
  final Map<String, DateTime> _endedSessionTags = {};
  final Map<int, String> _subjectChunks = {};
  int _subjectTotalChunks = 0;

  // Debounced proximity
  bool? _proximityOk;
  bool? _rawProximityOk;
  Timer? _proximityDebounceTimer;

  // Local presence tracking (mirrors teacher-side logic)
  int _totalBeaconReadings = 0;
  int _inRangeHits = 0;
  bool _biometricDone = false;
  bool _faceRegistered = false;
  double get _hitRatio =>
      _totalBeaconReadings > 0 ? _inRangeHits / _totalBeaconReadings : 0.0;
  bool get _meetsThreshold => _hitRatio >= kPresenceThreshold;

  void _resetStudentSessionState() {
    _proximityDebounceTimer?.cancel();
    _lastTeacherBeaconTime = null;
    _lectureDetected = false;
    _activeSessionTag = null;
    _currentClassDivisionId = null;
    _currentClassBatchId = null;
    _subject = null;
    _teacherName = null;
    _subjectChunks.clear();
    _subjectTotalChunks = 0;
    _proximityOk = null;
    _rawProximityOk = null;
    _finalizationOpen = false;
    _biometricDone = false;
    _totalBeaconReadings = 0;
    _inRangeHits = 0;
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _initForegroundTask();
    _watchBleStatus();
    _loadFaceRegistrationStatus();
    _bootstrap();
    // Prompt face setup after first frame if no face registered in DB
    if (widget.promptFaceSetup) {
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => _promptFaceSetupIfNeeded(),
      );
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      if (_bleStatus == BleStatus.ready &&
          _blePermissionsGranted &&
          !_scanning) {
        _startScan();
      }
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _scanSub?.cancel();
    _bleStatusSub?.cancel();
    _scanRetryTimer?.cancel();
    _scanCycleTimer?.cancel();
    _proximityDebounceTimer?.cancel();
    _blePeripheral.stop();
    FlutterForegroundTask.stopService();
    super.dispose();
  }


  void _watchBleStatus() {
    _bleStatusSub = _ble.statusStream.listen((status) {
      if (!mounted) return;
      setState(() => _bleStatus = status);

      if (status == BleStatus.ready &&
          _blePermissionsGranted &&
          !_scanning) {
        _startScan();
        return;
      }

      if (status != BleStatus.ready && _scanning) {
        _scanSub?.cancel();
        setState(() {
          _scanning = false;
          _scanError = 'Bluetooth state is $status';
        });
      }
    });
  }

  Future<void> _loadStudentDivisionIds() async {
    const storage = FlutterSecureStorage();
    final idsStr = await storage.read(key: 'student_division_ids');
    if (idsStr != null && idsStr.isNotEmpty) {
      _studentDivisionIds = idsStr
          .split(',')
          .map((e) => int.tryParse(e))
          .whereType<int>()
          .toList();
    }
    final enrollmentsStr = await storage.read(key: 'student_enrollments');
    if (enrollmentsStr != null && enrollmentsStr.isNotEmpty) {
      try {
        final decoded = jsonDecode(enrollmentsStr) as List<dynamic>;
        _studentEnrollments = decoded
            .whereType<Map>()
            .map(
              (e) => _EnrollmentScope(
                divisionId: e['division_id'] as int,
                batchId: e['batch_id'] as int?,
              ),
            )
            .toList();
      } catch (_) {
        _studentEnrollments = [];
      }
    }
    if (_studentEnrollments.isEmpty) {
      _studentEnrollments = _studentDivisionIds
          .map((divisionId) => _EnrollmentScope(divisionId: divisionId))
          .toList();
    }
  }

  Future<void> _bootstrap() async {
    // Load student division IDs
    await _loadStudentDivisionIds();
    // Load saved student identifier
    _studentIdentifier = await widget.api.readIdentifier();

    final permsOk = await _ensureBleScanPermissions();
    if (!permsOk) {
      if (mounted) {
        setState(() {
          _blePermissionsGranted = false;
          _scanError = 'Nearby devices permission denied.';
        });
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Bluetooth permissions are required for scanning.'),
          ),
        );
      }
      return;
    }

    // Prompt to enable BT if needed
    await _ensureBluetoothEnabled();

    _startScan();
    _startStudentAdvertising();
    _startForegroundService('BLE Attendance — scanning');
  }

  void _showNotEligibleDialog() {
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        title: const Text(
          'Not Eligible',
          style: TextStyle(fontWeight: FontWeight.w700, color: Colors.red),
        ),
        content: const Text(
          'You are not eligible for the test because your presence ratio is below 75%.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('OK'),
          ),
        ],
      ),
    );
  }

  Future<void> _startStudentAdvertising() async {
    if (_studentIdentifier == null) return;
    try {
      final permsOk = await _ensureBleAdvertisePermissions();
      if (!permsOk) return;
      await _updateStudentAdvertising();
      if (mounted) setState(() => _advertising = true);
    } catch (_) {
      // BLE peripheral advertising may fail on some devices
    }
  }

  Future<void> _updateStudentAdvertising() async {
    if (_studentIdentifier == null) return;
    try {
      final payloadBytes = encodeStudentBeaconPayload(
        studentId: _studentIdentifier!,
        hits: _inRangeHits,
        divisionId: _currentClassDivisionId,
        batchId: _currentClassBatchId,
        sessionTag: _activeSessionTag,
        biometricVerified: _biometricDone,
      );
      final data = AdvertiseData(
        serviceUuid: kStudentServiceUuid,
        includeDeviceName: false,
        manufacturerId: kManufacturerId,
        manufacturerData: Uint8List.fromList(payloadBytes),
      );
      await _blePeripheral.stop();
      await _blePeripheral.start(
        advertiseData: data,
        advertiseSettings: kMaxRangeAdvertiseSettings,
      );
    } catch (_) {}
  }

  Future<void> _startScan() async {
    if (_scanning) return;
    if (_bleStatus != BleStatus.ready) {
      if (mounted) {
        setState(() {
          _scanning = false;
          _scanError = 'Bluetooth not ready: $_bleStatus';
        });
      }
      _scheduleScanRetry();
      return;
    }
    _scanRetryTimer?.cancel();
    _scanCycleTimer?.cancel();
    await _scanSub?.cancel();

    setState(() {
      _scanning = true;
      _scanError = null;
    });

    _scanSub = _ble
        .scanForDevices(
          withServices: [Uuid.parse(kTeacherServiceUuid)],
          scanMode: ScanMode.lowLatency,
          requireLocationServicesEnabled: false,
        )
        .listen(
          (device) {
            final payload = _decodeTeacherPayload(device);
            if (payload == null) return;

            final divId = payload['divisionId'] as int?;
            final batchId = payload['batchId'] as int?;
            if (divId == null ||
                !_studentEnrollments.any((e) => e.matches(divId, batchId))) {
              return; // Ignore neighbor teacher's beacon
            }

            final ended = payload['ended'] as bool? ?? false;
            final sessionTag = payload['sessionTag'] as String?;

            if (ended) {
              if (sessionTag != null && sessionTag.isNotEmpty) {
                final now = DateTime.now();
                _endedSessionTags[sessionTag] = now;
                _endedSessionTags.removeWhere(
                  (_, t) => now.difference(t).inSeconds > 15,
                );
              }
              final hadState =
                  _lectureDetected ||
                  _subject != null ||
                  _biometricDone ||
                  _finalizationOpen ||
                  _currentClassDivisionId != null ||
                  _proximityOk != null;
              if (hadState) {
                if (mounted) {
                  setState(_resetStudentSessionState);
                } else {
                  _resetStudentSessionState();
                }
                _updateStudentAdvertising();
              }
              return;
            }

            // Ignore delayed packets from a session that just ended
            if (sessionTag != null) {
              final endedAt = _endedSessionTags[sessionTag];
              if (endedAt != null) {
                if (DateTime.now().difference(endedAt).inSeconds <= 15) {
                  return;
                }
                _endedSessionTags.remove(sessionTag);
              }
            }

            final seq = payload['seq'] as int?;
            final switchedTag =
                sessionTag != null &&
                _activeSessionTag != null &&
                sessionTag != _activeSessionTag;
            final switchedLegacySeq =
                seq != null &&
                ((_totalBeaconReadings > 0 && seq < _totalBeaconReadings) ||
                    (_biometricDone && seq == 0));
            final switchedScope =
                _lectureDetected &&
                (_currentClassDivisionId != divId ||
                    _currentClassBatchId != batchId);
            final isRestartedSession =
                switchedTag || switchedLegacySeq || switchedScope;

            if (isRestartedSession) {
              _resetStudentSessionState();
            }

            var shouldUpdateAdv = false;
            if (!_lectureDetected) {
              _lectureDetected = true;
              shouldUpdateAdv = true;
            }
            if (sessionTag != null && _activeSessionTag != sessionTag) {
              _activeSessionTag = sessionTag;
              shouldUpdateAdv = true;
            }
            if (_currentClassDivisionId != divId ||
                _currentClassBatchId != batchId) {
              _currentClassDivisionId = divId;
              _currentClassBatchId = batchId;
              shouldUpdateAdv = true;
            }

            final rssi = device.rssi;
            final ok = rssi > kRssiThreshold;

            if (seq != null && seq > _totalBeaconReadings) {
              _totalBeaconReadings = seq;
              if (ok) {
                _inRangeHits++;
              }
              shouldUpdateAdv = true;
            }

            if (shouldUpdateAdv) {
              _updateStudentAdvertising();
            }

            _lastTeacherBeaconTime = DateTime.now();

            // Debounce proximity changes
            _updateDebouncedProximity(ok);

            // Detect finalization via BLE (works even without internet)
            final bleFinalization =
                payload['finalizationOpen'] as bool? ?? false;
            var finalizationChanged = false;
            if (bleFinalization && !_finalizationOpen) {
              _finalizationOpen = true;
              finalizationChanged = true;
              if (mounted && !_meetsThreshold) {
                _showNotEligibleDialog();
              }
            } else if (!bleFinalization && _finalizationOpen) {
              _finalizationOpen = false;
              finalizationChanged = true;
            }

            // Reassemble full subject name from chunks (3| format) or legacy string
            String? resolvedSubject;
            final directSubject = payload['subject'] as String?;
            if (directSubject != null && directSubject.isNotEmpty) {
              resolvedSubject = directSubject;
            } else {
              final chunkIndex = payload['chunkIndex'] as int?;
              final totalChunks = payload['totalChunks'] as int?;
              final subjectChunk = payload['subjectChunk'] as String?;
              if (chunkIndex != null &&
                  totalChunks != null &&
                  totalChunks > 0 &&
                  subjectChunk != null) {
                if (_subjectTotalChunks != totalChunks) {
                  _subjectChunks.clear();
                  _subjectTotalChunks = totalChunks;
                }
                _subjectChunks[chunkIndex] = subjectChunk;
                if (_subjectChunks.length == totalChunks) {
                  final buffer = StringBuffer();
                  var complete = true;
                  for (var i = 0; i < totalChunks; i++) {
                    final part = _subjectChunks[i];
                    if (part == null) {
                      complete = false;
                      break;
                    }
                    buffer.write(part);
                  }
                  if (complete && buffer.isNotEmpty) {
                    resolvedSubject = buffer.toString();
                  }
                }
              }
            }

            final subjectChanged =
                resolvedSubject != null && _subject != resolvedSubject;
            if (mounted &&
                (isRestartedSession ||
                    shouldUpdateAdv ||
                    finalizationChanged ||
                    subjectChanged)) {
              setState(() {
                if (resolvedSubject != null) {
                  _subject = resolvedSubject;
                }
              });
            }
          },
          onError: (error) {
            if (mounted) {
              setState(() {
                _scanning = false;
                _scanError = 'Scan error: $error';
              });
              _scheduleScanRetry();
            }
          },
          onDone: () {
            if (mounted) {
              setState(() {
                _scanning = false;
                _scanError = 'Scan ended. Retrying...';
              });
              _scheduleScanRetry();
            }
          },
        );

    // Periodically restart the scan every 7 seconds to bypass Android/ColorOS advertisement deduplication
    // (Minimum 6-7 seconds is required to avoid triggering Android's scan throttle: max 5 starts per 30 seconds)
    _scanCycleTimer = Timer.periodic(const Duration(seconds: 7), (_) {
      if (!mounted) return;

      // Reset active session and proximity if teacher beacon hasn't been heard for > 20s
      if (_lastTeacherBeaconTime != null &&
          DateTime.now().difference(_lastTeacherBeaconTime!) >
              const Duration(seconds: 20)) {
        setState(_resetStudentSessionState);
        _updateStudentAdvertising();
      }

      if (_scanning && _bleStatus == BleStatus.ready) {
        setState(() {
          _scanning = false;
        });
        _startScan();
      }
    });
  }

  void _updateDebouncedProximity(bool newValue) {
    if (_rawProximityOk == newValue) return;

    _rawProximityOk = newValue;
    _proximityDebounceTimer?.cancel();
    _proximityDebounceTimer = Timer(kProximityDebounceDuration, () {
      if (!mounted) return;
      if (_proximityOk != newValue) {
        setState(() => _proximityOk = newValue);
      }
    });
  }

  Map<String, dynamic>? _decodeTeacherPayload(DiscoveredDevice device) =>
      decodeTeacherBeaconPayload(device);

  void _scheduleScanRetry() {
    _scanRetryTimer?.cancel();
    _scanRetryTimer = Timer(const Duration(seconds: 3), () async {
      if (!mounted || !_blePermissionsGranted || _scanning) return;
      await _startScan();
    });
  }

  Future<void> _promptFaceSetupIfNeeded() async {
    if (!mounted) return;
    final confirmed = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        title: const Text(
          'Set Up Face ID',
          style: TextStyle(fontWeight: FontWeight.w700),
        ),
        content: const Text(
          'You don\'t have a face profile registered yet.\n\n'
          'Face verification is required to finalize attendance. '
          'Set it up now so you\'re ready when class starts.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Later'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Set Up Now'),
          ),
        ],
      ),
    );
    if (confirmed == true) {
      await _registerFace();
    }
  }

  Future<void> _loadFaceRegistrationStatus() async {
    const storage = FlutterSecureStorage();
    final registered = await storage.read(key: 'face_registered');
    if (mounted) {
      setState(() => _faceRegistered = registered == 'true');
    }
  }

  Future<bool> _registerFace() async {
    // Request camera permission
    final camStatus = await Permission.camera.request();
    if (!camStatus.isGranted) {
      if (!mounted) return false;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Camera permission is required for face verification.'),
        ),
      );
      return false;
    }

    if (!mounted) return false;
    final registered = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => FaceRegistrationPage(
          onUpload: (embedding) async {
            await widget.api.registerFace(embedding);
            return true;
          },
        ),
      ),
    );
    if (registered == true && mounted) {
      setState(() => _faceRegistered = true);
      return true;
    }
    return false;
  }

  Future<void> _finalizeWithBiometric() async {
    if (!_finalizationOpen) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Teacher has not opened finalization yet.'),
        ),
      );
      return;
    }

    if (!_faceRegistered) {
      final registered = await _registerFace();
      if (!registered) {
        return; // User cancelled registration
      }
    }

    // Navigate to face verification
    final targetSessionTag = _activeSessionTag;
    final targetDivisionId = _currentClassDivisionId;

    if (!mounted) return;
    final verified = await Navigator.of(context).push<bool>(
      MaterialPageRoute(builder: (_) => const FaceVerificationDialog()),
    );

    if (verified == true) {
      if (!mounted) return;
      if (!_lectureDetected ||
          !_finalizationOpen ||
          _activeSessionTag != targetSessionTag ||
          _currentClassDivisionId != targetDivisionId) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Session ended before face verification completed.'),
          ),
        );
        return;
      }

      // Face matched — set flag and broadcast via BLE
      setState(() => _biometricDone = true);
      await _updateStudentAdvertising();

      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('✅ Face verified — your presence is recorded'),
          backgroundColor: Color(0xFF16A34A),
          duration: Duration(seconds: 4),
        ),
      );
    } else if (verified == false) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('❌ Face verification failed'),
          backgroundColor: Color(0xFFDC2626),
          duration: Duration(seconds: 4),
        ),
      );
    }
  }

  Future<void> _reRegisterFace() async {
    // Request camera permission
    final camStatus = await Permission.camera.request();
    if (!camStatus.isGranted) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Camera permission is required.')),
      );
      return;
    }

    if (!mounted) return;
    final registered = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => FaceRegistrationPage(
          onUpload: (embedding) async {
            await widget.api.reRegisterFace(embedding);
            return true;
          },
        ),
      ),
    );
    if (registered == true && mounted) {
      setState(() => _faceRegistered = true);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Face re-registered successfully.')),
      );
    }
  }

  Future<void> _logout() async {
    _scanRetryTimer?.cancel();
    _scanCycleTimer?.cancel();
    _proximityDebounceTimer?.cancel();
    _scanSub?.cancel();
    _bleStatusSub?.cancel();
    _blePeripheral.stop();
    FlutterForegroundTask.stopService();
    await widget.api.clearSession();
    if (!mounted) return;
    Navigator.of(context).pushAndRemoveUntil(
      MaterialPageRoute(builder: (_) => const LoginPage()),
      (route) => false,
    );
  }

  Future<void> _showChangePasswordDialog() async {
    final oldCtrl = TextEditingController();
    final newCtrl = TextEditingController();
    final confirmCtrl = TextEditingController();
    String? error;

    await showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setS) => AlertDialog(
          title: const Text(
            'Change Password',
            style: TextStyle(fontWeight: FontWeight.w700),
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: oldCtrl,
                obscureText: true,
                decoration: const InputDecoration(
                  labelText: 'Current password',
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: newCtrl,
                obscureText: true,
                decoration: const InputDecoration(
                  labelText: 'New password (min 6 chars)',
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: confirmCtrl,
                obscureText: true,
                decoration: const InputDecoration(
                  labelText: 'Confirm new password',
                ),
              ),
              if (error != null) ...[
                const SizedBox(height: 10),
                Text(
                  error!,
                  style: const TextStyle(color: Colors.red, fontSize: 13),
                ),
              ],
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () async {
                if (newCtrl.text != confirmCtrl.text) {
                  setS(() => error = 'Passwords do not match');
                  return;
                }
                if (newCtrl.text.length < 6) {
                  setS(
                    () => error = 'New password must be at least 6 characters',
                  );
                  return;
                }
                try {
                  await widget.api.changePassword(oldCtrl.text, newCtrl.text);
                  if (ctx.mounted) Navigator.pop(ctx);
                  if (mounted) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(
                        content: Text('Password changed successfully'),
                      ),
                    );
                  }
                } catch (e) {
                  setS(() => error = _friendlyError(e));
                }
              },
              child: const Text('Save'),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final hasLecture = _lectureDetected || _subject != null;
    final proximityText = _proximityOk == null
        ? 'Searching for teacher…'
        : (_proximityOk! ? 'In Range' : 'Out of Range');
    final proximityIcon = _proximityOk == null
        ? Icons.radar_rounded
        : (_proximityOk! ? Icons.wifi_rounded : Icons.wifi_off_rounded);

    return Scaffold(
      backgroundColor: const Color(0xFFF0F0F5),
      appBar: AppBar(
        backgroundColor: cs.primary,
        foregroundColor: Colors.white,
        elevation: 0,
        title: const Text(
          'Student Dashboard',
          style: TextStyle(fontWeight: FontWeight.w700),
        ),
        actions: [
          IconButton(
            onPressed: () {
              _loadFaceRegistrationStatus();
              _startScan();
              ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(
                  content: Text('Scanning for teacher beacon...'),
                  duration: Duration(seconds: 2),
                ),
              );
            },
            icon: const Icon(Icons.refresh_rounded),
            tooltip: 'Refresh',
          ),
          PopupMenuButton<String>(
            icon: const Icon(Icons.more_vert_rounded),
            onSelected: (value) {
              switch (value) {
                case 'password':
                  _showChangePasswordDialog();
                  break;
                case 'reregister':
                  _reRegisterFace();
                  break;
                case 'logout':
                  _logout();
                  break;
              }
            },
            itemBuilder: (_) => [
              const PopupMenuItem(
                value: 'password',
                child: Text('Change Password'),
              ),
              const PopupMenuItem(
                value: 'reregister',
                child: Text('Re-register Face'),
              ),
              const PopupMenuItem(value: 'logout', child: Text('Logout')),
            ],
          ),
        ],
      ),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // Subject card
            Container(
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: hasLecture
                    ? cs.primaryContainer
                    : const Color(0xFFF5F5F5),
                borderRadius: BorderRadius.circular(16),
                border: Border.all(
                  color: hasLecture
                      ? cs.primary.withAlpha(60)
                      : const Color(0xFFE8E8E8),
                ),
              ),
              child: Row(
                children: [
                  Container(
                    width: 44,
                    height: 44,
                    decoration: BoxDecoration(
                      color: hasLecture ? cs.primary : Colors.grey.shade300,
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Icon(
                      Icons.menu_book_rounded,
                      color: hasLecture ? Colors.white : Colors.grey,
                      size: 22,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          _subject ??
                              (_lectureDetected
                                  ? 'Loading lecture…'
                                  : 'No Active Lecture'),
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            color: cs.onSurface.withAlpha(200),
                            letterSpacing: 0.2,
                          ),
                        ),
                        if (hasLecture &&
                            _teacherName != null &&
                            _teacherName!.isNotEmpty) ...[
                          const SizedBox(height: 4),
                          Text(
                            'Teacher: $_teacherName',
                            style: TextStyle(
                              fontSize: 13,
                              color: cs.onSurface.withAlpha(160),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
              ),
            ),

            const SizedBox(height: 16),

            const SizedBox(height: 16),

            // Status info card
            Container(
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(16),
                border: Border.all(color: const Color(0xFFE8E8E8)),
              ),
              child: Column(
                children: [
                  _StatusRow(
                    icon: proximityIcon,
                    label: 'STATUS',
                    value: proximityText,
                    active: _proximityOk ?? false,
                  ),
                  const Divider(height: 16),
                  _StatusRow(
                    icon: Icons.bluetooth_searching_rounded,
                    label: 'BLE Scan',
                    value: _scanning ? 'Active' : 'Off',
                    active: _scanning,
                  ),
                  const Divider(height: 16),
                  _StatusRow(
                    icon: Icons.broadcast_on_personal_rounded,
                    label: 'Student ID',
                    value: _advertising ? (_studentIdentifier ?? 'On') : 'Off',
                    active: _advertising,
                  ),
                  const Divider(height: 16),
                  _StatusRow(
                    icon: Icons.how_to_reg_rounded,
                    label: 'Finalization',
                    value: _finalizationOpen
                        ? 'Open — tap button below'
                        : 'Waiting for teacher',
                    active: _finalizationOpen,
                  ),
                  if (_scanError != null) ...[
                    const Divider(height: 16),
                    _StatusRow(
                      icon: Icons.warning_amber_rounded,
                      label: 'Status',
                      value: _scanError!,
                      active: false,
                      isWarning: true,
                    ),
                  ],
                  if (!_blePermissionsGranted) ...[
                    const Divider(height: 16),
                    _StatusRow(
                      icon: Icons.block_rounded,
                      label: 'Permission',
                      value: 'Nearby devices denied',
                      active: false,
                      isWarning: true,
                    ),
                  ],
                ],
              ),
            ),

            const SizedBox(height: 16),

            // Finalize button
            FilledButton.icon(
              onPressed: (_finalizationOpen && !_biometricDone)
                  ? () {
                      if (!_meetsThreshold) {
                        _showNotEligibleDialog();
                      } else {
                        _finalizeWithBiometric();
                      }
                    }
                  : null,
              icon: Icon(
                _biometricDone
                    ? Icons.check_circle_rounded
                    : Icons.face_rounded,
              ),
              label: Text(
                _biometricDone
                    ? 'Attendance Verified ✅'
                    : 'Finalize Attendance (Face Scan)',
              ),
            ),

            if (Platform.isAndroid) ...[
              const SizedBox(height: 10),
              OutlinedButton.icon(
                onPressed: () async {
                  const intent = AndroidIntent(
                    action:
                        'android.settings.IGNORE_BATTERY_OPTIMIZATION_SETTINGS',
                  );
                  await intent.launch();
                },
                icon: const Icon(Icons.battery_saver_outlined),
                label: const Text('Disable Battery Optimization'),
              ),
              const SizedBox(height: 6),
              OutlinedButton.icon(
                onPressed: _openAutoStartSettings,
                icon: const Icon(Icons.settings_outlined),
                label: const Text('Fix Background Restrictions'),
              ),
            ],
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
  }

  Future<void> _openAutoStartSettings() async {
    if (!Platform.isAndroid) return;
    // Try Xiaomi/MIUI autostart intent
    try {
      final intent = AndroidIntent(
        action: 'android.intent.action.MAIN',
        package: 'com.miui.securitycenter',
        componentName:
            'com.miui.securitycenter/com.miui.permcenter.autostart.AutoStartManagementActivity',
      );
      await intent.launch();
      return;
    } catch (_) {}

    // Fallback: open app info
    try {
      final intent = AndroidIntent(
        action: 'android.settings.APPLICATION_DETAILS_SETTINGS',
        data: 'package:com.example.ble_attendance_mobile',
      );
      await intent.launch();
    } catch (_) {}
  }
}

class _StatusRow extends StatelessWidget {
  const _StatusRow({
    required this.icon,
    required this.label,
    required this.value,
    required this.active,
    this.isWarning = false,
  });
  final IconData icon;
  final String label;
  final String value;
  final bool active;
  final bool isWarning;

  @override
  Widget build(BuildContext context) {
    final color = isWarning
        ? Colors.orange
        : (active ? const Color(0xFF16A34A) : Colors.grey);
    return Row(
      children: [
        Icon(icon, size: 18, color: color),
        const SizedBox(width: 10),
        Text(
          label,
          style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
        ),
        const Spacer(),
        Text(
          value,
          style: TextStyle(
            fontSize: 12,
            color: color,
            fontWeight: FontWeight.w500,
          ),
        ),
      ],
    );
  }
}

// ===========================================================================
// API CLIENT
// ===========================================================================

class ApiClient {
  ApiClient();

  final Dio _dio = Dio(
    BaseOptions(
      baseUrl: kDefaultApiBaseUrl,
      connectTimeout: const Duration(seconds: 8),
      receiveTimeout: const Duration(seconds: 8),
    ),
  );

  final FlutterSecureStorage _storage = const FlutterSecureStorage();
  String _baseUrl = kDefaultApiBaseUrl;

  String get baseUrl => _baseUrl;

  Future<void> init() async {
    final saved = await _storage.read(key: 'api_base_url');
    if (saved != null && saved.trim().isNotEmpty) {
      var normalized = _normalizeBaseUrl(saved);
      if (normalized.contains('ble-attendance-api.onrender.com')) {
        normalized = normalized.replaceAll(
          'ble-attendance-api.onrender.com',
          'ble-attendance.onrender.com',
        );
        await _storage.write(key: 'api_base_url', value: normalized);
      }
      _baseUrl = normalized;
      _dio.options.baseUrl = normalized;
    }
  }

  Future<void> setBaseUrl(String input) async {
    final normalized = _normalizeBaseUrl(input);
    _baseUrl = normalized;
    _dio.options.baseUrl = normalized;
    await _storage.write(key: 'api_base_url', value: normalized);
  }

  Future<void> healthCheck() async {
    await _dio.get('/health');
  }

  // Token / role / identifier persistence
  Future<void> saveToken(String token) =>
      _storage.write(key: 'token', value: token);
  Future<String?> readToken() => _storage.read(key: 'token');
  Future<void> saveRole(String role) =>
      _storage.write(key: 'role', value: role);
  Future<String?> readRole() => _storage.read(key: 'role');
  Future<void> saveIdentifier(String id) =>
      _storage.write(key: 'identifier', value: id);
  Future<String?> readIdentifier() => _storage.read(key: 'identifier');

  Future<void> clearSession() async {
    await _storage.delete(key: 'token');
    await _storage.delete(key: 'role');
    await _storage.delete(key: 'identifier');
    await _storage.delete(key: 'student_division_ids');
    await _storage.delete(key: 'student_enrollments');
  }

  Future<void> enablePersistentConnection() async {
    _dio.options.connectTimeout = const Duration(seconds: 12);
    _dio.options.receiveTimeout = const Duration(seconds: 12);
  }

  Future<String?> _token() => _storage.read(key: 'token');

  Future<Map<String, dynamic>> _authedGet(String path) async {
    final token = await _token();
    final response = await _dio.get(
      path,
      options: Options(headers: {'Authorization': 'Bearer $token'}),
    );
    return Map<String, dynamic>.from(response.data as Map);
  }

  Future<Map<String, dynamic>> _authedPost(
    String path,
    Map<String, dynamic> data, {
    Map<String, dynamic>? queryParameters,
  }) async {
    final token = await _token();
    final response = await _dio.post(
      path,
      data: data,
      queryParameters: queryParameters,
      options: Options(headers: {'Authorization': 'Bearer $token'}),
    );
    return Map<String, dynamic>.from(response.data as Map);
  }

  // Auth
  Future<void> register({
    required String fullName,
    required String identifier,
    required String password,
    required AppRole role,
  }) async {
    await _dio.post(
      '/auth/register',
      data: {
        'full_name': fullName,
        'role': role.name,
        'identifier': identifier,
        'password': password,
      },
    );
  }

  Future<Map<String, dynamic>> login({
    required String identifier,
    required String password,
  }) async {
    final response = await _dio.post(
      '/auth/login',
      data: {'identifier': identifier, 'password': password},
    );
    return Map<String, dynamic>.from(response.data as Map);
  }

  // Sessions
  Future<Map<String, dynamic>> startSession(
    String subject, {
    int? assignmentId,
    String? startsAt,
  }) => _authedPost('/sessions', {
    'subject': subject,
    'assignment_id': ?assignmentId,
    'starts_at': ?startsAt,
  });

  Future<Map<String, dynamic>> endSession(
    String sessionId, {
    String? endsAt,
  }) => _authedPost(
    '/sessions/$sessionId/end',
    {},
    queryParameters: endsAt != null ? {'ends_at': endsAt} : null,
  );

  Future<Map<String, dynamic>> getActiveSession() =>
      _authedGet('/sessions/active');

  Future<Map<String, dynamic>> openFinalization(String sessionId) =>
      _authedPost('/teacher/sessions/$sessionId/open-finalization', {});

  // Today's schedule for mobile
  Future<List<Map<String, dynamic>>> getTodaySlots() async {
    final token = await _token();
    final response = await _dio.get(
      '/teacher/me/schedule/today/slots',
      options: Options(headers: {'Authorization': 'Bearer $token'}),
    );
    return (response.data as List)
        .map((e) => Map<String, dynamic>.from(e as Map))
        .toList();
  }

  // Batch submit final P/A at session end (replaces per-detection pings)
  Future<Map<String, dynamic>> batchSubmitAttendance(
    String sessionId,
    List<Map<String, dynamic>> decisions,
  ) async {
    final token = await _token();
    final response = await _dio.post(
      '/teacher/sessions/$sessionId/attendance/batch-submit',
      data: decisions,
      options: Options(headers: {'Authorization': 'Bearer $token'}),
    );
    return Map<String, dynamic>.from(response.data as Map);
  }

  // Attendance
  Future<Map<String, dynamic>> finalizeAttendance(String sessionId) =>
      _authedPost('/attendance/finalize', {
        'session_id': sessionId,
        'biometric_verified': true,
      });

  Future<Map<String, dynamic>> getAttendanceSummary(String sessionId) =>
      _authedGet('/teacher/sessions/$sessionId/attendance-summary');

  Future<Map<String, dynamic>> changePassword(
    String oldPassword,
    String newPassword,
  ) => _authedPost('/auth/change-password', {
    'old_password': oldPassword,
    'new_password': newPassword,
  });

  // Face profile
  Future<Map<String, dynamic>> registerFace(List<double> embedding) =>
      _authedPost('/auth/register-face', {'embedding': embedding});

  Future<Map<String, dynamic>?> getFaceProfile() async {
    try {
      return await _authedGet('/auth/face-profile');
    } catch (e) {
      if (e is DioException && e.response?.statusCode == 404) return null;
      rethrow;
    }
  }

  Future<Map<String, dynamic>> reRegisterFace(List<double> embedding) =>
      _authedPost('/auth/re-register-face', {'embedding': embedding});

  // Excel download
  Future<List<int>> downloadAttendanceExcel(String sessionId) async {
    final token = await _token();
    final response = await _dio.get(
      '/teacher/sessions/$sessionId/attendance-export',
      options: Options(
        headers: {'Authorization': 'Bearer $token'},
        responseType: ResponseType.bytes,
      ),
    );
    return response.data as List<int>;
  }
}

// ===========================================================================
// PERMISSIONS & UTILITIES
// ===========================================================================

Future<bool> _ensureBlePermissions() async {
  if (Platform.isAndroid) {
    await Permission.notification.request();
    if (!await FlutterForegroundTask.isIgnoringBatteryOptimizations) {
      await FlutterForegroundTask.requestIgnoreBatteryOptimization();
    }
  }
  final bleStatuses = await [
    Permission.bluetoothScan,
    Permission.bluetoothConnect,
    Permission.bluetoothAdvertise,
  ].request();

  for (final status in bleStatuses.values) {
    if (!status.isGranted && !status.isLimited) return false;
  }

  await Permission.locationWhenInUse.request();
  return true;
}

Future<bool> _ensureBleAdvertisePermissions() async {
  if (Platform.isAndroid) {
    await Permission.notification.request();
    if (!await FlutterForegroundTask.isIgnoringBatteryOptimizations) {
      await FlutterForegroundTask.requestIgnoreBatteryOptimization();
    }
  }
  final bleStatuses = await [
    Permission.bluetoothAdvertise,
    Permission.bluetoothConnect,
  ].request();

  for (final status in bleStatuses.values) {
    if (!status.isGranted && !status.isLimited) return false;
  }
  return true;
}

Future<bool> _ensureBleScanPermissions() async {
  if (Platform.isAndroid) {
    await Permission.notification.request();
    if (!await FlutterForegroundTask.isIgnoringBatteryOptimizations) {
      await FlutterForegroundTask.requestIgnoreBatteryOptimization();
    }
  }
  final bleStatuses = await [
    Permission.bluetoothScan,
    Permission.bluetoothConnect,
  ].request();

  for (final status in bleStatuses.values) {
    if (!status.isGranted && !status.isLimited) return false;
  }

  await Permission.locationWhenInUse.request();
  return true;
}

Future<void> _ensureBluetoothEnabled() async {
  if (!Platform.isAndroid) return;
  try {
    const intent = AndroidIntent(
      action: 'android.bluetooth.adapter.action.REQUEST_ENABLE',
    );
    await intent.launch();
  } catch (_) {
    // Silently fail — user will see BLE status in the UI
  }
}

void _initForegroundTask() {
  FlutterForegroundTask.init(
    androidNotificationOptions: AndroidNotificationOptions(
      channelId: 'ble_attendance_fg',
      channelName: 'BLE Attendance',
      channelDescription: 'Keeps BLE scanning/advertising alive',
      channelImportance: NotificationChannelImportance.HIGH,
      priority: NotificationPriority.HIGH,
    ),
    iosNotificationOptions: const IOSNotificationOptions(
      showNotification: false,
      playSound: false,
    ),
    foregroundTaskOptions: ForegroundTaskOptions(
      eventAction: ForegroundTaskEventAction.nothing(),
      autoRunOnBoot: false,
      autoRunOnMyPackageReplaced: false,
      allowWakeLock: true,
      allowWifiLock: true,
    ),
  );
}

Future<void> _startForegroundService(String text) async {
  if (!Platform.isAndroid) return;
  await FlutterForegroundTask.startService(
    notificationTitle: 'BLE Attendance',
    notificationText: text,
  );
}

String _friendlyError(Object error) {
  if (error is DioException) {
    final status = error.response?.statusCode;
    final data = error.response?.data;
    if (error.type == DioExceptionType.connectionTimeout ||
        error.type == DioExceptionType.receiveTimeout ||
        error.type == DioExceptionType.connectionError) {
      return 'Cannot reach server. Check Server URL and Wi-Fi.';
    }
    if (data is Map && data['detail'] != null) {
      return '${data['detail']} (HTTP ${status ?? '-'})';
    }
    return 'Network/API error (HTTP ${status ?? '-'})';
  }
  return error.toString();
}

String normalizeBaseUrl(String input, {bool isRelease = kReleaseMode}) {
  final raw = input.trim();
  if (raw.isEmpty) throw Exception('Server URL is required.');
  final withScheme = raw.startsWith('http://') || raw.startsWith('https://')
      ? raw
      : 'https://$raw';
  final uri = Uri.tryParse(withScheme);
  if (uri == null || uri.host.isEmpty) {
    throw Exception('Enter a valid server URL.');
  }
  if (isRelease && withScheme.startsWith('http://')) {
    throw Exception('Production builds require HTTPS. Please use an https:// URL.');
  }
  return withScheme.endsWith('/')
      ? withScheme.substring(0, withScheme.length - 1)
      : withScheme;
}

String _normalizeBaseUrl(String input) => normalizeBaseUrl(input);

/// Formats a student display label as `"<id> • <name>"` only when a real name
/// is available; otherwise returns just [studentId].
String formatStudentLabel(String studentId, String? rawName) {
  final name = sanitizeStudentName(studentId, rawName);
  return name != null ? '$studentId • $name' : studentId;
}

/// Computes live `(present, total)` counts for the Teacher Dashboard header.
///
/// Only students who have completed face verification (either reported via the
/// BLE `|V` flag in [bleVerifiedIds] or synced from the server summary in
/// [serverVerified]) are counted as present.
({int present, int total}) computeLiveAttendanceCounts({
  required Iterable<String> bleVerifiedIds,
  required Map<String, bool> serverVerified,
  required int? summaryTotalStudents,
  required int localRosterCount,
  required int detectedCount,
}) {
  final verifiedIds = <String>{
    ...bleVerifiedIds,
    for (final entry in serverVerified.entries)
      if (entry.value) entry.key,
  };
  final present = verifiedIds.length;
  final baseTotal = (summaryTotalStudents != null && summaryTotalStudents > 0)
      ? summaryTotalStudents
      : (localRosterCount > 0 ? localRosterCount : detectedCount);
  final total = baseTotal < present ? present : baseTotal;
  return (present: present, total: total);
}

/// Splits [subject] into UTF-8 chunks sized so each teacher BLE advertisement
/// fits within the legacy 20-byte manufacturer payload limit.
List<String> buildSubjectChunksForBeacon({
  required int divisionId,
  int? batchId,
  required String sessionTag,
  required String subject,
  int maxPayloadBytes = 20,
}) {
  final sanitized = subject.replaceAll(RegExp(r'[\x00-\x1F]'), ' ').trim();
  if (sanitized.isEmpty) return [''];

  final cleanTag = sessionTag
      .replaceAll('|', '')
      .replaceAll(':', '')
      .toLowerCase()
      .padRight(2, '0')
      .substring(0, 2);
  final scope =
      '${divisionId.toRadixString(36)}:${(batchId ?? 0).toRadixString(36)}';
  // Reserve 3 base-36 chars for seq (up to 46,655 hits) so chunk boundaries stay
  // invariant throughout the session.
  final fixedHeaderBytes = utf8.encode('3|$scope|${cleanTag}zzzA|00').length;
  final maxChunkBytes = (maxPayloadBytes - fixedHeaderBytes).clamp(1, 10);

  final chunks = <String>[];
  final currentRunes = <int>[];
  var currentBytes = 0;

  for (final rune in sanitized.runes) {
    final charStr = String.fromCharCode(rune);
    final charBytes = utf8.encode(charStr).length;
    if (charBytes > maxChunkBytes) {
      if (currentRunes.isNotEmpty) {
        chunks.add(String.fromCharCodes(currentRunes));
        currentRunes.clear();
        currentBytes = 0;
        if (chunks.length >= 35) break;
      }
      chunks.add(charStr);
      if (chunks.length >= 35) break;
      continue;
    }
    if (currentBytes + charBytes > maxChunkBytes) {
      chunks.add(String.fromCharCodes(currentRunes));
      currentRunes
        ..clear()
        ..add(rune);
      currentBytes = charBytes;
      if (chunks.length >= 35) break;
    } else {
      currentRunes.add(rune);
      currentBytes += charBytes;
    }
  }
  if (currentRunes.isNotEmpty && chunks.length < 35) {
    chunks.add(String.fromCharCodes(currentRunes));
  }
  return chunks.isEmpty ? [''] : chunks;
}

/// Encodes the compact teacher BLE payload (`3|...`) with session tag, status
/// flag (`A` active, `F` finalization open, `E` ended), and subject chunk.
List<int> encodeTeacherBeaconPayload({
  required int divisionId,
  int? batchId,
  required String sessionTag,
  required int seq,
  bool finalizationOpen = false,
  bool ended = false,
  int chunkIndex = 0,
  int totalChunks = 1,
  String subjectChunk = '',
}) {
  final cleanTag = sessionTag
      .replaceAll('|', '')
      .replaceAll(':', '')
      .toLowerCase()
      .padRight(2, '0')
      .substring(0, 2);
  final scope =
      '${divisionId.toRadixString(36)}:${(batchId ?? 0).toRadixString(36)}';
  final flag = ended ? 'E' : (finalizationOpen ? 'F' : 'A');
  final seq36 = (seq < 0 ? 0 : seq).toRadixString(36);
  final safeTotal = ended ? 1 : totalChunks.clamp(1, 35);
  final safeIndex = ended ? 0 : chunkIndex.clamp(0, safeTotal - 1);
  final chunkHeader =
      '${safeIndex.toRadixString(36)}${safeTotal.toRadixString(36)}';
  final body = ended ? '' : subjectChunk;
  return utf8.encode('3|$scope|$cleanTag$seq36$flag|$chunkHeader$body');
}

/// Decodes compact (`3|...`) and legacy (`T|...`, `T2|...`) teacher BLE
/// manufacturer payloads.
Map<String, dynamic>? decodeTeacherBeaconPayload(DiscoveredDevice device) {
  if (device.manufacturerData.isEmpty) return null;
  if (device.serviceUuids.isNotEmpty &&
      !device.serviceUuids.contains(Uuid.parse(kTeacherServiceUuid))) {
    return null;
  }
  try {
    final bytes = device.manufacturerData;
    if (bytes.length < 4) return null;
    // Strict UTF-8 decode to reject corrupted BLE frames.
    final payload = utf8.decode(bytes.sublist(2));
    if (!payload.contains('|')) return null;
    final parts = payload.split('|');
    if (parts.length < 4) return null;

    if (parts[0] == '3') {
      final scopeParts = parts[1].split(':');
      if (scopeParts.length != 2) return null;
      final divisionId = int.tryParse(scopeParts[0], radix: 36);
      final rawBatch = int.tryParse(scopeParts[1], radix: 36);
      if (divisionId == null || rawBatch == null) return null;

      final meta = parts[2];
      if (meta.length < 4) return null;
      final sessionTag = meta.substring(0, 2);
      final flag = meta.substring(meta.length - 1);
      final seq = int.tryParse(meta.substring(2, meta.length - 1), radix: 36);
      if (seq == null) return null;
      if (flag != 'A' && flag != 'F' && flag != 'E') return null;

      final chunkBody = parts.sublist(3).join('|');
      if (chunkBody.length < 2) return null;
      final chunkIndex = int.tryParse(chunkBody.substring(0, 1), radix: 36);
      final totalChunks = int.tryParse(chunkBody.substring(1, 2), radix: 36);
      if (chunkIndex == null ||
          totalChunks == null ||
          totalChunks <= 0 ||
          chunkIndex >= totalChunks) {
        return null;
      }
      final subjectChunk = chunkBody.substring(2);
      if (RegExp(r'[\x00-\x1F]').hasMatch(subjectChunk)) return null;

      return {
        'divisionId': divisionId,
        'batchId': rawBatch == 0 ? null : rawBatch,
        'sessionTag': sessionTag,
        'seq': seq,
        'finalizationOpen': flag == 'F',
        'ended': flag == 'E',
        'chunkIndex': chunkIndex,
        'totalChunks': totalChunks,
        'subjectChunk': subjectChunk,
      };
    }

    final isV2 = parts[0] == 'T2';
    if (!isV2 && parts[0] != 'T') return null;

    final divisionId = int.tryParse(parts[1]);
    final batchId = isV2 ? int.tryParse(parts[2]) : null;
    final subjectIndex = isV2 ? 3 : 2;
    final seqIndex = isV2 ? 4 : 3;
    final subject = parts.length > subjectIndex
        ? parts[subjectIndex].trim()
        : null;
    final seqStr = parts.length > seqIndex ? parts[seqIndex].trim() : null;
    final seq = seqStr != null ? int.tryParse(seqStr) : null;
    final finalizationOpen =
        parts.length > seqIndex + 1 && parts[seqIndex + 1].trim() == 'F';

    if (divisionId == null) return null;
    if (subject != null &&
        (subject.isEmpty || RegExp(r'[\x00-\x1F]').hasMatch(subject))) {
      return {
        'divisionId': divisionId,
        'batchId': batchId == 0 ? null : batchId,
        'subject': null,
        'seq': seq,
        'finalizationOpen': finalizationOpen,
        'ended': false,
      };
    }
    return {
      'divisionId': divisionId,
      'batchId': batchId == 0 ? null : batchId,
      'subject': subject,
      'seq': seq,
      'finalizationOpen': finalizationOpen,
      'ended': false,
    };
  } catch (_) {}
  return null;
}

/// Encodes the student BLE advertisement payload, binding biometric
/// verification strictly to an active session (`sessionTag`) and division scope.
List<int> encodeStudentBeaconPayload({
  required String studentId,
  required int hits,
  int? divisionId,
  int? batchId,
  String? sessionTag,
  bool biometricVerified = false,
}) {
  if (divisionId == null) {
    // Outside an active session, never broadcast scope or verification flags.
    return utf8.encode('$studentId|0|0');
  }
  final safeHits = hits < 0 ? 0 : hits;
  if (sessionTag != null && sessionTag.isNotEmpty) {
    final cleanTag = sessionTag
        .replaceAll('|', '')
        .replaceAll(':', '')
        .toLowerCase()
        .padRight(2, '0')
        .substring(0, 2);
    final div36 = divisionId.toRadixString(36);
    final batch36 = (batchId ?? 0).toRadixString(36);
    final hits36 = safeHits.toRadixString(36);
    final vSuffix = biometricVerified ? 'V' : '';
    return utf8.encode('$studentId|$hits36|$div36:$batch36:$cleanTag$vSuffix');
  }
  final vFlag = biometricVerified ? '|V' : '';
  return utf8.encode(
    '$studentId|$safeHits|$safeHits|$divisionId:${batchId ?? 0}$vFlag',
  );
}

/// Parses both compact session-tagged and legacy student BLE advertisement
/// payloads while rejecting teacher packets and malformed noise.
Map<String, dynamic>? extractStudentBeaconPayload(DiscoveredDevice device) {
  if (device.manufacturerData.isEmpty) return null;

  if (device.serviceUuids.isNotEmpty &&
      device.serviceUuids.contains(Uuid.parse(kTeacherServiceUuid))) {
    return null;
  }

  try {
    final bytes = device.manufacturerData;
    if (bytes.length < 4) return null;
    final payload = utf8.decode(bytes.sublist(2)).trim();
    if (!payload.contains('|')) return null;
    if (payload.startsWith('T|') ||
        payload.startsWith('T2|') ||
        payload.startsWith('3|')) {
      return null;
    }

    final parts = payload.split('|');
    final studentId = parts[0];
    if (studentId.length < 5 ||
        studentId.length > 12 ||
        !RegExp(r'^[A-Z0-9]+$').hasMatch(studentId)) {
      return null;
    }

    // Compact format: <id>|<hits36>|<div36>:<batch36>:<tag2>[V] (or |V)
    if (parts.length >= 3 && parts[2].contains(':')) {
      final hits = int.tryParse(parts[1], radix: 36);
      if (hits == null) return null;
      final scope = parts[2].split(':');
      if (scope.length < 2) return null;
      final divisionId = int.tryParse(scope[0], radix: 36);
      final parsedBatchId = int.tryParse(scope[1], radix: 36);
      if (divisionId == null || parsedBatchId == null) return null;
      final batchId = parsedBatchId == 0 ? null : parsedBatchId;

      String? sessionTag;
      bool verified = parts.length > 3 && parts.sublist(3).contains('V');
      if (scope.length >= 3 && scope[2].isNotEmpty) {
        final tagPart = scope[2];
        if (tagPart.length >= 3 && tagPart.endsWith('V')) {
          sessionTag = tagPart.substring(0, tagPart.length - 1);
          verified = true;
        } else {
          sessionTag = tagPart;
        }
      }

      return {
        'student_id': studentId,
        'hits': hits,
        'total': hits,
        'verified': verified,
        'division_id': divisionId,
        'batch_id': batchId,
        'session_tag': sessionTag,
      };
    }

    // Legacy format: <id>|<hits>|<total>[|<divId>:<batchId>][|V]
    final hits = parts.length > 1 ? int.tryParse(parts[1]) : null;
    final total = parts.length > 2 ? int.tryParse(parts[2]) : null;
    if (hits == null || total == null) return null;

    int? divisionId;
    int? batchId;
    bool verified = false;
    if (parts.length > 3) {
      for (final part in parts.sublist(3)) {
        if (part == 'V') {
          verified = true;
          continue;
        }
        final scope = part.split(':');
        if (scope.length == 2) {
          divisionId = int.tryParse(scope[0]);
          final parsedBatchId = int.tryParse(scope[1]);
          batchId = parsedBatchId == 0 ? null : parsedBatchId;
        }
      }
    }

    return {
      'student_id': studentId,
      'hits': hits,
      'total': total,
      'verified': verified,
      'division_id': divisionId,
      'batch_id': batchId,
      'session_tag': null,
    };
  } catch (_) {}
  return null;
}
