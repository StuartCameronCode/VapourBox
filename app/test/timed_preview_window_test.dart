import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vapourbox/services/timed_preview/timed_preview_protocol.dart';
import 'package:vapourbox/views/timed_preview/preview_player.dart';
import 'package:vapourbox/views/timed_preview/timed_preview_player_model.dart';
import 'package:vapourbox/views/timed_preview/timed_preview_window.dart';
import 'package:vapourbox/widgets/comparison_view_mode.dart';

/// A player that does what it is told and nothing else; [advance] plays.
class FakePlayer implements PreviewPlayer {
  final calls = <String>[];
  String? opened;
  double pos = 0;
  bool isPlayingNow = false;
  bool eof = false;
  bool muted = false;
  double length = 0;
  double? aspect = 32 / 9;

  /// Plays [seconds], stopping (at EOF) at [readTo].
  void advance(double seconds, {required double readTo}) {
    if (!isPlayingNow) return;
    pos += seconds;
    if (pos >= readTo) {
      pos = readTo;
      isPlayingNow = false;
      eof = true;
    }
  }

  @override
  Future<void> open(String path) async {
    calls.add('open');
    opened = path;
  }

  @override
  Future<void> play() async {
    calls.add('play');
    isPlayingNow = true;
    eof = false;
  }

  @override
  Future<void> pause() async {
    calls.add('pause');
    isPlayingNow = false;
  }

  @override
  Future<void> seek(double seconds) async {
    calls.add('seek ${seconds.toStringAsFixed(2)}');
    pos = seconds;
    eof = false;
  }

  @override
  Future<void> setMuted(bool value) async {
    calls.add('muted $value');
    muted = value;
  }

  @override
  Future<void> stepFrame({required bool forward}) async {
    calls.add(forward ? 'frame +' : 'frame -');
    isPlayingNow = false;
    pos = (pos + (forward ? 0.04 : -0.04)).clamp(0, 1e9).toDouble();
  }

  @override
  Future<void> stop() async {
    calls.add('stop');
    opened = null;
    isPlayingNow = false;
  }

  @override
  double get position => pos;
  @override
  bool get isPlaying => isPlayingNow;
  @override
  double get duration => length;
  @override
  Future<bool> atEnd() async => eof;
  @override
  Future<double?> displayAspect() async => aspect;
  @override
  Widget video({Key? key}) => ColoredBox(key: key, color: Colors.grey);
  @override
  Future<void> dispose() async {}
}

const clip = TimedPreviewLoad(
  clipId: 'a',
  path: '/tmp/a.mkv',
  title: 'a.mp4',
  totalSeconds: 5,
  viewMode: 'split',
);

TimedPreviewStatus status(double encoded,
        {double speed = 2, bool complete = false, String? error, double? processed}) =>
    TimedPreviewStatus(
      clipId: 'a',
      encodedSeconds: encoded,
      processedSeconds: processed,
      running: true,
      speed: speed,
      fps: 50,
      eta: 1,
      complete: complete,
      error: error,
    );

