import 'package:ble_attendance_mobile/main.dart';
import 'package:ble_attendance_mobile/offline_attendance_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('Student name display sanitization', () {
    test('suppresses synthetic "Student <id>" and redundant ID names', () {
      expect(sanitizeStudentName('25CE069', 'Student 25CE069'), isNull);
      expect(sanitizeStudentName('25CE069', 'student 25ce069'), isNull);
      expect(sanitizeStudentName('25CE069', '25CE069'), isNull);
      expect(sanitizeStudentName('25CE069', '   '), isNull);
      expect(sanitizeStudentName('25CE069', null), isNull);

      expect(formatStudentLabel('25CE069', 'Student 25CE069'), '25CE069');
      expect(formatStudentLabel('25CE069', '25CE069'), '25CE069');
      expect(formatStudentLabel('25CE069', null), '25CE069');
    });

    test('preserves real student names', () {
      expect(sanitizeStudentName('25CE069', '  Aarav Shah  '), 'Aarav Shah');
      expect(
        formatStudentLabel('25CE069', 'Aarav Shah'),
        '25CE069 • Aarav Shah',
      );
    });

    testWidgets(
      'OfflineAttendanceDetailsPage hides "Student <id>" placeholder but keeps real names',
      (tester) async {
        final session = {
          'sessionId': 'offline-123',
          'subject': 'Computer Networks',
          'savedAt': '2026-11-26T10:00:00',
          'decisions': [
            {
              'student_id': '25CE069',
              'student_name': 'Student 25CE069',
              'is_present': true,
              'hits': 10,
              'total': 10,
              'verified': true,
            },
            {
              'student_id': '25CE070',
              'student_name': 'Priya Patel',
              'is_present': true,
              'hits': 10,
              'total': 10,
              'verified': true,
            },
          ],
        };

        await tester.pumpWidget(
          MaterialApp(home: OfflineAttendanceDetailsPage(session: session)),
        );

        expect(find.text('25CE069'), findsOneWidget);
        expect(find.text('Student 25CE069'), findsNothing);
        expect(find.text('25CE070'), findsOneWidget);
        expect(find.text('Priya Patel'), findsOneWidget);
      },
    );
  });

  group('Live teacher present count calculation', () {
    test('counts only face-verified students against local roster total offline', () {
      final initial = computeLiveAttendanceCounts(
        bleVerifiedIds: const [],
        serverVerified: const {},
        summaryTotalStudents: null,
        localRosterCount: 71,
        detectedCount: 30,
      );
      expect(initial.present, 0);
      expect(initial.total, 71);

      final afterVerify = computeLiveAttendanceCounts(
        bleVerifiedIds: const ['25CE001', '25CE069'],
        serverVerified: const {},
        summaryTotalStudents: null,
        localRosterCount: 71,
        detectedCount: 30,
      );
      expect(afterVerify.present, 2);
      expect(afterVerify.total, 71);
    });

    test('deduplicates BLE and server verified flags and prefers server batch total', () {
      final counts = computeLiveAttendanceCounts(
        bleVerifiedIds: const ['25CE001', '25CE002'],
        serverVerified: const {'25CE002': true, '25CE003': true, '25CE004': false},
        summaryTotalStudents: 24,
        localRosterCount: 71,
        detectedCount: 10,
      );
      expect(counts.present, 3);
      expect(counts.total, 24);
    });

    test('falls back to detectedCount and clamps total >= present', () {
      final counts = computeLiveAttendanceCounts(
        bleVerifiedIds: const ['25CE001', '25CE002'],
        serverVerified: const {},
        summaryTotalStudents: 0,
        localRosterCount: 0,
        detectedCount: 1,
      );
      expect(counts.present, 2);
      expect(counts.total, 2);
    });
  });
}
