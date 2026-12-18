import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:android_intent_plus/android_intent.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_ble_peripheral/flutter_ble_peripheral.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:flutter_reactive_ble/flutter_reactive_ble.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:permission_handler/permission_handler.dart';

import 'app_notice.dart';
import 'app_theme.dart';
import 'app_updater.dart';
import 'attendance_ble_transport.dart';
import 'face_registration_page.dart';
import 'face_verification_dialog.dart';
import 'offline_attendance_page.dart';

export 'app_theme.dart';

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

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await appThemeController.load();
  runApp(const BleAttendanceApp());
}

class BleAttendanceApp extends StatelessWidget {
  const BleAttendanceApp({super.key});

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<ThemeMode>(
      valueListenable: appThemeController,
      builder: (context, mode, _) {
        return MaterialApp(
          title: 'BLE Attendance',
          debugShowCheckedModeBanner: false,
          theme: AppTheme.light(),
          darkTheme: AppTheme.dark(),
          themeMode: mode,
          home: const LoginPage(),
        );
      },
    );
  }
}

enum AppRole { teacher, student }

/// Extracts the mobile [AppRole] from a `/auth/login` JSON response.
///
/// Returns `null` when the backend role is missing or unsupported on mobile
/// (such as `"admin"`).
AppRole? resolveRoleFromLoginResponse(Map<String, dynamic> loginData) {
  final rawRole = loginData['role']?.toString().trim().toLowerCase();
  switch (rawRole) {
    case 'teacher':
      return AppRole.teacher;
    case 'student':
      return AppRole.student;
    default:
      return null;
  }
}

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
  bool _obscurePassword = true;
  bool _loading = false;
  bool _ready = false;
  String? _inlineError;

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
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        unawaited(checkForAppUpdateOnStartup(context));
      }
    });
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
    setState(() {
      _loading = true;
      _inlineError = null;
    });
    try {
      await _api.setBaseUrl(_serverUrlCtrl.text);
      final identifier = _identifierCtrl.text.trim().toUpperCase();
      if (_isRegister) {
        if (_nameCtrl.text.trim().isEmpty) {
          throw Exception('Full name is required.');
        }
        if (_passwordCtrl.text.length < 6) {
          throw Exception('Password must be at least 6 characters.');
        }
        await _api.register(
          fullName: _nameCtrl.text.trim(),
          identifier: identifier,
          password: _passwordCtrl.text,
          role: _role,
        );
      }
      final loginData = await _api.login(
        identifier: identifier,
        password: _passwordCtrl.text,
      );
      final resolvedRole = resolveRoleFromLoginResponse(loginData);
      if (resolvedRole == null) {
        final rawRole = (loginData['role'] ?? 'unknown').toString();
        throw Exception(
          'Account role "$rawRole" is not supported in the mobile app.',
        );
      }
      final token = loginData['access_token'] as String;
      await _api.saveToken(token);
      await _api.saveRole(resolvedRole.name);
      // Save identifier for BLE advertising (student) or display (teacher)
      await _api.saveIdentifier(identifier);

      // Save student's division IDs if they are a student
      if (resolvedRole == AppRole.student) {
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
      if (resolvedRole == AppRole.teacher) {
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
      final friendly = _friendlyError(error);
      setState(() => _inlineError = friendly);
      showAppNotice(
        context,
        title: 'Sign In Failed',
        message: friendly,
        kind: AppNoticeKind.error,
        bottomOffset: 24,
      );
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _openServerSettingsSheet() async {
    final tempCtrl = TextEditingController(text: _serverUrlCtrl.text);
    String? urlError;
    final p = context.palette;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: p.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheetState) {
          final sheetPalette = ctx.palette;
          final bottomInset = MediaQuery.of(ctx).viewInsets.bottom;
          return Padding(
            padding: EdgeInsets.fromLTRB(20, 12, 20, 20 + bottomInset),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Center(
                  child: Container(
                    width: 40,
                    height: 4,
                    decoration: BoxDecoration(
                      color: sheetPalette.borderStrong,
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
                const SizedBox(height: 16),
                Text(
                  'Server Configuration',
                  style: TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w800,
                    color: sheetPalette.heading,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  'Change backend API endpoint if self-hosting.',
                  style: TextStyle(fontSize: 13, color: sheetPalette.muted),
                ),
                const SizedBox(height: 16),
                TextField(
                  controller: tempCtrl,
                  decoration: InputDecoration(
                    labelText: 'API Base URL',
                    prefixIcon: const Icon(Icons.dns_outlined),
                    errorText: urlError,
                  ),
                  keyboardType: TextInputType.url,
                ),
                const SizedBox(height: 16),
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton(
                        onPressed: () {
                          tempCtrl.text = kDefaultApiBaseUrl;
                          setSheetState(() => urlError = null);
                        },
                        style: OutlinedButton.styleFrom(
                          padding: const EdgeInsets.symmetric(vertical: 13),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(12),
                          ),
                          side: BorderSide(color: sheetPalette.borderStrong),
                        ),
                        child: const Text('Reset Default'),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: FilledButton(
                        onPressed: () async {
                          try {
                            final normalized = normalizeBaseUrl(
                              tempCtrl.text,
                              isRelease: kReleaseMode,
                            );
                            _serverUrlCtrl.text = normalized;
                            await _api.setBaseUrl(normalized);
                            if (ctx.mounted) Navigator.pop(ctx);
                          } catch (e) {
                            setSheetState(
                              () => urlError = _friendlyError(e),
                            );
                          }
                        },
                        child: const Text('Save URL'),
                      ),
                    ),
                  ],
                ),
                if (!kIsWeb && Platform.isAndroid) ...[
                  const SizedBox(height: 10),
                  TextButton.icon(
                    onPressed: () {
                      Navigator.pop(ctx);
                      unawaited(showAppUpdateDialog(context));
                    },
                    icon: const Icon(Icons.system_update_outlined, size: 18),
                    label: const Text('Check for App Updates'),
                    style: TextButton.styleFrom(
                      foregroundColor: sheetPalette.accent,
                    ),
                  ),
                ],
              ],
            ),
          );
        },
      ),
    );
    tempCtrl.dispose();
  }

  Widget _buildSlidingRoleToggle(AppPalette p) {
    final isStudent = _role == AppRole.student;
    return Container(
      height: 46,
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(
        color: p.surfaceSubtle,
        borderRadius: BorderRadius.circular(24),
        border: Border.all(color: p.border),
      ),
      child: Stack(
        children: [
          AnimatedAlign(
            duration: const Duration(milliseconds: 190),
            curve: Curves.easeOutCubic,
            alignment: isStudent ? Alignment.centerLeft : Alignment.centerRight,
            child: FractionallySizedBox(
              widthFactor: 0.5,
              heightFactor: 1,
              child: Container(
                decoration: BoxDecoration(
                  color: p.primaryBtnBg,
                  borderRadius: BorderRadius.circular(20),
                ),
              ),
            ),
          ),
          Row(
            children: [
              Expanded(
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () {
                    if (_role != AppRole.student) {
                      HapticFeedback.selectionClick();
                      setState(() {
                        _role = AppRole.student;
                        _inlineError = null;
                      });
                    }
                  },
                  child: Center(
                    child: Text(
                      'Student',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                        color: isStudent ? p.primaryBtnFg : p.muted,
                      ),
                    ),
                  ),
                ),
              ),
              Expanded(
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () {
                    if (_role != AppRole.teacher) {
                      HapticFeedback.selectionClick();
                      setState(() {
                        _role = AppRole.teacher;
                        _inlineError = null;
                      });
                    }
                  },
                  child: Center(
                    child: Text(
                      'Teacher',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                        color: !isStudent ? p.primaryBtnFg : p.muted,
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final brightness = Theme.of(context).brightness;
    final isDark = brightness == Brightness.dark;
    return Scaffold(
      backgroundColor: p.canvasBg,
      body: SafeArea(
        child: Stack(
          children: [
            Center(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(24, 52, 24, 24),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 420),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      // Brand logo emblem + title
                      Container(
                        width: 72,
                        height: 72,
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: p.surface,
                          borderRadius: BorderRadius.circular(20),
                          border: Border.all(
                            color: isDark ? p.borderStrong : p.border,
                          ),
                        ),
                        child: Image.asset(
                          isDark
                              ? 'assets/ble_logo_dark.png'
                              : 'assets/ble_logo.png',
                          fit: BoxFit.contain,
                          errorBuilder: (context, error, stackTrace) => Icon(
                            Icons.school_rounded,
                            color: p.heading,
                            size: 34,
                          ),
                        ),
                      ),
                      const SizedBox(height: 16),
                      Text(
                        'BLE Attendance',
                        style: TextStyle(
                          fontSize: 26,
                          fontWeight: FontWeight.w800,
                          color: p.heading,
                          letterSpacing: -0.3,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        _isRegister
                            ? 'Create a student or teacher account'
                            : 'Sign in with your ID and password',
                        style: TextStyle(fontSize: 14, color: p.muted),
                      ),
                      const SizedBox(height: 28),

                      // Clean Login Card
                      Container(
                        decoration: BoxDecoration(
                          color: p.surface,
                          borderRadius: BorderRadius.circular(20),
                          border: Border.all(color: p.border),
                        ),
                        padding: const EdgeInsets.all(22),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            AnimatedSize(
                              duration: const Duration(milliseconds: 220),
                              curve: Curves.easeOutCubic,
                              child: _isRegister
                                  ? Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.stretch,
                                      children: [
                                        _buildSlidingRoleToggle(p),
                                        const SizedBox(height: 16),
                                        Padding(
                                          padding: const EdgeInsets.only(
                                            bottom: 12,
                                          ),
                                          child: TextField(
                                            controller: _nameCtrl,
                                            decoration: const InputDecoration(
                                              labelText: 'Full name',
                                              prefixIcon: Icon(
                                                Icons.badge_outlined,
                                              ),
                                            ),
                                          ),
                                        ),
                                      ],
                                    )
                                  : const SizedBox.shrink(),
                            ),
                            TextField(
                              controller: _identifierCtrl,
                              textCapitalization: TextCapitalization.characters,
                              onChanged: (_) {
                                if (_inlineError != null) {
                                  setState(() => _inlineError = null);
                                }
                              },
                              decoration: InputDecoration(
                                labelText: !_isRegister
                                    ? 'User ID (e.g. 25CE001 or T001)'
                                    : (_role == AppRole.teacher
                                        ? 'Teacher ID (e.g. T001)'
                                        : 'Student ID (e.g. 25CE001)'),
                                prefixIcon: const Icon(Icons.fingerprint),
                              ),
                            ),
                            const SizedBox(height: 12),
                            TextField(
                              controller: _passwordCtrl,
                              obscureText: _obscurePassword,
                              onChanged: (_) {
                                if (_inlineError != null) {
                                  setState(() => _inlineError = null);
                                }
                              },
                              decoration: InputDecoration(
                                labelText: 'Password',
                                prefixIcon: const Icon(Icons.lock_outline),
                                suffixIcon: IconButton(
                                  onPressed: () => setState(
                                    () => _obscurePassword = !_obscurePassword,
                                  ),
                                  icon: Icon(
                                    _obscurePassword
                                        ? Icons.visibility_outlined
                                        : Icons.visibility_off_outlined,
                                    color: p.muted,
                                  ),
                                ),
                              ),
                            ),
                            if (_inlineError != null) ...[
                              const SizedBox(height: 12),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 12,
                                  vertical: 10,
                                ),
                                decoration: BoxDecoration(
                                  color: p.crimsonSoft,
                                  borderRadius: BorderRadius.circular(10),
                                  border: Border.all(color: p.crimsonBorder),
                                ),
                                child: Text(
                                  _inlineError!,
                                  style: TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w600,
                                    color: p.crimsonText,
                                  ),
                                ),
                              ),
                            ],
                            const SizedBox(height: 18),
                            FilledButton(
                              onPressed: _loading || !_ready ? null : _submit,
                              child: _loading
                                  ? SizedBox(
                                      height: 20,
                                      width: 20,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2,
                                        color: p.primaryBtnFg,
                                      ),
                                    )
                                  : Text(
                                      _isRegister
                                          ? 'Register & Sign In'
                                          : 'Sign In',
                                    ),
                            ),
                            const SizedBox(height: 6),
                            TextButton(
                              onPressed: _loading
                                  ? null
                                  : () => setState(() {
                                      _isRegister = !_isRegister;
                                      _inlineError = null;
                                    }),
                              style: TextButton.styleFrom(
                                foregroundColor: p.accent,
                              ),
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
            Positioned(
              top: 12,
              left: 16,
              child: ValueListenableBuilder<AppUpdateInfo?>(
                valueListenable: appUpdaterService.availableUpdate,
                builder: (context, update, _) {
                  if (update == null) return const SizedBox.shrink();
                  return OutlinedButton.icon(
                    onPressed: () => unawaited(
                      showAppUpdateDialog(context, preloadedUpdate: update),
                    ),
                    icon: Icon(
                      Icons.system_update_rounded,
                      size: 14,
                      color: p.infoText,
                    ),
                    label: const Text(
                      'Update',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: p.infoText,
                      backgroundColor: p.infoSoft,
                      side: BorderSide(color: p.infoBorder),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 6,
                      ),
                      minimumSize: Size.zero,
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(20),
                      ),
                    ),
                  );
                },
              ),
            ),
            Positioned(
              top: 12,
              right: 16,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Tooltip(
                    message:
                        isDark ? 'Switch to Light Mode' : 'Switch to Dark Mode',
                    child: OutlinedButton(
                      onPressed: () =>
                          appThemeController.toggleFromBrightness(brightness),
                      style: OutlinedButton.styleFrom(
                        foregroundColor: p.heading,
                        backgroundColor: p.surface,
                        side: BorderSide(color: p.border),
                        padding: const EdgeInsets.all(7),
                        minimumSize: Size.zero,
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(20),
                        ),
                      ),
                      child: Icon(
                        isDark
                            ? Icons.light_mode_outlined
                            : Icons.dark_mode_outlined,
                        size: 16,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  OutlinedButton.icon(
                    onPressed: _openServerSettingsSheet,
                    icon: const Icon(Icons.dns_outlined, size: 15),
                    label: const Text('Server', style: TextStyle(fontSize: 12)),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: p.heading,
                      backgroundColor: p.surface,
                      side: BorderSide(color: p.border),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 6,
                      ),
                      minimumSize: Size.zero,
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(20),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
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
  final _blePeripheral = AttendanceBlePeripheral();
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
  String? _activeDivisionLabel;
  String? _activeBatchLabel;
  String? _activeSessionTag;
  String? _lastSessionTag;
  DateTime? _sessionStartedAt;
  List<String> _activeSubjectChunks = const [];
  int _activeSubjectChunkIndex = 0;
  int _advertiseTick = 0;
  String _studentFilter = 'all';

  Map<String, dynamic>? _summary;
  Map<String, String> _studentNames = {};
  Map<String, bool> _verifiedStudents = {};
  Timer? _scanRetryTimer;
  Timer? _refreshTimer;
  Timer? _sessionActiveTimer;
  Timer? _teacherAdvertiseTimer;
  int _globalTotalHits = 0;
  int _studentScanGeneration = 0;
  StreamSubscription<DiscoveredDevice>? _scanSub;

  // Today's schedule slots from server
  List<Map<String, dynamic>> _todaySlots = [];
  Map<String, dynamic>? _selectedSlot;
  // Track which calendar date we last fetched slots for, so we re-fetch on
  // a new day even if the app was left open overnight.
  String? _lastScheduleFetchDate; // "yyyy-MM-dd"

  // Local student detection tally
  final Map<String, _StudentTally> _studentTallies = {};

  // Pending (offline) attendance queue — auto-uploaded after session ends
  List<Map<String, dynamic>> _pendingAttendances = [];
  final ValueNotifier<List<Map<String, dynamic>>> _pendingAttendancesNotifier =
      ValueNotifier<List<Map<String, dynamic>>>(const []);
  late final OfflinePendingSyncController _pendingSyncController;
  bool _teacherBootstrapped = false;

  // Persistent per-division/batch student roster cache & offline-sync ID guard
  static const _kCachedRostersKey = 'teacher_cached_rosters_v1';
  static const _kOfflineUploadServerIdsKey =
      'teacher_offline_upload_server_ids';
  Map<String, Map<String, String>> _cachedRostersByScope = {};
  Set<String> _offlineUploadServerIds = {};

  void _setPendingAttendances(List<Map<String, dynamic>> updated) {
    final copy = updated.map((e) => Map<String, dynamic>.from(e)).toList();
    _pendingAttendances = copy;
    _pendingAttendancesNotifier.value = List.unmodifiable(copy);
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _pendingSyncController = OfflinePendingSyncController(
      isSessionActive: () => _sessionId != null,
      getPendingSessions: () => _pendingAttendances,
      uploadSession: _uploadPendingRecordCore,
      retryInterval: const Duration(seconds: 12),
      shouldAbortBatchOnError: (error) {
        if (error is DioException) {
          final code = error.response?.statusCode;
          // Bad/missing single record should not stall valid queued sessions,
          // while connectivity, 409 conflicts, auth, or 5xx should stop & retry.
          if (code == 400 || code == 404 || code == 422) {
            return false;
          }
        }
        return true;
      },
      onAutoUploadSuccess: (uploadedCount) {
        if (!mounted) return;
        showAppNotice(
          context,
          title: 'Synced to Server',
          message:
              'Uploaded $uploadedCount offline attendance session${uploadedCount > 1 ? 's' : ''}.',
          kind: AppNoticeKind.success,
          bottomOffset: 98,
        );
      },
    );
    _initForegroundTask();
    _bootstrapTeacher();
    // Refresh schedule + active session every 30s (date-aware — see
    // _loadTodaySchedule for the day-change logic)
    _refreshTimer = Timer.periodic(const Duration(seconds: 30), (_) {
      _loadTodaySchedule();
      if (_sessionId == null && !_pendingSyncController.hasActiveUploads) {
        _loadActiveSession();
      }
    });
    // Fast polling for active session student verifications
    _sessionActiveTimer = Timer.periodic(const Duration(seconds: 6), (_) {
      if (_sessionId != null) {
        _fetchStudentNames(_sessionId!);
      }
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        unawaited(checkForAppUpdateOnStartup(context));
      }
    });
  }

  Future<void> _bootstrapTeacher() async {
    await Future.wait([
      _loadCachedRosters(),
      _loadOfflineUploadServerIds(),
      _loadPendingAttendance(),
    ]);
    await Future.wait([
      _loadTodaySchedule(),
      _loadActiveSession(),
    ]);
    _teacherBootstrapped = true;
    if (mounted) {
      _pendingSyncController.reconcile(tryImmediately: true);
    }
  }

  Future<void> _refreshDashboard() async {
    await _loadTodaySchedule();
    if (_sessionId == null && !_pendingSyncController.hasActiveUploads) {
      await _loadActiveSession();
    }
    if (mounted) {
      _pendingSyncController.reconcile(tryImmediately: true);
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Refresh schedule and session whenever the app comes back to foreground
    // (e.g. teacher switches away and returns, or phone was sleeping).
    if (state == AppLifecycleState.resumed) {
      _refreshDashboard();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _pendingSyncController.dispose();
    _pendingAttendancesNotifier.dispose();
    _blePeripheral.stop();
    _studentScanGeneration++;
    _scanSub?.cancel();
    _scanRetryTimer?.cancel();
    _refreshTimer?.cancel();
    _sessionActiveTimer?.cancel();
    _serverSyncTimer?.cancel();
    _teacherAdvertiseTimer?.cancel();
    FlutterForegroundTask.stopService();
    super.dispose();
  }

  Future<void> _loadCachedRosters() async {
    try {
      final raw = await _storage.read(key: _kCachedRostersKey);
      if (raw == null || raw.trim().isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      final parsed = <String, Map<String, String>>{};
      for (final entry in decoded.entries) {
        if (entry.value is Map) {
          final inner = <String, String>{};
          (entry.value as Map).forEach((k, v) {
            final sid = k?.toString() ?? '';
            if (sid.isNotEmpty) {
              inner[sid] = v?.toString() ?? sid;
            }
          });
          if (inner.isNotEmpty) {
            parsed[entry.key.toString()] = inner;
          }
        }
      }
      if (mounted && parsed.isNotEmpty) {
        setState(() {
          _cachedRostersByScope = parsed;
        });
      }
    } catch (_) {}
  }

  Future<void> _saveCachedRosters() async {
    try {
      await _storage.write(
        key: _kCachedRostersKey,
        value: jsonEncode(_cachedRostersByScope),
      );
    } catch (_) {}
  }

  Future<void> _cacheRosterForScope(
    int divisionId,
    int? batchId,
    Map<String, String> roster, {
    bool persist = true,
  }) async {
    if (roster.isEmpty) return;
    final key = rosterScopeKey(divisionId, batchId);
    final merged = sanitizeAndMergeRoster(
      _cachedRostersByScope[key] ?? const {},
      roster,
    );
    _cachedRostersByScope[key] = merged;
    if (persist) {
      await _saveCachedRosters();
    }
  }

  Map<String, String> _rosterFromList(dynamic rawRoster) {
    if (rawRoster is! List || rawRoster.isEmpty) return {};
    final Map<String, String> names = {};
    for (final entry in rawRoster) {
      if (entry is Map) {
        final sid = entry['student_id']?.toString();
        if (sid != null && sid.isNotEmpty) {
          names[sid] = entry['student_name']?.toString() ?? sid;
        }
      }
    }
    return names;
  }

  Future<void> _hydrateRostersFromSlots(
    List<Map<String, dynamic>> slots, {
    bool fetchMissingFromServer = false,
  }) async {
    var changed = false;
    final missingDivisionIds = <int>{};

    for (final slot in slots) {
      final divId = (slot['division_id'] as num?)?.toInt();
      if (divId == null) continue;
      final batchId = (slot['batch_id'] as num?)?.toInt();
      final inline = _rosterFromList(slot['roster']);
      if (inline.isNotEmpty) {
        await _cacheRosterForScope(divId, batchId, inline, persist: false);
        changed = true;
      } else if (fetchMissingFromServer) {
        missingDivisionIds.add(divId);
      }
    }

    if (fetchMissingFromServer && missingDivisionIds.isNotEmpty) {
      for (final divId in missingDivisionIds) {
        try {
          final rows = await widget.api.getDivisionStudents(divId);
          final divAll = <String, String>{};
          final byBatch = <int, Map<String, String>>{};
          for (final row in rows) {
            final sid = row['student_id']?.toString();
            if (sid == null || sid.isEmpty) continue;
            final name = row['full_name']?.toString() ?? sid;
            divAll[sid] = name;
            final bId = (row['batch_id'] as num?)?.toInt();
            if (bId != null) {
              byBatch.putIfAbsent(bId, () => {})[sid] = name;
            }
          }
          if (divAll.isNotEmpty) {
            await _cacheRosterForScope(divId, null, divAll, persist: false);
            changed = true;
          }
          for (final entry in byBatch.entries) {
            await _cacheRosterForScope(
              divId,
              entry.key,
              entry.value,
              persist: false,
            );
            changed = true;
          }
        } catch (_) {}
      }
    }

    if (changed) {
      await _saveCachedRosters();
      if (mounted) setState(() {});
    }
  }

  Future<void> _loadOfflineUploadServerIds() async {
    try {
      final raw = await _storage.read(key: _kOfflineUploadServerIdsKey);
      if (raw == null || raw.trim().isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        _offlineUploadServerIds = decoded.map((e) => e.toString()).toSet();
      }
    } catch (_) {}
  }

  Future<void> _recordOfflineUploadServerId(String sessionId) async {
    if (sessionId.isEmpty ||
        sessionId.startsWith('offline-') ||
        sessionId.startsWith('local-')) {
      return;
    }
    if (_offlineUploadServerIds.add(sessionId)) {
      await _storage.write(
        key: _kOfflineUploadServerIdsKey,
        value: jsonEncode(_offlineUploadServerIds.toList()),
      );
    }
  }

  Future<void> _removeOfflineUploadServerId(String sessionId) async {
    if (_offlineUploadServerIds.remove(sessionId)) {
      await _storage.write(
        key: _kOfflineUploadServerIdsKey,
        value: jsonEncode(_offlineUploadServerIds.toList()),
      );
    }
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
      await _hydrateRostersFromSlots(slots, fetchMissingFromServer: true);
      if (_teacherBootstrapped &&
          _sessionId == null &&
          _pendingAttendances.isNotEmpty) {
        _pendingSyncController.reconcile(tryImmediately: true);
      }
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
              await _hydrateRostersFromSlots(cachedSlots);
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
          _setPendingAttendances(loaded);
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
        _setPendingAttendances(current);
      });
    }
    _pendingSyncController.reconcile();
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
        _setPendingAttendances(current);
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
    } else {
      await _storage.write(
        key: _kPendingAttendanceKey,
        value: jsonEncode(current.first),
      );
    }
    if (mounted) {
      setState(() {
        _setPendingAttendances(current);
      });
    }
    _pendingSyncController.reconcile();
  }

  Future<void> _uploadPendingRecordCore(Map<String, dynamic> session) async {
    var sessionId = (session['sessionId'] ?? '').toString();
    final assignmentId = session['assignmentId'] as int?;
    final subject = (session['subject'] as String?) ?? 'Lecture';
    final decisions = (session['decisions'] as List)
        .cast<Map<String, dynamic>>();

    // 1) Prefer atomic offline-sync endpoint so the server creates an already-ended
    // (is_active=False) session in a single transaction and never triggers live recovery.
    if (sessionId.startsWith('offline-') || sessionId.startsWith('local-')) {
      if (assignmentId == null) {
        throw Exception('Missing assignment ID to create server session.');
      }
      try {
        final synced = await widget.api.offlineSyncSession(
          assignmentId: assignmentId,
          subject: subject,
          decisions: decisions,
          startsAt: session['startedAt']?.toString(),
          endsAt: session['savedAt']?.toString(),
        );
        final syncedId = (synced['id'] ?? sessionId).toString();
        session['sessionId'] = syncedId;
        await _discardSpecificPendingAttendance(sessionId);
        return;
      } on DioException catch (e) {
        final status = e.response?.statusCode;
        // Fall back cleanly if the server doesn't have /offline-sync deployed yet.
        if (status != 404 && status != 405) rethrow;
      }

      // 2) Legacy server fallback: track created ID so _loadActiveSession()
      // cannot adopt it as a live class, and always end it on the server.
      final newSession = await widget.api.startSession(
        subject,
        assignmentId: assignmentId,
        startsAt: session['startedAt']?.toString(),
      );
      final createdId = newSession['id'] as String;
      await _recordOfflineUploadServerId(createdId);
      await _replacePendingSessionId(
        oldSessionId: sessionId,
        newSessionId: createdId,
      );
      session['sessionId'] = createdId;
      sessionId = createdId;
    } else {
      await _recordOfflineUploadServerId(sessionId);
    }

    Object? submitError;
    try {
      await widget.api.batchSubmitAttendance(sessionId, decisions);
    } catch (e) {
      submitError = e;
    }

    try {
      await widget.api.endSession(
        sessionId,
        endsAt: session['savedAt']?.toString(),
      );
    } on DioException catch (e) {
      if (e.response?.statusCode != 404) {
        submitError ??= e;
      }
    } catch (e) {
      submitError ??= e;
    }

    if (submitError != null) {
      throw submitError;
    }

    await _discardSpecificPendingAttendance(sessionId);
    await _removeOfflineUploadServerId(sessionId);
  }

  Future<void> _uploadSpecificPendingAttendance(
    Map<String, dynamic> session,
  ) async {
    setState(() => _loading = true);
    try {
      await _pendingSyncController.runManualUpload(session);
      if (!mounted) return;
      showAppNotice(
        context,
        title: 'Attendance Uploaded',
        message: 'Attendance uploaded successfully.',
        kind: AppNoticeKind.success,
        bottomOffset: _sessionId == null ? 98 : 86,
      );
    } catch (error) {
      if (!mounted) return;
      showAppNotice(
        context,
        title: 'Upload Failed',
        message: _friendlyError(error),
        kind: AppNoticeKind.error,
        bottomOffset: _sessionId == null ? 98 : 86,
      );
      rethrow;
    } finally {
      if (mounted) setState(() => _loading = false);
    }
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

  Map<String, String> _resolveLocalRoster({
    int? divisionId,
    int? batchId,
    Map<String, dynamic>? slot,
    String? startStudentId,
    String? endStudentId,
  }) {
    if (slot != null) {
      final inline = _rosterFromList(slot['roster']);
      if (inline.isNotEmpty) return inline;
    }
    final resolvedDivId = divisionId ?? (slot?['division_id'] as num?)?.toInt();
    final resolvedBatchId = batchId ?? (slot?['batch_id'] as num?)?.toInt();
    if (resolvedDivId != null) {
      final cached =
          _cachedRostersByScope[rosterScopeKey(resolvedDivId, resolvedBatchId)];
      if (cached != null && cached.isNotEmpty) {
        return Map<String, String>.from(cached);
      }
    }
    return _generateStudentRoster(
      (slot?['start_student_id'] as String?) ?? startStudentId,
      (slot?['end_student_id'] as String?) ?? endStudentId,
    );
  }

  String _generateSessionTag() {
    final rng = Random.secure();
    String tag;
    do {
      tag = rng.nextInt(1296).toRadixString(36).padLeft(2, '0');
    } while (tag == _lastSessionTag || tag == _activeSessionTag);
    return tag;
  }

  Future<void> _startSession() async {
    if (_selectedSlot == null) {
      showAppNotice(
        context,
        title: 'No Class Selected',
        message: 'Select a class from your schedule first.',
        kind: AppNoticeKind.warning,
        bottomOffset: 102,
      );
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
      _pendingSyncController.reconcile(); // Pause background pending uploads during live class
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
      _activeDivisionLabel = _selectedSlot!['division_label'] as String?;
      _activeBatchLabel = _selectedSlot!['batch_label'] as String?;
      _studentFilter = 'all';
      HapticFeedback.lightImpact();
      _activeSubjectChunks = buildSubjectChunksForBeacon(
        divisionId: divisionId,
        batchId: batchId,
        sessionTag: sessionTag,
        subject: subjectName,
      );
      _activeSubjectChunkIndex = 0;
      _studentTallies.clear();
      _verifiedStudents.clear();
      _studentNames = _resolveLocalRoster(
        divisionId: divisionId,
        batchId: batchId,
        slot: _selectedSlot,
        startStudentId: _activeDivisionStartStudentId,
        endStudentId: _activeDivisionEndStudentId,
      );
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
      showAppNotice(
        context,
        title: 'Could Not Start Session',
        message: _friendlyError(error),
        kind: AppNoticeKind.error,
        bottomOffset: 102,
      );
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
      await _blePeripheral.start(
        role: AttendanceBeaconRole.teacher,
        legacyServiceUuid: kTeacherServiceUuid,
        manufacturerId: kManufacturerId,
        payload: payloadBytes,
        settings: kMaxRangeAdvertiseSettings,
      );
    } catch (_) {}
  }

  Future<void> _startStudentScan() async {
    final generation = ++_studentScanGeneration;
    _scanRetryTimer?.cancel();
    final previousSub = _scanSub;
    _scanSub = null;
    await previousSub?.cancel();
    if (!mounted ||
        _sessionId == null ||
        generation != _studentScanGeneration) {
      return;
    }
    _isScanning = true;
    _scanSub = scanAttendanceBeacons(
          ble: _ble,
          role: AttendanceBeaconRole.student,
          legacyServiceUuid: kStudentServiceUuid,
          manufacturerId: kManufacturerId,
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

    // Compute Verified / Pending (eligible but unverified) / Absent counts
    final verifiedSet = <String>{
      for (final t in _studentTallies.values)
        if (t.biometricVerified) t.studentId,
      for (final e in _verifiedStudents.entries)
        if (e.value) e.key,
    };
    final unverifiedPresent = _studentTallies.values.where((t) {
      final ratio = _globalTotalHits > 0 ? t.hits / _globalTotalHits : 0.0;
      final isPresent = ratio >= 0.75;
      return isPresent && !verifiedSet.contains(t.studentId);
    }).toList()..sort((a, b) => a.studentId.compareTo(b.studentId));

    final liveCounts = computeLiveAttendanceCounts(
      bleVerifiedIds: _studentTallies.values
          .where((t) => t.biometricVerified)
          .map((t) => t.studentId),
      serverVerified: _verifiedStudents,
      summaryTotalStudents: (_summary?['total_students'] as num?)?.toInt(),
      localRosterCount: _studentNames.length,
      detectedCount: _studentTallies.length,
    );
    final verifiedCount = liveCounts.present;
    final pendingCount = unverifiedPresent.length;
    final absentCount = max(
      0,
      liveCounts.total - verifiedCount - pendingCount,
    );

    final p = context.palette;
    final action = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      backgroundColor: p.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (ctx) {
        final sp = ctx.palette;
        return SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Center(
                child: Container(
                  width: 40,
                  height: 4,
                  decoration: BoxDecoration(
                    color: sp.borderStrong,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
              const SizedBox(height: 16),
              Text(
                'End Lecture Session?',
                style: TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.w800,
                  color: sp.heading,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                _activeDivisionLabel != null && _activeDivisionLabel!.isNotEmpty
                    ? '${_activeSubjectName ?? "Lecture"} · $_activeDivisionLabel'
                    : (_activeSubjectName ?? 'Lecture'),
                style: TextStyle(fontSize: 13, color: sp.muted),
              ),
              const SizedBox(height: 14),
              Row(
                children: [
                  Expanded(
                    child: _SheetStatTile(
                      count: verifiedCount,
                      label: 'Verified',
                      textColor: sp.emeraldText,
                      bgColor: sp.emeraldSoft,
                      borderColor: sp.emeraldBorder,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: _SheetStatTile(
                      count: pendingCount,
                      label: 'Pending',
                      textColor: sp.amberText,
                      bgColor: sp.amberSoft,
                      borderColor: sp.amberBorder,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: _SheetStatTile(
                      count: absentCount,
                      label: 'Absent',
                      textColor: sp.body,
                      bgColor: sp.surfaceSubtle,
                      borderColor: sp.border,
                    ),
                  ),
                ],
              ),
              if (unverifiedPresent.isNotEmpty) ...[
                const SizedBox(height: 14),
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: sp.amberSoft,
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(color: sp.amberBorder),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'Pending Face Verification ($pendingCount student${pendingCount == 1 ? '' : 's'}):',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                          color: sp.amberBannerText,
                        ),
                      ),
                      const SizedBox(height: 8),
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxHeight: 210),
                        child: ListView.separated(
                          shrinkWrap: true,
                          itemCount: unverifiedPresent.length,
                          separatorBuilder: (_, _) => Divider(
                            height: 10,
                            color: sp.amberDivider,
                          ),
                          itemBuilder: (_, index) {
                            final t = unverifiedPresent[index];
                            return Row(
                              children: [
                                Expanded(
                                  child: Text(
                                    formatStudentLabel(
                                      t.studentId,
                                      _studentNames[t.studentId],
                                    ),
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 12,
                                      fontWeight: FontWeight.w600,
                                      color: sp.amberBannerText,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 8),
                                Text(
                                  '${t.hits} / $_globalTotalHits hits',
                                  style: TextStyle(
                                    fontSize: 11,
                                    fontWeight: FontWeight.w600,
                                    color: sp.amberText,
                                    fontFeatures: const [
                                      FontFeature.tabularFigures(),
                                    ],
                                  ),
                                ),
                              ],
                            );
                          },
                        ),
                      ),
                    ],
                  ),
                ),
              ],
              const SizedBox(height: 16),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      onPressed: () => Navigator.pop(ctx, 'keep'),
                      style: OutlinedButton.styleFrom(
                        foregroundColor: sp.heading,
                        side: BorderSide(color: sp.borderStrong),
                        padding: const EdgeInsets.symmetric(vertical: 13),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12),
                        ),
                      ),
                      child: const Text(
                        'Keep Open',
                        style: TextStyle(fontWeight: FontWeight.w700),
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: FilledButton(
                      onPressed: () => Navigator.pop(ctx, 'end'),
                      style: FilledButton.styleFrom(
                        backgroundColor: sp.crimsonText,
                        foregroundColor: Colors.white,
                        padding: const EdgeInsets.symmetric(vertical: 13),
                      ),
                      child: Text(
                        unverifiedPresent.isNotEmpty
                            ? 'End Anyway'
                            : 'End Session',
                        style: const TextStyle(fontWeight: FontWeight.w700),
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      );
      },
    );
    if (action != 'end') return;

    _serverSyncTimer?.cancel();
    _serverSyncTimer = null;
    _teacherAdvertiseTimer?.cancel();
    _scanRetryTimer?.cancel();
    _studentScanGeneration++;
    await _scanSub?.cancel();
    _scanSub = null;
    _isAdvertising = false;
    _isScanning = false;

    // Broadcast a short session-ended (|E) beacon immediately so students reset
    // to "No Active Lecture" right away instead of waiting for the 20s timeout.
    await _updateTeacherAdvertisingPayload(
      _activeSubjectName ?? '',
      ended: true,
    );
    final endBeaconHold = Future.delayed(
      Duration(milliseconds: Platform.isIOS ? 3500 : 1500),
    );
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
        _studentNames = _resolveLocalRoster(
          divisionId: _activeDivisionId,
          batchId: _activeBatchId,
          slot: _selectedSlot,
          startStudentId: _activeDivisionStartStudentId,
          endStudentId: _activeDivisionEndStudentId,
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
          showAppNotice(
            context,
            title: 'Saved Locally',
            message:
                'Session ended offline. Saved locally — will auto-upload when online.',
            kind: AppNoticeKind.warning,
            duration: const Duration(seconds: 5),
            bottomOffset: 102,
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
            showAppNotice(
              context,
              title: 'Saved Locally',
              message:
                  'Network error — saved locally. Will auto-upload when online.',
              kind: AppNoticeKind.warning,
              duration: const Duration(seconds: 5),
              bottomOffset: 102,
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
            showAppNotice(
              context,
              title: 'Partial Sync',
              message:
                  'Attendance saved, but failed to close session on server: ${_friendlyError(e)}',
              kind: AppNoticeKind.warning,
              bottomOffset: 102,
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
        showAppNotice(
          context,
          title: 'End Session Error',
          message: _friendlyError(error),
          kind: AppNoticeKind.error,
          bottomOffset: 86,
        );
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
          _activeDivisionLabel = null;
          _activeBatchLabel = null;
          _activeDivisionId = null;
          _activeBatchId = null;
          _lastSessionTag = _activeSessionTag;
          _activeSessionTag = null;
          _sessionStartedAt = null;
          _activeSubjectChunks = const [];
          _activeSubjectChunkIndex = 0;
          _advertiseTick = 0;
          _globalTotalHits = 0;
          _studentFilter = 'all';
          _studentTallies.clear();
          _verifiedStudents.clear();
          _studentNames = {};
        });
        // Session has ended: start pending upload retry timer iff offline
        // records are waiting.
        _pendingSyncController.reconcile();
      } else {
        _sessionId = null;
      }
    }
  }

  Future<void> _loadActiveSession() async {
    if (_sessionId != null || _pendingSyncController.hasActiveUploads) return;
    try {
      final session = await widget.api.getActiveSession();
      if (!mounted) return;
      final activeId = session['id'] as String;
      if (shouldBlockActiveSessionRecovery(
        currentSessionId: _sessionId,
        hasActivePendingUploads: _pendingSyncController.hasActiveUploads,
        candidateSessionId: activeId,
        pendingSessions: _pendingAttendances,
        offlineSyncServerIds: _offlineUploadServerIds,
      )) {
        final stillPending = _pendingAttendances.any(
          (s) => (s['sessionId'] ?? '').toString() == activeId,
        );
        if (!stillPending && _offlineUploadServerIds.contains(activeId)) {
          try {
            await widget.api.endSession(activeId);
            await _removeOfflineUploadServerId(activeId);
          } catch (_) {}
        }
        return;
      }

      final activeSubject = (session['subject'] as String?) ?? 'Lecture';
      final activeSubjectCode = session['subject_code'] as String?;
      final activeFinalization =
          (session['finalization_open'] as bool?) ?? false;
      final divisionId = session['division_id'] as int?;
      final batchId = session['batch_id'] as int?;
      final startStudentId = session['start_student_id'] as String?;
      final endStudentId = session['end_student_id'] as String?;
      final sessionTag = _activeSessionTag ?? _generateSessionTag();

      final initialRoster = _resolveLocalRoster(
        divisionId: divisionId,
        batchId: batchId,
        startStudentId: startStudentId,
        endStudentId: endStudentId,
      );

      setState(() {
        _sessionId = activeId;
        _serverSessionCreated = true;
        _activeAssignmentId = session['assignment_id'] as int?;
        _finalizationOpen = activeFinalization;
        _activeSubjectName = activeSubject;
        _activeSubjectCode = activeSubjectCode;
        _activeDivisionLabel = session['division_label'] as String?;
        _activeBatchLabel = session['batch_label'] as String?;
        _studentFilter = 'all';
        _activeDivisionId = divisionId;
        _activeBatchId = batchId;
        _activeDivisionStartStudentId = startStudentId;
        _activeDivisionEndStudentId = endStudentId;
        _activeSessionTag = sessionTag;
        if (_studentNames.isEmpty && initialRoster.isNotEmpty) {
          _studentNames = initialRoster;
        }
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
      _pendingSyncController.reconcile();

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
        final sid = record['student_id']?.toString();
        if (sid != null && sid.isNotEmpty) {
          names[sid] = record['student_name']?.toString() ?? sid;
          verified[sid] = record['biometric_verified'] == true;
        }
      }
      if (names.isNotEmpty && _activeDivisionId != null) {
        await _cacheRosterForScope(_activeDivisionId!, _activeBatchId, names);
      }
      if (!mounted) return;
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

    HapticFeedback.lightImpact();
    // Immediately open finalization locally so BLE payload broadcasts |F to students
    setState(() {
      _finalizationOpen = true;
      _studentFilter = 'all';
    });

    final subjectName = _activeSubjectName ?? '';
    await _updateTeacherAdvertisingPayload(subjectName);

    if (mounted) {
      showAppNotice(
        context,
        title: 'Finalization Opened',
        message: 'Finalization opened for students.',
        kind: AppNoticeKind.success,
        bottomOffset: 86,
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
    dismissCurrentAppNotice();
    _pendingSyncController.dispose();
    _refreshTimer?.cancel();
    _sessionActiveTimer?.cancel();
    _serverSyncTimer?.cancel();
    _teacherAdvertiseTimer?.cancel();
    _scanRetryTimer?.cancel();
    _studentScanGeneration++;
    await _blePeripheral.stop();
    await _scanSub?.cancel();
    _scanSub = null;
    FlutterForegroundTask.stopService();
    await widget.api.clearSession();
    if (!mounted) return;
    Navigator.of(context).pushAndRemoveUntil(
      MaterialPageRoute(builder: (_) => const LoginPage()),
      (route) => false,
    );
  }

  String _formattedTodayDate() {
    const weekdays = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
    const months = [
      'Jan',
      'Feb',
      'Mar',
      'Apr',
      'May',
      'Jun',
      'Jul',
      'Aug',
      'Sep',
      'Oct',
      'Nov',
      'Dec',
    ];
    final now = DateTime.now();
    return '${weekdays[now.weekday - 1]}, ${months[now.month - 1]} ${now.day}';
  }

  String _slotTimingState(Map<String, dynamic> slot) {
    final startStr = slot['time_start']?.toString();
    final endStr = slot['time_end']?.toString();
    if (startStr == null || endStr == null) return 'upcoming';
    final sParts = startStr.split(':');
    final eParts = endStr.split(':');
    if (sParts.length < 2 || eParts.length < 2) return 'upcoming';
    final sh = int.tryParse(sParts[0]);
    final sm = int.tryParse(sParts[1]);
    final eh = int.tryParse(eParts[0]);
    final em = int.tryParse(eParts[1]);
    if (sh == null || sm == null || eh == null || em == null) {
      return 'upcoming';
    }
    final now = DateTime.now();
    final nowMins = now.hour * 60 + now.minute;
    final startMins = sh * 60 + sm;
    final endMins = eh * 60 + em;
    if (nowMins >= endMins) return 'earlier';
    if (nowMins >= startMins && nowMins < endMins) return 'now';
    return 'upcoming';
  }

  int _slotRosterCount(Map<String, dynamic> slot) {
    return _resolveLocalRoster(
      divisionId: (slot['division_id'] as num?)?.toInt(),
      batchId: (slot['batch_id'] as num?)?.toInt(),
      slot: slot,
    ).length;
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final brightness = Theme.of(context).brightness;
    final isDark = brightness == Brightness.dark;
    final sortedStudents = _studentTallies.values.toList()
      ..sort((a, b) => a.studentId.compareTo(b.studentId));
    final pendingCount = _pendingAttendances.length;
    final bool isActiveSession = _sessionId != null;

    return Scaffold(
      backgroundColor: p.canvasBg,
      appBar: AppBar(
        backgroundColor: p.surface,
        foregroundColor: p.heading,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        titleSpacing: 16,
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(1),
          child: Divider(height: 1, thickness: 1, color: p.border),
        ),
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Teacher Dashboard',
              style: TextStyle(
                fontWeight: FontWeight.w800,
                fontSize: 18,
                color: p.heading,
              ),
            ),
            Text(
              isActiveSession
                  ? (_finalizationOpen ? 'Finalization Open' : 'Active Session')
                  : _formattedTodayDate(),
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: isActiveSession && _finalizationOpen
                    ? p.emeraldText
                    : p.muted,
              ),
            ),
          ],
        ),
        actions: [
          IconButton(
            onPressed: () =>
                appThemeController.toggleFromBrightness(brightness),
            icon: Icon(
              isDark ? Icons.light_mode_outlined : Icons.dark_mode_outlined,
            ),
            tooltip: isDark ? 'Light Mode' : 'Dark Mode',
          ),
          IconButton(
            onPressed: () {
              Navigator.push(
                context,
                MaterialPageRoute(
                  builder: (_) => OfflineAttendanceListPage(
                    sessions: _pendingAttendances,
                    sessionsListenable: _pendingAttendancesNotifier,
                    onUpload: _uploadSpecificPendingAttendance,
                    onDiscard: _discardSpecificPendingAttendance,
                  ),
                ),
              );
            },
            icon: Stack(
              clipBehavior: Clip.none,
              children: [
                Icon(
                  pendingCount > 0
                      ? Icons.cloud_off_rounded
                      : Icons.cloud_queue_rounded,
                  color: pendingCount > 0 ? p.heading : p.muted,
                ),
                if (pendingCount > 0)
                  Positioned(
                    right: -6,
                    top: -5,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 5,
                        vertical: 1,
                      ),
                      decoration: BoxDecoration(
                        color: p.amberText,
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(color: p.surface, width: 1.5),
                      ),
                      child: Text(
                        '$pendingCount',
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 10,
                          fontWeight: FontWeight.w800,
                          fontFeatures: [FontFeature.tabularFigures()],
                        ),
                      ),
                    ),
                  ),
              ],
            ),
            tooltip: 'Offline / Pending Attendance',
          ),
          if (!isActiveSession)
            ValueListenableBuilder<AppUpdateInfo?>(
              valueListenable: appUpdaterService.availableUpdate,
              builder: (context, update, _) => IconButton(
                onPressed: () => unawaited(
                  showAppUpdateDialog(context, preloadedUpdate: update),
                ),
                icon: Stack(
                  clipBehavior: Clip.none,
                  children: [
                    const Icon(Icons.system_update_outlined),
                    if (update != null)
                      Positioned(
                        right: -2,
                        top: -2,
                        child: Container(
                          width: 8,
                          height: 8,
                          decoration: BoxDecoration(
                            color: p.accent,
                            shape: BoxShape.circle,
                            border: Border.all(color: p.surface, width: 1),
                          ),
                        ),
                      ),
                  ],
                ),
                tooltip: update != null
                    ? 'Update Available (${update.displayVersion})'
                    : 'Check for Updates',
              ),
            ),
          if (!isActiveSession)
            IconButton(
              onPressed: _refreshDashboard,
              icon: const Icon(Icons.refresh_rounded),
              tooltip: 'Refresh',
            ),
          IconButton(
            onPressed: _logout,
            icon: const Icon(Icons.logout_rounded),
            tooltip: 'Logout',
          ),
        ],
      ),
      body: isActiveSession
          ? _buildActiveSessionBody(sortedStudents)
          : _buildPreSessionBody(),
    );
  }

  Widget _buildPreSessionBody() {
    final p = context.palette;
    final isLabSelected =
        _selectedSlot != null &&
        ((_selectedSlot!['subject_type']?.toString() == 'lab') ||
            (_selectedSlot!['batch_label'] != null));
    final batchLabel = _selectedSlot?['batch_label']?.toString();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: RefreshIndicator(
            onRefresh: _refreshDashboard,
            color: p.accent,
            child: ListView(
              physics: const AlwaysScrollableScrollPhysics(),
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 16),
              children: [
                Text(
                  "TODAY'S SCHEDULE (${_todaySlots.length})",
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    color: p.muted,
                    letterSpacing: 0.6,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
                const SizedBox(height: 12),
                if (_todaySlots.isEmpty)
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 20,
                      vertical: 32,
                    ),
                    decoration: BoxDecoration(
                      color: p.surface,
                      borderRadius: BorderRadius.circular(16),
                      border: Border.all(color: p.border),
                    ),
                    child: Column(
                      children: [
                        Icon(
                          Icons.event_busy_rounded,
                          size: 38,
                          color: p.subtleText,
                        ),
                        const SizedBox(height: 10),
                        Text(
                          'No classes scheduled today',
                          style: TextStyle(
                            fontSize: 15,
                            fontWeight: FontWeight.w700,
                            color: p.heading,
                          ),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          'Pull down or tap Refresh to check updates',
                          style: TextStyle(fontSize: 12, color: p.muted),
                        ),
                      ],
                    ),
                  )
                else
                  ...List.generate(_todaySlots.length, (index) {
                    final slot = _todaySlots[index];
                    final isSelected =
                        _selectedSlot?['slot_id'] == slot['slot_id'];
                    final timing = _slotTimingState(slot);
                    final isEarlier = timing == 'earlier';
                    final isNow = timing == 'now';
                    final isLab =
                        slot['subject_type']?.toString() == 'lab' ||
                        slot['batch_label'] != null;
                    final rosterCount = _slotRosterCount(slot);
                    final isLast = index == _todaySlots.length - 1;
                    final divLabel =
                        slot['division_label']?.toString() ?? '';
                    final slotBatch = slot['batch_label']?.toString();
                    final room = slot['room']?.toString();
                    final subjectCode = slot['subject_code']?.toString() ?? '';
                    final timeStart = slot['time_start']?.toString() ?? '--:--';
                    final timeEnd = slot['time_end']?.toString() ?? '--:--';

                    return IntrinsicHeight(
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          // Left Time Rail
                          SizedBox(
                            width: 50,
                            child: Column(
                              children: [
                                Padding(
                                  padding: const EdgeInsets.only(top: 14),
                                  child: Text(
                                    timeStart,
                                    style: TextStyle(
                                      fontSize: 12,
                                      fontWeight: isNow || isSelected
                                          ? FontWeight.w800
                                          : FontWeight.w600,
                                      color: isEarlier
                                          ? p.subtleText
                                          : p.heading,
                                      fontFeatures: const [
                                        FontFeature.tabularFigures(),
                                      ],
                                    ),
                                  ),
                                ),
                                if (!isLast)
                                  Expanded(
                                    child: Container(
                                      width: 1.5,
                                      margin: const EdgeInsets.symmetric(
                                        vertical: 6,
                                      ),
                                      color: isSelected
                                          ? p.accent
                                          : p.borderStrong,
                                    ),
                                  ),
                              ],
                            ),
                          ),
                          const SizedBox(width: 8),
                          // Slot Card
                          Expanded(
                            child: Padding(
                              padding: EdgeInsets.only(
                                bottom: isLast ? 0 : 12,
                              ),
                              child: InkWell(
                                onTap: () {
                                  HapticFeedback.selectionClick();
                                  setState(() => _selectedSlot = slot);
                                },
                                borderRadius: BorderRadius.circular(16),
                                child: AnimatedContainer(
                                  duration: const Duration(milliseconds: 200),
                                  curve: Curves.easeOutCubic,
                                  padding: const EdgeInsets.all(14),
                                  decoration: BoxDecoration(
                                    color: isSelected
                                        ? p.infoSoft
                                        : (isEarlier
                                            ? p.surfaceSubtle
                                            : p.surface),
                                    borderRadius: BorderRadius.circular(16),
                                    border: Border.all(
                                      color: isSelected
                                          ? p.accent
                                          : p.border,
                                      width: isSelected ? 2 : 1,
                                    ),
                                  ),
                                  child: Opacity(
                                    opacity: isEarlier && !isSelected
                                        ? 0.72
                                        : 1.0,
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Row(
                                          children: [
                                            if (isNow)
                                              Container(
                                                margin: const EdgeInsets.only(
                                                  right: 6,
                                                ),
                                                padding:
                                                    const EdgeInsets.symmetric(
                                                      horizontal: 8,
                                                      vertical: 2,
                                                    ),
                                                decoration: BoxDecoration(
                                                  color: p.primaryBtnBg,
                                                  borderRadius:
                                                      BorderRadius.circular(20),
                                                ),
                                                child: const Text(
                                                  'NOW',
                                                  style: TextStyle(
                                                    color: Colors.white,
                                                    fontSize: 10,
                                                    fontWeight: FontWeight.w800,
                                                  ),
                                                ),
                                              ),
                                            if (isLab)
                                              Container(
                                                margin: const EdgeInsets.only(
                                                  right: 6,
                                                ),
                                                padding:
                                                    const EdgeInsets.symmetric(
                                                      horizontal: 8,
                                                      vertical: 2,
                                                    ),
                                                decoration: BoxDecoration(
                                                  color: p.surfaceSubtle,
                                                  borderRadius:
                                                      BorderRadius.circular(20),
                                                ),
                                                child: Text(
                                                  slotBatch != null
                                                      ? 'LAB · $slotBatch'
                                                      : 'LAB',
                                                  style: TextStyle(
                                                    color: p.heading,
                                                    fontSize: 10,
                                                    fontWeight: FontWeight.w700,
                                                  ),
                                                ),
                                              ),
                                            if (isEarlier && !isNow)
                                              Container(
                                                padding:
                                                    const EdgeInsets.symmetric(
                                                      horizontal: 8,
                                                      vertical: 2,
                                                    ),
                                                decoration: BoxDecoration(
                                                  color: p.surfaceSubtle,
                                                  borderRadius:
                                                      BorderRadius.circular(20),
                                                ),
                                                child: Text(
                                                  'Earlier',
                                                  style: TextStyle(
                                                    color: p.muted,
                                                    fontSize: 10,
                                                    fontWeight: FontWeight.w700,
                                                  ),
                                                ),
                                              ),
                                            const Spacer(),
                                            if (isSelected)
                                              Icon(
                                                Icons.check_circle_rounded,
                                                color: p.accent,
                                                size: 20,
                                              ),
                                          ],
                                        ),
                                        if (isNow ||
                                            isLab ||
                                            isEarlier ||
                                            isSelected)
                                          const SizedBox(height: 6),
                                        Text(
                                          '${slot['subject_name']}',
                                          style: TextStyle(
                                            fontWeight: FontWeight.w800,
                                            fontSize: 15,
                                            color: p.heading,
                                          ),
                                        ),
                                        const SizedBox(height: 4),
                                        Text(
                                          [
                                            if (subjectCode.isNotEmpty)
                                              subjectCode,
                                            if (divLabel.isNotEmpty) divLabel,
                                            if (room != null && room.isNotEmpty)
                                              room,
                                            if (rosterCount > 0)
                                              '$rosterCount students',
                                          ].join(' · '),
                                          style: TextStyle(
                                            fontSize: 12,
                                            color: p.muted,
                                            fontFeatures: [
                                              FontFeature.tabularFigures(),
                                            ],
                                          ),
                                        ),
                                        AnimatedSize(
                                          duration: const Duration(
                                            milliseconds: 200,
                                          ),
                                          curve: Curves.easeOutCubic,
                                          child: isSelected
                                              ? Padding(
                                                  padding:
                                                      const EdgeInsets.only(
                                                        top: 10,
                                                      ),
                                                  child: Wrap(
                                                    spacing: 6,
                                                    runSpacing: 6,
                                                    children: [
                                                      _MetaPill(
                                                        isLab
                                                            ? 'LAB'
                                                            : 'LECTURE',
                                                      ),
                                                      if (slotBatch != null)
                                                        _MetaPill(slotBatch),
                                                      if (rosterCount > 0)
                                                        _MetaPill(
                                                          '$rosterCount Students',
                                                        ),
                                                      _MetaPill(
                                                        '$timeStart – $timeEnd',
                                                      ),
                                                    ],
                                                  ),
                                                )
                                              : const SizedBox.shrink(),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    );
                  }),
              ],
            ),
          ),
        ),
        // Pinned Bottom Start Dock
        Container(
          decoration: BoxDecoration(
            color: p.surface,
            border: Border(top: BorderSide(color: p.border)),
          ),
          child: SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 14),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (_selectedSlot != null)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: Text(
                        'Selected: ${_selectedSlot!['subject_name']}',
                        textAlign: TextAlign.center,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: p.muted,
                        ),
                      ),
                    ),
                  FilledButton.icon(
                    onPressed: _loading || _selectedSlot == null
                        ? null
                        : _startSession,
                    icon: const Icon(Icons.play_arrow_rounded),
                    label: Text(
                      isLabSelected && batchLabel != null
                          ? 'Start Lab Session · $batchLabel'
                          : 'Start Session · BLE Broadcast',
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildActiveSessionBody(List<_StudentTally> sortedStudents) {
    final liveCounts = computeLiveAttendanceCounts(
      bleVerifiedIds: _studentTallies.values
          .where((t) => t.biometricVerified)
          .map((t) => t.studentId),
      serverVerified: _verifiedStudents,
      summaryTotalStudents: (_summary?['total_students'] as num?)?.toInt(),
      localRosterCount: _studentNames.length,
      detectedCount: _studentTallies.length,
    );

    bool isVerifiedStudent(_StudentTally t) =>
        t.biometricVerified || (_verifiedStudents[t.studentId] == true);

    bool isEligibleStudent(_StudentTally t) {
      final ratio = _globalTotalHits > 0 ? t.hits / _globalTotalHits : 0.0;
      return ratio >= 0.75;
    }

    final verifiedCount = liveCounts.present;
    final totalClassCount = liveCounts.total > 0
        ? liveCounts.total
        : sortedStudents.length;
    final detectedCount = sortedStudents.length;
    final eligibleCount = sortedStudents.where(isEligibleStudent).length;
    final lowCount = sortedStudents.where((t) => !isEligibleStudent(t)).length;
    final pendingCount = sortedStudents
        .where((t) => isEligibleStudent(t) && !isVerifiedStudent(t))
        .length;

    final filteredStudents = sortedStudents.where((t) {
      switch (_studentFilter) {
        case 'eligible':
          return isEligibleStudent(t);
        case 'verified':
          return isVerifiedStudent(t);
        case 'pending':
          return isEligibleStudent(t) && !isVerifiedStudent(t);
        case 'low':
          return !isEligibleStudent(t);
        default:
          return true;
      }
    }).toList();

    final p = context.palette;
    final arcNumerator = _finalizationOpen ? verifiedCount : detectedCount;
    final double arcProgress = totalClassCount > 0
        ? (arcNumerator / totalClassCount).clamp(0.0, 1.0)
        : 0.0;
    final Color arcColor = _finalizationOpen ? p.emeraldText : p.accent;

    final subtitleParts = <String>[
      if (_activeSubjectCode != null && _activeSubjectCode!.isNotEmpty)
        _activeSubjectCode!,
      if (_activeDivisionLabel != null && _activeDivisionLabel!.isNotEmpty)
        _activeDivisionLabel!,
      if (_activeBatchLabel != null && _activeBatchLabel!.isNotEmpty)
        _activeBatchLabel!,
    ];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 14, 16, 0),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // 1) Compact Lecture Card with explicit "Hits: XX"
              Container(
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  color: p.surface,
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(color: p.border),
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            _activeSubjectName ?? 'Lecture',
                            style: TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w800,
                              color: p.heading,
                            ),
                          ),
                          if (subtitleParts.isNotEmpty) ...[
                            const SizedBox(height: 2),
                            Text(
                              subtitleParts.join(' · '),
                              style: TextStyle(
                                fontSize: 12,
                                color: p.muted,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                    const SizedBox(width: 10),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 6,
                      ),
                      decoration: BoxDecoration(
                        color: _finalizationOpen ? p.emeraldSoft : p.infoSoft,
                        borderRadius: BorderRadius.circular(20),
                        border: Border.all(
                          color: _finalizationOpen
                              ? p.emeraldBorder
                              : p.infoBorder,
                        ),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          _LivePulseDot(
                            active: _isAdvertising,
                            color: _finalizationOpen
                                ? p.emeraldText
                                : p.infoText,
                          ),
                          const SizedBox(width: 6),
                          Text(
                            'Hits: $_globalTotalHits',
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w700,
                              color: _finalizationOpen
                                  ? p.emeraldText
                                  : p.infoText,
                              fontFeatures: const [
                                FontFeature.tabularFigures(),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 12),

              // 2) Animated Metric Arc Card
              Container(
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  color: p.surface,
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(color: p.border),
                ),
                child: Row(
                  children: [
                    TweenAnimationBuilder<double>(
                      tween: Tween<double>(end: arcProgress),
                      duration: const Duration(milliseconds: 420),
                      curve: Curves.easeOutCubic,
                      builder: (_, value, _) => SizedBox(
                        width: 72,
                        height: 72,
                        child: Stack(
                          fit: StackFit.expand,
                          children: [
                            CustomPaint(
                              painter: _CircularArcPainter(
                                progress: value,
                                activeColor: arcColor,
                                trackColor: p.border,
                                strokeWidth: 6.5,
                              ),
                            ),
                            Center(
                              child: Text(
                                '$arcNumerator/$totalClassCount',
                                style: TextStyle(
                                  fontSize: 13,
                                  fontWeight: FontWeight.w800,
                                  color: _finalizationOpen
                                      ? p.emeraldText
                                      : p.heading,
                                  fontFeatures: const [
                                    FontFeature.tabularFigures(),
                                  ],
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(width: 14),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            _finalizationOpen
                                ? '$verifiedCount Verified'
                                : '$detectedCount Detected in Range',
                            style: TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w800,
                              color: p.heading,
                              fontFeatures: const [
                                FontFeature.tabularFigures(),
                              ],
                            ),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            _finalizationOpen
                                ? '$pendingCount pending · $lowCount below 75%'
                                : '$eligibleCount eligible (≥75%) · $lowCount low',
                            style: TextStyle(
                              fontSize: 12,
                              color: p.muted,
                              fontFeatures: const [
                                FontFeature.tabularFigures(),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 12),

              // 3) Full-Word Filter Chips
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: _finalizationOpen
                      ? [
                          _FilterChipPill(
                            label: 'All',
                            selected: _studentFilter == 'all',
                            onTap: () => setState(() => _studentFilter = 'all'),
                          ),
                          const SizedBox(width: 8),
                          _FilterChipPill(
                            label: 'Verified ($verifiedCount)',
                            selected: _studentFilter == 'verified',
                            onTap: () =>
                                setState(() => _studentFilter = 'verified'),
                          ),
                          const SizedBox(width: 8),
                          _FilterChipPill(
                            label: 'Pending ($pendingCount)',
                            selected: _studentFilter == 'pending',
                            onTap: () =>
                                setState(() => _studentFilter = 'pending'),
                          ),
                          const SizedBox(width: 8),
                          _FilterChipPill(
                            label: 'Low ($lowCount)',
                            selected: _studentFilter == 'low',
                            onTap: () => setState(() => _studentFilter = 'low'),
                          ),
                        ]
                      : [
                          _FilterChipPill(
                            label: 'All ($detectedCount)',
                            selected: _studentFilter == 'all',
                            onTap: () => setState(() => _studentFilter = 'all'),
                          ),
                          const SizedBox(width: 8),
                          _FilterChipPill(
                            label: 'Eligible ($eligibleCount)',
                            selected: _studentFilter == 'eligible',
                            onTap: () =>
                                setState(() => _studentFilter = 'eligible'),
                          ),
                          const SizedBox(width: 8),
                          _FilterChipPill(
                            label: 'Low ($lowCount)',
                            selected: _studentFilter == 'low',
                            onTap: () => setState(() => _studentFilter = 'low'),
                          ),
                        ],
                ),
              ),
              const SizedBox(height: 10),
            ],
          ),
        ),

        // 4) Detected Students List
        Expanded(
          child: filteredStudents.isEmpty
              ? Center(
                  child: Text(
                    sortedStudents.isEmpty
                        ? 'Waiting for students…'
                        : 'No students in this filter',
                    style: TextStyle(color: p.muted, fontSize: 13),
                  ),
                )
              : ListView.separated(
                  padding: const EdgeInsets.fromLTRB(16, 2, 16, 16),
                  itemCount: filteredStudents.length,
                  separatorBuilder: (_, _) => const SizedBox(height: 8),
                  itemBuilder: (context, index) {
                    final s = filteredStudents[index];
                    final ratio = _globalTotalHits > 0
                        ? (s.hits / _globalTotalHits).clamp(0.0, 1.0)
                        : 0.0;
                    final verified = isVerifiedStudent(s);

                    Color rowBg = p.surface;
                    Color rowBorder = p.border;
                    String? pillText;
                    Color? pillTextColor;
                    Color? pillBg;
                    Color? pillBorder;

                    if (_finalizationOpen) {
                      if (verified) {
                        rowBg = p.emeraldSoft;
                        rowBorder = p.emeraldBorder;
                        pillText = 'Verified ✓';
                        pillTextColor = Colors.white;
                        pillBg = kEmeraldSuccess;
                        pillBorder = kEmeraldSuccess;
                      } else if (ratio < 0.75) {
                        pillText = 'Below 75%';
                        pillTextColor = p.crimsonText;
                        pillBg = p.crimsonSoft;
                        pillBorder = p.crimsonBorder;
                      } else {
                        pillText = 'Pending';
                        pillTextColor = p.amberText;
                        pillBg = p.amberSoft;
                        pillBorder = p.amberBorder;
                      }
                    }

                    return Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 11,
                      ),
                      decoration: BoxDecoration(
                        color: rowBg,
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(color: rowBorder),
                      ),
                      child: Row(
                        children: [
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  formatStudentLabel(
                                    s.studentId,
                                    _studentNames[s.studentId],
                                  ),
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontWeight: FontWeight.w700,
                                    fontSize: 14,
                                    color: p.heading,
                                  ),
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  '${s.hits} / $_globalTotalHits hits',
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: p.muted,
                                    fontFeatures: const [
                                      FontFeature.tabularFigures(),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                          if (pillText != null) ...[
                            const SizedBox(width: 8),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 9,
                                vertical: 4,
                              ),
                              decoration: BoxDecoration(
                                color: pillBg,
                                borderRadius: BorderRadius.circular(20),
                                border: Border.all(color: pillBorder!),
                              ),
                              child: Text(
                                pillText,
                                style: TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w700,
                                  color: pillTextColor,
                                ),
                              ),
                            ),
                          ],
                          const SizedBox(width: 10),
                          SizedBox(
                            width: 26,
                            height: 26,
                            child: CircularProgressIndicator(
                              value: ratio,
                              strokeWidth: 3,
                              backgroundColor: p.border,
                              color: ratio >= 0.75
                                  ? p.emeraldText
                                  : p.amberText,
                            ),
                          ),
                        ],
                      ),
                    );
                  },
                ),
        ),

        // 5) Pinned Bottom CTA Dock
        Container(
          decoration: BoxDecoration(
            color: p.surface,
            border: Border(top: BorderSide(color: p.border)),
          ),
          child: SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 14),
              child: !_finalizationOpen
                  ? FilledButton.icon(
                      onPressed: _loading ? null : _openFinalization,
                      icon: const Icon(Icons.how_to_reg_rounded),
                      label: const Text('Open Finalization'),
                    )
                  : FilledButton.icon(
                      style: FilledButton.styleFrom(
                        backgroundColor: p.crimsonText,
                        foregroundColor: Colors.white,
                      ),
                      onPressed: _loading ? null : _endSession,
                      icon: const Icon(Icons.stop_circle_outlined),
                      label: const Text('End Session'),
                    ),
            ),
          ),
        ),
      ],
    );
  }
}

class _MetaPill extends StatelessWidget {
  const _MetaPill(this.label);
  final String label;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: p.surface,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: p.borderStrong),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w700,
          color: p.heading,
          fontFeatures: const [FontFeature.tabularFigures()],
        ),
      ),
    );
  }
}

