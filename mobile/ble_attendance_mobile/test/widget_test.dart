// This is a basic Flutter widget test.
//
// To perform an interaction with a widget in your test, use the WidgetTester
// utility in the flutter_test package. For example, you can send tap and scroll
// gestures. You can also use WidgetTester to find child widgets in the widget
// tree, read text, and verify that the values of widget properties are correct.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:ble_attendance_mobile/main.dart';

void main() {
  testWidgets('App loads login screen', (WidgetTester tester) async {
    await tester.pumpWidget(const BleAttendanceApp());
    expect(find.text('BLE Attendance'), findsOneWidget);
    expect(find.text('Sign in to continue'), findsOneWidget);
  });

  testWidgets('Login screen opens server modal and register full name field',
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

    await tester.tap(find.text('New user? Register'));
    await tester.pumpAndSettle();

    expect(find.text('Full name'), findsOneWidget);
    expect(find.text('Register & Sign In'), findsOneWidget);
    expect(find.byType(TextField), findsWidgets);
  });
}
