// Smoke test for the OTA snapshot-redirect spike UI.
//
// The app is intentionally not the Flutter counter template: it shows the
// compile-time build marker that distinguishes base vs patch snapshots.

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:snapshot_redirect_test/build_marker.dart';
import 'package:snapshot_redirect_test/main.dart';

void main() {
  testWidgets('shows the compile-time build marker', (WidgetTester tester) async {
    await tester.pumpWidget(const SnapshotRedirectTestApp());

    expect(find.text('Dart snapshot build marker'), findsOneWidget);
    expect(find.byKey(const Key('build_marker')), findsOneWidget);
    expect(find.text(kBuildId), findsOneWidget);
  });
}
