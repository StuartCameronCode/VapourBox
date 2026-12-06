import 'package:json_annotation/json_annotation.dart';

import 'video_job.dart' show ContainerFormat;

part 'audio_restoration_parameters.g.dart';

/// The add-on speech enhancement runs (`assets/addons/deepfilternet.json`).
const deepFilterNetAddonId = 'deepfilternet';

/// The add-on soundtrack noise removal runs (`assets/addons/audio-uvr-denoise.json`);
/// it requires the AI runtime, which the prompt installs first.
const uvrDenoiseAddonId = 'audio-uvr-denoise';

/// Whether an edit to [filterId]'s values switches soundtrack noise removal
/// on — the moment the UVR-DeNoise-Lite add-on is offered.
bool uvrDenoiseChosen(
  String filterId,
  Map<String, dynamic> oldValues,
  Map<String, dynamic> newValues,
) =>
    filterId == 'audio_restoration' &&
    newValues['uvrDenoise'] == true &&
    oldValues['uvrDenoise'] != true;

/// Whether an edit to [filterId]'s values switches speech enhancement on —
/// the moment the DeepFilterNet add-on is offered.
bool deepFilterChosen(
  String filterId,
  Map<String, dynamic> oldValues,
  Map<String, dynamic> newValues,
) =>
    filterId == 'audio_restoration' &&
    newValues['deepFilter'] == true &&
    oldValues['deepFilter'] != true;

/// The video start offset (seconds) from which the pass list suggests Audio
/// Restoration for "start the sound with the picture". ffmpeg's own MPEG-TS
/// muxer leaves 10-21 ms between streams, which is not worth a badge;
/// broadcast captures measured 1.0-1.3 s (docs/reports/2026-11-video-start-offset).
const double videoStartSuggestThreshold = 0.25;

/// What the Audio Restoration panel says about a source whose sound starts
/// before its picture, or null when they start together. Informational
/// only: it never ticks the step, and it never suggests the sync offset,
/// which would move the sound against the picture.
///
/// For a [container] that cannot store a later video start (AVI) it says that
/// the output starts both with the picture and leaves the gap's sound out,
/// as the worker does (`VideoJob::lead_sound_left_out`, task #30).
String? videoStartNotice(double videoStartOffset, {ContainerFormat? container}) {
  if (videoStartOffset <= 0) return null;
  final secs = videoStartOffset.toStringAsFixed(2);
  if (container != null && !container.storesStreamStart) {
    return "This video's sound starts $secs s before its picture. "
        "${container.displayName} can't store a picture that starts after its "
        'sound, so the output starts both with the picture and leaves those '
        '$secs s out. MKV, MP4 or MOV keep them, in sync.';
  }
  return "This video's sound starts $secs s before its picture. The output "
      'keeps that, in sync: sound first, the picture joining when it does in '
      'the recording. "Start the sound with the picture" drops those $secs s '
      'instead, so both start together (the sound is then re-encoded).';
}

/// What to do about the two channels of a stereo source.
enum ChannelFix {
  @JsonValue('off')
  off('Leave as is'),
  @JsonValue('auto')
  auto('Automatic (fix a silent channel)'),
  @JsonValue('leftOnly')
  leftOnly('Left channel only'),
  @JsonValue('rightOnly')
  rightOnly('Right channel only'),
  @JsonValue('mix')
  mix('Mix both channels');

  const ChannelFix(this.displayName);
  final String displayName;
}

/// Which mains frequency to notch out.
enum HumFrequency {
  @JsonValue('auto')
  auto('Automatic'),
  @JsonValue('50')
  hz50('50 Hz'),
  @JsonValue('60')
  hz60('60 Hz');

  const HumFrequency(this.displayName);
  final String displayName;
}

/// How mains hum is removed (twin of the worker's `HumMethod`).
enum HumMethod {
  /// Three fixed notches at f, 2f and 3f: the default, and what a pipeline
  /// saved before this existed means.
  @JsonValue('notch')
  notch('Fixed notches'),

  /// The worker's tracking de-hum (cathar's adaptive de-hum, task #150): up to
  /// 8 harmonics, each only where it stands out, followed as tape speed
  /// wanders, decided over the whole track.
  @JsonValue('tracking')
  tracking('Tracking');

