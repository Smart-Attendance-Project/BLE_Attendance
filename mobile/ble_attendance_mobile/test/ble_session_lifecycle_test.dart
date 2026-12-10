import 'dart:convert';
import 'dart:typed_data';

import 'package:ble_attendance_mobile/main.dart';
import 'package:flutter_reactive_ble/flutter_reactive_ble.dart';
import 'package:flutter_test/flutter_test.dart';

DiscoveredDevice _teacherDeviceFromPayload(List<int> payloadBytes) {
  final mfrId = [kManufacturerId & 0xFF, (kManufacturerId >> 8) & 0xFF];
  return DiscoveredDevice(
    id: 'AA:BB:CC:DD:EE:01',
    name: '',
    serviceData: const {},
    serviceUuids: [Uuid.parse(kTeacherServiceUuid)],
    manufacturerData: Uint8List.fromList([...mfrId, ...payloadBytes]),
    rssi: -58,
  );
}

DiscoveredDevice _studentDeviceFromPayload(List<int> payloadBytes) {
  final mfrId = [kManufacturerId & 0xFF, (kManufacturerId >> 8) & 0xFF];
  return DiscoveredDevice(
    id: 'AA:BB:CC:DD:EE:02',
    name: '',
    serviceData: const {},
    serviceUuids: [Uuid.parse(kStudentServiceUuid)],
    manufacturerData: Uint8List.fromList([...mfrId, ...payloadBytes]),
    rssi: -62,
  );
}

