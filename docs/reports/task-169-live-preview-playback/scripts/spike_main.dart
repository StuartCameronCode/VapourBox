import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:desktop_multi_window/desktop_multi_window.dart';
import 'package:flutter/material.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

// Spike for task #169: media_kit in a desktop_multi_window sub-window,
// playing an MKV ffmpeg is still writing. Everything is logged to a file
// (SPIKE_LOG) so a run can be measured without watching it.
final _t0 = DateTime.now();
late IOSink _log;
void log(String s) {
  final ms = DateTime.now().difference(_t0).inMilliseconds;
  _log.writeln('+${ms}ms $s');
}

Future<void> main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();
  final wc = await WindowController.fromCurrentEngine();
  final logPath = Platform.environment['SPIKE_LOG'] ?? '${Directory.systemTemp.path}/spike.log';
  if (wc.arguments.isEmpty) {
    _log = File(logPath).openWrite(mode: FileMode.append);
    log('main window');
    runApp(const MaterialApp(home: MainPage()));
  } else {
    final a = jsonDecode(wc.arguments) as Map<String, dynamic>;
    _log = File('$logPath.sub').openWrite(mode: FileMode.append);
    log('sub window args=${wc.arguments}');
    MediaKit.ensureInitialized();
    runApp(MaterialApp(home: PlayerPage(a)));
  }
}

class MainPage extends StatefulWidget {
  const MainPage({super.key});
  @override
  State<MainPage> createState() => _MainPageState();
}

class _MainPageState extends State<MainPage> {
  @override
  void initState() {
    super.initState();
    _go();
  }

  Future<void> _go() async {
    final env = Platform.environment;
    final out = env['SPIKE_OUT'] ?? '${Directory.systemTemp.path}/spike.mkv';
    final rate = env['SPIKE_RATE'] ?? '0.5';
    try {
      File('$out.done').deleteSync();
    } catch (_) {}
    try {
      File(out).deleteSync();
    } catch (_) {}
    final p = await Process.start(Platform.environment['FFMPEG'] ?? 'ffmpeg', [
      '-hide_banner', '-loglevel', 'error',
      '-readrate', rate,
      '-f', 'lavfi', '-i', 'testsrc2=size=1280x360:rate=25:duration=10',
      '-readrate', rate,
      '-f', 'lavfi', '-i', 'sine=frequency=440:duration=10',
      '-c:v', 'libx264', '-preset', 'veryfast', '-crf', '14',
      '-c:a', 'aac', '-b:a', '192k',
      '-cluster_time_limit', '500', '-flush_packets', '1',
      '-f', 'matroska', out,
    ]);
    p.stderr.transform(utf8.decoder).listen((s) => log('ffmpeg: $s'));
    unawaited(p.exitCode.then((c) { log('ffmpeg exited $c'); File('$out.done').writeAsStringSync(''); }));
    // Wait for the first data, then open the window.
    while (!File(out).existsSync() || File(out).lengthSync() < 20000) {
      await Future.delayed(const Duration(milliseconds: 50));
    }
    log('file has data (${File(out).lengthSync()} bytes)');
    final c = await WindowController.create(WindowConfiguration(
      hiddenAtLaunch: false,
      arguments: jsonEncode({
        'path': out,
        'mode': env['SPIKE_MODE'] ?? 'appending',
      }),
    ));
    await c.show();
    log('sub window created ${c.windowId}');
    onWindowsChanged.listen((_) async {
      final all = await WindowController.getAll();
      log('windows changed: ${all.length}');
    });
  }

  @override
  Widget build(BuildContext context) =>
      const Scaffold(body: Center(child: Text('main')));
}

class PlayerPage extends StatefulWidget {
  const PlayerPage(this.args, {super.key});
  final Map<String, dynamic> args;
  @override
  State<PlayerPage> createState() => _PlayerPageState();
}

class _PlayerPageState extends State<PlayerPage> {
  final player = Player();
  late final controller = VideoController(player);
  Timer? _tick;
  int _lastLen = 0;
  bool _ffDone() => File('${widget.args['path']}.done').existsSync();

  @override
  void initState() {
    super.initState();
    _start();
  }

  Future<void> _start() async {
    final native = player.platform as NativePlayer;
    for (final kv in {
      'cache': 'yes',
      'demuxer-seekable-cache': 'yes',
      'demuxer-max-bytes': '1073741824',
      'demuxer-max-back-bytes': '1073741824',
      'keep-open': 'yes',
    }.entries) {
      await native.setProperty(kv.key, kv.value);
    }
    player.stream.error.listen((e) => log('error: $e'));
    player.stream.completed.listen((c) => log('completed: $c'));
    player.stream.playing.listen((c) => log('playing: $c'));
    player.stream.width.listen((w) => log('width: $w'));
    player.stream.tracks.listen((t) => log('tracks: audio=${t.audio.length} video=${t.video.length}'));
    final path = widget.args['path'] as String;
    final mode = widget.args['mode'] as String;
    final uri = mode == 'appending' ? 'appending://$path' : path;
    log('open $uri');
    await player.open(Media(uri));
    final steps = <int, Future<void> Function()>{
      3000: () async {
        await player.setVolume(0);
        log('mute');
      },
      7000: () async {
        log('seek back to 1.0 s');
        await player.seek(const Duration(seconds: 1));
      },
      9000: () async {
        log('seek forward to 6.0 s');
        await player.seek(const Duration(seconds: 6));
      },
    };
    final start = DateTime.now();
    final done = <int>{};
    _tick = Timer.periodic(const Duration(milliseconds: 250), (_) async {
      final el = DateTime.now().difference(start).inMilliseconds;
      for (final k in steps.keys) {
        if (el >= k && done.add(k)) await steps[k]!();
      }
      final dur = await native.getProperty('duration');
      final cache = await native.getProperty('demuxer-cache-time');
      final eof = await native.getProperty('eof-reached');
      final len = File(path).lengthSync();
      if (eof == 'yes' && len > _lastLen && !_ffDone()) {
        log('revive at ${player.state.position.inMilliseconds} (file $len)');
        await player.seek(player.state.position);
        await player.play();
      }
      _lastLen = len;
      log('pos=${player.state.position.inMilliseconds} dur=$dur '
          'cacheEnd=$cache eof=$eof playing=${player.state.playing} '
          'buffering=${player.state.buffering} vol=${player.state.volume}');
      if (el > int.parse(Platform.environment["SPIKE_SECS"] ?? "30") * 1000) exit(0);
    });
  }

  @override
  void dispose() {
    _tick?.cancel();
    player.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      body: Column(children: [
        Expanded(child: Video(controller: controller, controls: NoVideoControls)),
        Expanded(child: Video(controller: controller, controls: NoVideoControls)),
      ]),
    );
  }
}