void main() {
  late FakePlayer player;
  late TimedPreviewPlayerModel model;

  setUp(() {
    player = FakePlayer();
    model = TimedPreviewPlayerModel(player, fileHasData: (_) => true);
  });

  group('the player window model', () {
    test('opens and plays once enough is encoded', () async {
      await model.load(clip);
      await model.updateStatus(status(1.0));
      expect(player.opened, isNull, reason: '1.5 s needed at 2x');
      await model.updateStatus(status(1.6));
      expect(player.opened, '/tmp/a.mkv');
      expect(player.calls, containsAllInOrder(['open', 'play']));
      expect(model.started, isTrue);
    });

    test('closing the window stops the player and lets go of the file; the '
        'same player plays the next clip', () async {
      await model.load(clip);
      await model.updateStatus(status(5, complete: true));
      expect(player.opened, '/tmp/a.mkv');
      await model.unload();
      expect(player.calls.last, 'stop');
      expect(player.opened, isNull, reason: 'the main window deletes the file next');
      expect(model.clip, isNull);
      expect(model.started, isFalse);
      // A status for the closed clip is ignored.
      await model.updateStatus(status(5, complete: true));
      expect(player.calls.last, 'stop');
      await model.load(const TimedPreviewLoad(
          clipId: 'b', path: '/tmp/b.mkv', title: 'b', totalSeconds: 5, viewMode: 'split'));
      await model.updateStatus(const TimedPreviewStatus(
          clipId: 'b', encodedSeconds: 5, complete: true));
      expect(player.opened, '/tmp/b.mkv');
      expect(player.calls.last, 'play');
    });

    test('a status that arrives before its clip is kept (task #179)', () async {
      // The window's handlers interleave: the controller's first status can
      // be handled while the load is still on its way.
      await model.updateStatus(const TimedPreviewStatus(clipId: 'a'));
      expect(model.statusText, 'Waiting for a preview…');
      await model.load(clip);
      expect(model.statusText, 'Starting the encode…');
    });

    test('the line before the first frame says what is happening (task #179)', () async {
      var now = DateTime(2026, 12, 15, 10);
      model = TimedPreviewPlayerModel(player, fileHasData: (_) => true, clock: () => now);
      await model.load(clip);
      expect(model.statusText, 'Starting…');
      await model.updateStatus(const TimedPreviewStatus(
          clipId: 'a', phase: TimedPreviewStatus.waitingForSeekCheck));
      expect(model.statusText, 'Waiting for the timestamp check…');
      await model.updateStatus(const TimedPreviewStatus(clipId: 'a'));
      expect(model.statusText, 'Starting the encode…');
      await model.updateStatus(const TimedPreviewStatus(clipId: 'a', running: true));
      expect(model.statusText, 'Processing the first frame…');
      now = now.add(const Duration(seconds: 14));
      var notified = 0;
      model.addListener(() => notified++);
      await model.tick();
      expect(model.statusText, 'Processing the first frame… 14 s');
      expect(notified, greaterThan(0), reason: 'the seconds are redrawn');
      // A frame processed, no rate measured yet.
      await model.updateStatus(const TimedPreviewStatus(
          clipId: 'a', running: true, processedSeconds: 0.2));
      expect(model.statusText, 'Encoding 4% · estimating time left');
      await model.updateStatus(const TimedPreviewStatus(
          clipId: 'a', running: true, processedSeconds: 1, fps: 2.2, eta: 50.2));
      expect(model.statusText, 'Encoding 20% · 2.2 fps · 51 s left');
      // Everything processed, the encoder finishing: no estimate to wait for.
      await model.updateStatus(const TimedPreviewStatus(
          clipId: 'a', running: true, processedSeconds: 5, encodedSeconds: 4, fps: 2.2));
      expect(model.statusText, 'Encoding 100% · 2.2 fps');
    });

    test("another clip's list line follows its processed count (task #179)", () async {
      await model.load(clip);
      var notified = 0;
      model.addListener(() => notified++);
      // Processed moves on while nothing more is written.
      await model.updateStatus(const TimedPreviewStatus(
          clipId: 'other', running: true, processedSeconds: 1));
      await model.updateStatus(const TimedPreviewStatus(
          clipId: 'other', running: true, processedSeconds: 3));
      expect(notified, 2);
    });

    test('progress shows what is processed; playback waits for what is written '
        '(task #179)', () async {
      await model.load(clip);
      // 4 s processed but only 1 s in the file: not enough to start at 2x.
      await model.updateStatus(status(1.0, processed: 4.0));
      expect(player.opened, isNull);
      expect(model.statusText, startsWith('Encoding 80%'));
      expect(model.encoded, 1.0);
      expect(model.seekLimit, lessThanOrEqualTo(1.0));
    });

    test('unload before anything opened does not touch the player', () async {
      await model.load(clip);
      await model.unload();
      expect(player.calls, isNot(contains('stop')));
    });

    test('frame steps pause, and stop at the encoded edge', () async {
      await model.load(clip);
      await model.updateStatus(status(3));
      expect(player.isPlayingNow, isTrue);
      await model.stepFrame(forward: true);
      expect(player.isPlayingNow, isFalse);
      expect(player.calls.last, 'frame +');
      await model.tick();
      expect(player.isPlayingNow, isFalse, reason: 'stays paused');
      player.pos = 2.6; // the seek limit: 0.5 s before the 3.1 s encoded
      await model.tick();
      final before = player.calls.length;
      await model.stepFrame(forward: true);
      expect(player.calls.length, before, reason: 'nothing encoded past here');
      await model.stepFrame(forward: false);
      expect(player.calls.last, 'frame -');
    });

    test('waits for a file with data', () async {
      model = TimedPreviewPlayerModel(player, fileHasData: (_) => false);
      await model.load(clip);
      await model.updateStatus(status(5, complete: true));
      expect(player.opened, isNull);
    });

    test('waits at the encoded edge and resumes a second later', () async {
      await model.load(clip);
      await model.updateStatus(status(2));
      player.advance(1.8, readTo: 10);
      await model.tick();
      expect(model.waiting, isTrue);
      expect(player.isPlayingNow, isFalse);
      expect(model.statusText, startsWith('Buffering'));
      await model.updateStatus(status(2.5));
      expect(model.waiting, isTrue, reason: 'only 0.7 s ahead');
      await model.updateStatus(status(2.9));
      expect(model.waiting, isFalse);
      expect(player.isPlayingNow, isTrue);
      expect(player.calls.last, 'play');
      expect(player.calls, contains('seek 1.80'));
    });

    test('revives mpv after it gave up at the edge', () async {
      await model.load(clip);
      await model.updateStatus(status(2, speed: 10));
      // mpv stops at what it had read, before the model's edge margin.
      player.advance(0.5, readTo: 0.5);
      expect(player.eof, isTrue);
      expect(player.isPlayingNow, isFalse);
      await model.tick();
      expect(player.isPlayingNow, isTrue, reason: 'more is written: seek + play');
      expect(player.calls.reversed.take(2), ['play', 'seek 0.50']);
    });

    test('loops at the end, using the file length once complete', () async {
      await model.load(clip);
      await model.updateStatus(status(5, complete: true));
      player.length = 4.17;
      expect(model.total, 4.17);
      player.advance(5, readTo: 4.16);
      await model.tick();
      expect(player.calls.reversed.take(2), ['play', 'seek 0.00']);
    });

    test('with loop off it stays at the end; Play starts again', () async {
      await model.load(clip);
      model.setLoop(false);
      await model.updateStatus(status(5, complete: true));
      player.length = 5;
      player.advance(5, readTo: 5);
      await model.tick();
      await model.tick();
      expect(player.isPlayingNow, isFalse);
      await model.togglePlay();
      expect(player.isPlayingNow, isTrue);
      expect(player.calls, contains('seek 0.00'));
    });

    test('seeks are clamped to what is encoded', () async {
      await model.load(clip);
      await model.updateStatus(status(3));
      await model.seek(4.5);
      expect(player.pos, 2.5);
      await model.updateStatus(status(5, complete: true));
      player.length = 5;
      await model.seek(4.5);
      expect(player.pos, 4.5);
    });

    test('mute reaches the player, before and after it opens', () async {
      await model.load(clip);
      await model.setMuted(true);
      await model.updateStatus(status(5, complete: true));
      expect(player.muted, isTrue);
      await model.setMuted(false);
      expect(player.muted, isFalse);
    });

    test('a new clip starts again; a late status of the old one is ignored', () async {
      await model.load(clip);
      await model.updateStatus(status(5, complete: true));
      await model.load(const TimedPreviewLoad(
          clipId: 'b', path: '/tmp/b.mkv', title: 'b', totalSeconds: 2, viewMode: 'processed'));
      expect(model.started, isFalse);
      expect(model.viewMode, ComparisonViewMode.processed);
      await model.updateStatus(status(5, complete: true));
      expect(model.complete, isFalse, reason: "clip a's status");
    });

    test('an error is shown', () async {
      await model.load(clip);
      await model.updateStatus(status(0, error: 'The VapourSynth script failed: boom'));
      expect(model.statusText, contains('boom'));
      expect(player.opened, isNull);
    });
  });

  group('the player window', () {
    final selected = <String>[];
    final renamed = <(String, String)>[];

    Future<void> pump(WidgetTester tester,
        {VoidCallback? onClose, Size size = const Size(1200, 700)}) async {
      selected.clear();
      renamed.clear();
      await tester.binding.setSurfaceSize(size);
      await tester.pumpWidget(MaterialApp(
        home: TimedPreviewWindow(
          model: model,
          onClose: onClose ?? () {},
          onSelectClip: selected.add,
          onRenameClip: (id, name) => renamed.add((id, name)),
          tickInterval: Duration.zero,
        ),
      ));
    }

    testWidgets('shows the status until the clip starts', (tester) async {
      await pump(tester);
      await tester.runAsync(() async {
        await model.load(clip);
        await model.updateStatus(status(0.4, speed: 0.5));
      });
      await tester.pump();
      expect(find.byKey(const Key('timed-preview-placeholder')), findsOneWidget);
      expect(find.textContaining('Encoding 8%'), findsOneWidget);
    });

    List<TimedPreviewClipInfo> listed() => [
          for (final (id, name, minute) in [('b', 'Second', 6), ('a', '14:05:09', 5)])
            TimedPreviewClipInfo(
              clipId: id,
              name: name,
              title: '$id.mp4 at 0:04.0 (5.0 s)',
              recordedAt: DateTime(2026, 12, 12, 14, minute, 9),
              seconds: 5,
            ),
        ];

    testWidgets('no list until there are clips', (tester) async {
      await pump(tester);
      expect(find.byKey(const Key('timed-preview-clips')), findsNothing);
    });

    testWidgets('lists the clips; a click asks for one, the playing one is marked',
        (tester) async {
      await pump(tester);
      await tester.runAsync(() async {
        model.setClips(listed());
        await model.load(clip);
        await model.updateStatus(status(5, complete: true));
        await model.updateStatus(
            const TimedPreviewStatus(clipId: 'b', encodedSeconds: 2, running: true));
      });
      await tester.pump();
      expect(find.text('Second'), findsOneWidget);
      expect(find.text('14:05:09'), findsOneWidget);
      expect(find.textContaining('Encoding 40%'), findsOneWidget);
      expect(find.textContaining('5.0 s\n'), findsOneWidget);
      final playing = tester.widget<ListTile>(find.byKey(const Key('timed-preview-clip-a')));
      expect(playing.selected, isTrue);
      await tester.tap(find.text('Second'));
      expect(selected, ['b']);
      await tester.tap(find.text('14:05:09'));
      expect(selected, ['b'], reason: 'already playing');
      // ↑ the newer clip, ↓ none older.
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      expect(selected, ['b', 'b']);
    });

    testWidgets('rename asks the main window with the new name', (tester) async {
      await pump(tester);
      await tester.runAsync(() async => model.setClips(listed()));
      await tester.pump();
      await tester.tap(find.byKey(const Key('timed-preview-rename-a')));
      await tester.pump(const Duration(milliseconds: 400));
      await tester.enterText(find.byKey(const Key('timed-preview-rename-field')), 'Slow preset');
      await tester.tap(find.byKey(const Key('timed-preview-rename-ok')));
      await tester.pump(const Duration(milliseconds: 400));
      expect(renamed, [('a', 'Slow preset')]);
      // Cancel sends nothing.
      await tester.tap(find.byKey(const Key('timed-preview-rename-b')));
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(find.text('Cancel'));
      await tester.pump(const Duration(milliseconds: 400));
      expect(renamed, hasLength(1));
    });

    testWidgets('a long error scrolls instead of overflowing the window', (tester) async {
      await tester.binding.setSurfaceSize(const Size(480, 360));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await pump(tester);
      final traceback = List.generate(60, (i) => 'File "x.vpy", line $i, in f').join('\n');
      await tester.runAsync(() async {
        await model.load(clip);
        await model.updateStatus(status(0, error: 'The VapourSynth script failed:\n$traceback'));
      });
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(find.textContaining('script failed'), findsOneWidget);
    });

    testWidgets('Split shows both halves; B / P one; M mutes; Space pauses',
        (tester) async {
      await pump(tester);
      await tester.runAsync(() async {
        await model.load(clip);
        await model.updateStatus(status(5, complete: true));
      });
      await tester.pump();
      expect(find.byKey(const ValueKey('original-half')), findsOneWidget);
      expect(find.byKey(const ValueKey('processed-half')), findsOneWidget);
      expect(find.byKey(const Key('timed-preview-divider')), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.keyB);
      await tester.pump();
      expect(model.viewMode, ComparisonViewMode.original);
      expect(find.byKey(const ValueKey('processed-half')), findsNothing);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyP);
      await tester.pump();
      expect(find.byKey(const ValueKey('original-half')), findsNothing);

      await tester.sendKeyEvent(LogicalKeyboardKey.keyM);
      await tester.pump();
      expect(player.muted, isTrue);
      expect(find.byIcon(Icons.volume_off), findsOneWidget);

      expect(player.isPlayingNow, isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();
      expect(player.isPlayingNow, isFalse);
    });

    testWidgets('each half is the matching side of the frame', (tester) async {
      await pump(tester, size: const Size(1000, 700));
      await tester.runAsync(() async {
        await model.load(clip);
        await model.updateStatus(status(5, complete: true));
        await model.tick();
      });
      await tester.pump();
      // Each copy is the whole 32:9 frame, clipped to a 16:9 box: the
      // original's at the box, the processed one shifted left by a half.
      final orig = tester.getRect(find.byKey(const ValueKey('original-half')));
      final proc = tester.getRect(find.byKey(const ValueKey('processed-half')));
      expect(orig.width / orig.height, closeTo(32 / 9, 0.01));
      expect(proc.size, orig.size);
      expect(proc.left, closeTo(orig.left - orig.width / 2, 0.01));
      // The box: the area above the controls, 1000 px wide.
      expect(orig.width / 2, closeTo(1000, 0.01));
    });

    testWidgets('after clicking the controls, Space still pauses / resumes, '
        '← / → step frames and Esc closes', (tester) async {
      var closed = false;
      await pump(tester, onClose: () => closed = true);
      await tester.runAsync(() async {
        await model.load(clip);
        await model.updateStatus(status(5, complete: true));
      });
      await tester.pump();
      // Clicks that would otherwise take the keyboard focus.
      await tester.tap(find.byKey(const Key('timed-preview-loop')));
      await tester.tap(find.byKey(const Key('timed-preview-slider')));
      await tester.pump();
      await tester.runAsync(() async => model.seek(1));
      await tester.pump();
      player.calls.clear();

      expect(player.isPlayingNow, isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();
      expect(player.isPlayingNow, isFalse, reason: 'Space paused, not the Loop button');
      expect(model.loop, isFalse, reason: 'only the click toggled loop');
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();
      expect(player.isPlayingNow, isTrue);

      player.calls.clear();
      await tester.runAsync(() async {
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      });
      await tester.pump();
      expect(player.calls.where((c) => c.startsWith('frame')),
          ['frame +', 'frame +', 'frame -']);
      expect(player.isPlayingNow, isFalse, reason: 'stepping pauses');
      expect(player.calls.where((c) => c.startsWith('seek')), isEmpty,
          reason: 'not the slider moving');

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      expect(closed, isTrue);
    });

    testWidgets('keys work after the window lost and regained the focus',
        (tester) async {
      var closed = false;
      await pump(tester, onClose: () => closed = true);
      await tester.runAsync(() async {
        await model.load(clip);
        await model.updateStatus(status(5, complete: true));
      });
      await tester.pump();
      // What hiding the window does: Flutter's focus leaves the window's
      // own node for a scope above it, and showing it did not always give
      // it back.
      FocusManager.instance.primaryFocus!.unfocus(disposition: UnfocusDisposition.scope);
      await tester.pump();
      expect(FocusManager.instance.primaryFocus, isA<FocusScopeNode>());

      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();
      expect(player.isPlayingNow, isFalse);
      await tester.runAsync(() async {
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      });
      expect(player.calls.last, 'frame +');
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      expect(closed, isTrue);
    });

    testWidgets('typing a name in Rename is text, not player keys', (tester) async {
      await pump(tester);
      await tester.runAsync(() async {
        model.setClips(listed());
        await model.load(clip);
        await model.updateStatus(status(5, complete: true));
      });
      await tester.pump();
      await tester.tap(find.byKey(const Key('timed-preview-rename-a')));
      await tester.pump(const Duration(milliseconds: 400));
      player.calls.clear();
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyM);
      await tester.pump();
      expect(player.calls, isEmpty);
      expect(model.muted, isFalse);
    });

    testWidgets('Esc closes', (tester) async {
      var closed = false;
      await pump(tester, onClose: () => closed = true);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      expect(closed, isTrue);
    });
  });
}