  const HumMethod(this.displayName);
  final String displayName;
}

/// Audio restoration: the one pass that works on the soundtrack.
///
/// Rendered by the worker before the encode (`worker/src/audio_restoration.rs`);
/// nothing here reaches the VapourSynth script, and the preview is picture
/// only. Every step is off by default, so switching the pass on changes
/// nothing until a step is chosen.
@JsonSerializable()
class AudioRestorationParameters {
  final bool enabled;

  /// Which of the source's audio streams to restore (0 = the first).
  final int streamIndex;

  final ChannelFix channelFix;

  /// Move the right channel into step with the left when the two carry one
  /// mono recording slightly apart (twin of the worker's `stereo_align`,
  /// task #151). Opt-in only: never suggested, never in a preset.
  @JsonKey(defaultValue: false)
  final bool stereoAlign;

  /// Positive delays the sound, negative advances it (milliseconds).
  final int offsetMs;

  /// Drop the sound before the video's first picture, so the output starts
  /// with both (twin of the worker's `start_with_picture`). Only does
  /// anything on a source whose video starts after its audio
  /// ([VideoInfo.videoStartOffset]); without it the output keeps that
  /// layout, in sync. Never a value: the worker reads the gap from the
  /// file's timestamps.
  final bool startWithPicture;

  final bool driftCorrection;

  /// The largest drift corrected, as a percentage of the length.
  final double driftMaxPercent;

  final bool declip;
  final bool declick;

  /// adeclick threshold: lower removes more.
  final double declickThreshold;

  final bool humRemoval;
  final HumFrequency humFrequency;

  @JsonKey(defaultValue: HumMethod.notch, unknownEnumValue: HumMethod.notch)
  final HumMethod humMethod;

  final bool rumbleFilter;
  final int rumbleCutoffHz;

  final bool denoise;

  /// afftdn noise reduction in dB.
  final double denoiseStrength;

  /// DeepFilterNet speech enhancement (an add-on).
  final bool deepFilter;

  /// DeepFilterNet's attenuation limit in dB (100 = no limit).
  final int deepFilterAttenuation;

  /// Soundtrack noise removal with UVR-DeNoise-Lite (an add-on).
  final bool uvrDenoise;

  /// How far UVR-DeNoise-Lite may turn the sound down, in dB (100 = no
  /// limit). Default chosen by measurement (docs/reports/issue-164-uvr-denoise-addon),
  /// the worker's `UVR_DENOISE_DEFAULT_ATTENUATION`.
  final int uvrDenoiseAttenuation;

  final bool loudnessNormalize;

  /// Integrated loudness target, LUFS.
  final double loudnessTarget;

  final bool limiter;

  /// Limiter ceiling, dBFS.
  final double limiterCeilingDb;

  const AudioRestorationParameters({
    this.enabled = false,
    this.streamIndex = 0,
    this.channelFix = ChannelFix.off,
    this.stereoAlign = false,
    this.offsetMs = 0,
    this.startWithPicture = false,
    this.driftCorrection = false,
    this.driftMaxPercent = 0.5,
    this.declip = false,
    this.declick = false,
    this.declickThreshold = 2.0,
    this.humRemoval = false,
    this.humFrequency = HumFrequency.auto,
    this.humMethod = HumMethod.notch,
    this.rumbleFilter = false,
    this.rumbleCutoffHz = 40,
    this.denoise = false,
    this.denoiseStrength = 12.0,
    this.deepFilter = false,
    this.deepFilterAttenuation = 100,
    this.uvrDenoise = false,
    this.uvrDenoiseAttenuation = 9,
    this.loudnessNormalize = false,
    this.loudnessTarget = -16.0,
    this.limiter = false,
    this.limiterCeilingDb = -1.0,
  });

