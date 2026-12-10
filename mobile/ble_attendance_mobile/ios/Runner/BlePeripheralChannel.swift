import CoreBluetooth
import Flutter

final class BlePeripheralChannel: NSObject, CBPeripheralManagerDelegate {
  private static let payloadUUID = CBUUID(string: "1ecb90aa-5db8-45e8-b5fe-45e7819cdc42")
  private let channel: FlutterMethodChannel
  private var manager: CBPeripheralManager?
  private var service: CBMutableService?
  private var serviceIsPublished = false
  private var advertisingIsStarting = false
  private var payload: Data?
  private var pendingStarts: [FlutterResult] = []

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "ble_attendance/peripheral", binaryMessenger: messenger)
    super.init()
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self else {
        result(FlutterError(code: "BLE_UNAVAILABLE", message: "Bluetooth is unavailable.", details: nil))
        return
      }
      self.handle(call, result: result)
    }
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "startAdvertising":
      guard let arguments = call.arguments as? [String: Any],
            let uuidString = arguments["serviceUuid"] as? String,
            let uuid = UUID(uuidString: uuidString),
            let data = (arguments["payload"] as? FlutterStandardTypedData)?.data,
            (1...512).contains(data.count) else {
        result(FlutterError(code: "INVALID_BEACON", message: "Invalid attendance beacon.", details: nil))
        return
      }
      publish(uuid: CBUUID(nsuuid: uuid), data: data, result: result)
    case "stopAdvertising":
      stop()
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func publish(uuid: CBUUID, data: Data, result: @escaping FlutterResult) {
    if service?.uuid != uuid {
      stop()
      let newService = CBMutableService(type: uuid, primary: true)
      newService.characteristics = [CBMutableCharacteristic(
        type: Self.payloadUUID, properties: [.read], value: nil, permissions: [.readable]
      )]
      service = newService
    }
    payload = data
    if manager?.isAdvertising == true {
      result(nil)
      return
    }

    pendingStarts.append(result)
    if let manager {
      advance(manager)
    } else {
      manager = CBPeripheralManager(delegate: self, queue: nil)
    }
  }

  private func advance(_ peripheral: CBPeripheralManager) {
    guard let service, !pendingStarts.isEmpty else { return }
    switch peripheral.state {
    case .poweredOn:
      if serviceIsPublished && !advertisingIsStarting {
        advertisingIsStarting = true
        peripheral.startAdvertising([CBAdvertisementDataServiceUUIDsKey: [service.uuid]])
      } else if !serviceIsPublished && !advertisingIsStarting {
        advertisingIsStarting = true
        peripheral.add(service)
      }
    case .unknown, .resetting:
      break
    default:
      fail(message: "Bluetooth is unavailable (state \(peripheral.state.rawValue)).")
    }
  }

  private func finishStarts(_ response: Any?) {
    let results = pendingStarts
    pendingStarts.removeAll()
    for result in results {
      result(response)
    }
  }

  private func fail(message: String) {
    stop(response: FlutterError(code: "BLE_ADVERTISING_FAILED", message: message, details: nil))
  }

  private func stop(response: FlutterError? = nil) {
    manager?.delegate = nil
    manager?.stopAdvertising()
    manager?.removeAllServices()
    manager = nil
    service = nil
    serviceIsPublished = false
    advertisingIsStarting = false
    payload = nil
    finishStarts(response ?? FlutterError(code: "BLE_CANCELLED", message: "Advertising stopped.", details: nil))
  }

  func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
    guard peripheral === manager else { return }
    if peripheral.state != .poweredOn && pendingStarts.isEmpty {
      stop()
      return
    }
    advance(peripheral)
  }

  func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: Error?) {
    guard peripheral === manager, service.uuid == self.service?.uuid else { return }
    advertisingIsStarting = false
    if let error {
      fail(message: error.localizedDescription)
      return
    }
    serviceIsPublished = true
    advance(peripheral)
  }

  func peripheralManagerDidStartAdvertising(_ peripheral: CBPeripheralManager, error: Error?) {
    guard peripheral === manager else { return }
    advertisingIsStarting = false
    if let error {
      fail(message: error.localizedDescription)
    } else {
      finishStarts(nil)
    }
  }

  func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveRead request: CBATTRequest) {
    guard request.characteristic.uuid == Self.payloadUUID,
          request.characteristic.service?.uuid == service?.uuid,
          let payload else {
      peripheral.respond(to: request, withResult: .attributeNotFound)
      return
    }
    guard request.offset <= payload.count else {
      peripheral.respond(to: request, withResult: .invalidOffset)
      return
    }
    request.value = Data(payload.dropFirst(request.offset))
    peripheral.respond(to: request, withResult: .success)
  }
}
