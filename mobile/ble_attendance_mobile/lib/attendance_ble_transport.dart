import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart';
import 'package:flutter_ble_peripheral/flutter_ble_peripheral.dart';
import 'package:flutter_reactive_ble/flutter_reactive_ble.dart';

bool containsExpandedUuid(List<Uuid> uuids, Uuid target) {
  final expected = target.expanded;
  return uuids.any((uuid) => uuid.expanded == expected);
}

enum AttendanceBeaconRole {
  teacher('a76b0031-bcc3-4b0c-8a75-475cf5cd874e'),
  student('1f1c03a9-03df-4899-bee8-b5b18f75916f');

  const AttendanceBeaconRole(this.gattServiceId);

  final String gattServiceId;
}

final _payloadCharacteristic = Uuid.parse(
  '1ecb90aa-5db8-45e8-b5fe-45e7819cdc42',
);

class AttendanceBlePeripheral {
  AttendanceBlePeripheral({
    @visibleForTesting bool? isIOSOverride,
    @visibleForTesting FlutterBlePeripheral? androidPeripheral,
  }) : _isIOSOverride = isIOSOverride,
       _androidPeripheral = androidPeripheral ?? FlutterBlePeripheral();

  static const _iosChannel = MethodChannel('ble_attendance/peripheral');

  final bool? _isIOSOverride;
  final FlutterBlePeripheral _androidPeripheral;

  bool get _useIosChannel => _isIOSOverride ?? Platform.isIOS;

  Future<void> start({
    required AttendanceBeaconRole role,
    required String legacyServiceUuid,
    required int manufacturerId,
    required List<int> payload,
    required AdvertiseSettings settings,
  }) async {
    final bytes = Uint8List.fromList(payload);
    if (_useIosChannel) {
      await _iosChannel.invokeMethod<void>('startAdvertising', {
        'serviceUuid': role.gattServiceId,
        'payload': bytes,
      });
      return;
    }

    final data = AdvertiseData(
      serviceUuid: legacyServiceUuid,
      includeDeviceName: false,
      manufacturerId: manufacturerId,
      manufacturerData: bytes,
    );
    await _androidPeripheral.stop();
    await _androidPeripheral.start(
      advertiseData: data,
      advertiseSettings: settings,
    );
  }

  Future<void> stop() async {
    if (_useIosChannel) {
      await _iosChannel.invokeMethod<void>('stopAdvertising');
    } else {
      await _androidPeripheral.stop();
    }
  }
}