  AudioRestorationParameters copyWith({
    bool? enabled,
    int? streamIndex,
    ChannelFix? channelFix,
    bool? stereoAlign,
    int? offsetMs,
    bool? startWithPicture,
    bool? driftCorrection,
    double? driftMaxPercent,
    bool? declip,
    bool? declick,
    double? declickThreshold,
    bool? humRemoval,
    HumFrequency? humFrequency,
    HumMethod? humMethod,
    bool? rumbleFilter,
    int? rumbleCutoffHz,
    bool? denoise,
    double? denoiseStrength,
    bool? deepFilter,
    int? deepFilterAttenuation,
    bool? uvrDenoise,
    int? uvrDenoiseAttenuation,
    bool? loudnessNormalize,
    double? loudnessTarget,
    bool? limiter,
    double? limiterCeilingDb,
  }) {
    return AudioRestorationParameters(
      enabled: enabled ?? this.enabled,
      streamIndex: streamIndex ?? this.streamIndex,
      channelFix: channelFix ?? this.channelFix,
      stereoAlign: stereoAlign ?? this.stereoAlign,
      offsetMs: offsetMs ?? this.offsetMs,
      startWithPicture: startWithPicture ?? this.startWithPicture,
      driftCorrection: driftCorrection ?? this.driftCorrection,
      driftMaxPercent: driftMaxPercent ?? this.driftMaxPercent,
      declip: declip ?? this.declip,
      declick: declick ?? this.declick,
      declickThreshold: declickThreshold ?? this.declickThreshold,
      humRemoval: humRemoval ?? this.humRemoval,
      humFrequency: humFrequency ?? this.humFrequency,
      humMethod: humMethod ?? this.humMethod,
      rumbleFilter: rumbleFilter ?? this.rumbleFilter,
      rumbleCutoffHz: rumbleCutoffHz ?? this.rumbleCutoffHz,
      denoise: denoise ?? this.denoise,
      denoiseStrength: denoiseStrength ?? this.denoiseStrength,
      deepFilter: deepFilter ?? this.deepFilter,
      deepFilterAttenuation:
          deepFilterAttenuation ?? this.deepFilterAttenuation,
      uvrDenoise: uvrDenoise ?? this.uvrDenoise,
      uvrDenoiseAttenuation:
          uvrDenoiseAttenuation ?? this.uvrDenoiseAttenuation,
      loudnessNormalize: loudnessNormalize ?? this.loudnessNormalize,
      loudnessTarget: loudnessTarget ?? this.loudnessTarget,
      limiter: limiter ?? this.limiter,
      limiterCeilingDb: limiterCeilingDb ?? this.limiterCeilingDb,
    );
  }

  /// On, with at least one step chosen (twin of the worker's `has_effect`).
  bool get hasEffect =>
      enabled &&
      (channelFix != ChannelFix.off ||
          stereoAlign ||
          offsetMs != 0 ||
          startWithPicture ||
          driftCorrection ||
          declip ||
          declick ||
          humRemoval ||
          rumbleFilter ||
          denoise ||
          deepFilter ||
          uvrDenoise ||
          loudnessNormalize ||
          limiter);

  /// The steps switched on, in the order they run, for the pass row.
  List<String> get activeSteps => [
        if (stereoAlign) 'Align channels',
        if (channelFix != ChannelFix.off) 'Channels',
        if (declip) 'Declip',
        if (declick) 'Declick',
        if (rumbleFilter) 'Rumble',
        if (humRemoval) 'Hum',
        if (denoise) 'Denoise',
        if (startWithPicture) 'Start with picture',
        if (offsetMs != 0) 'Sync ${offsetMs > 0 ? '+' : ''}$offsetMs ms',
        if (driftCorrection) 'Drift',
        if (uvrDenoise) 'UVR-DeNoise',
        if (deepFilter) 'DeepFilterNet',
        if (loudnessNormalize) 'Loudness',
        if (limiter) 'Limiter',
      ];

  String get summary {
    if (!enabled) return 'Off';
    final steps = activeSteps;
    if (steps.isEmpty) return 'Nothing selected';
    if (steps.length <= 3) return steps.join(', ');
    return '${steps.take(2).join(', ')} +${steps.length - 2}';
  }

  factory AudioRestorationParameters.fromJson(Map<String, dynamic> json) =>
      _$AudioRestorationParametersFromJson(json);
  Map<String, dynamic> toJson() => _$AudioRestorationParametersToJson(this);
}
