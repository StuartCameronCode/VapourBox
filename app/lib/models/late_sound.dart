/// A sound that starts after its picture (task #162): what the worker's
/// encode does about it, so Settings can warn before a run where the output
/// will play it early.
///
/// A twin of `VideoJob::late_sound_secs` and
/// `audio_restoration::late_sound_actions` (worker), kept because Settings
/// needs the answer before any job exists (docs/TWINS.md). Both sides are
/// pinned to `Tests/TestResources/late_sound_cases.json` by
/// `late_sound_warning_test.dart` and the worker's
/// `late_sound_cases_match_the_shared_table`.
library;

import 'encoding_settings.dart';
import 'source_model.dart';
import 'track_selection.dart';

/// How late a sound must start after its picture to count, seconds
/// (`audio_restoration::LATE_SOUND_MIN_SECS`).
const lateSoundMinSecs = 0.0005;

/// What the encode does about one late-starting stream it carries from the
/// source.
class LateSound {
  const LateSound({required this.output, required this.stream, required this.lead, required this.padded});

  /// The output audio index.
  final int output;

  /// The source audio stream.
  final int stream;

  /// How far it starts after the picture, seconds.
  final double lead;

  /// Whether the encode pads it with silence; else it plays early by [lead].
  final bool padded;
}

/// PCM codecs a copy re-writes exactly (`audio_restoration::EXACT_PCM_CODECS`).
const _exactPcmCodecs = {'pcm_u8', 'pcm_s16le', 'pcm_s24le', 'pcm_s32le', 'pcm_f32le', 'pcm_f64le'};

/// How far each source audio stream starts after the output's first picture
/// (`VideoJob::late_sound_secs`): 0 when it doesn't, by no more than
/// [lateSoundMinSecs], or its start is unknown.
///
/// [startFrame] is the in-point (null untrimmed). [startWithPicture] is
/// Audio Restoration's "start the sound with the picture", which, as in the
/// worker, only matters when the pass is on.
List<double> lateSoundSecs(
  SourceModel model,
  EncodingSettings settings, {
  int? startFrame,
  bool startWithPicture = false,
}) {
  final fps = model.frameRate > 0 ? model.frameRate : 29.97;
  final inPoint = (startFrame ?? 0) > 0 ? startFrame! / fps : 0.0;
  final videoStart = model.videoStartOffset > 0 ? model.videoStartOffset : 0.0;
  // VideoJob::sound_first_gap / output_video_delay / source_audio_start.
  final gap = videoStart <= 0 ||
          inPoint > 0 ||
          settings.audioMode == AudioMode.none ||
          !model.hasAudio ||
          startWithPicture
      ? 0.0
      : videoStart;
  final delay = settings.container.storesStreamStart ? gap : 0.0;
  final soundStart = delay > 0 ? 0.0 : videoStart + inPoint;
  final container = model.containerStart ?? 0.0;
  return [
    for (final a in model.audioStreams)
      switch (a.startTime) {
        final t? when t.isFinite && t - container - soundStart > lateSoundMinSecs => t - container - soundStart,
        _ => 0.0,
      },
  ];
}

/// The late-starting streams the encode carries from the source into a
/// container that cannot store where a stream starts (AVI), and whether it
/// pads each (`audio_restoration::late_sound_actions`). [restoredStream] is
/// the stream Audio Restoration renders (already padded), null when none.
/// [selection] is Track selection (task #185): a stream left out is not
/// carried, and each stream is padded by its own mode.
List<LateSound> lateSoundActions(
  SourceModel model,
  EncodingSettings settings, {
  int? startFrame,
  int? restoredStream,
  bool startWithPicture = false,
  TrackSelection selection = TrackSelection.all,
}) {
  if (settings.container.storesStreamStart || settings.audioMode == AudioMode.none || !model.hasAudio) {
    return const [];
  }
  final late = lateSoundSecs(model, settings, startFrame: startFrame, startWithPicture: startWithPicture);
  final custom = customArgsOwnAudio(settings.customFfmpegArgs);
  final streams = model.audioStreams;
  final out = <LateSound>[];
  var j = restoredStream != null ? 1 : 0;
  for (var k = 0; k < late.length; k++) {
    if (k == restoredStream || !selection.keepsAudio(k)) continue;
    final output = j++;
    if (late[k] <= 0) continue;
    final padded = !custom &&
        (selection.audioModeOf(k, settings.audioMode) == AudioMode.convert ||
            _exactPcmCodecs.contains(streams[k].codec));
    out.add(LateSound(output: output, stream: k, lead: late[k], padded: padded));
  }
  return out;
}

/// Whether Custom FFmpeg Arguments filter or copy the audio themselves
/// (`audio_restoration::custom_args_own_audio`).
bool customArgsOwnAudio(String custom) {
  final args = custom.split(RegExp(r'\s+')).where((a) => a.isNotEmpty).toList();
  bool audioSpec(String opt, String name) {
    if (opt == name) return true;
    if (!opt.startsWith('$name:')) return false;
    return opt.substring(name.length + 1).startsWith('a');
  }

  for (var i = 0; i < args.length; i++) {
    final a = args[i];
    final filter = a == '-af' || audioSpec(a, '-filter') || a.startsWith('-filter_complex') || a == '-lavfi';
    final copy = (a == '-acodec' || audioSpec(a, '-c') || audioSpec(a, '-codec')) &&
        i + 1 < args.length &&
        args[i + 1] == 'copy';
    if (filter || copy) return true;
  }
  return false;
}

/// The Settings warning for a source whose sound starts after its picture
/// and that the encode will not pad (a compressed copy into AVI, or Custom
/// FFmpeg Arguments that own the audio), or null. Advisory only: it never
/// changes a setting or blocks a job; the worker's job log says the same.
String? lateSoundWarning(
  SourceModel? model,
  EncodingSettings settings, {
  int? startFrame,
  int? restoredStream,
  bool startWithPicture = false,
  TrackSelection selection = TrackSelection.all,
}) {
  if (model == null) return null;
  final early = lateSoundActions(model, settings,
          startFrame: startFrame,
          restoredStream: restoredStream,
          startWithPicture: startWithPicture,
          selection: selection)
      .where((l) => !l.padded)
      .toList();
  if (early.isEmpty) return null;
  final lead = early.map((l) => l.lead).reduce((a, b) => a > b ? a : b);
  final secs = lead.toStringAsFixed(2);
  final codec = model.audioStreams[early.first.stream].codec ?? 'source';
  final name = settings.container.displayName;
  if (customArgsOwnAudio(settings.customFfmpegArgs)) {
    return "This video's sound starts $secs s after its picture. $name can't "
        'store that, and a Custom FFmpeg Argument sets the audio filter or '
        'copies the audio, so the sound will play $secs s early. Without that '
        'argument (or in MKV, MP4, MOV) it stays in place.';
  }
  return "This video's sound starts $secs s after its picture. $name can't "
      'store that, so the copied $codec sound will play $secs s early. '
      'Convert (or MKV, MP4, MOV) keeps it in place.';
}
