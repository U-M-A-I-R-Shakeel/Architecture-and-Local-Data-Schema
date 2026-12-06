package com.umair.queue_system

import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMethodCodec

class MainActivity : FlutterActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val messenger = flutterEngine.dartExecutor.binaryMessenger
        // Off the UI thread: the Keystore can be slow on low-end phones.
        val queue = messenger.makeBackgroundTaskQueue()
        MethodChannel(messenger, "queue_system/device_key", StandardMethodCodec.INSTANCE, queue)
            .setMethodCallHandler { call, result ->
                if (call.method != "get") return@setMethodCallHandler result.notImplemented()
                try {
                    result.success(DeviceKey.get(applicationContext))
                } catch (e: Exception) {
                    result.error("device_key", e.message, null)
                }
            }
    }
}
