import 'dart:async';

// Ships with flutter_test.
// ignore: depend_on_referenced_packages
import 'package:leak_tracker_flutter_testing/leak_tracker_flutter_testing.dart';

/// Every widget test also fails if something that should have been disposed
/// (controllers, notifiers, listeners) wasn't, or is still held in memory.
Future<void> testExecutable(FutureOr<void> Function() testMain) async {
  LeakTesting.enable();
  LeakTesting.settings = LeakTesting.settings.withTrackedAll();
  await testMain();
}
