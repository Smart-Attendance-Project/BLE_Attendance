import 'dart:async';
import 'dart:convert';

import 'package:ble_attendance_mobile/attendance_ble_transport.dart';
import 'package:ble_attendance_mobile/main.dart';
import 'package:flutter/services.dart';
import 'package:flutter_reactive_ble/flutter_reactive_ble.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakeReactiveBle implements FlutterReactiveBle {
  final List<List<Uuid>> scanServiceFilters = [];
  final Map<String, List<int>> payloadsByDevice = {};
  final Set<String> failNextReadFor = {};
  final List<String> connectedDevices = [];
  int scanStartCount = 0;
  bool isScanning = false;
  bool overlappingScanDetected = false;
  int activeConnectionStreams = 0;

  late StreamController<DiscoveredDevice> _currentScanController;

  void emitScan(DiscoveredDevice device) {
    if (!_currentScanController.isClosed) {
      _currentScanController.add(device);
    }
  }

  @override
  Stream<DiscoveredDevice> scanForDevices({
    required List<Uuid> withServices,
    ScanMode scanMode = ScanMode.balanced,
    bool requireLocationServicesEnabled = true,
  }) {
    if (isScanning) {
      overlappingScanDetected = true;
    }
    isScanning = true;
    scanStartCount++;
    scanServiceFilters.add(withServices);
    _currentScanController = StreamController<DiscoveredDevice>();
    _currentScanController.onCancel = () {
      isScanning = false;
    };
    return _currentScanController.stream;
  }

  @override
  Stream<ConnectionStateUpdate> connectToDevice({
    required String id,
    Map<Uuid, List<Uuid>>? servicesWithCharacteristicsToDiscover,
    Duration? connectionTimeout,
  }) {
    late StreamController<ConnectionStateUpdate> controller;
    controller = StreamController<ConnectionStateUpdate>(
      onListen: () {
        activeConnectionStreams++;
        connectedDevices.add(id);
        controller.add(
          ConnectionStateUpdate(
            deviceId: id,
            connectionState: DeviceConnectionState.connecting,
            failure: null,
          ),
        );
        scheduleMicrotask(() {
          if (!controller.isClosed) {
            controller.add(
              ConnectionStateUpdate(
                deviceId: id,
                connectionState: DeviceConnectionState.connected,
                failure: null,
              ),
            );
          }
        });
      },
      onCancel: () {
        activeConnectionStreams--;
      },
    );
    return controller.stream;
  }

  @override
  Future<List<int>> readCharacteristic(
    QualifiedCharacteristic characteristic,
  ) async {
    if (failNextReadFor.remove(characteristic.deviceId)) {
      throw Exception('Transient GATT read error');
    }
    return payloadsByDevice[characteristic.deviceId] ?? const [];
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Stage 2 AttendanceBlePeripheral channel routing', () {
    test(
      'iOS peripheral forwards teacher and student GATT service UUIDs and payload bytes',
      () async {
        const channel = MethodChannel('ble_attendance/peripheral');
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        final calls = <MethodCall>[];
        messenger.setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          return null;
        });
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

        final peripheral = AttendanceBlePeripheral(isIOSOverride: true);
        final teacherPayload = encodeTeacherBeaconPayload(
          divisionId: 4,
          batchId: 1,
          sessionTag: 'a7',
          seq: 3,
          finalizationOpen: true,
          chunkIndex: 0,
          totalChunks: 1,
          subjectChunk: 'OS',
        );
        final studentPayload = encodeStudentBeaconPayload(
          studentId: '25CE001',
          hits: 4,
          divisionId: 4,
          batchId: 1,
          sessionTag: 'a7',
          biometricVerified: true,
        );

        await peripheral.start(
          role: AttendanceBeaconRole.teacher,
          legacyServiceUuid: kTeacherServiceUuid,
          manufacturerId: kManufacturerId,
          payload: teacherPayload,
          settings: kMaxRangeAdvertiseSettings,
        );
        await peripheral.start(
          role: AttendanceBeaconRole.student,
          legacyServiceUuid: kStudentServiceUuid,
          manufacturerId: kManufacturerId,
          payload: studentPayload,
          settings: kMaxRangeAdvertiseSettings,
        );
        await peripheral.stop();

        expect(calls.map((c) => c.method), [
          'startAdvertising',
          'startAdvertising',
          'stopAdvertising',
        ]);
        expect(calls[0].arguments, {
          'serviceUuid': AttendanceBeaconRole.teacher.gattServiceId,
          'payload': Uint8List.fromList(teacherPayload),
        });
        expect(calls[1].arguments, {
          'serviceUuid': AttendanceBeaconRole.student.gattServiceId,
          'payload': Uint8List.fromList(studentPayload),
        });
      },
    );

    test(
      'Android peripheral keeps legacy manufacturerData advertising path',
      () async {
        const channel = MethodChannel(
          'dev.steenbakker.flutter_ble_peripheral/ble_state',
        );
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        final calls = <MethodCall>[];
        messenger.setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          return 0;
        });
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

        final peripheral = AttendanceBlePeripheral(isIOSOverride: false);
        final payload = encodeStudentBeaconPayload(
          studentId: '25CE007',
          hits: 2,
          divisionId: 1,
          sessionTag: 'z1',
        );

        await peripheral.start(
          role: AttendanceBeaconRole.student,
          legacyServiceUuid: kStudentServiceUuid,
          manufacturerId: kManufacturerId,
          payload: payload,
          settings: kMaxRangeAdvertiseSettings,
        );
        await peripheral.stop();

        expect(calls.map((c) => c.method), ['stop', 'start', 'stop']);
      },
    );
  });

  group('Stage 2 Cross-platform SIG UUID & GATT beacon scanning', () {
    test(
      'decodes Android teacher and student beacons represented with 2-byte SIG UUIDs on iOS',
      () {
        final sigTeacherUuid = Uuid([0x18, 0x0D]);
        final sigStudentUuid = Uuid([0x18, 0x1C]);

        final teacherPayload = encodeTeacherBeaconPayload(
          divisionId: 5,
          batchId: null,
          sessionTag: 'k2',
          seq: 9,
          finalizationOpen: true,
          chunkIndex: 0,
          totalChunks: 1,
          subjectChunk: 'DBMS',
        );
        final teacherDevice = DiscoveredDevice(
          id: 'android-teacher-1',
          name: '',
          serviceData: const {},
          serviceUuids: [sigTeacherUuid],
          manufacturerData: Uint8List.fromList([
            kManufacturerId & 0xff,
            kManufacturerId >> 8,
            ...teacherPayload,
          ]),
          rssi: -61,
        );

        final decodedTeacher = decodeTeacherBeaconPayload(teacherDevice);
        expect(decodedTeacher, isNotNull);
        expect(decodedTeacher!['divisionId'], 5);
        expect(decodedTeacher['finalizationOpen'], isTrue);
        expect(decodedTeacher['subjectChunk'], 'DBMS');
        expect(extractStudentBeaconPayload(teacherDevice), isNull);

        final studentPayload = encodeStudentBeaconPayload(
          studentId: '25CE042',
          hits: 7,
          divisionId: 5,
          sessionTag: 'k2',
          biometricVerified: true,
        );
        final studentDevice = DiscoveredDevice(
          id: 'android-student-1',
          name: '',
          serviceData: const {},
          serviceUuids: [sigStudentUuid],
          manufacturerData: Uint8List.fromList([
            kManufacturerId & 0xff,
            kManufacturerId >> 8,
            ...studentPayload,
          ]),
          rssi: -59,
        );

        final decodedStudent = extractStudentBeaconPayload(studentDevice);
        expect(decodedStudent, isNotNull);
        expect(decodedStudent!['student_id'], '25CE042');
        expect(decodedStudent['hits'], 7);
        expect(decodedStudent['verified'], isTrue);
      },
    );

    test(
      'reads iOS GATT teacher & student beacons and adapts them into standard payloads',
      () async {
        final ble = _FakeReactiveBle();
        final teacherGattUuid = Uuid.parse(
          AttendanceBeaconRole.teacher.gattServiceId,
        );
        ble.payloadsByDevice['ios-teacher-uuid'] = encodeTeacherBeaconPayload(
          divisionId: 3,
          batchId: 2,
          sessionTag: 'm8',
          seq: 12,
          finalizationOpen: true,
          chunkIndex: 0,
          totalChunks: 1,
          subjectChunk: 'Networks',
        );

        final results = <DiscoveredDevice>[];
        final sub = scanAttendanceBeacons(
          ble: ble,
          role: AttendanceBeaconRole.teacher,
          legacyServiceUuid: kTeacherServiceUuid,
          manufacturerId: kManufacturerId,
        ).listen(results.add);

        // Non-connectable GATT advertisement must be ignored.
        ble.emitScan(
          DiscoveredDevice(
            id: 'ios-nonconnectable',
            name: '',
            serviceData: const {},
            serviceUuids: [teacherGattUuid],
            manufacturerData: Uint8List(0),
            rssi: -50,
            connectable: Connectable.unavailable,
          ),
        );

        // Android legacy beacon passes directly through alongside iOS GATT peers.
        ble.emitScan(
          DiscoveredDevice(
            id: 'android-teacher-legacy',
            name: '',
            serviceData: const {},
            serviceUuids: [
              Uuid([0x18, 0x0D]),
            ],
            manufacturerData: Uint8List.fromList([
              kManufacturerId & 0xff,
              kManufacturerId >> 8,
              ...utf8.encode('3|3:2|m8cA|01Math'),
            ]),
            rssi: -64,
          ),
        );

        // iOS GATT beacon (Connectable.available or Connectable.unknown) triggers read.
        ble.emitScan(
          DiscoveredDevice(
            id: 'ios-teacher-uuid',
            name: 'iPhone',
            serviceData: const {},
            serviceUuids: [teacherGattUuid],
            manufacturerData: Uint8List(0),
            rssi: -55,
            connectable: Connectable.available,
          ),
        );

        await Future<void>.delayed(const Duration(milliseconds: 80));

        expect(ble.scanServiceFilters.single, [
          Uuid.parse(kTeacherServiceUuid),
          teacherGattUuid,
        ]);
        expect(results.length, 2);
        expect(ble.connectedDevices, ['ios-teacher-uuid']);

        final legacyDecoded = decodeTeacherBeaconPayload(results[0]);
        expect(legacyDecoded!['subjectChunk'], 'Math');

        final gattDecoded = decodeTeacherBeaconPayload(results[1]);
        expect(gattDecoded, isNotNull);
        expect(gattDecoded!['divisionId'], 3);
        expect(gattDecoded['batchId'], 2);
        expect(gattDecoded['sessionTag'], 'm8');
        expect(gattDecoded['seq'], 12);
        expect(gattDecoded['finalizationOpen'], isTrue);
        expect(gattDecoded['subjectChunk'], 'Networks');

        await sub.cancel();
        expect(ble.activeConnectionStreams, 0);
      },
    );

    test(
      'recovers from transient GATT read errors and reads updated student verification',
      () async {
        final ble = _FakeReactiveBle();
        final studentGattUuid = Uuid.parse(
          AttendanceBeaconRole.student.gattServiceId,
        );
        ble.failNextReadFor.add('ios-student-1');
        ble.payloadsByDevice['ios-student-1'] = encodeStudentBeaconPayload(
          studentId: '25CE099',
          hits: 11,
          divisionId: 8,
          sessionTag: 'p4',
          biometricVerified: true,
        );

        final results = <DiscoveredDevice>[];
        final sub = scanAttendanceBeacons(
          ble: ble,
          role: AttendanceBeaconRole.student,
          legacyServiceUuid: kStudentServiceUuid,
          manufacturerId: kManufacturerId,
        ).listen(results.add);

        ble.emitScan(
          DiscoveredDevice(
            id: 'ios-student-1',
            name: '',
            serviceData: const {},
            serviceUuids: [studentGattUuid],
            manufacturerData: Uint8List(0),
            rssi: -58,
            connectable: Connectable.unknown,
          ),
        );

        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(results, isEmpty);

        // Wait past the 1s peer retry cooldown + 500ms poll tick.
        await Future<void>.delayed(const Duration(milliseconds: 1600));
        expect(results.length, 1);

        final parsed = extractStudentBeaconPayload(results.single);
        expect(parsed, isNotNull);
        expect(parsed!['student_id'], '25CE099');
        expect(parsed['hits'], 11);
        expect(parsed['verified'], isTrue);

        await sub.cancel();
      },
    );

    test(
      'scanRestartInterval awaits prior scan cancellation with no overlapping scans',
      () async {
        final ble = _FakeReactiveBle();
        final sub = scanAttendanceBeacons(
          ble: ble,
          role: AttendanceBeaconRole.student,
          legacyServiceUuid: kStudentServiceUuid,
          manufacturerId: kManufacturerId,
          scanRestartInterval: const Duration(milliseconds: 40),
        ).listen((_) {});

        await Future<void>.delayed(const Duration(milliseconds: 150));
        await sub.cancel();

        expect(ble.scanStartCount, greaterThanOrEqualTo(3));
        expect(ble.overlappingScanDetected, isFalse);
        expect(ble.isScanning, isFalse);
      },
    );
  });
}
