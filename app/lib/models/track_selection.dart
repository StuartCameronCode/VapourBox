/// Track selection (task #185, issue #293): which of a video's audio and
/// subtitle tracks the output keeps, and whether each audio track is copied
/// or converted.
///
/// Per video, never per preset (it lives on `QueueItem`, like the pitch
/// factor file), sent in the job as `droppedAudioStreams`,
/// `droppedSubtitleStreams` and `audioStreamModes`. The worker normalises it
/// (`VideoJob::apply_track_selection`) and is the one decision of what the
/// encode does with each stream; this file only says what the panel shows.
library;

import 'encoding_settings.dart';
import 'source_model.dart';
import 'video_job.dart';

/// Which tracks the output keeps, and each audio track's own mode where it
/// differs from Output → Audio. Indices are type-relative (`a:N`, `s:N`).
class TrackSelection {
  const TrackSelection({
    this.droppedAudio = const {},
    this.droppedSubtitles = const {},
    this.audioModes = const {},
  });

  /// Every track kept, every audio track in the job's mode.
  static const all = TrackSelection();

  final Set<int> droppedAudio;
  final Set<int> droppedSubtitles;

  /// Audio stream -> its own mode ([AudioMode.passthrough] or
  /// [AudioMode.convert]); absent means Output → Audio's.
  final Map<int, AudioMode> audioModes;

  /// Whether this changes nothing.
  bool get isEmpty => droppedAudio.isEmpty && droppedSubtitles.isEmpty && audioModes.isEmpty;

  bool keepsAudio(int k) => !droppedAudio.contains(k);
  bool keepsSubtitle(int k) => !droppedSubtitles.contains(k);

  /// Audio stream [k]'s mode: its own, or [global]. [AudioMode.none] when
  /// the job writes no audio.
  AudioMode audioModeOf(int k, AudioMode global) =>
      global == AudioMode.none ? AudioMode.none : (audioModes[k] ?? global);

  TrackSelection withAudioKept(int k, bool kept) => TrackSelection(
        droppedAudio: kept ? ({...droppedAudio}..remove(k)) : {...droppedAudio, k},
        droppedSubtitles: droppedSubtitles,
        audioModes: audioModes,
      );

  TrackSelection withSubtitleKept(int k, bool kept) => TrackSelection(
        droppedAudio: droppedAudio,
        droppedSubtitles: kept ? ({...droppedSubtitles}..remove(k)) : {...droppedSubtitles, k},
        audioModes: audioModes,
      );

  /// Audio stream [k] set to [mode]; an override equal to [global] is not
  /// kept, so the job carries only real differences.
  TrackSelection withAudioMode(int k, AudioMode mode, AudioMode global) {
    final modes = {...audioModes};
    if (mode == global || mode == AudioMode.none) {
      modes.remove(k);
    } else {
      modes[k] = mode;
    }
    return TrackSelection(droppedAudio: droppedAudio, droppedSubtitles: droppedSubtitles, audioModes: modes);
  }

  TrackSelection withAllAudioKept(bool kept, int count) => TrackSelection(
        droppedAudio: kept ? const {} : {for (var k = 0; k < count; k++) k},
        droppedSubtitles: droppedSubtitles,
        audioModes: audioModes,
      );

  TrackSelection withAllSubtitlesKept(bool kept, int count) => TrackSelection(
        droppedAudio: droppedAudio,
        droppedSubtitles: kept ? const {} : {for (var k = 0; k < count; k++) k},
        audioModes: audioModes,
      );

  /// The selection after Output → Audio became [global]: an override that
  /// now equals it goes (it would change nothing).
  TrackSelection normalizedFor(AudioMode global) => TrackSelection(
        droppedAudio: droppedAudio,
        droppedSubtitles: droppedSubtitles,
        audioModes: {
          for (final e in audioModes.entries)
            if (e.value != global && e.value != AudioMode.none) e.key: e.value,
        },
      );

  /// The job's `droppedAudioStreams`: null (left out of the JSON) when empty.
  List<int>? get droppedAudioWire => droppedAudio.isEmpty ? null : (droppedAudio.toList()..sort());

