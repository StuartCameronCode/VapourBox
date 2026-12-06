// Installs the Whisper engine and small model the app ships
// (app/assets/whisper-addon.json), with the app's own installer, into the
// add-ons directory the heavy tests and the worker read (task #165).
//
// The macOS nightly legs run this as a step of its own before the heavy
// suite. They used `brew install whisper-cpp`, which follows Homebrew: its
// arm64 bottle moved from 1.9.5 to 1.9.6 (ggml 1.1.1) on 2026-12-03, and
// "subtitles are transcribed from the restored sound" failed on every
// macOS arm64 nightly after it, while the app installs 1.8.3. A test of an
// engine no user gets is no test; this pins it to the manifest.
//
// Does nothing unless VAPOURBOX_PROVISION_WHISPER=1, so a local
// `flutter test --tags heavy` never downloads ~470 MB by surprise. Tagged
// heavy so the push gate never runs it.
@Tags(['heavy'])
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'support/worker_harness.dart';

void main() {
  test('the Whisper add-on the app ships is installed', () async {
    if (Platform.environment['VAPOURBOX_PROVISION_WHISPER'] != '1') {
      markTestSkipped('set VAPOURBOX_PROVISION_WHISPER=1 to install the whisper add-on');
      return;
    }
    final dir = await WorkerHarness.ensureWhisper(model: 'small');
    final cli = Platform.isWindows
        ? p.join(dir.path, 'whisper-cli.exe')
        : p.join(dir.path, 'bin', 'whisper-cli');
    expect(File(cli).existsSync(), isTrue, reason: cli);
    expect(File(p.join(dir.path, 'models', 'ggml-small.bin')).existsSync(), isTrue);

    final manifest = jsonDecode(File(p.join(WorkerHarness.repoRoot, 'app', 'assets',
            'whisper-addon.json'))
        .readAsStringSync()) as Map<String, dynamic>;
    final version = (manifest['binary'] as Map<String, dynamic>)['version'] as String;
    if (Platform.isMacOS) {
      // A Homebrew bottle names its library by version: the log should say
      // which engine the nightly tested.
      expect(File(p.join(dir.path, 'lib', 'libwhisper.$version.dylib')).existsSync(), isTrue,
          reason: 'expected whisper.cpp $version from the manifest in ${dir.path}');
    }
    // ignore: avoid_print
    print('whisper add-on: whisper.cpp $version (app/assets/whisper-addon.json) at ${dir.path}');
  }, timeout: const Timeout(Duration(minutes: 20)));
}
