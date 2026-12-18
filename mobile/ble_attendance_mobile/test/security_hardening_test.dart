import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:ble_attendance_mobile/app_updater.dart';
import 'package:ble_attendance_mobile/main.dart';
import 'package:ble_attendance_mobile/offline_attendance_exporter.dart';
import 'package:flutter_reactive_ble/flutter_reactive_ble.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';

class _DirectHttpOverrides extends HttpOverrides {}

DiscoveredDevice _rawStudentDevice(List<int> payloadBytes) {
  final mfrId = [kManufacturerId & 0xFF, (kManufacturerId >> 8) & 0xFF];
  return DiscoveredDevice(
    id: 'AA:BB:CC:DD:EE:10',
    name: '',
    serviceData: const {},
    serviceUuids: [Uuid.parse(kStudentServiceUuid)],
    manufacturerData: Uint8List.fromList([...mfrId, ...payloadBytes]),
    rssi: -60,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
  });

  group('Updater download security', () {
    test('sanitizeApkFilename rejects path traversal and accepts safe filenames',
        () {
      expect(
        sanitizeApkFilename('ble_attendance-arm64-v4.1.0-15-abcdef1.apk'),
        'ble_attendance-arm64-v4.1.0-15-abcdef1.apk',
      );
      expect(
        () => sanitizeApkFilename('../evil.apk'),
        throwsArgumentError,
      );
      expect(
        () => sanitizeApkFilename(r'sub\dir\evil.apk'),
        throwsArgumentError,
      );
      expect(
        () => sanitizeApkFilename('nested/evil.apk'),
        throwsArgumentError,
      );
      expect(
        () => sanitizeApkFilename('not_an_apk.txt'),
        throwsArgumentError,
      );
    });

    test('isTrustedDownloadUri allows GitHub HTTPS and blocks untrusted hosts or HTTP',
        () {
      expect(
        isTrustedDownloadUri(
          Uri.parse(
            'https://github.com/Smart-Attendance-Project/BLE_Attendance/releases/download/v4.1.0/app.apk',
          ),
          allowLoopback: false,
        ),
        isTrue,
      );
      expect(
        isTrustedDownloadUri(
          Uri.parse('https://objects.githubusercontent.com/github-production-release-asset/app.apk'),
          allowLoopback: false,
        ),
        isTrue,
      );
      expect(
        isTrustedDownloadUri(
          Uri.parse('http://github.com/Smart-Attendance-Project/app.apk'),
          allowLoopback: false,
        ),
        isFalse,
      );
      expect(
        isTrustedDownloadUri(
          Uri.parse('https://evil.example.com/app.apk'),
          allowLoopback: false,
        ),
        isFalse,
      );
      expect(
        isTrustedDownloadUri(
          Uri.parse('https://user:pass@github.com/app.apk'),
          allowLoopback: false,
        ),
        isFalse,
      );
      expect(
        isTrustedDownloadUri(
          Uri.parse('http://127.0.0.1:8080/app.apk'),
          allowLoopback: false,
        ),
        isFalse,
      );
    });

    test('transferApkWithResume blocks redirects to untrusted external hosts',
        () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final tempDir = await Directory.systemTemp.createTemp('sec_updater_');
      try {
        server.listen((req) async {
          req.response.statusCode = HttpStatus.movedTemporarily;
          req.response.headers.set(
            HttpHeaders.locationHeader,
            'https://evil.example.com/malicious.apk',
          );
          await req.response.close();
        });

        await HttpOverrides.runWithHttpOverrides(() async {
          final partial = File('${tempDir.path}/update.apk.part');
          await expectLater(
            () => transferApkWithResume(
              Uri.parse('http://127.0.0.1:${server.port}/app.apk'),
              partial,
              isCancelled: () => false,
              allowLoopback: true,
            ),
            throwsA(
              isA<Exception>().having(
                (e) => e.toString(),
                'message',
                contains('Untrusted update download URL'),
              ),
            ),
          );
        }, _DirectHttpOverrides());
      } finally {
        await server.close(force: true);
        if (tempDir.existsSync()) {
          await tempDir.delete(recursive: true);
        }
      }
    });
  });

  group('ApiClient & URL hardening', () {
    test('normalizeBaseUrl rejects embedded credentials and whitespace', () {
      expect(
        () => normalizeBaseUrl('https://user:pass@api.college.edu', isRelease: true),
        throwsA(isA<Exception>()),
      );
      expect(
        () => normalizeBaseUrl('https://api.college.edu /v1', isRelease: true),
        throwsA(isA<Exception>()),
      );
      expect(
        normalizeBaseUrl('https://api.college.edu', isRelease: true),
        'https://api.college.edu',
      );
    });

    test('clearSession wipes tokens, division metadata, and cached face profile',
        () async {
      FlutterSecureStorage.setMockInitialValues({
        'token': 'jwt-secret',
        'role': 'student',
        'identifier': '25CE001',
        'student_division_ids': '1,2',
        'student_enrollments': '[{"id":1}]',
        'face_embedding': '[[0.1,0.2]]',
        'face_registered': 'true',
      });

      final client = ApiClient();
      await client.clearSession();

      const storage = FlutterSecureStorage();
      expect(await storage.read(key: 'token'), isNull);
      expect(await storage.read(key: 'role'), isNull);
      expect(await storage.read(key: 'identifier'), isNull);
      expect(await storage.read(key: 'student_division_ids'), isNull);
      expect(await storage.read(key: 'student_enrollments'), isNull);
      expect(await storage.read(key: 'face_embedding'), isNull);
      expect(await storage.read(key: 'face_registered'), isNull);
    });

    test('setBaseUrl clears stale credentials when changing server origin',
        () async {
      FlutterSecureStorage.setMockInitialValues({
        'token': 'stale-token-from-old-server',
        'role': 'teacher',
        'identifier': 'T001',
        'face_embedding': '[[0.5,0.6]]',
        'face_registered': 'true',
      });

      final client = ApiClient();
      await client.setBaseUrl('https://new-server.example.edu');

      expect(await client.readToken(), isNull);
      expect(await client.readRole(), isNull);
      expect(client.baseUrl, 'https://new-server.example.edu');
    });

    test('authenticated API methods fail closed when no token is present',
        () async {
      final client = ApiClient();
      for (final call in [
        () => client.getActiveSession(),
        () => client.getTodaySlots(),
        () => client.getDivisionStudents(1),
        () => client.downloadAttendanceExcel('sess-1'),
      ]) {
        await expectLater(
          call,
          throwsA(
            isA<Exception>().having(
              (e) => e.toString(),
              'message',
              contains('Authentication required'),
            ),
          ),
        );
      }
    });

    test('401 Unauthorized clears cached token and face profile', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      try {
        server.listen((req) async {
          req.response.statusCode = HttpStatus.unauthorized;
          await req.response.close();
        });

        await HttpOverrides.runWithHttpOverrides(() async {
          var unauthorizedTriggered = false;
          final client = ApiClient(
            onUnauthorized: () => unauthorizedTriggered = true,
          );
          await client.setBaseUrl('http://127.0.0.1:${server.port}');
          await client.saveToken('expired-or-revoked-jwt');
          const storage = FlutterSecureStorage();
          await storage.write(key: 'face_embedding', value: '[[0.1,0.2]]');
          await storage.write(key: 'face_registered', value: 'true');

          await expectLater(
            () => client.getActiveSession(),
            throwsA(anything),
          );

          expect(unauthorizedTriggered, isTrue);
          expect(await client.readToken(), isNull);
          expect(await storage.read(key: 'face_embedding'), isNull);
          expect(await storage.read(key: 'face_registered'), isNull);
        }, _DirectHttpOverrides());
      } finally {
        await server.close(force: true);
      }
    });
  });

  group('XML export & BLE payload hardening', () {
    test('OfflineAttendanceExporter escapes XML metacharacters in all fields',
        () {
      final xml = OfflineAttendanceExporter.generateXml({
        'sessionId': 's1<injected/>&"',
        'subject': 'CS101 & <script>',
        'assignmentId': '7</assignmentId><hack/>',
        'savedAt': '2026-12-18T10:00:00<tag/>',
        'decisions': [
          {
            'student_id': '25CE<01>',
            'student_name': 'Alice & "Bob"',
            'is_present': true,
            'hits': '5</hits><evil/>',
            'total': '10&<>',
            'verified': true,
          },
        ],
      });

      expect(xml, isNot(contains('<injected/>')));
      expect(xml, isNot(contains('<hack/>')));
      expect(xml, isNot(contains('<evil/>')));
      expect(xml, isNot(contains('<script>')));
      expect(xml, isNot(contains('<tag/>')));
      expect(xml, contains('&lt;injected/&gt;&amp;&quot;'));
      expect(xml, contains('&lt;script&gt;'));
      expect(xml, contains('&lt;/hits&gt;&lt;evil/&gt;'));
    });

    test('BLE payload decoders reject invalid UTF-8 and malformed packets safely',
        () {
      expect(
        extractStudentBeaconPayload(_rawStudentDevice([0xFF, 0xFE, 0xFD])),
        isNull,
      );
      expect(
        extractStudentBeaconPayload(_rawStudentDevice(utf8.encode('malformed'))),
        isNull,
      );
      expect(
        decodeTeacherBeaconPayload(_rawStudentDevice([0xFF, 0xFE, 0xFD])),
        isNull,
      );
    });
  });
}