class _FilterChipPill extends StatelessWidget {
  const _FilterChipPill({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return InkWell(
      onTap: () {
        HapticFeedback.selectionClick();
        onTap();
      },
      borderRadius: BorderRadius.circular(20),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 160),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
        decoration: BoxDecoration(
          color: selected ? p.primaryBtnBg : p.surface,
          borderRadius: BorderRadius.circular(20),
          border: Border.all(
            color: selected ? p.primaryBtnBg : p.border,
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w700,
            color: selected ? p.primaryBtnFg : p.body,
            fontFeatures: const [FontFeature.tabularFigures()],
          ),
        ),
      ),
    );
  }
}

class _SheetStatTile extends StatelessWidget {
  const _SheetStatTile({
    required this.count,
    required this.label,
    required this.textColor,
    required this.bgColor,
    required this.borderColor,
  });

  final int count;
  final String label;
  final Color textColor;
  final Color bgColor;
  final Color borderColor;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(vertical: 10),
      decoration: BoxDecoration(
        color: bgColor,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: borderColor),
      ),
      child: Column(
        children: [
          Text(
            '$count',
            style: TextStyle(
              fontSize: 18,
              fontWeight: FontWeight.w800,
              color: textColor,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
          const SizedBox(height: 2),
          Text(
            label,
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w600,
              color: textColor,
            ),
          ),
        ],
      ),
    );
  }
}

