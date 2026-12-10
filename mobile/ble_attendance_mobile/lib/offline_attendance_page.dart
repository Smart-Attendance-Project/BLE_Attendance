import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'app_notice.dart';


enum AttendanceFilter { all, present, absent }

/// Returns [rawName] trimmed when it represents a real student name, or `null`
/// when empty, equal to [studentId], or a synthetic `"Student <id>"` placeholder.
String? sanitizeStudentName(String studentId, String? rawName) {
  final trimmed = rawName?.trim();
  if (trimmed == null || trimmed.isEmpty) return null;
  final normalizedId = studentId.trim().toLowerCase();
  final normalizedName = trimmed.toLowerCase();
  if (normalizedName == normalizedId ||
      normalizedName == 'student $normalizedId') {
    return null;
  }
  return trimmed;
}

/// Page displaying detailed student records for an offline session with
/// filtering (All, Present, Absent).
class OfflineAttendanceDetailsPage extends StatefulWidget {
  final Map<String, dynamic> session;
  final Future<void> Function(Map<String, dynamic> session)? onUpload;

  const OfflineAttendanceDetailsPage({
    super.key,
    required this.session,
    this.onUpload,
  });

  @override
  State<OfflineAttendanceDetailsPage> createState() =>
      _OfflineAttendanceDetailsPageState();
}

const Color _kNavyPrimary = Color(0xFF0F294A);
const Color _kCobaltAccent = Color(0xFF1565C0);
const Color _kEmeraldSuccess = Color(0xFF15803D);
const Color _kEmeraldSoft = Color(0xFFF0FDF4);
const Color _kEmeraldBorder = Color(0xFFBBF7D0);
const Color _kAmberWarning = Color(0xFFB45309);
const Color _kAmberSoft = Color(0xFFFFFBEB);
const Color _kAmberBorder = Color(0xFFFDE68A);
const Color _kCrimsonDanger = Color(0xFFB91C1C);
const Color _kCrimsonSoft = Color(0xFFFEF2F2);
const Color _kCrimsonBorder = Color(0xFFFECACA);
const Color _kCanvasBg = Color(0xFFF6F8FB);
const Color _kBorderHairline = Color(0xFFE2E8F0);
const Color _kMutedSlate = Color(0xFF64748B);

