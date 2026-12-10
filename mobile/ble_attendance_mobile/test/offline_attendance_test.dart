import 'dart:async';

import 'package:ble_attendance_mobile/main.dart';
import 'package:ble_attendance_mobile/offline_attendance_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final sampleSession = {
    'sessionId': 'offline-1730745600000',
    'subject': 'Database Management',
    'savedAt': '2026-11-04T10:15:00.000000',
    'decisions': [
      {
        'student_id': '25CE001',
        'student_name': 'Student One',
        'is_present': true,
        'hits': 15,
        'total': 15,
        'verified': true,
      },
      {
        'student_id': '25CE002',
        'student_name': 'Student Two',
        'is_present': false,
        'hits': 1,
        'total': 15,
        'verified': false,
      },
      {
        'student_id': '25CE003',
        'student_name': 'Student Three',
        'is_present': true,
        'hits': 12,
        'total': 15,
        'verified': false,
      },
    ],
  };

  group('OfflineAttendanceListPage Widget Tests', () {
    testWidgets('renders clean session card without session ID or obsolete banner',
        (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: OfflineAttendanceListPage(
            sessions: [sampleSession],
            onUpload: (_) async {},
            onDiscard: (_) async {},
          ),
        ),
      );

      // Verify subject, student count, turnout summary, and date are displayed
      expect(find.text('Database Management'), findsOneWidget);
      expect(find.text('3 students'), findsOneWidget);
      expect(find.text('2 Present \u00B7 1 Absent'), findsOneWidget);
      expect(find.textContaining('Date: 2026-11-04'), findsOneWidget);

      // Session ID and obsolete banner message must not appear
      expect(find.textContaining('offline-1730745600000'), findsNothing);
      expect(
        find.text(
          'You can upload this attendance. Previously it was not stored on the server, but now that your phone is connected to the server, you can send it.',
        ),
        findsNothing,
      );

      // Safety Show and Upload buttons remain available
      expect(find.widgetWithText(OutlinedButton, 'Show'), findsOneWidget);
      expect(find.widgetWithText(FilledButton, 'Upload'), findsOneWidget);
    });

    testWidgets('removes uploaded session card (including renamed ID) and keeps failed uploads',
        (tester) async {
      final secondSession = Map<String, dynamic>.from(sampleSession)
        ..['sessionId'] = 'offline-second'
        ..['subject'] = 'Operating Systems';

      var shouldFail = false;
      final uploadedIds = <String>[];

      await tester.pumpWidget(
        MaterialApp(
          home: OfflineAttendanceListPage(
            sessions: [sampleSession, secondSession],
            onUpload: (session) async {
              if (shouldFail) {
                throw Exception('Network unreachable');
              }
              final originalId = session['sessionId'] as String;
              uploadedIds.add(originalId);
              // Simulate assigning a server UUID in place during offline sync
              session['sessionId'] = 'server-uuid-1';
            },
            onDiscard: (_) async {},
          ),
        ),
      );

      // Upload the first card -> succeeds and removes only the first card
      await tester.tap(find.widgetWithText(FilledButton, 'Upload').first);
      await tester.pumpAndSettle();

      expect(uploadedIds, ['offline-1730745600000']);
      expect(find.text('Database Management'), findsNothing);
      expect(find.text('Operating Systems'), findsOneWidget);

      // Fail upload on the second card -> card must remain and retry stays enabled
      shouldFail = true;
      await tester.tap(find.widgetWithText(FilledButton, 'Upload').first);
      await tester.pumpAndSettle();

      expect(find.text('Operating Systems'), findsOneWidget);
      expect(find.widgetWithText(FilledButton, 'Upload'), findsOneWidget);
      expect(find.text('Uploading...'), findsNothing);
    });

    testWidgets('updates live when sessionsListenable changes from background sync',
        (tester) async {
      final notifier = ValueNotifier<List<Map<String, dynamic>>>([sampleSession]);

      await tester.pumpWidget(
        MaterialApp(
          home: OfflineAttendanceListPage(
            sessions: notifier.value,
            sessionsListenable: notifier,
            onUpload: (_) async {},
            onDiscard: (_) async {},
          ),
        ),
      );

      expect(find.text('Database Management'), findsOneWidget);

      // Background auto-upload removes the pending item
      notifier.value = const [];
      await tester.pumpAndSettle();

      expect(find.text('Database Management'), findsNothing);
      expect(find.text('All Attendance Uploaded'), findsOneWidget);
      expect(find.text('Back to Dashboard'), findsOneWidget);

      notifier.dispose();
    });

    testWidgets('discards a session card after confirmation', (tester) async {
      final discardedIds = <String>[];

      await tester.pumpWidget(
        MaterialApp(
          home: OfflineAttendanceListPage(
            sessions: [sampleSession],
            onUpload: (_) async {},
            onDiscard: (id) async {
              discardedIds.add(id);
            },
          ),
        ),
      );

      await tester.tap(find.byTooltip('Discard'));
      await tester.pumpAndSettle();

      expect(find.text('Discard offline attendance?'), findsOneWidget);
      await tester.tap(find.widgetWithText(FilledButton, 'Discard'));
      await tester.pumpAndSettle();

      expect(discardedIds, ['offline-1730745600000']);
      expect(find.text('Database Management'), findsNothing);
    });
  });

  group('OfflineAttendanceDetailsPage Widget Tests', () {
    testWidgets('displays present and absent numbers and filters students',
        (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: OfflineAttendanceDetailsPage(
            session: sampleSession,
          ),
        ),
      );

      // Verify summary numbers: 3 total, 2 present, 1 absent
      expect(find.text('Total'), findsOneWidget);
      expect(find.text('3'), findsOneWidget); // Total count
      expect(find.text('Present'), findsWidgets);
      expect(find.text('2'), findsOneWidget); // Present count
      expect(find.text('Absent'), findsWidgets);
      expect(find.text('1'), findsOneWidget); // Absent count

      // Verify initially all students are shown
      expect(find.text('25CE001'), findsOneWidget);
      expect(find.text('25CE002'), findsOneWidget);
      expect(find.text('25CE003'), findsOneWidget);

      // Tap Present filter tab
      await tester.tap(find.text('Present (2)'));
      await tester.pumpAndSettle();

      // Only present students should be visible in the list
      expect(find.text('25CE001'), findsOneWidget);
      expect(find.text('25CE003'), findsOneWidget);
      expect(find.text('25CE002'), findsNothing);

      // Tap Absent filter tab
      await tester.tap(find.text('Absent (1)'));
      await tester.pumpAndSettle();

      // Only absent student should be visible in the list
      expect(find.text('25CE002'), findsOneWidget);
      expect(find.text('25CE001'), findsNothing);
      expect(find.text('25CE003'), findsNothing);

      // Tap All filter tab to verify all students return
      await tester.tap(find.text('All (3)'));
      await tester.pumpAndSettle();

      expect(find.text('25CE001'), findsOneWidget);
      expect(find.text('25CE002'), findsOneWidget);
      expect(find.text('25CE003'), findsOneWidget);
      expect(find.byIcon(Icons.file_download_outlined), findsNothing);
      expect(find.byType(LinearProgressIndicator), findsNothing);
      // Internal session ID must remain hidden from details page
      expect(find.text('Offline Record'), findsOneWidget);
      expect(find.textContaining('offline-1730745600000'), findsNothing);

      // Verify roll/name search filtering
      await tester.enterText(find.byType(TextField), '25CE002');
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: find.byType(ListView),
          matching: find.text('25CE002'),
        ),
        findsOneWidget,
      );
      expect(find.text('Student Two'), findsOneWidget);
      expect(find.text('25CE001'), findsNothing);
      expect(find.text('25CE003'), findsNothing);

      await tester.enterText(find.byType(TextField), '');
      await tester.pumpAndSettle();
      expect(find.text('25CE001'), findsOneWidget);
      expect(find.text('25CE002'), findsOneWidget);
      expect(find.text('25CE003'), findsOneWidget);
    });
  });

  group('OfflinePendingSyncController Unit Tests', () {
    test('does not activate retry timer when no pending requests exist', () {
      var uploadCalls = 0;
      final pending = <Map<String, dynamic>>[];

      final controller = OfflinePendingSyncController(
        isSessionActive: () => false,
        getPendingSessions: () => pending,
        uploadSession: (_) async {
          uploadCalls++;
        },
      );

      controller.reconcile(tryImmediately: true);
      expect(controller.isTimerActive, isFalse);
      expect(uploadCalls, 0);
      controller.dispose();
    });

    test('pauses during active session and auto-uploads chronologically afterwards',
        () async {
      var sessionActive = true;
      // Ordered newest-first just like _pendingAttendances in TeacherPage
      final pending = <Map<String, dynamic>>[
        {'sessionId': 'offline-2', 'subject': 'Second'},
        {'sessionId': 'offline-1', 'subject': 'First'},
      ];
      final uploadedOrder = <String>[];
      int? reportedSuccessCount;

      final controller = OfflinePendingSyncController(
        isSessionActive: () => sessionActive,
        getPendingSessions: () => pending,
        uploadSession: (session) async {
          final id = session['sessionId'] as String;
          uploadedOrder.add(id);
          pending.removeWhere((s) => s['sessionId'] == id);
        },
        onAutoUploadSuccess: (count) => reportedSuccessCount = count,
      );

      // While a live lecture session is active, never connect or run timer
      controller.reconcile(tryImmediately: true);
      expect(controller.isTimerActive, isFalse);
      expect(await controller.syncNow(), 0);
      expect(uploadedOrder, isEmpty);

      // Session ends: timer starts, then sync uploads oldest -> newest and shuts down
      sessionActive = false;
      controller.reconcile();
      expect(controller.isTimerActive, isTrue);

      final count = await controller.syncNow();
      expect(count, 2);
      expect(uploadedOrder, ['offline-1', 'offline-2']);
      expect(reportedSuccessCount, 2);
      expect(pending, isEmpty);
      expect(controller.isTimerActive, isFalse);

      controller.dispose();
    });

    test('aborts batch on connectivity failure and resumes when server connects',
        () async {
      var serverReachable = false;
      final pending = <Map<String, dynamic>>[
        {'sessionId': 'offline-2', 'subject': 'Second'},
        {'sessionId': 'offline-1', 'subject': 'First'},
      ];
      var attempts = 0;

      final controller = OfflinePendingSyncController(
        isSessionActive: () => false,
        getPendingSessions: () => pending,
        uploadSession: (session) async {
          attempts++;
          if (!serverReachable) {
            throw Exception('Connection timed out');
          }
          final id = session['sessionId'] as String;
          pending.removeWhere((s) => s['sessionId'] == id);
        },
      );

      controller.reconcile();
      expect(controller.isTimerActive, isTrue);

      // Fails on first item and aborts remainder instead of hammering server
      expect(await controller.syncNow(), 0);
      expect(attempts, 1);
      expect(pending.length, 2);
      expect(controller.isTimerActive, isTrue);

      // Phone regains connectivity -> next sync empties queue and stops timer
      serverReachable = true;
      expect(await controller.syncNow(), 2);
      expect(pending, isEmpty);
      expect(controller.isTimerActive, isFalse);

      controller.dispose();
    });

    test('deduplicates concurrent manual and background uploads for same session',
        () async {
      final gate = Completer<void>();
      final pending = <Map<String, dynamic>>[
        {'sessionId': 'offline-1', 'subject': 'DBMS'},
      ];
      var uploadCount = 0;

      final controller = OfflinePendingSyncController(
        isSessionActive: () => false,
        getPendingSessions: () => pending,
        uploadSession: (session) async {
          uploadCount++;
          await gate.future;
          pending.clear();
        },
      );

      final manualFuture = controller.runManualUpload(pending.first);
      expect(controller.hasActiveUploads, isTrue);
      // Background sync kicks in while manual upload is still in flight
      final bgFuture = controller.syncNow();

      gate.complete();
      await manualFuture;
      await bgFuture;

      expect(uploadCount, 1);
      expect(pending, isEmpty);
      expect(controller.hasActiveUploads, isFalse);
      expect(controller.isTimerActive, isFalse);

      controller.dispose();
    });

    test('shouldBlockActiveSessionRecovery prevents reviving offline-sync sessions',
        () {
      expect(
        shouldBlockActiveSessionRecovery(
          currentSessionId: null,
          hasActivePendingUploads: true,
          candidateSessionId: 'srv-1',
          pendingSessions: const [],
          offlineSyncServerIds: const {},
        ),
        isTrue,
      );
      expect(
        shouldBlockActiveSessionRecovery(
          currentSessionId: null,
          hasActivePendingUploads: false,
          candidateSessionId: 'srv-offline-1',
          pendingSessions: const [],
          offlineSyncServerIds: const {'srv-offline-1'},
        ),
        isTrue,
      );
      expect(
        shouldBlockActiveSessionRecovery(
          currentSessionId: null,
          hasActivePendingUploads: false,
          candidateSessionId: 'srv-queued',
          pendingSessions: const [
            {'sessionId': 'srv-queued', 'subject': 'DBMS'},
          ],
          offlineSyncServerIds: const {},
        ),
        isTrue,
      );
      expect(
        shouldBlockActiveSessionRecovery(
          currentSessionId: null,
          hasActivePendingUploads: false,
          candidateSessionId: 'srv-real-live',
          pendingSessions: const [
            {'sessionId': 'offline-123', 'subject': 'DBMS'},
          ],
          offlineSyncServerIds: const {'srv-offline-1'},
        ),
        isFalse,
      );
    });
  });

  group('Persistent Local Roster Merge Tests', () {
    test('sanitizeAndMergeRoster preserves real names over bare IDs or placeholders',
        () {
      final merged = sanitizeAndMergeRoster(
        {
          '25CE001': 'Aarav Shah',
          '25CE002': '25CE002',
        },
        {
          '25CE001': 'Student 25CE001',
          '25CE002': 'Diya Patel',
          '25CE003': '25CE003',
        },
      );

      expect(merged, {
        '25CE001': 'Aarav Shah',
        '25CE002': 'Diya Patel',
        '25CE003': '25CE003',
      });
      expect(rosterScopeKey(4, null), 'd:4:b:0');
      expect(rosterScopeKey(4, 2), 'd:4:b:2');
    });
  });
}