class _LivePulseDot extends StatefulWidget {
  const _LivePulseDot({required this.active, required this.color});
  final bool active;
  final Color color;

  @override
  State<_LivePulseDot> createState() => _LivePulseDotState();
}

class _LivePulseDotState extends State<_LivePulseDot>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1800),
  );

  @override
  void initState() {
    super.initState();
    if (widget.active) _controller.repeat();
  }

  @override
  void didUpdateWidget(covariant _LivePulseDot oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.active && !_controller.isAnimating) {
      _controller.repeat();
    } else if (!widget.active && _controller.isAnimating) {
      _controller.stop();
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return TickerMode(
      enabled: widget.active,
      child: SizedBox(
        width: 12,
        height: 12,
        child: Stack(
          alignment: Alignment.center,
          children: [
            if (widget.active)
              AnimatedBuilder(
                animation: _controller,
                builder: (_, _) {
                  final t = _controller.value;
                  return Opacity(
                    opacity: (1 - t) * 0.65,
                    child: Transform.scale(
                      scale: 0.7 + t * 1.1,
                      child: Container(
                        width: 10,
                        height: 10,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: widget.color,
                        ),
                      ),
                    ),
                  );
                },
              ),
            Container(
              width: 7,
              height: 7,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: widget.color,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _CircularArcPainter extends CustomPainter {
  const _CircularArcPainter({
    required this.progress,
    required this.activeColor,
    required this.trackColor,
    required this.strokeWidth,
  });

  final double progress;
  final Color activeColor;
  final Color trackColor;
  final double strokeWidth;

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final radius = (size.shortestSide - strokeWidth) / 2;
    final trackPaint = Paint()
      ..color = trackColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth;
    final activePaint = Paint()
      ..color = activeColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth
      ..strokeCap = StrokeCap.round;

    canvas.drawCircle(center, radius, trackPaint);
    canvas.drawArc(
      Rect.fromCircle(center: center, radius: radius),
      -pi / 2,
      2 * pi * progress,
      false,
      activePaint,
    );
  }

  @override
  bool shouldRepaint(covariant _CircularArcPainter oldDelegate) =>
      oldDelegate.progress != progress ||
      oldDelegate.activeColor != activeColor ||
      oldDelegate.trackColor != trackColor;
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
  final _blePeripheral = AttendanceBlePeripheral();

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
  bool _startingScan = false;
  bool _advertising = false;
  bool _finalizationOpen = false;
  bool _blePermissionsGranted = true;
  String? _scanError;
  Timer? _scanRetryTimer;
  Timer? _scanCycleTimer;
  int _scanGeneration = 0;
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
  bool _setupExpanded = false;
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
    } else {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          unawaited(checkForAppUpdateOnStartup(context));
        }
      });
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
    _scanGeneration++;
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

      if (status != BleStatus.ready && (_scanning || _startingScan)) {
        _scanGeneration++;
        _scanSub?.cancel();
        _scanSub = null;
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
        showAppNotice(
          context,
          title: 'Bluetooth Required',
          message: 'Bluetooth permissions are required for scanning.',
          kind: AppNoticeKind.warning,
          bottomOffset: _biometricDone ? 24 : 86,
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
      await _blePeripheral.start(
        role: AttendanceBeaconRole.student,
        legacyServiceUuid: kStudentServiceUuid,
        manufacturerId: kManufacturerId,
        payload: payloadBytes,
        settings: kMaxRangeAdvertiseSettings,
      );
    } catch (_) {}
  }

  Future<void> _startScan() async {
    if (_scanning || _startingScan) return;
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
    _startingScan = true;
    final generation = ++_scanGeneration;
    _scanRetryTimer?.cancel();
    _scanCycleTimer?.cancel();
    try {
      final previousSub = _scanSub;
      _scanSub = null;
      await previousSub?.cancel();
      if (!mounted ||
          generation != _scanGeneration ||
          _bleStatus != BleStatus.ready ||
          !_blePermissionsGranted) {
        return;
      }

      setState(() {
        _scanning = true;
        _scanError = null;
      });

      _scanSub = scanAttendanceBeacons(
            ble: _ble,
            role: AttendanceBeaconRole.teacher,
            legacyServiceUuid: kTeacherServiceUuid,
            manufacturerId: kManufacturerId,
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

      // Periodically check for stale teacher beacons (> 20s silent); Android scan
      // cycling runs inside scanAttendanceBeacons without interrupting GATT reads.
      _scanCycleTimer = Timer.periodic(const Duration(seconds: 7), (_) {
        if (!mounted) return;

        // Reset active session and proximity if teacher beacon hasn't been heard for > 20s
        if (_lastTeacherBeaconTime != null &&
            DateTime.now().difference(_lastTeacherBeaconTime!) >
                const Duration(seconds: 20)) {
          setState(_resetStudentSessionState);
          _updateStudentAdvertising();
        }
      });
    } finally {
      _startingScan = false;
    }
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
      showAppNotice(
        context,
        title: 'Camera Required',
        message: 'Camera permission is required for face verification.',
        kind: AppNoticeKind.warning,
        bottomOffset: _biometricDone ? 24 : 86,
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
      showAppNotice(
        context,
        title: 'Please Wait',
        message: 'Teacher has not opened finalization yet.',
        kind: AppNoticeKind.info,
        bottomOffset: _biometricDone ? 24 : 86,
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
        showAppNotice(
          context,
          title: 'Session Ended',
          message: 'Session ended before face verification completed.',
          kind: AppNoticeKind.warning,
          bottomOffset: 86,
        );
        return;
      }

      // Face matched — set flag and broadcast via BLE
      setState(() => _biometricDone = true);
      await _updateStudentAdvertising();

      if (!mounted) return;
      showAppNotice(
        context,
        title: 'Attendance Verified',
        message: 'Face verified — your presence is recorded.',
        kind: AppNoticeKind.success,
        duration: const Duration(seconds: 4),
        bottomOffset: 24,
      );
    } else if (verified == false) {
      if (!mounted) return;
      showAppNotice(
        context,
        title: 'Verification Failed',
        message: 'Face verification failed. Please try again.',
        kind: AppNoticeKind.error,
        duration: const Duration(seconds: 4),
        bottomOffset: 86,
      );
    }
  }

  Future<void> _reRegisterFace() async {
    // Request camera permission
    final camStatus = await Permission.camera.request();
    if (!camStatus.isGranted) {
      if (!mounted) return;
      showAppNotice(
        context,
        title: 'Camera Required',
        message: 'Camera permission is required.',
        kind: AppNoticeKind.warning,
        bottomOffset: _biometricDone ? 24 : 86,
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
      showAppNotice(
        context,
        title: 'Face ID Updated',
        message: 'Face re-registered successfully.',
        kind: AppNoticeKind.success,
        bottomOffset: _biometricDone ? 24 : 86,
      );
    }
  }

  Future<void> _logout() async {
    dismissCurrentAppNotice();
    _scanGeneration++;
    _scanRetryTimer?.cancel();
    _scanCycleTimer?.cancel();
    _proximityDebounceTimer?.cancel();
    await _scanSub?.cancel();
    _scanSub = null;
    _bleStatusSub?.cancel();
    await _blePeripheral.stop();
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
                  style: TextStyle(
                    color: ctx.palette.crimsonText,
                    fontSize: 13,
                  ),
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
                    showAppNotice(
                      context,
                      title: 'Password Updated',
                      message: 'Password changed successfully.',
                      kind: AppNoticeKind.success,
                      bottomOffset: _biometricDone ? 24 : 86,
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
    final p = context.palette;
    final brightness = Theme.of(context).brightness;
    final isDark = brightness == Brightness.dark;
    final hasLecture = _lectureDetected || _subject != null;
    final proximityText = _proximityOk == null
        ? 'Searching…'
        : (_proximityOk! ? 'In Range' : 'Out of Range');
    final proximityColor = _proximityOk == null
        ? p.body
        : (_proximityOk! ? p.emeraldText : p.crimsonText);

    final statusValue = _biometricDone
        ? 'Verified'
        : _finalizationOpen
            ? 'Scan Ready'
            : (hasLecture ? 'In Class' : 'Standby');
    final statusColor = _biometricDone
        ? p.emeraldText
        : (_finalizationOpen ? p.accent : p.heading);

    final stageBorderColor = _biometricDone
        ? p.emeraldText
        : (_finalizationOpen ? p.accent : p.border);
    final stageBorderWidth = (_biometricDone || _finalizationOpen) ? 2.0 : 1.0;

    final studentIdLabel = (_studentIdentifier != null &&
            _studentIdentifier!.isNotEmpty)
        ? _studentIdentifier!
        : (_advertising ? 'Broadcasting' : '—');

    return Scaffold(
      backgroundColor: p.canvasBg,
      appBar: AppBar(
        backgroundColor: p.surface,
        foregroundColor: p.heading,
        elevation: 0,
        scrolledUnderElevation: 0,
        surfaceTintColor: Colors.transparent,
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(1),
          child: Divider(height: 1, thickness: 1, color: p.border),
        ),
        title: Text(
          'Student Dashboard',
          style: TextStyle(
            fontSize: 18,
            fontWeight: FontWeight.w700,
            color: p.heading,
          ),
        ),
        actions: [
          IconButton(
            onPressed: () {
              _loadFaceRegistrationStatus();
              _startScan();
              showAppNotice(
                context,
                title: 'Scanning Nearby',
                message: 'Scanning for teacher beacon...',
                kind: AppNoticeKind.info,
                duration: const Duration(seconds: 2),
                bottomOffset: _biometricDone ? 24 : 86,
              );
            },
            icon: Icon(Icons.refresh_rounded, color: p.heading),
            tooltip: 'Refresh',
          ),
          PopupMenuButton<String>(
            icon: Icon(Icons.more_vert_rounded, color: p.heading),
            tooltip: 'Account & Settings',
            color: p.surface,
            surfaceTintColor: Colors.transparent,
            elevation: 8,
            shadowColor: p.shadow,
            offset: const Offset(0, 46),
            constraints: const BoxConstraints(minWidth: 232, maxWidth: 280),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(14),
              side: BorderSide(color: p.border),
            ),
            onSelected: (value) {
              switch (value) {
                case 'theme':
                  appThemeController.toggleFromBrightness(brightness);
                  break;
                case 'password':
                  _showChangePasswordDialog();
                  break;
                case 'reregister':
                  _reRegisterFace();
                  break;
                case 'update':
                  unawaited(showAppUpdateDialog(context));
                  break;
                case 'logout':
                  _logout();
                  break;
              }
            },
            itemBuilder: (_) => [
              PopupMenuItem<String>(
                value: 'theme',
                padding:
                    const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
                child: _buildMenuOptionRow(
                  icon: isDark
                      ? Icons.light_mode_outlined
                      : Icons.dark_mode_outlined,
                  title: isDark ? 'Light Mode' : 'Dark Mode',
                  subtitle: isDark
                      ? 'Switch to light appearance'
                      : 'Switch to dark appearance',
                  iconBg: p.surfaceSubtle,
                  iconColor: p.heading,
                  titleColor: p.heading,
                ),
              ),
              PopupMenuItem<String>(
                value: 'password',
                padding:
                    const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
                child: _buildMenuOptionRow(
                  icon: Icons.lock_reset_rounded,
                  title: 'Change Password',
                  subtitle: 'Update account password',
                  iconBg: p.surfaceSubtle,
                  iconColor: p.heading,
                  titleColor: p.heading,
                ),
              ),
              PopupMenuItem<String>(
                value: 'reregister',
                padding:
                    const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
                child: _buildMenuOptionRow(
                  icon: Icons.face_retouching_natural_rounded,
                  title: 'Re-register Face',
                  subtitle: _faceRegistered
                      ? 'Update your Face ID profile'
                      : 'Set up your Face ID profile',
                  iconBg: p.infoSoft,
                  iconColor: p.infoText,
                  titleColor: p.heading,
                ),
              ),
              PopupMenuItem<String>(
                value: 'update',
                padding:
                    const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
                child: _buildMenuOptionRow(
                  icon: Icons.system_update_outlined,
                  title: 'Check for Updates',
                  subtitle: 'Download & install latest APK',
                  iconBg: p.surfaceSubtle,
                  iconColor: p.heading,
                  titleColor: p.heading,
                ),
              ),
              const PopupMenuDivider(height: 8),
              PopupMenuItem<String>(
                value: 'logout',
                padding:
                    const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
                child: _buildMenuOptionRow(
                  icon: Icons.logout_rounded,
                  title: 'Logout',
                  subtitle: 'Sign out of this device',
                  iconBg: p.crimsonSoft,
                  iconColor: p.crimsonText,
                  titleColor: p.crimsonText,
                ),
              ),
            ],
          ),
        ],
      ),
      body: LayoutBuilder(
        builder: (context, constraints) {
          final stageMinHeight =
              (constraints.maxHeight - (_setupExpanded ? 330 : 220))
                  .clamp(210.0, 380.0);

          return SingleChildScrollView(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                // Top compact Student ID & BLE active bar
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 10,
                  ),
                  decoration: BoxDecoration(
                    color: p.surface,
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: p.border),
                  ),
                  child: Row(
                    children: [
                      Text(
                        'ID: ',
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w500,
                          color: p.muted,
                        ),
                      ),
                      Expanded(
                        child: Text(
                          studentIdLabel,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w700,
                            color: p.heading,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Container(
                        width: 7,
                        height: 7,
                        decoration: BoxDecoration(
                          color: _scanning ? p.emeraldText : p.muted,
                          shape: BoxShape.circle,
                        ),
                      ),
                      const SizedBox(width: 6),
                      Text(
                        _scanning ? 'BLE Active' : 'BLE Off',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: _scanning ? p.emeraldText : p.muted,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 12),

                // Centered Focus Stage Card (Option 2)
                AnimatedContainer(
                  duration: const Duration(milliseconds: 220),
                  curve: Curves.easeOut,
                  constraints: BoxConstraints(minHeight: stageMinHeight),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 20,
                    vertical: 28,
                  ),
                  decoration: BoxDecoration(
                    color: p.surface,
                    borderRadius: BorderRadius.circular(18),
                    border: Border.all(
                      color: stageBorderColor,
                      width: stageBorderWidth,
                    ),
                  ),
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      if (_biometricDone) ...[
                        Container(
                          width: 68,
                          height: 68,
                          decoration: BoxDecoration(
                            color: p.emeraldSoft,
                            shape: BoxShape.circle,
                            border: Border.all(
                              color: p.emeraldText,
                              width: 1.8,
                            ),
                          ),
                          child: Icon(
                            Icons.check_rounded,
                            size: 34,
                            color: p.emeraldText,
                          ),
                        ),
                        const SizedBox(height: 16),
                        Text(
                          'Attendance Verified',
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontSize: 18,
                            fontWeight: FontWeight.w800,
                            color: p.emeraldText,
                          ),
                        ),
                        if (_subject != null && _subject!.isNotEmpty) ...[
                          const SizedBox(height: 6),
                          Text(
                            _subject!,
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              fontSize: 13.5,
                              fontWeight: FontWeight.w600,
                              color: p.heading,
                            ),
                          ),
                        ],
                      ] else if (!hasLecture) ...[
                        _IdleBreathingRings(
                          active: _scanning,
                          ringColor: p.ringMuted,
                          child: Container(
                            width: 52,
                            height: 52,
                            decoration: BoxDecoration(
                              color: p.surfaceSubtle,
                              borderRadius: BorderRadius.circular(16),
                            ),
                            child: Icon(
                              Icons.bluetooth_rounded,
                              size: 26,
                              color: p.body,
                            ),
                          ),
                        ),
                        const SizedBox(height: 16),
                        Text(
                          'No Active Lecture',
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontSize: 18,
                            fontWeight: FontWeight.w700,
                            color: p.heading,
                          ),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          'Scanning silently nearby',
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontSize: 13,
                            color: p.muted,
                          ),
                        ),
                      ] else if (_lectureDetected && _subject == null) ...[
                        Container(
                          width: 60,
                          height: 60,
                          decoration: BoxDecoration(
                            color: p.primaryBtnBg,
                            borderRadius: BorderRadius.circular(18),
                          ),
                          child: const Icon(
                            Icons.menu_book_rounded,
                            size: 28,
                            color: Colors.white,
                          ),
                        ),
                        const SizedBox(height: 16),
                        Text(
                          'Loading lecture…',
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w700,
                            color: p.heading,
                          ),
                        ),
                        const SizedBox(height: 12),
                        const _ShimmerBar(width: 160),
                      ] else if (_finalizationOpen) ...[
                        Container(
                          width: 66,
                          height: 66,
                          decoration: BoxDecoration(
                            color: p.accent,
                            borderRadius: BorderRadius.circular(18),
                          ),
                          child: const Icon(
                            Icons.face_rounded,
                            size: 34,
                            color: Colors.white,
                          ),
                        ),
                        const SizedBox(height: 16),
                        Text(
                          _subject ?? 'Active Lecture',
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontSize: 17,
                            fontWeight: FontWeight.w700,
                            color: p.heading,
                          ),
                        ),
                        if (_teacherName != null &&
                            _teacherName!.isNotEmpty) ...[
                          const SizedBox(height: 4),
                          Text(
                            'Teacher: $_teacherName',
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              fontSize: 12.5,
                              color: p.muted,
                            ),
                          ),
                        ],
                        const SizedBox(height: 12),
                        Wrap(
                          alignment: WrapAlignment.center,
                          spacing: 8,
                          runSpacing: 6,
                          children: [
                            _StatusBadgePill(
                              label:
                                  _meetsThreshold ? 'Eligible' : 'Not Eligible',
                              bgColor: _meetsThreshold
                                  ? p.emeraldSoft
                                  : p.crimsonSoft,
                              fgColor: _meetsThreshold
                                  ? p.emeraldText
                                  : p.crimsonText,
                              borderColor: _meetsThreshold
                                  ? p.emeraldBorder
                                  : p.crimsonBorder,
                            ),
                            _StatusBadgePill(
                              label: 'Finalization Open',
                              bgColor: p.infoSoft,
                              fgColor: p.infoText,
                              borderColor: p.infoBorder,
                            ),
                          ],
                        ),
                      ] else ...[
                        _IdleBreathingRings(
                          active: true,
                          ringColor: p.ringInfo,
                          child: Container(
                            width: 58,
                            height: 58,
                            decoration: BoxDecoration(
                              color: p.primaryBtnBg,
                              borderRadius: BorderRadius.circular(18),
                            ),
                            child: const Icon(
                              Icons.menu_book_rounded,
                              size: 28,
                              color: Colors.white,
                            ),
                          ),
                        ),
                        const SizedBox(height: 16),
                        Text(
                          _subject ?? 'Active Lecture',
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontSize: 17,
                            fontWeight: FontWeight.w700,
                            color: p.heading,
                          ),
                        ),
                        if (_teacherName != null &&
                            _teacherName!.isNotEmpty) ...[
                          const SizedBox(height: 4),
                          Text(
                            'Teacher: $_teacherName',
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              fontSize: 12.5,
                              color: p.muted,
                            ),
                          ),
                        ],
                        const SizedBox(height: 12),
                        Wrap(
                          alignment: WrapAlignment.center,
                          spacing: 8,
                          runSpacing: 6,
                          children: [
                            _StatusBadgePill(
                              label:
                                  _meetsThreshold ? 'Eligible' : 'Not Eligible',
                              bgColor: _meetsThreshold
                                  ? p.emeraldSoft
                                  : p.crimsonSoft,
                              fgColor: _meetsThreshold
                                  ? p.emeraldText
                                  : p.crimsonText,
                              borderColor: _meetsThreshold
                                  ? p.emeraldBorder
                                  : p.crimsonBorder,
                            ),
                            _StatusBadgePill(
                              label: 'Waiting',
                              bgColor: p.surfaceSubtle,
                              fgColor: p.body,
                              borderColor: p.border,
                            ),
                          ],
                        ),
                      ],
                    ],
                  ),
                ),
                const SizedBox(height: 12),

                // Two compact bottom telemetry tiles: Proximity & Status
                Row(
                  children: [
                    Expanded(
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 12,
                        ),
                        decoration: BoxDecoration(
                          color: p.surface,
                          borderRadius: BorderRadius.circular(14),
                          border: Border.all(color: p.border),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'Proximity',
                              style: TextStyle(
                                fontSize: 11.5,
                                fontWeight: FontWeight.w500,
                                color: p.muted,
                              ),
                            ),
                            const SizedBox(height: 4),
                            Text(
                              proximityText,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 13.5,
                                fontWeight: FontWeight.w700,
                                color: proximityColor,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 12,
                        ),
                        decoration: BoxDecoration(
                          color: p.surface,
                          borderRadius: BorderRadius.circular(14),
                          border: Border.all(color: p.border),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'Status',
                              style: TextStyle(
                                fontSize: 11.5,
                                fontWeight: FontWeight.w500,
                                color: p.muted,
                              ),
                            ),
                            const SizedBox(height: 4),
                            Text(
                              statusValue,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 13.5,
                                fontWeight: FontWeight.w700,
                                color: statusColor,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),

                // Optional warning strip (BLE error or denied permissions)
                if (_scanError != null || !_blePermissionsGranted) ...[
                  const SizedBox(height: 10),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 10,
                    ),
                    decoration: BoxDecoration(
                      color: p.amberSoft,
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: p.amberBorder),
                    ),
                    child: Row(
                      children: [
                        Icon(
                          Icons.warning_amber_rounded,
                          size: 18,
                          color: p.amberText,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            !_blePermissionsGranted
                                ? 'Nearby devices permission denied — grant permission to scan.'
                                : _scanError!,
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: p.amberText,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
                const SizedBox(height: 12),

                // Collapsible Device Background & Face ID Setup Accordion
                Container(
                  decoration: BoxDecoration(
                    color: p.surface,
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(color: p.border),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      InkWell(
                        borderRadius: BorderRadius.circular(14),
                        onTap: () =>
                            setState(() => _setupExpanded = !_setupExpanded),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 12,
                          ),
                          child: Row(
                            children: [
                              Container(
                                width: 8,
                                height: 8,
                                decoration: BoxDecoration(
                                  color: _faceRegistered
                                      ? p.emeraldText
                                      : p.amberText,
                                  shape: BoxShape.circle,
                                ),
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: Text(
                                  _faceRegistered
                                      ? 'Device Background Setup'
                                      : 'Face ID & Background Setup',
                                  style: TextStyle(
                                    fontSize: 13,
                                    fontWeight: FontWeight.w600,
                                    color: p.heading,
                                  ),
                                ),
                              ),
                              Text(
                                _faceRegistered ? 'Setup' : 'Action Needed',
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600,
                                  color: _faceRegistered
                                      ? p.muted
                                      : p.amberText,
                                ),
                              ),
                              const SizedBox(width: 4),
                              AnimatedRotation(
                                turns: _setupExpanded ? 0.5 : 0.0,
                                duration: const Duration(milliseconds: 200),
                                child: Icon(
                                  Icons.keyboard_arrow_down_rounded,
                                  size: 18,
                                  color: p.muted,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                      AnimatedSize(
                        duration: const Duration(milliseconds: 200),
                        curve: Curves.easeOut,
                        child: _setupExpanded
                            ? Padding(
                                padding: const EdgeInsets.fromLTRB(
                                  14,
                                  0,
                                  14,
                                  12,
                                ),
                                child: Column(
                                  crossAxisAlignment:
                                      CrossAxisAlignment.stretch,
                                  children: [
                                    Divider(
                                      height: 1,
                                      color: p.border,
                                    ),
                                    if (!_faceRegistered) ...[
                                      const SizedBox(height: 10),
                                      _buildSetupActionRow(
                                        label: 'Face ID Profile',
                                        buttonText: 'Register Face',
                                        onPressed: _registerFace,
                                      ),
                                    ],
                                    if (Platform.isAndroid) ...[
                                      const SizedBox(height: 10),
                                      _buildSetupActionRow(
                                        label: 'Disable Battery Optimization',
                                        buttonText: 'Open',
                                        onPressed: () async {
                                          const intent = AndroidIntent(
                                            action:
                                                'android.settings.IGNORE_BATTERY_OPTIMIZATION_SETTINGS',
                                          );
                                          await intent.launch();
                                        },
                                      ),
                                      const SizedBox(height: 8),
                                      _buildSetupActionRow(
                                        label: 'Fix Background Restrictions',
                                        buttonText: 'Open',
                                        onPressed: _openAutoStartSettings,
                                      ),
                                    ] else if (_faceRegistered) ...[
                                      const SizedBox(height: 10),
                                      Text(
                                        'No additional background settings required on this platform.',
                                        style: TextStyle(
                                          fontSize: 12,
                                          color: p.muted,
                                        ),
                                      ),
                                    ],
                                  ],
                                ),
                              )
                            : const SizedBox.shrink(),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          );
        },
      ),
      bottomNavigationBar: _biometricDone
          ? null
          : Container(
              decoration: BoxDecoration(
                color: p.surface,
                border: Border(top: BorderSide(color: p.border)),
              ),
              child: SafeArea(
                top: false,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
                  child: FilledButton.icon(
                    onPressed: _finalizationOpen
                        ? () {
                            if (!_meetsThreshold) {
                              _showNotEligibleDialog();
                            } else {
                              _finalizeWithBiometric();
                            }
                          }
                        : null,
                    style: FilledButton.styleFrom(
                      backgroundColor: p.primaryBtnBg,
                      foregroundColor: p.primaryBtnFg,
                      disabledBackgroundColor: p.disabledBg,
                      disabledForegroundColor: p.disabledFg,
                      padding: const EdgeInsets.symmetric(vertical: 14),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12),
                      ),
                    ),
                    icon: const Icon(Icons.face_rounded, size: 20),
                    label: const Text(
                      'Finalize Attendance (Face Scan)',
                      style: TextStyle(fontWeight: FontWeight.w700),
                    ),
                  ),
                ),
              ),
            ),
    );
  }

  Widget _buildMenuOptionRow({
    required IconData icon,
    required String title,
    required String subtitle,
    required Color iconBg,
    required Color iconColor,
    required Color titleColor,
  }) {
    final p = context.palette;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 34,
          height: 34,
          decoration: BoxDecoration(
            color: iconBg,
            borderRadius: BorderRadius.circular(10),
          ),
          child: Icon(icon, size: 18, color: iconColor),
        ),
        const SizedBox(width: 12),
        Flexible(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                title,
                style: TextStyle(
                  fontSize: 13.5,
                  fontWeight: FontWeight.w700,
                  color: titleColor,
                ),
              ),
              const SizedBox(height: 1),
              Text(
                subtitle,
                style: TextStyle(
                  fontSize: 11,
                  color: p.muted,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildSetupActionRow({
    required String label,
    required String buttonText,
    required VoidCallback onPressed,
  }) {
    final p = context.palette;
    return Row(
      children: [
        Expanded(
          child: Text(
            label,
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w500,
              color: p.body,
            ),
          ),
        ),
        OutlinedButton(
          onPressed: onPressed,
          style: OutlinedButton.styleFrom(
            foregroundColor: p.heading,
            side: BorderSide(color: p.border),
            visualDensity: VisualDensity.compact,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(8),
            ),
          ),
          child: Text(
            buttonText,
            style: const TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
      ],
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

class _StatusBadgePill extends StatelessWidget {
  const _StatusBadgePill({
    required this.label,
    required this.bgColor,
    required this.fgColor,
    required this.borderColor,
  });

  final String label;
  final Color bgColor;
  final Color fgColor;
  final Color borderColor;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 5),
      decoration: BoxDecoration(
        color: bgColor,
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: borderColor),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 12,
          fontWeight: FontWeight.w600,
          color: fgColor,
        ),
      ),
    );
  }
}

class _IdleBreathingRings extends StatefulWidget {
  const _IdleBreathingRings({
    required this.active,
    required this.ringColor,
    required this.child,
  });

  final bool active;
  final Color ringColor;
  final Widget child;

  @override
  State<_IdleBreathingRings> createState() => _IdleBreathingRingsState();
}

class _IdleBreathingRingsState extends State<_IdleBreathingRings>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 2200),
    );
    if (widget.active) {
      _controller.repeat(reverse: true);
    }
  }

  @override
  void didUpdateWidget(covariant _IdleBreathingRings oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.active != oldWidget.active) {
      if (widget.active) {
        _controller.repeat(reverse: true);
      } else {
        _controller.stop();
        _controller.value = 0;
      }
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _controller,
      builder: (context, child) {
        final t = widget.active ? _controller.value : 0.0;
        return SizedBox(
          width: 96,
          height: 96,
          child: Stack(
            alignment: Alignment.center,
            children: [
              Transform.scale(
                scale: 0.94 + t * 0.08,
                child: Container(
                  width: 92,
                  height: 92,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    border: Border.all(
                      color: widget.ringColor.withAlpha(110),
                      width: 1.5,
                    ),
                  ),
                ),
              ),
              Transform.scale(
                scale: 0.96 + (1.0 - t) * 0.06,
                child: Container(
                  width: 74,
                  height: 74,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    border: Border.all(
                      color: widget.ringColor.withAlpha(180),
                      width: 1.5,
                    ),
                  ),
                ),
              ),
              child!,
            ],
          ),
        );
      },
      child: widget.child,
    );
  }
}