class _OfflineAttendanceDetailsPageState
    extends State<OfflineAttendanceDetailsPage> {
  AttendanceFilter _filter = AttendanceFilter.all;
  bool _uploading = false;
  final TextEditingController _searchCtrl = TextEditingController();
  String _searchQuery = '';

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  List<Map<String, dynamic>> get _allStudents {
    final raw = widget.session['decisions'];
    if (raw is List) {
      return raw.map((e) => Map<String, dynamic>.from(e as Map)).toList()
        ..sort((a, b) {
          final idA = (a['student_id'] ?? a['id'] ?? '').toString();
          final idB = (b['student_id'] ?? b['id'] ?? '').toString();
          return idA.compareTo(idB);
        });
    }
    return [];
  }

  List<Map<String, dynamic>> get _filteredStudents {
    final q = _searchQuery.trim().toLowerCase();
    return _allStudents.where((s) {
      switch (_filter) {
        case AttendanceFilter.present:
          if (s['is_present'] != true) return false;
          break;
        case AttendanceFilter.absent:
          if (s['is_present'] == true) return false;
          break;
        case AttendanceFilter.all:
          break;
      }
      if (q.isNotEmpty) {
        final sid = (s['student_id'] ?? s['id'] ?? '').toString().toLowerCase();
        final sname = (s['student_name'] ?? '').toString().toLowerCase();
        if (!sid.contains(q) && !sname.contains(q)) return false;
      }
      return true;
    }).toList();
  }

  int get _presentCount =>
      _allStudents.where((s) => s['is_present'] == true).length;
  int get _absentCount => _allStudents.length - _presentCount;

  String _formatDateTime(String? raw) {
    if (raw == null || raw.isEmpty) return 'Unknown';
    if (raw.contains('T')) {
      final parts = raw.split('T');
      final date = parts[0];
      final time = parts[1].split('.').first;
      return '$date at $time';
    }
    return raw;
  }

  Future<void> _handleUpload() async {
    if (widget.onUpload == null) return;
    setState(() => _uploading = true);
    try {
      await widget.onUpload!(widget.session);
      if (!mounted) return;
      Navigator.pop(context, true);
    } catch (e) {
      if (!mounted) return;
      showAppNotice(
        context,
        title: 'Upload Failed',
        message: 'Upload failed: $e',
        kind: AppNoticeKind.error,
        bottomOffset: 88,
      );
    } finally {
      if (mounted) setState(() => _uploading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final subject = (widget.session['subject'] ?? 'Lecture').toString();
    final savedAt = widget.session['savedAt']?.toString();
    final filtered = _filteredStudents;

    return Scaffold(
      backgroundColor: _kCanvasBg,
      appBar: AppBar(
        title: Text(
          '$subject Attendance',
          style: const TextStyle(
            fontWeight: FontWeight.w800,
            fontSize: 18,
            color: _kNavyPrimary,
          ),
        ),
        backgroundColor: Colors.white,
        foregroundColor: _kNavyPrimary,
        surfaceTintColor: Colors.white,
        elevation: 0,
        bottom: const PreferredSize(
          preferredSize: Size.fromHeight(1),
          child: Divider(height: 1, thickness: 1, color: _kBorderHairline),
        ),
      ),
      body: LayoutBuilder(
        builder: (context, constraints) => Column(
          children: [
            // ── Session Header info ──
            ConstrainedBox(
              constraints: BoxConstraints(
                maxHeight: constraints.maxHeight * 0.62,
              ),
              child: SingleChildScrollView(
                child: Container(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
                  color: Colors.white,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 4,
                            ),
                            decoration: BoxDecoration(
                              color: _kAmberSoft,
                              borderRadius: BorderRadius.circular(6),
                              border: Border.all(color: _kAmberBorder),
                            ),
                            child: const Text(
                              'Offline Record',
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w700,
                                color: _kAmberWarning,
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              _formatDateTime(savedAt),
                              textAlign: TextAlign.end,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 12,
                                color: _kMutedSlate,
                              ),
                            ),
                          ),
                        ],
                      ),
                const SizedBox(height: 12),
                // Summary counts (NO horizontal green bar)
                Row(
                  children: [
                    _buildStatCard(
                      label: 'Total',
                      count: _allStudents.length,
                      color: _kNavyPrimary,
                      icon: Icons.people_outline,
                    ),
                    const SizedBox(width: 8),
                    _buildStatCard(
                      label: 'Present',
                      count: _presentCount,
                      color: _kEmeraldSuccess,
                      icon: Icons.check_circle_outline,
                    ),
                    const SizedBox(width: 8),
                    _buildStatCard(
                      label: 'Absent',
                      count: _absentCount,
                      color: _kCrimsonDanger,
                      icon: Icons.cancel_outlined,
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                // Quick roll / name search
                TextField(
                  controller: _searchCtrl,
                  onChanged: (v) => setState(() => _searchQuery = v),
                  decoration: InputDecoration(
                    hintText: 'Search roll no. or name',
                    hintStyle: const TextStyle(fontSize: 13),
                    prefixIcon: const Icon(Icons.search_rounded, size: 20),
                    suffixIcon: _searchQuery.isNotEmpty
                        ? IconButton(
                            onPressed: () {
                              _searchCtrl.clear();
                              setState(() => _searchQuery = '');
                            },
                            icon: const Icon(Icons.close_rounded, size: 18),
                          )
                        : null,
                    isDense: true,
                    filled: true,
                    fillColor: _kCanvasBg,
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 10,
                    ),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(12),
                      borderSide: const BorderSide(color: _kBorderHairline),
                    ),
                    enabledBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(12),
                      borderSide: const BorderSide(color: _kBorderHairline),
                    ),
                    focusedBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(12),
                      borderSide: const BorderSide(
                        color: _kCobaltAccent,
                        width: 1.5,
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 10),
                // Top filter segmented tabs
                SizedBox(
                  width: double.infinity,
                  child: SegmentedButton<AttendanceFilter>(
                    segments: [
                      ButtonSegment(
                        value: AttendanceFilter.all,
                        label: Text('All (${_allStudents.length})'),
                      ),
                      ButtonSegment(
                        value: AttendanceFilter.present,
                        label: Text('Present ($_presentCount)'),
                      ),
                      ButtonSegment(
                        value: AttendanceFilter.absent,
                        label: Text('Absent ($_absentCount)'),
                      ),
                    ],
                    selected: {_filter},
                    onSelectionChanged: (val) {
                      setState(() => _filter = val.first);
                    },
                  ),
                ),
                  ],
                ),
              ),
            ),
          ),
          const Divider(height: 1, color: _kBorderHairline),

          // ── Students List ──
          Expanded(
            child: filtered.isEmpty
                ? Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.person_search_outlined,
                          size: 48,
                          color: Colors.grey.shade400,
                        ),
                        const SizedBox(height: 8),
                        Text(
                          _searchQuery.isNotEmpty
                              ? 'No matching students'
                              : 'No students match "${_filter.name.toUpperCase()}"',
                          style: const TextStyle(
                            fontSize: 14,
                            color: _kMutedSlate,
                          ),
                        ),
                      ],
                    ),
                  )
                : ListView.builder(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 12,
                    ),
                    itemCount: filtered.length,
                    itemBuilder: (context, index) {
                      final s = filtered[index];
                      final studentId =
                          (s['student_id'] ?? s['id'] ?? '').toString();
                      final studentName = sanitizeStudentName(
                        studentId,
                        s['student_name']?.toString(),
                      );
                      final isPresent = s['is_present'] == true;
                      final hits = (s['hits'] as num?)?.toInt() ?? 0;
                      final total = (s['total'] as num?)?.toInt() ?? 0;
                      final verified = s['verified'] == true;
                      final ratio = total > 0
                          ? (hits / total).clamp(0.0, 1.0)
                          : (isPresent ? 1.0 : 0.0);

                      return Card(
                        margin: const EdgeInsets.only(bottom: 8),
                        elevation: 0,
                        color: Colors.white,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(14),
                          side: BorderSide(
                            color: isPresent
                                ? _kEmeraldBorder
                                : _kCrimsonBorder,
                          ),
                        ),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 10,
                          ),
                          child: Row(
                            children: [
                              CircleAvatar(
                                radius: 18,
                                backgroundColor: isPresent
                                    ? _kEmeraldSoft
                                    : _kCrimsonSoft,
                                child: Icon(
                                  isPresent ? Icons.check : Icons.close_rounded,
                                  color: isPresent
                                      ? _kEmeraldSuccess
                                      : _kCrimsonDanger,
                                  size: 18,
                                ),
                              ),
                              const SizedBox(width: 12),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      studentId,
                                      style: const TextStyle(
                                        fontWeight: FontWeight.w700,
                                        fontSize: 14,
                                        color: _kNavyPrimary,
                                      ),
                                    ),
                                    if (studentName != null)
                                      Text(
                                        studentName,
                                        style: const TextStyle(
                                          fontSize: 12,
                                          color: _kMutedSlate,
                                        ),
                                      ),
                                  ],
                                ),
                              ),
                              Column(
                                crossAxisAlignment: CrossAxisAlignment.end,
                                children: [
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 8,
                                      vertical: 3,
                                    ),
                                    decoration: BoxDecoration(
                                      color: isPresent
                                          ? _kEmeraldSoft
                                          : _kCrimsonSoft,
                                      borderRadius: BorderRadius.circular(20),
                                      border: Border.all(
                                        color: isPresent
                                            ? _kEmeraldBorder
                                            : _kCrimsonBorder,
                                      ),
                                    ),
                                    child: Text(
                                      isPresent ? 'Present' : 'Absent',
                                      style: TextStyle(
                                        fontSize: 11,
                                        fontWeight: FontWeight.w700,
                                        color: isPresent
                                            ? _kEmeraldSuccess
                                            : _kCrimsonDanger,
                                      ),
                                    ),
                                  ),
                                  const SizedBox(height: 4),
                                  Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Text(
                                        total > 0
                                            ? '$hits / $total hits'
                                            : '$hits hits',
                                        style: const TextStyle(
                                          fontSize: 11,
                                          color: _kMutedSlate,
                                        ),
                                      ),
                                      if (verified) ...[
                                        const SizedBox(width: 6),
                                        const Icon(
                                          Icons.verified_rounded,
                                          size: 14,
                                          color: _kCobaltAccent,
                                        ),
                                      ],
                                    ],
                                  ),
                                ],
                              ),
                              const SizedBox(width: 10),
                              SizedBox(
                                width: 24,
                                height: 24,
                                child: CircularProgressIndicator(
                                  value: ratio,
                                  strokeWidth: 2.8,
                                  backgroundColor: _kBorderHairline,
                                  color: ratio >= 0.75
                                      ? _kEmeraldSuccess
                                      : Colors.orange,
                                ),
                              ),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
          ),

          // ── Bottom Upload Button ──
          if (widget.onUpload != null)
            Container(
              decoration: const BoxDecoration(
                color: Colors.white,
                border: Border(top: BorderSide(color: _kBorderHairline)),
              ),
              child: SafeArea(
                top: false,
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: SizedBox(
                    width: double.infinity,
                    child: FilledButton.icon(
                      style: FilledButton.styleFrom(
                        backgroundColor: _kNavyPrimary,
                        foregroundColor: Colors.white,
                        padding: const EdgeInsets.symmetric(vertical: 14),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12),
                        ),
                      ),
                      onPressed: _uploading ? null : _handleUpload,
                      icon: _uploading
                          ? const SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: Colors.white,
                              ),
                            )
                          : const Icon(Icons.cloud_upload_outlined),
                      label: Text(
                        _uploading
                            ? 'Uploading...'
                            : 'Upload Attendance to Server',
                        style: const TextStyle(fontWeight: FontWeight.w600),
                      ),
                    ),
                  ),
                ),
              ),
            ),
            ],
          ),
        ),
    );
  }

  Widget _buildStatCard({
    required String label,
    required int count,
    required Color color,
    required IconData icon,
  }) {
    return Expanded(
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        decoration: BoxDecoration(
          color: color.withAlpha(20),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: color.withAlpha(60)),
        ),
        child: Row(
          children: [
            Icon(icon, size: 20, color: color),
            const SizedBox(width: 6),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '$count',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w800,
                      color: color,
                    ),
                  ),
                  Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w500,
                      color: color.withAlpha(220),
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

/// Page displaying all pending offline attendances with Show, Upload, and
/// Discard actions.
class OfflineAttendanceListPage extends StatefulWidget {
  final List<Map<String, dynamic>> sessions;
  final ValueListenable<List<Map<String, dynamic>>>? sessionsListenable;
  final Future<void> Function(Map<String, dynamic> session) onUpload;
  final Future<void> Function(String sessionId) onDiscard;

  const OfflineAttendanceListPage({
    super.key,
    required this.sessions,
    this.sessionsListenable,
    required this.onUpload,
    required this.onDiscard,
  });

  @override
  State<OfflineAttendanceListPage> createState() =>
      _OfflineAttendanceListPageState();
}

class _OfflineAttendanceListPageState extends State<OfflineAttendanceListPage> {
  late List<Map<String, dynamic>> _sessions;
  final Set<String> _uploadingIds = {};

  List<Map<String, dynamic>> _copyList(List<Map<String, dynamic>> source) =>
      source.map((e) => Map<String, dynamic>.from(e)).toList();

  void _onSessionsChanged() {
    if (!mounted || widget.sessionsListenable == null) return;
    setState(() {
      _sessions = _copyList(widget.sessionsListenable!.value);
    });
  }

  @override
  void initState() {
    super.initState();
    _sessions = _copyList(widget.sessionsListenable?.value ?? widget.sessions);
    widget.sessionsListenable?.addListener(_onSessionsChanged);
  }

  @override
  void didUpdateWidget(covariant OfflineAttendanceListPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.sessionsListenable != widget.sessionsListenable) {
      oldWidget.sessionsListenable?.removeListener(_onSessionsChanged);
      widget.sessionsListenable?.addListener(_onSessionsChanged);
      _sessions = _copyList(widget.sessionsListenable?.value ?? widget.sessions);
    } else if (widget.sessionsListenable == null &&
        widget.sessions != oldWidget.sessions) {
      _sessions = _copyList(widget.sessions);
    }
  }

  @override
  void dispose() {
    widget.sessionsListenable?.removeListener(_onSessionsChanged);
    super.dispose();
  }

  Future<void> _handleUpload(Map<String, dynamic> session) async {
    final sessionId = (session['sessionId'] ?? '').toString();
    if (_uploadingIds.contains(sessionId)) return;
    setState(() => _uploadingIds.add(sessionId));
    try {
      await widget.onUpload(session);
      final updatedId = (session['sessionId'] ?? '').toString();
      if (mounted) {
        setState(() {
          _sessions.removeWhere((s) {
            final id = (s['sessionId'] ?? '').toString();
            return id == sessionId || id == updatedId;
          });
        });
      }
    } catch (_) {
      // Failure feedback is surfaced by the caller's SnackBar.
    } finally {
      final updatedId = (session['sessionId'] ?? '').toString();
      if (mounted) {
        setState(() {
          _uploadingIds.remove(sessionId);
          _uploadingIds.remove(updatedId);
        });
      }
    }
  }

  String _formatDateTime(String? raw) {
    if (raw == null || raw.isEmpty) return 'Date & Time: Unknown';
    if (raw.contains('T')) {
      final parts = raw.split('T');
      final date = parts[0];
      final time = parts[1].split('.').first;
      return 'Date: $date  •  Time: $time';
    }
    return 'Date/Time: $raw';
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: _kCanvasBg,
      appBar: AppBar(
        backgroundColor: Colors.white,
        foregroundColor: _kNavyPrimary,
        elevation: 0,
        scrolledUnderElevation: 0,
        surfaceTintColor: Colors.transparent,
        bottom: const PreferredSize(
          preferredSize: Size.fromHeight(1),
          child: Divider(height: 1, thickness: 1, color: _kBorderHairline),
        ),
        title: const Text(
          'Offline Attendance',
          style: TextStyle(
            fontSize: 18,
            fontWeight: FontWeight.w700,
            color: _kNavyPrimary,
          ),
        ),
      ),
      body: _sessions.isEmpty
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 72,
                      height: 72,
                      decoration: BoxDecoration(
                        color: _kEmeraldSoft,
                        shape: BoxShape.circle,
                        border: Border.all(color: _kEmeraldBorder),
                      ),
                      child: const Icon(
                        Icons.cloud_done_outlined,
                        size: 36,
                        color: _kEmeraldSuccess,
                      ),
                    ),
                    const SizedBox(height: 16),
                    const Text(
                      'All Attendance Uploaded',
                      style: TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.w700,
                        color: _kNavyPrimary,
                      ),
                    ),
                    const SizedBox(height: 6),
                    const Text(
                      'No pending offline attendance records found.',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 13,
                        color: _kMutedSlate,
                      ),
                    ),
                    const SizedBox(height: 20),
                    FilledButton(
                      onPressed: () => Navigator.maybePop(context),
                      style: FilledButton.styleFrom(
                        backgroundColor: _kNavyPrimary,
                        foregroundColor: Colors.white,
                        padding: const EdgeInsets.symmetric(
                            horizontal: 20, vertical: 12),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(10),
                        ),
                      ),
                      child: const Text(
                        'Back to Dashboard',
                        style: TextStyle(fontWeight: FontWeight.w600),
                      ),
                    ),
                  ],
                ),
              ),
            )
          : ListView.builder(
              padding: const EdgeInsets.all(16),
              itemCount: _sessions.length,
              itemBuilder: (context, index) {
                final session = _sessions[index];
                final subject = (session['subject'] ?? 'Lecture').toString();
                final sessionId = (session['sessionId'] ?? '').toString();
                final savedAt = session['savedAt']?.toString();
                final rawDecisions = session['decisions'];
                final count = (rawDecisions is List) ? rawDecisions.length : 0;
                int presentCount = 0;
                if (rawDecisions is List) {
                  for (final item in rawDecisions) {
                    if (item is Map &&
                        (item['is_present'] == true ||
                            item['present'] == true)) {
                      presentCount++;
                    }
                  }
                }
                final absentCount = count - presentCount;
                final isUploading = _uploadingIds.contains(sessionId);

                return Card(
                  margin: const EdgeInsets.only(bottom: 14),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(16),
                    side: const BorderSide(color: _kBorderHairline),
                  ),
                  elevation: 0,
                  color: Colors.white,
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Row(
                          children: [
                            Container(
                              width: 44,
                              height: 44,
                              decoration: BoxDecoration(
                                color: _kAmberSoft,
                                borderRadius: BorderRadius.circular(12),
                                border: Border.all(color: _kAmberBorder),
                              ),
                              child: const Icon(
                                Icons.cloud_off_rounded,
                                color: _kAmberWarning,
                                size: 22,
                              ),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    subject,
                                    style: const TextStyle(
                                      fontSize: 16,
                                      fontWeight: FontWeight.w700,
                                      color: _kNavyPrimary,
                                    ),
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    '$count student${count == 1 ? '' : 's'}',
                                    style: const TextStyle(
                                      fontSize: 12,
                                      fontWeight: FontWeight.w500,
                                      color: _kMutedSlate,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 12),
                        Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 12, vertical: 9),
                          decoration: BoxDecoration(
                            color: _kCanvasBg,
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(color: _kBorderHairline),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                _formatDateTime(savedAt),
                                style: const TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600,
                                  color: _kNavyPrimary,
                                ),
                              ),
                              const SizedBox(height: 4),
                              Text(
                                '$presentCount Present \u00B7 $absentCount Absent',
                                style: const TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600,
                                  color: _kMutedSlate,
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 14),
                        Row(
                          children: [
                            Expanded(
                              child: OutlinedButton.icon(
                                onPressed: isUploading
                                    ? null
                                    : () async {
                                        final uploaded =
                                            await Navigator.push<bool>(
                                          context,
                                          MaterialPageRoute(
                                            builder: (_) =>
                                                OfflineAttendanceDetailsPage(
                                              session: session,
                                              onUpload: widget.onUpload,
                                            ),
                                          ),
                                        );
                                        if (uploaded == true && mounted) {
                                          final updatedId =
                                              (session['sessionId'] ?? '')
                                                  .toString();
                                          setState(() {
                                            _sessions.removeWhere((s) {
                                              final id =
                                                  (s['sessionId'] ?? '')
                                                      .toString();
                                              return id == sessionId ||
                                                  id == updatedId;
                                            });
                                          });
                                        }
                                      },
                                icon: const Icon(Icons.visibility_outlined,
                                    size: 18),
                                label: const Text(
                                  'Show',
                                  style: TextStyle(fontWeight: FontWeight.w600),
                                ),
                                style: OutlinedButton.styleFrom(
                                  foregroundColor: _kNavyPrimary,
                                  side:
                                      const BorderSide(color: _kBorderHairline),
                                  padding:
                                      const EdgeInsets.symmetric(vertical: 12),
                                  shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(10),
                                  ),
                                ),
                              ),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: FilledButton.icon(
                                onPressed: isUploading
                                    ? null
                                    : () => _handleUpload(session),
                                icon: isUploading
                                    ? const SizedBox(
                                        width: 16,
                                        height: 16,
                                        child: CircularProgressIndicator(
                                          strokeWidth: 2,
                                          color: Colors.white,
                                        ),
                                      )
                                    : const Icon(Icons.cloud_upload_outlined,
                                        size: 18),
                                label: Text(
                                  isUploading ? 'Uploading...' : 'Upload',
                                  style: const TextStyle(
                                      fontWeight: FontWeight.w600),
                                ),
                                style: FilledButton.styleFrom(
                                  padding:
                                      const EdgeInsets.symmetric(vertical: 12),
                                  backgroundColor: _kNavyPrimary,
                                  foregroundColor: Colors.white,
                                  shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(10),
                                  ),
                                ),
                              ),
                            ),
                            const SizedBox(width: 6),
                            IconButton(
                              icon: const Icon(Icons.delete_outline_rounded,
                                  color: _kCrimsonDanger, size: 20),
                              tooltip: 'Discard',
                              onPressed: isUploading
                                  ? null
                                  : () async {
                                      final confirm = await showDialog<bool>(
                                        context: context,
                                        builder: (ctx) => AlertDialog(
                                          title: const Text(
                                              'Discard offline attendance?'),
                                          content: const Text(
                                            'This session record will be permanently deleted from this device.',
                                          ),
                                          actions: [
                                            TextButton(
                                              onPressed: () =>
                                                  Navigator.pop(ctx, false),
                                              child: const Text('Cancel'),
                                            ),
                                            FilledButton(
                                              style: FilledButton.styleFrom(
                                                  backgroundColor:
                                                      _kCrimsonDanger),
                                              onPressed: () =>
                                                  Navigator.pop(ctx, true),
                                              child: const Text('Discard'),
                                            ),
                                          ],
                                        ),
                                      );
                                      if (confirm == true) {
                                        await widget.onDiscard(sessionId);
                                        if (mounted) {
                                          setState(() {
                                            _sessions.removeWhere(
                                              (s) =>
                                                  (s['sessionId'] ?? '')
                                                      .toString() ==
                                                  sessionId,
                                            );
                                          });
                                        }
                                      }
                                    },
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
    );
  }
}
