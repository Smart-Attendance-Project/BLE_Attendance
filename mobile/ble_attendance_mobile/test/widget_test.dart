// This is a basic Flutter widget test.
//
// To perform an interaction with a widget in your test, use the WidgetTester
// utility in the flutter_test package. For example, you can send tap and scroll
// gestures. You can also use WidgetTester to find child widgets in the widget
// tree, read text, and verify that the values of widget properties are correct.

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:ble_attendance_mobile/app_notice.dart';
import 'package:ble_attendance_mobile/main.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    await appThemeController.setMode(ThemeMode.light);
  });

  testWidgets('App loads unified login screen without role toggle',
      (WidgetTester tester) async {
    await tester.pumpWidget(const BleAttendanceApp());
    await tester.pumpAndSettle();

    expect(find.text('BLE Attendance'), findsOneWidget);
    expect(find.text('Sign in with your ID and password'), findsOneWidget);
    expect(find.text('User ID (e.g. 25CE001 or T001)'), findsOneWidget);
    expect(find.text('Password'), findsOneWidget);
    expect(find.text('Teacher'), findsNothing);
    expect(find.text('Student'), findsNothing);
  });

  testWidgets('Login screen opens server modal, register toggle, and dark mode',
      (WidgetTester tester) async {
    await tester.pumpWidget(const BleAttendanceApp());
    await tester.pumpAndSettle();

    await tester.tap(find.text('Server'));
    await tester.pumpAndSettle();

    expect(find.text('Server Configuration'), findsOneWidget);
    expect(find.text('API Base URL'), findsOneWidget);
    expect(find.text('Reset Default'), findsOneWidget);
    expect(find.text('Save URL'), findsOneWidget);

    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();

    // Toggle dark mode from login screen
    expect(find.byIcon(Icons.dark_mode_outlined), findsOneWidget);
    final lightLogo = tester.widget<Image>(find.byType(Image)).image as AssetImage;
    expect(lightLogo.assetName, 'assets/ble_logo.png');

    await tester.tap(find.byIcon(Icons.dark_mode_outlined));
    await tester.pumpAndSettle();
    expect(appThemeController.value, ThemeMode.dark);
    expect(find.byIcon(Icons.light_mode_outlined), findsOneWidget);
    final darkLogo = tester.widget<Image>(find.byType(Image)).image as AssetImage;
    expect(darkLogo.assetName, 'assets/ble_logo_dark.png');

    // Role selector appears only in Registration mode
    await tester.tap(find.text('New user? Register'));
    await tester.pumpAndSettle();

    expect(find.text('Student'), findsOneWidget);
    expect(find.text('Teacher'), findsOneWidget);
    expect(find.text('Full name'), findsOneWidget);
    expect(find.text('Register & Sign In'), findsOneWidget);

    await tester.tap(find.text('Teacher'));
    await tester.pumpAndSettle();
    expect(find.text('Teacher ID (e.g. T001)'), findsOneWidget);
  });

  test('resolveRoleFromLoginResponse maps backend role accurately', () {
    expect(
      resolveRoleFromLoginResponse({'role': 'teacher'}),
      AppRole.teacher,
    );
    expect(
      resolveRoleFromLoginResponse({'role': 'Student'}),
      AppRole.student,
    );
    expect(resolveRoleFromLoginResponse({'role': 'admin'}), isNull);
    expect(resolveRoleFromLoginResponse({}), isNull);
  });

  testWidgets('Option 9 showAppNotice renders above dock and dismisses on tap',
      (WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => Center(
              child: FilledButton(
                onPressed: () => showAppNotice(
                  context,
                  title: 'Saved Locally',
                  message: 'Session ended offline — saved locally.',
                  kind: AppNoticeKind.warning,
                ),
                child: const Text('Show Notice'),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Show Notice'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));

    expect(find.text('Saved Locally'), findsOneWidget);
    expect(find.text('Session ended offline — saved locally.'), findsOneWidget);

    await tester.tap(find.text('Saved Locally'));
    await tester.pumpAndSettle();

    expect(find.text('Saved Locally'), findsNothing);
    dismissCurrentAppNotice();
  });
}
