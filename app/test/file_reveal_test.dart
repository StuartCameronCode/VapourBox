// FileReveal (task #148): the one way the app shows a file in the platform's
// file manager.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:vapourbox/services/file_reveal.dart';

void main() {
  FileReveal reveal(String os,
      {bool file = true, bool dir = true, List<List<String>>? ran}) {
    return FileReveal(
      operatingSystem: os,
      fileExists: (_) => file,
      directoryExists: (_) => dir,
      run: (exe, args) async {
        ran?.add([exe, ...args]);
        return ProcessResult(0, 0, '', '');
      },
    );
  }

  test('each platform names its own file manager', () {
    expect(reveal('macos').label, 'Show in Finder');
    expect(reveal('windows').label, 'Show in Explorer');
    expect(reveal('linux').label, 'Show in Folder');
  });

  test('an existing file is selected where the platform can', () {
    expect(reveal('macos').commandFor('/v/out.mkv'),
        ['open', '-R', '/v/out.mkv']);
    expect(reveal('windows').commandFor('C:/v/out.mkv'),
        ['explorer', '/select,', r'C:\v\out.mkv']);
    expect(reveal('linux').commandFor('/v/out.mkv'), ['xdg-open', '/v']);
  });

  test('a file not written yet opens its folder', () {
    expect(reveal('macos', file: false).commandFor('/v/out.mkv'),
        ['open', '/v']);
    expect(reveal('windows', file: false).commandFor(r'C:\v\out.mkv'),
        ['explorer', r'C:\v']);
    expect(reveal('linux', file: false).commandFor('/v/out.mkv'),
        ['xdg-open', '/v']);
  });

  test('with no folder either, nothing runs', () async {
    final ran = <List<String>>[];
    final r = reveal('macos', file: false, dir: false, ran: ran);
    expect(await r.reveal('/gone/out.mkv'), isNull);
    expect(await r.reveal(null), isNull);
    expect(await r.reveal(''), isNull);
    expect(ran, isEmpty);
  });

  test('reveal runs the command', () async {
    final ran = <List<String>>[];
    await reveal('macos', ran: ran).reveal('/v/out.mkv');
    expect(ran, [
      ['open', '-R', '/v/out.mkv']
    ]);
  });

  test('a missing tool is not an error', () async {
    final r = FileReveal(
      operatingSystem: 'linux',
      fileExists: (_) => true,
      directoryExists: (_) => true,
      run: (exe, args) async => throw ProcessException(exe, args),
    );
    expect(await r.reveal('/v/out.mkv'), isNull);
  });
}
