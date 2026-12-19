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

/// Which tracks the output keeps, each audio track's own choice of Copy or
/// Convert, and this video's burn-in choice. Indices are type-relative
/// (`a:N`, `s:N`).
class TrackSelection {
  const TrackSelection({
    this.droppedAudio = const {},
    this.droppedSubtitles = const {},
    this.audioModes = const {},
    this.dropGenerated = false,
    this.burnInTrack,
  });

  /// Every track kept, every audio track in the job's mode.
  static const all = TrackSelection();

  final Set<int> droppedAudio;
  final Set<int> droppedSubtitles;

  /// Audio stream -> its own choice ([AudioMode.passthrough]: copy, or
  /// [AudioMode.convert]); absent means Output → Audio's. Kept as chosen
  /// when Output → Audio changes (the wire carries only real differences).
  final Map<int, AudioMode> audioModes;

  /// The generated subtitles are left out (they may still be burnt in).
  final bool dropGenerated;

  /// This video's burn-in, where it differs from Output → Subtitles':
  /// `generated`, `s:N` or `none`.
  final String? burnInTrack;

  /// Whether this changes nothing.
  bool get isEmpty =>
      droppedAudio.isEmpty && droppedSubtitles.isEmpty && audioModes.isEmpty && !dropGenerated && burnInTrack == null;

  bool keepsAudio(int k) => !droppedAudio.contains(k);
  bool keepsSubtitle(int k) => !droppedSubtitles.contains(k);

  /// Audio stream [k]'s mode: its own, or [global]. [AudioMode.none] when
  /// the job writes no audio.
  AudioMode audioModeOf(int k, AudioMode global) =>
      global == AudioMode.none ? AudioMode.none : (audioModes[k] ?? global);

  TrackSelection _with({
    Set<int>? droppedAudio,
    Set<int>? droppedSubtitles,
    Map<int, AudioMode>? audioModes,
    bool? dropGenerated,
    String? burnInTrack,
    bool clearBurnIn = false,
  }) =>
      TrackSelection(
        droppedAudio: droppedAudio ?? this.droppedAudio,
        droppedSubtitles: droppedSubtitles ?? this.droppedSubtitles,
        audioModes: audioModes ?? this.audioModes,
        dropGenerated: dropGenerated ?? this.dropGenerated,
        burnInTrack: clearBurnIn ? null : (burnInTrack ?? this.burnInTrack),
      );

  TrackSelection withAudioKept(int k, bool kept) =>
      _with(droppedAudio: kept ? ({...droppedAudio}..remove(k)) : {...droppedAudio, k});

  TrackSelection withSubtitleKept(int k, bool kept) =>
      _with(droppedSubtitles: kept ? ({...droppedSubtitles}..remove(k)) : {...droppedSubtitles, k});

  TrackSelection withGeneratedKept(bool kept) => _with(dropGenerated: !kept);

  /// This video's burn-in ([burnInTrack]); null follows Output → Subtitles.
  TrackSelection withBurnIn(String? track) => _with(burnInTrack: track, clearBurnIn: track == null);

  /// Audio stream [k] set to [mode] (copy or convert); null goes back to
  /// Output → Audio's.
  TrackSelection withAudioMode(int k, AudioMode? mode) {
    final modes = {...audioModes};
    if (mode == null || mode == AudioMode.none) {
      modes.remove(k);
    } else {
      modes[k] = mode;
    }
    return _with(audioModes: modes);
  }

  TrackSelection withAllAudioKept(bool kept, int count) =>
      _with(droppedAudio: kept ? const {} : {for (var k = 0; k < count; k++) k});

  TrackSelection withAllSubtitlesKept(bool kept, int count) =>
      _with(droppedSubtitles: kept ? const {} : {for (var k = 0; k < count; k++) k});

  /// The job's `droppedAudioStreams`: null (left out of the JSON) when empty.
  List<int>? get droppedAudioWire => droppedAudio.isEmpty ? null : (droppedAudio.toList()..sort());

  /// The job's `droppedSubtitleStreams`: null when empty.
  List<int>? get droppedSubtitlesWire =>
      droppedSubtitles.isEmpty ? null : (droppedSubtitles.toList()..sort());

  /// The job's `audioStreamModes` against [global]: null when nothing differs.
  /// A left-out stream's mode is sent too: the worker discards it.
  List<AudioStreamModeDto>? audioModesWire(AudioMode global) {
    final list = [
      for (final e in audioModes.entries)
        if (e.value != global && e.value != AudioMode.none && global != AudioMode.none)
          AudioStreamModeDto(stream: e.key, mode: e.value),
    ]..sort((a, b) => a.stream.compareTo(b.stream));
    return list.isEmpty ? null : list;
  }