void main() {
  group('Teacher compact 3| beacon chunking & lifecycle', () {
    test('chunks long subjects <= 20 bytes per packet and reassembles full name',
        () {
      const subjects = [
        'Data Structures and Algorithms',
        'Artificial Intelligence – Machine Learning',
        'Operating Systems & Linux Kernel Programming',
        'DBMS',
      ];

      for (final subject in subjects) {
        final chunks = buildSubjectChunksForBeacon(
          divisionId: 12,
          batchId: 2,
          sessionTag: 'k9',
          subject: subject,
        );
        expect(chunks, isNotEmpty);

        final reassembled = <int, String>{};
        int? totalChunks;

        for (var i = 0; i < chunks.length; i++) {
          final bytes = encodeTeacherBeaconPayload(
            divisionId: 12,
            batchId: 2,
            sessionTag: 'k9',
            seq: 2000 + i, // 3-char base36 seq stress test
            finalizationOpen: false,
            ended: false,
            chunkIndex: i,
            totalChunks: chunks.length,
            subjectChunk: chunks[i],
          );
          expect(
            bytes.length,
            lessThanOrEqualTo(20),
            reason:
                'Payload "${utf8.decode(bytes)}" exceeded 20 bytes for "$subject"',
          );

          final decoded = decodeTeacherBeaconPayload(
            _teacherDeviceFromPayload(bytes),
          );
          expect(decoded, isNotNull);
          expect(decoded!['divisionId'], 12);
          expect(decoded['batchId'], 2);
          expect(decoded['sessionTag'], 'k9');
          expect(decoded['seq'], 2000 + i);
          expect(decoded['ended'], isFalse);
          expect(decoded['finalizationOpen'], isFalse);

          totalChunks = decoded['totalChunks'] as int;
          reassembled[decoded['chunkIndex'] as int] =
              decoded['subjectChunk'] as String;
        }

        expect(totalChunks, chunks.length);
        final full = [for (var i = 0; i < totalChunks!; i++) reassembled[i]!]
            .join();
        expect(full, subject);
      }
    });

    test('encodes ended flag E for immediate student session reset', () {
      final bytes = encodeTeacherBeaconPayload(
        divisionId: 3,
        batchId: null,
        sessionTag: 'm4',
        seq: 14,
        ended: true,
      );
      expect(bytes.length, lessThanOrEqualTo(20));

      final decoded = decodeTeacherBeaconPayload(
        _teacherDeviceFromPayload(bytes),
      );
      expect(decoded, isNotNull);
      expect(decoded!['divisionId'], 3);
      expect(decoded['batchId'], isNull);
      expect(decoded['sessionTag'], 'm4');
      expect(decoded['seq'], 14);
      expect(decoded['ended'], isTrue);
      expect(decoded['finalizationOpen'], isFalse);
      expect(decoded['subjectChunk'], '');
    });

    test('encodes finalization flag F and distinguishes restarted sessions', () {
      final fBytes = encodeTeacherBeaconPayload(
        divisionId: 1,
        batchId: 0,
        sessionTag: 'a1',
        seq: 0,
        finalizationOpen: true,
        chunkIndex: 0,
        totalChunks: 1,
        subjectChunk: 'OS',
      );
      final fDecoded = decodeTeacherBeaconPayload(
        _teacherDeviceFromPayload(fBytes),
      );
      expect(fDecoded!['finalizationOpen'], isTrue);
      expect(fDecoded['ended'], isFalse);
      expect(fDecoded['sessionTag'], 'a1');
      expect(fDecoded['seq'], 0);

      final nextSessionBytes = encodeTeacherBeaconPayload(
        divisionId: 1,
        batchId: 0,
        sessionTag: 'b2',
        seq: 0,
        finalizationOpen: false,
        chunkIndex: 0,
        totalChunks: 1,
        subjectChunk: 'OS',
      );
      final nextDecoded = decodeTeacherBeaconPayload(
        _teacherDeviceFromPayload(nextSessionBytes),
      );
      expect(nextDecoded!['finalizationOpen'], isFalse);
      expect(nextDecoded['sessionTag'], 'b2');
      expect(nextDecoded['sessionTag'], isNot(fDecoded['sessionTag']));
    });

    test('preserves legacy T and T2 teacher payload compatibility', () {
      final t2 = decodeTeacherBeaconPayload(
        _teacherDeviceFromPayload(utf8.encode('T2|5|2|Networks|11|F')),
      );
      expect(t2, isNotNull);
      expect(t2!['divisionId'], 5);
      expect(t2['batchId'], 2);
      expect(t2['subject'], 'Networks');
      expect(t2['seq'], 11);
      expect(t2['finalizationOpen'], isTrue);
      expect(t2['ended'], isFalse);

      final t1 = decodeTeacherBeaconPayload(
        _teacherDeviceFromPayload(utf8.encode('T|5|Networks|11')),
      );
      expect(t1, isNotNull);
      expect(t1!['divisionId'], 5);
      expect(t1['batchId'], isNull);
      expect(t1['subject'], 'Networks');
      expect(t1['seq'], 11);
      expect(t1['finalizationOpen'], isFalse);
      expect(t1['ended'], isFalse);
    });
  });

  group('Student compact & legacy beacon encoding/decoding', () {
    test('never leaks verified flag outside an active session', () {
      final bytes = encodeStudentBeaconPayload(
        studentId: '25CE010',
        hits: 18,
        divisionId: null,
        sessionTag: 'k9',
        biometricVerified: true,
      );
      expect(bytes.length, lessThanOrEqualTo(20));

      final parsed = extractStudentBeaconPayload(
        _studentDeviceFromPayload(bytes),
      );
      expect(parsed, isNotNull);
      expect(parsed!['student_id'], '25CE010');
      expect(parsed['hits'], 0);
      expect(parsed['verified'], isFalse);
      expect(parsed['division_id'], isNull);
      expect(parsed['session_tag'], isNull);
    });

    test('binds student verification to session tag inside <= 20 bytes', () {
      final bytes = encodeStudentBeaconPayload(
        studentId: '25BCE10045',
        hits: 28,
        divisionId: 12,
        batchId: 2,
        sessionTag: 'k9',
        biometricVerified: true,
      );
      expect(bytes.length, lessThanOrEqualTo(20));

      final parsed = extractStudentBeaconPayload(
        _studentDeviceFromPayload(bytes),
      );
      expect(parsed, isNotNull);
      expect(parsed!['student_id'], '25BCE10045');
      expect(parsed['hits'], 28);
      expect(parsed['verified'], isTrue);
      expect(parsed['division_id'], 12);
      expect(parsed['batch_id'], 2);
      expect(parsed['session_tag'], 'k9');
    });

    test('decodes legacy student format and rejects teacher beacons', () {
      final legacyParsed = extractStudentBeaconPayload(
        _studentDeviceFromPayload(utf8.encode('25CE010|15|20|1:0|V')),
      );
      expect(legacyParsed, isNotNull);
      expect(legacyParsed!['student_id'], '25CE010');
      expect(legacyParsed['hits'], 15);
      expect(legacyParsed['total'], 20);
      expect(legacyParsed['verified'], isTrue);
      expect(legacyParsed['division_id'], 1);
      expect(legacyParsed['batch_id'], isNull);
      expect(legacyParsed['session_tag'], isNull);

      final compactTeacher = encodeTeacherBeaconPayload(
        divisionId: 1,
        sessionTag: 'a1',
        seq: 3,
        chunkIndex: 0,
        totalChunks: 1,
        subjectChunk: 'Math',
      );
      expect(
        extractStudentBeaconPayload(_studentDeviceFromPayload(compactTeacher)),
        isNull,
      );
      expect(
        extractStudentBeaconPayload(
          _studentDeviceFromPayload(utf8.encode('T2|1|0|Math|3')),
        ),
        isNull,
      );
    });
  });
}
