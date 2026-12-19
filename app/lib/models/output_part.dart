/// The pass list's Output stage (task #185, planned as task #186): what the
/// Settings dialog's Output tab held, as five rows. What a preset saves
/// (`EncodingSettings`) is in the pass list; what belongs to the computer
/// stays in Settings.
library;

import 'package:path/path.dart' as p;

import '../services/whats_new_service.dart';
import 'encoding_settings.dart';
import 'video_job.dart';

/// One row of the Output stage. No row has a switch: output always applies.
enum OutputPart {
  /// Container, output directory, filename pattern, the output file.
  file('File & container'),

  /// Codec, encoder speed, quality, ProRes options.
  videoCodec('Video codec'),

  /// Chroma subsampling and its warnings.
  colourFormat('Colour format'),

  /// How audio tracks are written: copied when possible, all converted,
  /// or none; the codec for converted tracks.
  audio('Audio'),

  /// Where subtitle tracks go, and what is burnt in (task #185).
  subtitles('Subtitles'),

  /// Custom FFmpeg arguments, custom VapourSynth, the VapourSynth cache.
  /// Shown in advanced mode only.
  advanced('Advanced');

  const OutputPart(this.title);

  final String title;

  /// The release the Output stage first shipped in: its header carries a NEW
  /// badge until the next minor update, so users find where the settings
  /// went.
  static const sinceAppVersion = '1.11.0';

  /// Whether a codec is new since the last update: badges the Video codec
  /// row and the Output stage header (it used to badge Settings → Output).
  static bool get isCodecNew =>
      VideoCodec.values.any((c) => WhatsNewService.instance.isNew(c.sinceAppVersion));

  /// Whether the Output stage header carries a NEW badge.
  static bool get isStageNew => WhatsNewService.instance.isNew(sinceAppVersion) || isCodecNew;

  /// The row's one-line summary of [s].
  String summary(EncodingSettings s) => switch (this) {
        OutputPart.file => [
            s.container.shortName,
            s.outputDirectory == null ? 'same folder' : p.basename(s.outputDirectory!),
            s.filenamePattern.replaceAll('{input_filename}', '{name}'),
          ].join(' · '),
        OutputPart.videoCodec => _videoSummary(s),
        OutputPart.audio => switch (s.audioMode) {
            AudioMode.passthrough => 'Copy when possible · else ${_codecSummary(s)}',
            AudioMode.convert => 'Convert all · ${_codecSummary(s)}',
            AudioMode.none => 'No audio',
          },
        OutputPart.subtitles => s.subtitleSummary,
        OutputPart.colourFormat => s.chromaSubsampling.label,
        OutputPart.advanced => _advancedSummary(s),
      };

  static String _videoSummary(EncodingSettings s) {
    final codec = s.codec;
    final parts = <String>[codec.displayName];
    final presets = codec.availablePresets;
    if (presets != null) {
      final preset = presets.contains(s.encoderPreset) ? s.encoderPreset : codec.defaultPreset;
      parts.add(codec.presetLabel(preset));
    }
    if (codec.hasQualityControl) {
      final kbps = s.videoBitrateKbps;
      final videotoolbox = codec == VideoCodec.h264Videotoolbox || codec == VideoCodec.h265Videotoolbox;
      parts.add(videotoolbox && kbps != null ? '${(kbps / 1000).toStringAsFixed(0)} Mb/s' : 'CRF ${s.quality}');
    }
    return parts.join(' · ');
  }

  static String _codecSummary(EncodingSettings s) =>
      s.audioCodecAuto ? 'Automatic (${s.convertedCodecName()})' : s.convertedCodecName();

  static String _advancedSummary(EncodingSettings s) {
    final set = [
      if (s.customFfmpegArgs.trim().isNotEmpty) 'Custom FFmpeg args',
      if (s.customVapoursynth.trim().isNotEmpty) 'Custom VapourSynth',
      if (s.maxCacheSizeMb != null && s.maxCacheSizeMb! > 0) 'Cache ${s.maxCacheSizeMb} MB',
    ];
    return set.isEmpty ? 'None set' : set.join(' · ');
  }
}
