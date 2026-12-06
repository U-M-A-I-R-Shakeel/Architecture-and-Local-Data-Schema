import Flutter
import Security
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    GeneratedPluginRegistrant.register(with: self)
    if let registrar = registrar(forPlugin: "DeviceKey") {
      FlutterMethodChannel(name: "queue_system/device_key", binaryMessenger: registrar.messenger())
        .setMethodCallHandler { call, result in
          guard call.method == "get" else { return result(FlutterMethodNotImplemented) }
          do {
            result(FlutterStandardTypedData(bytes: try DeviceKey.get()))
          } catch {
            result(FlutterError(code: "device_key", message: "\(error)", details: nil))
          }
        }
    }
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }
}

/// A random 32-byte secret kept in the Keychain. It is never backed up or moved to another phone.
enum DeviceKey {
  struct KeychainError: Error { let status: OSStatus }

  private static let item: [String: Any] = [
    kSecClass as String: kSecClassGenericPassword,
    kSecAttrService as String: "queue_system",
    kSecAttrAccount as String: "device_key",
  ]

  static func get() throws -> Data {
    var query = item
    query[kSecReturnData as String] = true
    var found: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &found)
    if status == errSecSuccess, let key = found as? Data, key.count == 32 { return key }
    guard status == errSecItemNotFound else { throw KeychainError(status: status) }

    var key = Data(count: 32)
    let random = key.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }
    guard random == errSecSuccess else { throw KeychainError(status: random) }
    var new = item
    new[kSecValueData as String] = key
    new[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    let added = SecItemAdd(new as CFDictionary, nil)
    guard added == errSecSuccess else { throw KeychainError(status: added) }
    return key
  }
}