class _ShimmerBar extends StatefulWidget {
  const _ShimmerBar({this.width = 160});

  final double width;

  @override
  State<_ShimmerBar> createState() => _ShimmerBarState();
}

class _ShimmerBarState extends State<_ShimmerBar>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1100),
    )..repeat();
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return Container(
      width: widget.width,
      height: 6,
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: p.border,
        borderRadius: BorderRadius.circular(999),
      ),
      child: AnimatedBuilder(
        animation: _controller,
        builder: (context, _) {
          final dx = (_controller.value * 2.0) - 1.0;
          return Align(
            alignment: Alignment(dx, 0),
            child: FractionallySizedBox(
              widthFactor: 0.42,
              child: Container(
                height: 6,
                decoration: BoxDecoration(
                  color: p.accent,
                  borderRadius: BorderRadius.circular(999),
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}

// ===========================================================================
// API CLIENT
// ===========================================================================

class ApiClient {
  ApiClient({void Function()? onUnauthorized}) : _onUnauthorized = onUnauthorized {
    _dio.interceptors.add(
      InterceptorsWrapper(
        onError: (DioException error, ErrorInterceptorHandler handler) async {
          if (error.response?.statusCode == 401 &&
              error.requestOptions.headers.containsKey('Authorization')) {
            await clearSession();
            _onUnauthorized?.call();
          }
          handler.next(error);
        },
      ),
    );
  }

  final void Function()? _onUnauthorized;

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
    final prevOrigin = Uri.tryParse(_baseUrl)?.origin;
    final nextOrigin = Uri.tryParse(normalized)?.origin;
    if (prevOrigin != null && nextOrigin != null && prevOrigin != nextOrigin) {
      await clearSession();
    }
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
    await _storage.delete(key: 'face_embedding');
    await _storage.delete(key: 'face_registered');
  }

  Future<void> enablePersistentConnection() async {
    _dio.options.connectTimeout = const Duration(seconds: 12);
    _dio.options.receiveTimeout = const Duration(seconds: 12);
  }

  Future<String?> _token() => _storage.read(key: 'token');

  Future<String> _requireToken() async {
    final token = await _token();
    if (token == null || token.trim().isEmpty) {
      throw Exception('Authentication required. Please sign in again.');
    }
    return token;
  }

  Future<Map<String, dynamic>> _authedGet(String path) async {
    final token = await _requireToken();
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
    final token = await _requireToken();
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
    '/sessions/${Uri.encodeComponent(sessionId)}/end',
    {},
    queryParameters: endsAt != null ? {'ends_at': endsAt} : null,
  );

  Future<Map<String, dynamic>> getActiveSession() =>
      _authedGet('/sessions/active');

  Future<Map<String, dynamic>> openFinalization(String sessionId) =>
      _authedPost(
        '/teacher/sessions/${Uri.encodeComponent(sessionId)}/open-finalization',
        {},
      );

  // Today's schedule for mobile
  Future<List<Map<String, dynamic>>> getTodaySlots() async {
    final token = await _requireToken();
    final response = await _dio.get(
      '/teacher/me/schedule/today/slots',
      options: Options(headers: {'Authorization': 'Bearer $token'}),
    );
    return (response.data as List)
        .map((e) => Map<String, dynamic>.from(e as Map))
        .toList();
  }

  Future<List<Map<String, dynamic>>> getDivisionStudents(int divisionId) async {
    final token = await _requireToken();
    final response = await _dio.get(
      '/teacher/divisions/$divisionId/students',
      options: Options(headers: {'Authorization': 'Bearer $token'}),
    );
    return (response.data as List)
        .map((e) => Map<String, dynamic>.from(e as Map))
        .toList();
  }

  Future<Map<String, dynamic>> offlineSyncSession({
    required int assignmentId,
    required String subject,
    required List<Map<String, dynamic>> decisions,
    String? startsAt,
    String? endsAt,
  }) => _authedPost('/teacher/sessions/offline-sync', {
    'assignment_id': assignmentId,
    'subject': subject,
    'starts_at': ?startsAt,
    'ends_at': ?endsAt,
    'decisions': decisions,
  });

  // Batch submit final P/A at session end (replaces per-detection pings)
  Future<Map<String, dynamic>> batchSubmitAttendance(
    String sessionId,
    List<Map<String, dynamic>> decisions,
  ) async {
    final token = await _requireToken();
    final response = await _dio.post(
      '/teacher/sessions/${Uri.encodeComponent(sessionId)}/attendance/batch-submit',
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
      _authedGet(
        '/teacher/sessions/${Uri.encodeComponent(sessionId)}/attendance-summary',
      );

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
    final token = await _requireToken();
    final response = await _dio.get(
      '/teacher/sessions/${Uri.encodeComponent(sessionId)}/attendance-export',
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
  if (Platform.isIOS) return _requestIosBluetooth();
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
  if (Platform.isIOS) return _requestIosBluetooth();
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
  if (Platform.isIOS) return _requestIosBluetooth();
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

Future<bool> _requestIosBluetooth() async {
  final status = await Permission.bluetooth.request();
  return status.isGranted || status.isLimited;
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
  if (raw.contains(RegExp(r'\s'))) {
    throw Exception('Enter a valid server URL.');
  }
  final withScheme = raw.startsWith('http://') || raw.startsWith('https://')
      ? raw
      : 'https://$raw';
  final uri = Uri.tryParse(withScheme);
  if (uri == null ||
      (uri.scheme != 'http' && uri.scheme != 'https') ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty) {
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

String rosterScopeKey(int divisionId, int? batchId) =>
    'd:$divisionId:b:${batchId ?? 0}';

/// Merges [incoming] student names into [existing], preserving real names
/// instead of overwriting them with bare IDs or synthetic `"Student <id>"`.
Map<String, String> sanitizeAndMergeRoster(
  Map<String, String> existing,
  Map<String, String> incoming,
) {
  final merged = Map<String, String>.from(existing);
  for (final entry in incoming.entries) {
    final sid = entry.key;
    if (sid.isEmpty) continue;
    final cleanIncoming = sanitizeStudentName(sid, entry.value);
    final cleanExisting = sanitizeStudentName(sid, merged[sid]);
    if (cleanIncoming != null) {
      merged[sid] = cleanIncoming;
    } else if (cleanExisting != null) {
      merged[sid] = cleanExisting;
    } else {
      merged.putIfAbsent(sid, () => sid);
    }
  }
  return merged;
}

/// Guards `_loadActiveSession()` against reviving an offline session while it
/// is being uploaded or was created exclusively for offline sync.
bool shouldBlockActiveSessionRecovery({
  required String? currentSessionId,
  required bool hasActivePendingUploads,
  required String candidateSessionId,
  required Iterable<Map<String, dynamic>> pendingSessions,
  required Set<String> offlineSyncServerIds,
}) {
  if (currentSessionId != null || hasActivePendingUploads) return true;
  if (offlineSyncServerIds.contains(candidateSessionId)) return true;
  return pendingSessions.any(
    (s) => (s['sessionId'] ?? '').toString() == candidateSessionId,
  );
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
      !containsExpandedUuid(
        device.serviceUuids,
        Uuid.parse(kTeacherServiceUuid),
      )) {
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
      containsExpandedUuid(
        device.serviceUuids,
        Uuid.parse(kTeacherServiceUuid),
      )) {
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

/// Coordinates automatic upload of cached offline attendance sessions strictly
/// when a session is not active (`isSessionActive()` is false) and pending
/// items exist (`getPendingSessions().isNotEmpty`).
class OfflinePendingSyncController {
  OfflinePendingSyncController({
    required this.isSessionActive,
    required this.getPendingSessions,
    required this.uploadSession,
    this.retryInterval = const Duration(seconds: 12),
    this.onAutoUploadSuccess,
    this.shouldAbortBatchOnError,
  });

  final bool Function() isSessionActive;
  final List<Map<String, dynamic>> Function() getPendingSessions;
  final Future<void> Function(Map<String, dynamic> session) uploadSession;
  final Duration retryInterval;
  final void Function(int uploadedCount)? onAutoUploadSuccess;
  final bool Function(Object error)? shouldAbortBatchOnError;

  Timer? _timer;
  bool _batchRunning = false;
  bool _disposed = false;
  final Map<String, Future<void>> _inFlightUploads = {};

  bool get isTimerActive => _timer != null;
  bool get isSyncRunning => _batchRunning;
  bool get hasActiveUploads => _batchRunning || _inFlightUploads.isNotEmpty;
  bool isSessionUploading(String sessionId) =>
      _inFlightUploads.containsKey(sessionId);

  /// Ensures the periodic retry timer is active if and only if no live class
  /// is running and at least one pending attendance session is queued.
  void reconcile({bool tryImmediately = false}) {
    if (_disposed || isSessionActive() || getPendingSessions().isEmpty) {
      _timer?.cancel();
      _timer = null;
      return;
    }
    _timer ??= Timer.periodic(retryInterval, (_) {
      syncNow();
    });
    if (tryImmediately) {
      syncNow();
    }
  }

  /// Shares in-flight tracking with background sync so a manual tap never
  /// duplicates an upload that auto-sync already started for the same session.
  Future<void> runManualUpload(Map<String, dynamic> session) {
    final sessionId = (session['sessionId'] ?? '').toString();
    final existing = _inFlightUploads[sessionId];
    if (existing != null) return existing;

    final future = uploadSession(session).whenComplete(() {
      _inFlightUploads.remove(sessionId);
      final updatedId = (session['sessionId'] ?? '').toString();
      _inFlightUploads.remove(updatedId);
      reconcile();
    });
    if (sessionId.isNotEmpty) {
      _inFlightUploads[sessionId] = future;
    }
    return future;
  }

  Future<int> syncNow() async {
    if (_disposed ||
        _batchRunning ||
        isSessionActive() ||
        getPendingSessions().isEmpty) {
      reconcile();
      return 0;
    }
    _batchRunning = true;
    var uploadedCount = 0;
    try {
      // Sync oldest pending records first to preserve lecture chronology.
      final snapshot = List<Map<String, dynamic>>.from(
        getPendingSessions().reversed,
      );
      for (final raw in snapshot) {
        if (_disposed || isSessionActive()) break;
        final session = Map<String, dynamic>.from(raw);
        final sessionId = (session['sessionId'] ?? '').toString();
        if (sessionId.isEmpty || _inFlightUploads.containsKey(sessionId)) {
          continue;
        }

        final future = uploadSession(session);
        _inFlightUploads[sessionId] = future;
        try {
          await future;
          uploadedCount++;
        } catch (error) {
          final abort = shouldAbortBatchOnError?.call(error) ?? true;
          if (abort) break;
        } finally {
          _inFlightUploads.remove(sessionId);
          final updatedId = (session['sessionId'] ?? '').toString();
          _inFlightUploads.remove(updatedId);
        }
      }
    } finally {
      _batchRunning = false;
      reconcile();
    }
    if (uploadedCount > 0 && !_disposed) {
      onAutoUploadSuccess?.call(uploadedCount);
    }
    return uploadedCount;
  }

  void dispose() {
    _disposed = true;
    _timer?.cancel();
    _timer = null;
  }
}
