import 'package:flutter/services.dart';

/// This phone's own 32-byte secret, created on first use.
///
/// It never leaves the phone: Android wraps it with a hardware-backed
/// Keystore key, iOS keeps it in the Keychain. Copying the app's files to
/// another device therefore doesn't give access to it.
abstract final class DeviceKey {
  static const _channel = MethodChannel('queue_system/device_key');

  static Future<Uint8List> load() async =>
      (await _channel.invokeMethod<Uint8List>('get'))!;
}