  @override
  bool operator ==(Object other) =>
      other is TrackSelection &&
      _setEq(droppedAudio, other.droppedAudio) &&
      _setEq(droppedSubtitles, other.droppedSubtitles) &&
      dropGenerated == other.dropGenerated &&
      burnInTrack == other.burnInTrack &&
      audioModes.length == other.audioModes.length &&
      audioModes.entries.every((e) => other.audioModes[e.key] == e.value);

  @override
  int get hashCode => Object.hash(
        Object.hashAllUnordered(droppedAudio),
        Object.hashAllUnordered(droppedSubtitles),
        Object.hashAllUnordered(audioModes.entries.map((e) => Object.hash(e.key, e.value))),
        dropGenerated,
        burnInTrack,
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

/// What happens to one audio track, as Track selection shows it.
enum AudioTrackKind {
  /// Copied as it is.
  copy,

  /// Converted (its own choice or Output → Audio's).
  convert,

  /// Would be copied, but the container can't hold it: converted.
  cantCopy,

  /// Audio Restoration renders it: re-encoded.
  restored,

  /// Track selection leaves it out.
  leftOut,

  /// Output → Audio is No audio.
  none,
}

/// One audio track's result: worked out from Output → Audio, the track's
/// own choice and Audio Restoration, never stored (task #185). Twin of the
/// worker's `VideoJob::apply_track_selection`.
class AudioTrackResult {
  const AudioTrackResult(this.kind, this.label, {this.reason, this.canCopy = false, this.canConvert = false, this.changed = false});

  final AudioTrackKind kind;

  /// "Copy", "Convert → AAC 192 kb/s", "Restored → FLAC", "Left out".
  final String label;

  /// Why it is what it is, when it is not the user's choice.
  final String? reason;

  /// Whether a Copy override would hold (the container can hold it).
  final bool canCopy;

  /// Whether a Convert override makes sense (it is copied now).
  final bool canConvert;

  /// The track's own choice differs from Output → Audio's.
  final bool changed;
}

/// Whether the output's container can take a copy of audio track [a].
bool canCopyAudio(SourceAudioStream a, ContainerFormat container) =>
    a.codec != null && container.copies(a.codec!);

/// Audio track [k]'s result ([AudioTrackResult]).
AudioTrackResult audioTrackResult(
  SourceModel model,
  int k,
  TrackSelection selection,
  EncodingSettings settings, {
  int? restoredStream,
}) {
  if (settings.audioMode == AudioMode.none) {
    return const AudioTrackResult(AudioTrackKind.none, 'No audio', reason: 'Output \u2192 Audio is No audio.');
  }
  if (k == restoredStream) {
    return AudioTrackResult(AudioTrackKind.restored, 'Restored \u2192 ${settings.convertedCodecName(restored: true)}',
        reason: 'Audio Restoration re-encodes it.');
  }
  if (!selection.keepsAudio(k)) return const AudioTrackResult(AudioTrackKind.leftOut, 'Left out');
  final a = model.audioStreams[k];
  final copyable = canCopyAudio(a, settings.container);
  final own = selection.audioModes[k];
  final changed = own != null && own != settings.audioMode;
  final convert = 'Convert \u2192 ${settings.convertedCodecName()}';
  if (selection.audioModeOf(k, settings.audioMode) == AudioMode.convert) {
    return AudioTrackResult(AudioTrackKind.convert, convert, canCopy: copyable, changed: changed);
  }
  if (!copyable) {
    return AudioTrackResult(AudioTrackKind.cantCopy, convert,
        reason: '${settings.container.shortName} can\u2019t hold ${codecDisplayName(a.codec)}, so it is converted.',
        changed: changed);
  }
  return AudioTrackResult(AudioTrackKind.copy, 'Copy', canConvert: true, changed: changed);
}

/// Whether any kept track can be copied: Output → Audio's Copy when
/// possible does nothing otherwise. True with no video to judge by.
bool anyAudioCopyable(SourceModel? model, TrackSelection selection, EncodingSettings settings, {int? restoredStream}) {
  if (model == null || model.audioStreams.isEmpty) return true;
  return [
    for (var k = 0; k < model.audioStreams.length; k++)
      if (k != restoredStream && selection.keepsAudio(k) && canCopyAudio(model.audioStreams[k], settings.container)) k,
  ].isNotEmpty;
}

/// Where subtitle track [k] goes: "In the video", ".srt file", "In the video
/// + .srt", "Left out", "Not written", or why an image track is left out.
/// Twin of the worker's `subtitle_delivery::plan`.
String subtitleTrackFate(SourceSubtitleStream s, int k, TrackSelection selection, EncodingSettings settings) {
  if (!selection.keepsSubtitle(k)) return 'Left out';
  final delivery = settings.subtitleDelivery;
  if (delivery == SubtitleDelivery.none) return 'Not written';
  final form = settings.container.subtitleForm;
  final text = isTextSubtitle(s.codec);
  final inVideo = switch (delivery) {
    SubtitleDelivery.inVideo || SubtitleDelivery.both => form == 'copy' || (form == 'movText' && text),
    SubtitleDelivery.srtFiles => !text && form == 'copy',
    SubtitleDelivery.none => false,
  };
  final srt = text && (delivery.writesSrtFiles || (delivery == SubtitleDelivery.inVideo && form == 'none'));
  if (inVideo && srt) return 'In the video + .srt';
  if (inVideo) return 'In the video';
  if (srt) return '.srt file';
  return 'Left out: an image track can\u2019t be an .srt file${form == 'copy' ? '' : ' or go into ${settings.container.shortName}'}';
}

/// Where the generated subtitles go (with Subtitle generation on).
String generatedSubtitleFate(TrackSelection selection, EncodingSettings settings) {
  if (selection.dropGenerated) return 'Left out';
  final delivery = settings.subtitleDelivery;
  final form = settings.container.subtitleForm;
  final track = delivery.putsInVideo && form != 'none';
  final srt = delivery.writesSrtFiles || (delivery == SubtitleDelivery.inVideo && form == 'none');
  if (track && srt) return 'In the video + .srt';
  if (track) return 'In the video';
  if (srt) return '.srt file';
  return 'Not written';
}

/// ISO 639-2 B and T spellings of one language.
const _bT = {
  'alb': 'sqi', 'arm': 'hye', 'baq': 'eus', 'bur': 'mya', 'chi': 'zho', 'cze': 'ces', 'dut': 'nld',
  'fre': 'fra', 'geo': 'kat', 'ger': 'deu', 'gre': 'ell', 'ice': 'isl', 'mac': 'mkd', 'mao': 'mri',
  'may': 'msa', 'per': 'fas', 'rum': 'ron', 'slo': 'slk', 'tib': 'bod', 'wel': 'cym',
};

/// Whether two language tags name one language. Twin of the worker's
/// `subtitle_delivery::same_language`.
bool sameLanguage(String? a, String? b) {
  if (a == null || b == null) return false;
  final x = a.trim().toLowerCase(), y = b.trim().toLowerCase();
  return x == y || _bT[x] == y || _bT[y] == x;
}

/// What is burnt into this video's picture: `generated`, `s:N`, a file
/// (`file`), or null. Twin of the worker's burn choice in
/// `subtitle_delivery::plan`.
String? burntInTrack(SourceModel? model, TrackSelection selection, EncodingSettings settings, {required bool generating}) {
  final subs = model?.subtitleStreams ?? const <SourceSubtitleStream>[];
  bool text(int k) => k < subs.length && isTextSubtitle(subs[k].codec);
  final own = selection.burnInTrack;
  if (own != null) {
    if (own == 'none') return null;
    if (own == 'generated') return generating ? own : null;
    final k = int.tryParse(own.replaceFirst('s:', ''));
    return k != null && text(k) ? own : null;
  }
  switch (settings.burnIn) {
    case BurnInChoice.off:
      return null;
    case BurnInChoice.generated:
      return generating ? 'generated' : null;
    case BurnInChoice.file:
      return (settings.burnInFile ?? '').trim().isEmpty ? null : 'file';
    case BurnInChoice.sourceLanguage:
      final matching = [
        for (var k = 0; k < subs.length; k++)
          if (text(k) && sameLanguage(subs[k].language, settings.burnInLanguage)) k,
      ];
      if (matching.isEmpty) return null;
      final forced = matching.where((k) => subs[k].forced);
      return 's:${forced.isNotEmpty ? forced.first : matching.first}';
  }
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
      : keptAudio
          .where((k) => audioTrackResult(model, k, selection, settings, restoredStream: restoredStream).kind != AudioTrackKind.copy)
          .length;
  final mixed = converted > 0 && converted < keptAudio.length;
  if (keptAudio.length == audio && keptSubs.length == subs && !mixed) return 'All tracks kept';
  final parts = <String>[
    if (audio > 0) 'Audio ${keptAudio.length} of $audio${mixed ? ' ($converted converted)' : ''}',
    if (subs > 0) 'Subtitles ${keptSubs.length} of $subs',
  ];
  final silent = audio > 0 && (keptAudio.isEmpty || settings.audioMode == AudioMode.none);
  return '${parts.join(' · ')}${silent ? ' · silent' : ''}';
}