/// Keeps Android manufacturer beacons on the original scan path and reads
/// the same attendance message from the advertised iOS GATT service.
Stream<DiscoveredDevice> scanAttendanceBeacons({
  required FlutterReactiveBle ble,
  required AttendanceBeaconRole role,
  required String legacyServiceUuid,
  required int manufacturerId,
  Duration? scanRestartInterval,
}) {
  final legacyService = Uuid.parse(legacyServiceUuid);
  final gattService = Uuid.parse(role.gattServiceId);
  final effectiveRestart =
      scanRestartInterval ??
      (Platform.isAndroid ? const Duration(seconds: 7) : null);
  final peers = <String, _GattPeer>{};
  final connections = <String, StreamIterator<ConnectionStateUpdate>>{};
  StreamSubscription<DiscoveredDevice>? scan;
  Timer? poll;
  Timer? restartTimer;
  var stopped = false;
  var restartingScan = false;
  var startScanQueued = false;
  late final StreamController<DiscoveredDevice> output;

  Future<void> readPeer(_GattPeer peer) async {
    final id = peer.device.id;
    final characteristic = QualifiedCharacteristic(
      deviceId: id,
      serviceId: gattService,
      characteristicId: _payloadCharacteristic,
    );
    final connection = StreamIterator(
      ble.connectToDevice(
        id: id,
        connectionTimeout: const Duration(seconds: 3),
        servicesWithCharacteristicsToDiscover: {
          gattService: [_payloadCharacteristic],
        },
      ),
    );
    connections[id] = connection;

    try {
      while (await connection.moveNext()) {
        final state = connection.current.connectionState;
        if (state == DeviceConnectionState.disconnected) return;
        if (state != DeviceConnectionState.connected) continue;

        final payload = await ble
            .readCharacteristic(characteristic)
            .timeout(const Duration(seconds: 2));
        if (!stopped &&
            !output.isClosed &&
            payload.isNotEmpty &&
            payload.length <= 512) {
          // Adapt the transport envelope for the existing beacon decoders.
          output.add(
            peer.device.copyWith(
              serviceUuids: [legacyService],
              manufacturerData: Uint8List.fromList([
                manufacturerId & 0xff,
                manufacturerId >> 8,
                ...payload,
              ]),
            ),
          );
        }
        return;
      }
    } catch (_) {
      // The device may have gone out of range. The scanner can try again.
    } finally {
      peer.nextRead = DateTime.now().add(const Duration(seconds: 1));
      try {
        await connection.cancel();
      } catch (_) {
        // Ignore teardown errors during disconnect.
      } finally {
        if (identical(connections[id], connection)) {
          connections.remove(id);
        }
      }
    }
  }

  void pollPeers() {
    if (stopped) return;
    final now = DateTime.now();
    peers.removeWhere(
      (id, peer) =>
          !connections.containsKey(id) &&
          now.difference(peer.lastSeen) > const Duration(seconds: 10),
    );
    final ready =
        peers.values
            .where(
              (peer) =>
                  !connections.containsKey(peer.device.id) &&
                  !now.isBefore(peer.nextRead),
            )
            .toList()
          ..sort((left, right) => left.nextRead.compareTo(right.nextRead));
    for (final peer in ready) {
      if (connections.length >= 4) break;
      peer.nextRead = now.add(const Duration(seconds: 1));
      unawaited(readPeer(peer));
    }
  }

  Future<void> startRawScan() async {
    if (stopped) return;
    if (restartingScan) {
      startScanQueued = true;
      return;
    }
    restartingScan = true;
    try {
      do {
        startScanQueued = false;
        final previousScan = scan;
        scan = null;
        if (previousScan != null) {
          try {
            await previousScan.cancel();
          } catch (_) {
            // Ignore scan teardown errors when restarting.
          }
        }
        if (stopped) return;
        scan = ble
            .scanForDevices(
              withServices: [legacyService, gattService],
              scanMode: ScanMode.lowLatency,
              requireLocationServicesEnabled: false,
            )
            .listen(
              (device) {
                if (stopped) return;
                if (!containsExpandedUuid(device.serviceUuids, gattService)) {
                  output.add(device);
                  return;
                }
                if (device.connectable == Connectable.unavailable) return;
                final now = DateTime.now();
                final peer = peers.putIfAbsent(
                  device.id,
                  () => _GattPeer(device, now),
                );
                peer.device = device;
                peer.lastSeen = now;
                pollPeers();
              },
              onError: (Object error, StackTrace stackTrace) {
                if (!stopped && !output.isClosed) {
                  output.addError(error, stackTrace);
                }
              },
              onDone: () {
                if (!stopped && !restartingScan && !output.isClosed) {
                  output.close();
                }
              },
            );
      } while (startScanQueued && !stopped);
    } finally {
      restartingScan = false;
    }
  }

  Future<void> stop() async {
    stopped = true;
    poll?.cancel();
    restartTimer?.cancel();
    final activeScan = scan;
    scan = null;
    try {
      await activeScan?.cancel();
    } catch (_) {}
    await Future.wait(
      connections.values.toList().map((connection) async {
        try {
          await connection.cancel();
        } catch (_) {}
      }),
    );
    connections.clear();
    peers.clear();
  }

  output = StreamController<DiscoveredDevice>(
    onListen: () {
      unawaited(startRawScan());
      poll = Timer.periodic(
        const Duration(milliseconds: 500),
        (_) => pollPeers(),
      );
      if (effectiveRestart != null && effectiveRestart > Duration.zero) {
        restartTimer = Timer.periodic(
          effectiveRestart,
          (_) => unawaited(startRawScan()),
        );
      }
    },
    onCancel: stop,
  );
  return output.stream;
}

class _GattPeer {
  _GattPeer(this.device, this.lastSeen) : nextRead = lastSeen;

  DiscoveredDevice device;
  DateTime lastSeen;
  DateTime nextRead;
}
