import 'dart:io';

import 'package:path/path.dart' as p;

import 'system_shutdown.dart' show ProcessRunner;

/// Showing a file in the platform's file manager (task #148).
///
/// The one place that knows how: the progress panel, the queue's video info
/// dialog and Settings all go through [FileReveal.instance].
class FileReveal {
  FileReveal({
    ProcessRunner? run,
    String? operatingSystem,
    bool Function(String path)? fileExists,
    bool Function(String path)? directoryExists,
  })  : _run = run ?? Process.run,
        _os = operatingSystem ?? Platform.operatingSystem,
        _fileExists = fileExists ?? ((path) => File(path).existsSync()),
        _dirExists =
            directoryExists ?? ((path) => Directory(path).existsSync());

  /// The instance the UI uses. Tests may replace it.
  static FileReveal instance = FileReveal();

  final ProcessRunner _run;
  final String _os;
  final bool Function(String) _fileExists;
  final bool Function(String) _dirExists;

  /// What a button that calls [reveal] says, in the platform's own words.
  String get label {
    switch (_os) {
      case 'macos':
        return 'Show in Finder';
      case 'windows':
        return 'Show in Explorer';
      default:
        return 'Show in Folder';
    }
  }

  /// Show [path] selected in the file manager. A file that doesn't exist (yet)
  /// opens its folder instead; with no folder either, nothing happens.
  ///
  /// Returns the command it ran, or null when it ran none.
  Future<List<String>?> reveal(String? path) async {
    if (path == null || path.isEmpty) return null;
    final command = commandFor(path);
    if (command == null) return null;
    try {
      await _run(command.first, command.sublist(1));
    } on ProcessException {
      return null;
    }
    return command;
  }

  /// The command [reveal] runs for [path], as executable then arguments.
  List<String>? commandFor(String path) {
    final windows = _os == 'windows';
    final context = windows ? p.windows : p.posix;
    final target = windows ? path.replaceAll('/', r'\') : path;
    if (_fileExists(path)) {
      switch (_os) {
        case 'macos':
          return ['open', '-R', target];
        case 'windows':
          return ['explorer', '/select,', target];
        case 'linux':
          // xdg-open has no "select"; open the folder that holds it.
          return ['xdg-open', context.dirname(target)];
        default:
          return null;
      }
    }
    final dir = context.dirname(target);
    if (!_dirExists(dir)) return null;
    switch (_os) {
      case 'macos':
        return ['open', dir];
      case 'windows':
        return ['explorer', dir];
      case 'linux':
        return ['xdg-open', dir];
      default:
        return null;
    }
  }
}
