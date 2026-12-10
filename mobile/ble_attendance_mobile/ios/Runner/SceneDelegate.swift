import Flutter
import UIKit

class SceneDelegate: FlutterSceneDelegate {
  private var blePeripheralChannel: BlePeripheralChannel?
  private var brightnessChannel: FlutterMethodChannel?
  private weak var adjustedScreen: UIScreen?
  private var originalBrightness: CGFloat?

  override func scene(
    _ scene: UIScene,
    willConnectTo session: UISceneSession,
    options connectionOptions: UIScene.ConnectionOptions
  ) {
    super.scene(scene, willConnectTo: session, options: connectionOptions)

    guard let controller = window?.rootViewController as? FlutterViewController else { return }
    blePeripheralChannel = BlePeripheralChannel(messenger: controller.binaryMessenger)

    let channel = FlutterMethodChannel(
      name: "ble_attendance_mobile/screen_brightness", binaryMessenger: controller.binaryMessenger
    )
    brightnessChannel = channel
    channel.setMethodCallHandler { [weak self] call, result in
      switch call.method {
      case "boostMax":
        self?.boostBrightness()
        result(nil)
      case "restore":
        self?.restoreBrightness()
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  override func sceneWillResignActive(_ scene: UIScene) {
    restoreBrightness()
    super.sceneWillResignActive(scene)
  }

  private func boostBrightness() {
    guard let screen = window?.windowScene?.screen else { return }
    if originalBrightness == nil {
      adjustedScreen = screen
      originalBrightness = screen.brightness
    }
    screen.brightness = 1
  }

  private func restoreBrightness() {
    if let originalBrightness {
      adjustedScreen?.brightness = originalBrightness
    }
    originalBrightness = nil
    adjustedScreen = nil
  }
}