  /// The job's `droppedSubtitleStreams`: null when empty.
  List<int>? get droppedSubtitlesWire =>
      droppedSubtitles.isEmpty ? null : (droppedSubtitles.toList()..sort());

  /// The job's `audioStreamModes` against [global]: null when nothing differs.
  /// A left-out stream's mode is sent too: the worker discards it, unless the
  /// stream is the one Audio Restoration restores, which is always kept.
  List<AudioStreamModeDto>? audioModesWire(AudioMode global) {
    final list = [
      for (final e in normalizedFor(global).audioModes.entries)
        AudioStreamModeDto(stream: e.key, mode: e.value),
    ]..sort((a, b) => a.stream.compareTo(b.stream));
    return list.isEmpty ? null : list;
  }

  @override
  bool operator ==(Object other) =>
      other is TrackSelection &&
      _setEq(droppedAudio, other.droppedAudio) &&
      _setEq(droppedSubtitles, other.droppedSubtitles) &&
      audioModes.length == other.audioModes.length &&
      audioModes.entries.every((e) => other.audioModes[e.key] == e.value);

  @override
  int get hashCode => Object.hash(
        Object.hashAllUnordered(droppedAudio),
        Object.hashAllUnordered(droppedSubtitles),
        Object.hashAllUnordered(audioModes.entries.map((e) => Object.hash(e.key, e.value))),
      );

  static bool _setEq(Set<int> a, Set<int> b) => a.length == b.length && a.containsAll(b);
}

/// What identifies a video's track list for "Apply to other videos with
/// these tracks": per audio track its codec, channels and language, per
/// subtitle track its codec and language, in order. Episodes of one series
/// match; a different release of the same film usually doesn't.
class TrackSignature {
  TrackSignature(SourceModel model)
      : _audio = [
          for (final a in model.audioStreams) '${a.codec}|${a.channels}|${a.language}',
        ],
        _subtitles = [
          for (final s in model.subtitleStreams) '${s.codec}|${s.language}',
        ];

  final List<String> _audio;
  final List<String> _subtitles;

  /// Whether the video has any track to select.
  bool get hasTracks => _audio.isNotEmpty || _subtitles.isNotEmpty;

  @override
  bool operator ==(Object other) =>
      other is TrackSignature && _listEq(_audio, other._audio) && _listEq(_subtitles, other._subtitles);

  @override
  int get hashCode => Object.hash(Object.hashAll(_audio), Object.hashAll(_subtitles));

