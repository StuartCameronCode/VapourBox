import 'package:flutter/widgets.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

/// The player the timed preview's window drives (task #169), behind an
/// interface so the window's logic and widgets are tested without libmpv.
abstract interface class PreviewPlayer {
  /// Opens [path], a file that may still be growing, paused at its start.
  Future<void> open(String path);

  Future<void> play();
  Future<void> pause();
  Future<void> seek(double seconds);
  Future<void> setMuted(bool muted);

  /// Shows the next ([forward]) or previous frame, paused (mpv's
  /// `frame-step` / `frame-back-step`).
  Future<void> stepFrame({required bool forward});

  /// Stops and closes the file, so it can be deleted (Windows refuses while
  /// it is open). The player stays usable: [open] starts again.
  Future<void> stop();

  /// Where playback is, in seconds.
  double get position;

  bool get isPlaying;

  /// The length of what the player has read, in seconds (0 when unknown).
  double get duration;

  /// Playback has stopped at the end of what the player has read: the end
  /// of the clip, or (while it is written) the encoded edge, where mpv gives
  /// up after about 2 s with no new data.
  Future<bool> atEnd();

  /// The whole frame's display aspect (width / height), once known.
  Future<double?> displayAspect();

  /// The video, drawn to fill its box (the caller sizes the box).
  Widget video({Key? key});

  Future<void> dispose();
}

/// [PreviewPlayer] on media_kit (libmpv).
///
/// The file is opened through mpv's `appending://` protocol, which keeps
/// reading a file that grows, with the whole clip kept in mpv's seekable
/// demuxer cache: seeking anywhere already read works whatever the
/// container's index says (docs/reports/task-169-live-preview-playback).
class MediaKitPreviewPlayer implements PreviewPlayer {
  MediaKitPreviewPlayer() : _player = Player() {
    _controller = VideoController(_player);
  }

  final Player _player;
  late final VideoController _controller;
  bool _configured = false;

  NativePlayer get _native => _player.platform as NativePlayer;

  static const _properties = {
    'cache': 'yes',
    'demuxer-seekable-cache': 'yes',
    'demuxer-max-bytes': '1073741824',
    'demuxer-max-back-bytes': '1073741824',
    // Hold the last frame at the end instead of unloading the file, so the
    // clip can be played again or revived where it stopped.
    'keep-open': 'yes',
  };

  @override
  Future<void> open(String path) async {
    if (!_configured) {
      for (final e in _properties.entries) {
        await _native.setProperty(e.key, e.value);
      }
      _configured = true;
    }
    await _player.open(Media('appending://$path'), play: false);
  }

  @override
  Future<void> play() => _player.play();

  @override
  Future<void> pause() => _player.pause();

  @override
  Future<void> seek(double seconds) =>
      _player.seek(Duration(microseconds: (seconds * 1e6).round()));

  @override
  Future<void> setMuted(bool muted) => _player.setVolume(muted ? 0 : 100);

  @override
  Future<void> stepFrame({required bool forward}) =>
      _native.command([forward ? 'frame-step' : 'frame-back-step']);

  @override
  Future<void> stop() => _player.stop();

  @override
  double get position => _player.state.position.inMicroseconds / 1e6;

  @override
  bool get isPlaying => _player.state.playing;

  @override
  double get duration => _player.state.duration.inMicroseconds / 1e6;

  @override
  Future<bool> atEnd() async => await _native.getProperty('eof-reached') == 'yes';

  @override
  Future<double?> displayAspect() async {
    final value = double.tryParse(await _native.getProperty('video-params/aspect'));
    return value != null && value > 0 ? value : null;
  }

  @override
  Widget video({Key? key}) => Video(
        key: key,
        controller: _controller,
        controls: NoVideoControls,
        fit: BoxFit.fill,
        fill: const Color(0x00000000),
      );

  @override
  Future<void> dispose() => _player.dispose();
}
