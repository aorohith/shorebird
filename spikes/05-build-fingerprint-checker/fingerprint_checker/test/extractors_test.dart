import 'dart:convert';
import 'dart:typed_data';

import 'package:fingerprint_checker/src/extractors/build_meta.dart';
import 'package:fingerprint_checker/src/extractors/platform_channels.dart';
import 'package:fingerprint_checker/src/extractors/plugin_registrant.dart';
import 'package:fingerprint_checker/src/hashing.dart';
import 'package:test/test.dart';

Uint8List _blobOf(List<String> strings) {
  final bytes = <int>[];
  for (final value in strings) {
    bytes.addAll(utf8.encode(value));
    bytes.add(0);
  }
  return Uint8List.fromList(bytes);
}

void main() {
  group('parseBuildMeta', () {
    test('reads the runbook snake_case schema', () {
      final meta = parseBuildMeta(
        jsonEncode({
          'flutter_version': '3.27.4',
          'dart_version': '3.6.2',
          'engine_revision': '82bd5b7209',
        }),
        'build_meta.json',
      );
      expect(meta!.dartVersion, '3.6.2');
      expect(meta.flutterVersion, '3.27.4');
      expect(meta.engineRevision, '82bd5b7209');
      expect(meta.source, 'build_meta.json');
    });

    test('reads the camelCase keys of `flutter --version --machine`', () {
      final meta = parseBuildMeta(
        jsonEncode({
          'frameworkVersion': '3.35.4',
          'dartSdkVersion': '3.9.2 (build 3.9.2)',
          'engineRevision': 'c298091351',
        }),
        'machine.json',
      );
      expect(meta!.dartVersion, '3.9.2');
      expect(meta.flutterVersion, '3.35.4');
      expect(meta.engineRevision, 'c298091351');
    });

    test('returns null for json without any known key', () {
      expect(parseBuildMeta(jsonEncode({'app_name': 'x'}), 'v.json'), isNull);
    });

    test('returns null for malformed json', () {
      expect(parseBuildMeta('not json', 'v.json'), isNull);
    });

    test('ignores blank values', () {
      final meta = parseBuildMeta(
        jsonEncode({'dart_version': '  ', 'flutter_version': '3.27.4'}),
        'build_meta.json',
      );
      expect(meta!.dartVersion, isNull);
      expect(meta.flutterVersion, '3.27.4');
    });
  });

  group('findChannelNames', () {
    test('finds framework channels', () {
      expect(
        findChannelNames(['flutter/platform', 'flutter/textinput']),
        {'flutter/platform', 'flutter/textinput'},
      );
    });

    test('finds plugin and pigeon channels', () {
      expect(
        findChannelNames([
          'plugins.flutter.io/url_launcher',
          'dev.flutter.pigeon.MyApi.doThing',
        ]),
        {'plugins.flutter.io/url_launcher', 'dev.flutter.pigeon.MyApi.doThing'},
      );
    });

    test('ignores framework asset paths that merely contain "flutter/"', () {
      expect(
        findChannelNames(['packages/flutter/lib/src/widgets/framework.dart']),
        isEmpty,
      );
    });

    test('stops at the first path segment', () {
      expect(findChannelNames(['flutter/platform/extra']), {
        'flutter/platform',
      });
    });

    test('finds channels embedded in a longer run of text', () {
      expect(
        findChannelNames(['\u0001x flutter/lifecycle\u0002y']),
        {'flutter/lifecycle'},
      );
    });

    test('accepts caller-supplied patterns', () {
      expect(
        findChannelNames(
          ['com.example/custom'],
          patterns: [r'com\.example/[a-z_]+'],
        ),
        {'com.example/custom'},
      );
    });

    test('scans binary blobs', () {
      final channels = findChannelNamesInBinary(
        _blobOf(['flutter/platform', 'packages/flutter/lib/x.dart']),
      );
      expect(channels, {'flutter/platform'});
    });

    test('hash is unchanged by unrelated snapshot bytes', () {
      final before = findChannelNamesInBinary(
        _blobOf(['flutter/platform', 'some old dart string']),
      );
      final after = findChannelNamesInBinary(
        _blobOf(['flutter/platform', 'a totally different dart string']),
      );
      expect(hashStringSet(after), hashStringSet(before));
    });

    test('hash changes when a plugin channel appears', () {
      final before = findChannelNamesInBinary(_blobOf(['flutter/platform']));
      final after = findChannelNamesInBinary(
        _blobOf(['flutter/platform', 'plugins.flutter.io/url_launcher']),
      );
      expect(hashStringSet(after), isNot(hashStringSet(before)));
    });
  });

  group('findPluginDescriptors', () {
    test('finds plugin class descriptors', () {
      expect(
        findPluginDescriptors([
          'Lio/flutter/plugins/urllauncher/UrlLauncherPlugin;',
        ]),
        {'Lio/flutter/plugins/urllauncher/UrlLauncherPlugin;'},
      );
    });

    test('finds the generated registrant descriptor', () {
      expect(
        findPluginDescriptors(['Lio/flutter/plugins/GeneratedPluginRegistrant;']),
        {'Lio/flutter/plugins/GeneratedPluginRegistrant;'},
      );
    });

    test('finds descriptors concatenated in one dex string run', () {
      expect(
        findPluginDescriptors([
          '0Lio/flutter/plugins/GeneratedPluginRegistrant;'
              '2Lio/flutter/plugins/pathprovider/PathProviderPlugin;',
        ]),
        {
          'Lio/flutter/plugins/GeneratedPluginRegistrant;',
          'Lio/flutter/plugins/pathprovider/PathProviderPlugin;',
        },
      );
    });

    test('ignores non-plugin classes', () {
      expect(findPluginDescriptors(['Landroidx/core/app/Activity;']), isEmpty);
    });

    test('scans dex bytes', () {
      expect(
        findPluginDescriptorsInDex(
          _blobOf([
            'dex\n035',
            'Lio/flutter/plugins/GeneratedPluginRegistrant;',
            'Ljava/lang/String;',
          ]),
        ),
        {'Lio/flutter/plugins/GeneratedPluginRegistrant;'},
      );
    });

    test('recovers registered plugins from the registrant log literals', () {
      expect(
        findRegisteredPlugins([
          'Error registering plugin url_launcher_android, '
              'io.flutter.plugins.urllauncher.UrlLauncherPlugin',
        ]),
        {
          'url_launcher_android,'
              'io.flutter.plugins.urllauncher.UrlLauncherPlugin',
        },
      );
    });

    test('finds registrant evidence in a minified dex', () {
      // Mirrors a real release APK: R8 renamed the plugin class, so only the
      // registrant descriptor and the log literal survive.
      final evidence = findRegistrantEvidenceInDex(
        _blobOf([
          'Lio/flutter/plugins/GeneratedPluginRegistrant;',
          'Lio/flutter/plugin/editing/a;',
          'Error registering plugin url_launcher_android, '
              'io.flutter.plugins.urllauncher.UrlLauncherPlugin',
        ]),
      );
      expect(evidence, hasLength(2));
      expect(
        evidence.where((e) => e.startsWith('registers:')),
        hasLength(1),
      );
    });

    test('minified dex evidence changes when a plugin is registered', () {
      final before = hashStringSet(
        findRegistrantEvidenceInDex(
          _blobOf(['Lio/flutter/plugins/GeneratedPluginRegistrant;']),
        ),
      );
      final after = hashStringSet(
        findRegistrantEvidenceInDex(
          _blobOf([
            'Lio/flutter/plugins/GeneratedPluginRegistrant;',
            'Error registering plugin url_launcher_android, '
                'io.flutter.plugins.urllauncher.UrlLauncherPlugin',
          ]),
        ),
      );
      expect(after, isNot(before));
    });

    test('hash changes when a plugin class is added', () {
      final before = hashStringSet(
        findPluginDescriptors(['Lio/flutter/plugins/GeneratedPluginRegistrant;']),
      );
      final after = hashStringSet(
        findPluginDescriptors([
          'Lio/flutter/plugins/GeneratedPluginRegistrant;',
          'Lio/flutter/plugins/urllauncher/UrlLauncherPlugin;',
        ]),
      );
      expect(after, isNot(before));
    });
  });
}
