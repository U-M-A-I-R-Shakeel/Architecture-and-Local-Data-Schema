import 'dart:async';

import 'package:flutter/material.dart';

import 'app_services.dart';
import 'features/queue/presentation/queue_dashboard_screen.dart';
import 'features/queue/presentation/widgets/dashboard_skeleton.dart';

void main() => runApp(const QueueApp());

class QueueApp extends StatefulWidget {
  const QueueApp({super.key});

  @override
  State<QueueApp> createState() => _QueueAppState();
}

class _QueueAppState extends State<QueueApp> {
  // Built once: working out a colour scheme is slow on low-end phones.
  static final _light = ThemeData(colorSchemeSeed: Colors.indigo);
  static final _dark = ThemeData(
    colorSchemeSeed: Colors.indigo,
    brightness: Brightness.dark,
  );

  AppServices? _services;
  Object? _error;

  @override
  void initState() {
    super.initState();
    _start();
  }

  Future<void> _start() async {
    try {
      final services = await AppServices.start();
      if (!mounted) return unawaited(services.dispose());
      setState(() => _services = services);
    } catch (e) {
      if (mounted) setState(() => _error = e);
    }
  }

  void _retry() {
    setState(() => _error = null);
    _start();
  }

  @override
  void dispose() {
    unawaited(_services?.dispose());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'Queue',
    debugShowCheckedModeBanner: false,
    theme: _light,
    darkTheme: _dark,
    home: switch (_services) {
      final s? => QueueDashboardScreen(
        controller: s.controller,
        sync: s.sync,
        monitor: s.monitor,
        demo: s.demo,
      ),
      null => Scaffold(
        appBar: AppBar(title: const Text('My Queue')),
        body: SafeArea(
          child: _error == null
              ? const DashboardSkeleton()
              : Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text('Could not start: $_error'),
                      const SizedBox(height: 12),
                      FilledButton(
                        onPressed: _retry,
                        child: const Text('Try again'),
                      ),
                    ],
                  ),
                ),
        ),
      ),
    },
  );
}
