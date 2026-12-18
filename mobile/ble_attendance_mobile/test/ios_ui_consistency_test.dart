import 'package:ble_attendance_mobile/app_notice.dart';
import 'package:ble_attendance_mobile/main.dart';
import 'package:ble_attendance_mobile/offline_attendance_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final iosLayouts = <(String, Size, FakeViewPadding)>[
    ('compact iPhone', const Size(375, 667), const FakeViewPadding(top: 20)),
    (
      'notched iPhone',
      const Size(390, 844),
      const FakeViewPadding(top: 47, bottom: 34),
    ),
    (
      'Pro Max iPhone',
      const Size(430, 932),
      const FakeViewPadding(top: 59, bottom: 34),
    ),
    (
      'landscape iPhone',
      const Size(844, 390),
      const FakeViewPadding(left: 47, right: 47, bottom: 21),
    ),
  ];

  final sampleSession = {
    'sessionId': 'offline-1730745600000',
    'subject': 'Distributed Systems & Cloud Security',
    'savedAt': '2026-12-10T10:15:00.000000',
    'decisions': [
      {
        'student_id': '25CE001',
        'student_name': 'Aarav Patel',
        'is_present': true,
        'hits': 15,
        'total': 15,
        'verified': true,
      },
      {
        'student_id': '25CE002',
        'student_name': 'Meera Shah',
        'is_present': false,
        'hits': 2,
        'total': 15,
        'verified': false,
      },
      {
        'student_id': '25CE003',
        'student_name': 'Rohan Mehta',
        'is_present': true,
        'hits': 13,
        'total': 15,
        'verified': true,
      },
    ],
  };

  group('Stage 1 iOS UI consistency', () {
    for (final (name, size, padding) in iosLayouts) {
      testWidgets(
        '$name renders login, role toggle, server modal, and registration cleanly',
        (tester) async {
          tester.view.devicePixelRatio = 1;
          tester.view.physicalSize = size;
          tester.view.padding = padding;
          addTearDown(tester.view.reset);
          FlutterSecureStorage.setMockInitialValues({});
          await appThemeController.setMode(ThemeMode.light);

          await tester.pumpWidget(const BleAttendanceApp());
          await tester.pumpAndSettle();

          expect(find.text('BLE Attendance'), findsOneWidget);
          expect(find.text('User ID (e.g. 25CE001 or T001)'), findsOneWidget);
          expect(find.text('Teacher'), findsNothing);
          expect(
            tester.widget<FilledButton>(find.byType(FilledButton)).onPressed,
            isNotNull,
          );

          final serverBtn = find.text('Server');
          await tester.ensureVisible(serverBtn);
          await tester.tap(serverBtn);
          await tester.pumpAndSettle();
          expect(find.text('Server Configuration'), findsOneWidget);
          expect(find.text('Save URL'), findsOneWidget);

          await tester.tapAt(const Offset(10, 10));
          await tester.pumpAndSettle();

          final registerToggle = find.text('New user? Register');
          await tester.ensureVisible(registerToggle);
          await tester.tap(registerToggle);
          await tester.pumpAndSettle();
          expect(find.text('Full name'), findsOneWidget);

          final teacherToggle = find.text('Teacher');
          await tester.ensureVisible(teacherToggle);
          await tester.tap(teacherToggle);
          await tester.pumpAndSettle();
          expect(find.text('Teacher ID (e.g. T001)'), findsOneWidget);

          final submit = find.text('Register & Sign In');
          await tester.ensureVisible(submit);
          expect(submit.hitTestable(), findsOneWidget);
          expect(tester.takeException(), isNull);
        },
        variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      );

      testWidgets(
        '$name renders offline attendance list, details, and notice banner cleanly',
        (tester) async {
          tester.view.devicePixelRatio = 1;
          tester.view.physicalSize = size;
          tester.view.padding = padding;
          addTearDown(tester.view.reset);

          await tester.pumpWidget(
            MaterialApp(
              home: OfflineAttendanceListPage(
                sessions: [sampleSession],
                onUpload: (_) async {},
                onDiscard: (_) async {},
              ),
            ),
          );
          await tester.pumpAndSettle();

          expect(
            find.text('Distributed Systems & Cloud Security'),
            findsOneWidget,
          );
          expect(find.text('2 Present \u00B7 1 Absent'), findsOneWidget);

          final showBtn = find.widgetWithText(OutlinedButton, 'Show');
          await tester.ensureVisible(showBtn);
          await tester.tap(showBtn);
          await tester.pumpAndSettle();

          await tester.ensureVisible(find.text('Aarav Patel'));
          expect(find.text('Aarav Patel'), findsOneWidget);

          final absentFilter = find.text('Absent (1)');
          await tester.ensureVisible(absentFilter);
          await tester.tap(absentFilter);
          await tester.pumpAndSettle();

          await tester.scrollUntilVisible(
            find.text('Meera Shah'),
            100,
            scrollable: find.descendant(
              of: find.byType(ListView),
              matching: find.byType(Scrollable),
            ),
          );
          expect(find.text('Meera Shah'), findsOneWidget);
          expect(tester.takeException(), isNull);
        },
        variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      );
    }

    testWidgets(
      'notched iPhone displays and dismisses elevated AppNotice above dock',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(390, 844);
        tester.view.padding = const FakeViewPadding(top: 47, bottom: 34);
        addTearDown(tester.view.reset);

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (context) => Center(
                  child: FilledButton(
                    onPressed: () => showAppNotice(
                      context,
                      title: 'Bluetooth Ready',
                      message: 'iOS GATT scanner initialized.',
                      kind: AppNoticeKind.info,
                      bottomOffset: 86,
                    ),
                    child: const Text('Trigger Notice'),
                  ),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('Trigger Notice'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));

        expect(find.text('Bluetooth Ready'), findsOneWidget);
        expect(find.text('iOS GATT scanner initialized.'), findsOneWidget);

        await tester.tap(find.text('Bluetooth Ready'));
        await tester.pumpAndSettle();

        expect(find.text('Bluetooth Ready'), findsNothing);
        dismissCurrentAppNotice();
        expect(tester.takeException(), isNull);
      },
      variant: TargetPlatformVariant.only(TargetPlatform.iOS),
    );
  });
}