  static bool _listEq(List<String> a, List<String> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}

/// Text subtitle codecs, which MP4/MOV take as mov_text. A twin of the
/// worker's `PipelineExecutor::is_text_subtitle`, which decides; this only
/// says so on the row.
const textSubtitleCodecs = {
  'subrip', 'srt', 'ass', 'ssa', 'mov_text', 'text', 'webvtt', //
  'subviewer', 'subviewer1', 'microdvd', 'stl',
};

bool isTextSubtitle(String? codec) => codec != null && textSubtitleCodecs.contains(codec);

const _codecNames = {
  'aac': 'AAC',
  'ac3': 'AC-3',
  'eac3': 'E-AC-3',
  'dts': 'DTS',
  'truehd': 'TrueHD',
  'mp3': 'MP3',
  'mp2': 'MP2',
  'mp1': 'MP1',
  'flac': 'FLAC',
  'opus': 'Opus',
  'vorbis': 'Vorbis',
  'alac': 'ALAC',
  'pcm_s16le': 'PCM 16-bit',
  'pcm_s16be': 'PCM 16-bit',
  'pcm_s24le': 'PCM 24-bit',
  'pcm_s24be': 'PCM 24-bit',
  'pcm_s32le': 'PCM 32-bit',
  'pcm_f32le': 'PCM float',
  'pcm_u8': 'PCM 8-bit',
  'pcm_dvd': 'LPCM',
  'pcm_bluray': 'LPCM',
  'subrip': 'SRT',
  'ass': 'ASS',
  'ssa': 'SSA',
  'mov_text': 'MP4 text',
  'webvtt': 'WebVTT',
  'hdmv_pgs_subtitle': 'PGS',
  'dvd_subtitle': 'VobSub',
  'dvb_subtitle': 'DVB',
  'dvb_teletext': 'Teletext',
  'xsub': 'XSUB',
  'eia_608': 'CEA-608',
};

/// A codec's name as people know it ("AC-3", "PGS"); the codec in capitals
/// when unknown.
String codecDisplayName(String? codec) =>
    codec == null ? 'Unknown codec' : (_codecNames[codec] ?? codec.toUpperCase());

const _languages = {
  'eng': 'English', 'en': 'English', 'fre': 'French', 'fra': 'French', 'fr': 'French',
  'ger': 'German', 'deu': 'German', 'de': 'German', 'spa': 'Spanish', 'es': 'Spanish',
  'ita': 'Italian', 'it': 'Italian', 'jpn': 'Japanese', 'ja': 'Japanese',
  'chi': 'Chinese', 'zho': 'Chinese', 'zh': 'Chinese', 'kor': 'Korean', 'ko': 'Korean',
  'por': 'Portuguese', 'pt': 'Portuguese', 'rus': 'Russian', 'ru': 'Russian',
  'dut': 'Dutch', 'nld': 'Dutch', 'nl': 'Dutch', 'swe': 'Swedish', 'sv': 'Swedish',
  'nor': 'Norwegian', 'nob': 'Norwegian', 'dan': 'Danish', 'da': 'Danish',
  'fin': 'Finnish', 'fi': 'Finnish', 'pol': 'Polish', 'pl': 'Polish',
  'cze': 'Czech', 'ces': 'Czech', 'hun': 'Hungarian', 'gre': 'Greek', 'ell': 'Greek',
  'tur': 'Turkish', 'ara': 'Arabic', 'heb': 'Hebrew', 'hin': 'Hindi', 'tha': 'Thai',
  'vie': 'Vietnamese', 'ind': 'Indonesian', 'may': 'Malay', 'msa': 'Malay',
  'ukr': 'Ukrainian', 'rum': 'Romanian', 'ron': 'Romanian', 'cat': 'Catalan',
  'ice': 'Icelandic', 'isl': 'Icelandic', 'wel': 'Welsh', 'cym': 'Welsh',
  'gle': 'Irish', 'gla': 'Gaelic', 'lat': 'Latin', 'zxx': 'No language',
};

/// A track's language for display; "Unknown language" when untagged or
/// `und`, and the code itself when not in the list.
String languageName(String? code) {
  if (code == null || code.isEmpty || code == 'und') return 'Unknown language';
  return _languages[code.toLowerCase()] ?? code;
}

/// "Mono", "Stereo", "5.1", or "N ch".
String channelsLabel(SourceAudioStream a) {
  final layout = a.channelLayout;
  if (layout != null && RegExp(r'^\d\.\d').hasMatch(layout)) return layout.split('(').first;
  return switch (a.channels) {
    null => '',
    1 => 'Mono',
    2 => 'Stereo',
    6 => '5.1',
    8 => '7.1',
    final n => '$n ch',
  };
}

/// An audio track's detail line: "AC-3 · 5.1 · 48 kHz · 448 kb/s".
String describeAudio(SourceAudioStream a) {
  final codec = codecDisplayName(a.codec);
  final profile = a.profile;
  final parts = <String>[
    if (profile != null && !codec.contains(profile) && profile != 'LC') '$codec $profile' else codec,
    channelsLabel(a),
    if (a.sampleRate != null) '${_khz(a.sampleRate!)} kHz',
    if (a.bitRate != null && a.bitRate! > 0) '${(a.bitRate! / 1000).round()} kb/s',
  ];
  return parts.where((p) => p.isNotEmpty).join(' · ');
}

/// A subtitle track's detail line: "SRT · text" / "PGS · image".
String describeSubtitle(SourceSubtitleStream s) =>
    '${codecDisplayName(s.codec)} · ${isTextSubtitle(s.codec) ? 'text' : 'image'}';

String _khz(int rate) {
  final k = rate / 1000;
  return k == k.roundToDouble() ? k.round().toString() : k.toStringAsFixed(1);
}

/// What the encode writes for audio track [k], for its detail line:
/// "copied", "AAC 192 kb/s", "restored, FLAC".
String audioOutcome(int k, TrackSelection selection, EncodingSettings settings, {int? restoredStream}) {
  final mode = selection.audioModeOf(k, settings.audioMode);
  final convert = '${settings.audioCodec.shortName}'
      '${settings.audioCodec.isLossless ? '' : ' ${settings.audioQuality.bitrate} kb/s'}';
  if (k == restoredStream) {
    if (mode == AudioMode.convert) return 'restored, $convert';
    final codec = (settings.codec.isProRes || settings.codec.isUncompressed) ? 'pcm_s24le' : settings.container.restoredPassthrough;
    return 'restored, ${codecDisplayName(codec)}';
  }
  return mode == AudioMode.convert ? convert : 'copied';
}

/// The streams a run would copy that the container can't hold (DTS into
/// MP4): kept, copied (their own mode or Output → Audio's) and not the
/// restored one. What the pre-run check offers to convert.
List<int> uncopyableAudioStreams(
  SourceModel model,
  TrackSelection selection,
  EncodingSettings settings, {
  int? restoredStream,
}) {
  if (settings.audioMode == AudioMode.none) return const [];
  final streams = model.audioStreams;
  return [
    for (var k = 0; k < streams.length; k++)
      if (k != restoredStream &&
          selection.keepsAudio(k) &&
          selection.audioModeOf(k, settings.audioMode) == AudioMode.passthrough &&
          streams[k].codec != null &&
          !settings.container.copies(streams[k].codec!))
        k,
  ];
}

/// Why subtitle track [s] can't go into the output's container, or null:
/// AVI holds none, MP4/MOV only text (as mov_text). The encode already
/// leaves such a track out; the row says so.
String? subtitleUnavailableReason(SourceSubtitleStream s, ContainerFormat container) {
  return switch (container.subtitleForm) {
    'none' => '${container.shortName} can\u2019t hold subtitle tracks.',
    'movText' when !isTextSubtitle(s.codec) =>
      'Image subtitles can\u2019t go into ${container.shortName} (text only), so this track is left out.',
    _ => null,
  };
}

/// The row summary: "All tracks kept", or "Audio 2 of 3 (1 converted) ·
/// Subtitles 1 of 3", with "· silent" when no audio is kept.
String describeTrackSelection(SourceModel? model, TrackSelection selection, EncodingSettings settings,
    {int? restoredStream}) {
  if (model == null) return 'Select a video to see its tracks';
  final audio = model.audioStreams.length;
  final subs = model.subtitleStreams.length;
  if (audio == 0 && subs == 0) return 'No audio or subtitle tracks';
  final keptAudio = [for (var k = 0; k < audio; k++) if (selection.keepsAudio(k) || k == restoredStream) k];
  final keptSubs = [for (var k = 0; k < subs; k++) if (selection.keepsSubtitle(k)) k];
  final converted = settings.audioMode == AudioMode.none
      ? 0
      : keptAudio.where((k) => selection.audioModeOf(k, settings.audioMode) == AudioMode.convert).length;
  final mixed = converted > 0 && converted < keptAudio.length;
  if (keptAudio.length == audio && keptSubs.length == subs && !mixed) return 'All tracks kept';
  final parts = <String>[
    if (audio > 0) 'Audio ${keptAudio.length} of $audio${mixed ? ' ($converted converted)' : ''}',
    if (subs > 0) 'Subtitles ${keptSubs.length} of $subs',
  ];
  final silent = audio > 0 && (keptAudio.isEmpty || settings.audioMode == AudioMode.none);
  return '${parts.join(' · ')}${silent ? ' · silent' : ''}';
}
