import 'package:face_check_app/main.dart';
import 'package:face_check_app/ml/camera_lighting_tuner.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('FaceCheckApp renders register and verify controls', (
    WidgetTester tester,
  ) async {
    FlutterSecureStorage.setMockInitialValues({});
    await tester.pumpWidget(const FaceCheckApp());
    await tester.pumpAndSettle();

    expect(find.text('Face Check'), findsOneWidget);
    expect(find.text('No Face Registered'), findsOneWidget);
    expect(find.text('Register Face'), findsOneWidget);
    expect(find.text('Verify Face'), findsOneWidget);
  });

  test('CameraLightingTuner lowers EV under high glare', () {
    const glare = FaceLuminanceMetrics(
      frameLuma: 190.0,
      faceLuma: 215.0,
      highlightClipRatio: 0.18,
      shadowRatio: 0.0,
      hasFace: true,
    );
    final ev = CameraLightingTuner.computeNextExposureOffset(
      metrics: glare,
      currentEv: 0.0,
      minEv: -2.0,
      maxEv: 2.0,
      stepSize: 0.25,
    );
    expect(ev, lessThan(0.0));
  });
}
