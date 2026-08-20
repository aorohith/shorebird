import 'package:flutter/material.dart';
import 'package:snapshot_redirect_test/build_marker.dart';

/// Printed at startup so the marker is greppable in logcat even in release
/// builds, where the engine routes `print` to the Android log with tag
/// `flutter`.
const String kMarkerLogPrefix = 'OTA_SPIKE_MARKER=';

void main() {
  // ignore: avoid_print -- intentional: greppable in release logcat (tag `flutter`)
  print('$kMarkerLogPrefix$kBuildId');
  runApp(const SnapshotRedirectTestApp());
}

class SnapshotRedirectTestApp extends StatelessWidget {
  const SnapshotRedirectTestApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'OTA Snapshot Redirect Spike',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: Colors.indigo),
        useMaterial3: true,
      ),
      home: const _MarkerPage(),
    );
  }
}

class _MarkerPage extends StatelessWidget {
  const _MarkerPage();

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: <Widget>[
            const Text('Dart snapshot build marker'),
            const SizedBox(height: 16),
            Text(
              kBuildId,
              key: const Key('build_marker'),
              style: const TextStyle(
                fontSize: 72,
                fontWeight: FontWeight.bold,
                letterSpacing: 4,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
