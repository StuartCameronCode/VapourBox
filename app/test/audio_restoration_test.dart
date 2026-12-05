// Audio restoration's model, converter and wiring — the parts that run without
// a worker. The generated arguments are checked against the worker itself in
// integration_audio_plan_test.dart, and the audio in
// integration_audio_restoration_test.dart (heavy).

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:vapourbox/models/audio_restoration_parameters.dart';
import 'package:vapourbox/models/filter_schema.dart';
import 'package:vapourbox/models/parameter_converter.dart';
import 'package:vapourbox/models/processing_pipeline.dart';
import 'package:vapourbox/models/processing_preset.dart';
import 'package:vapourbox/models/progress_info.dart';

const _everything = AudioRestorationParameters(
  enabled: true,
  streamIndex: 1,
  channelFix: ChannelFix.rightOnly,
  stereoAlign: true,
  offsetMs: -120,
  startWithPicture: true,
  driftCorrection: true,
  driftMaxPercent: 0.3,
  declip: true,
  declick: true,
  declickThreshold: 3.5,
  humRemoval: true,
  humFrequency: HumFrequency.hz60,
  humMethod: HumMethod.tracking,
  rumbleFilter: true,
  rumbleCutoffHz: 60,
  denoise: true,
  denoiseStrength: 18,
  deepFilter: true,
  deepFilterAttenuation: 30,
  uvrDenoise: true,
  uvrDenoiseAttenuation: 18,
  loudnessNormalize: true,
  loudnessTarget: -23,
  limiter: true,
  limiterCeilingDb: -2,
);

void main() {
  test('the JSON is what the worker reads', () {
    // The same names and values as the worker's json_names_match_the_app.
    final json = _everything.toJson();
    expect(json['channelFix'], 'rightOnly');
    expect(json['humFrequency'], '60');
    expect(json['humMethod'], 'tracking');
    expect(json['offsetMs'], -120);
    expect(json['startWithPicture'], true);
    expect(json['deepFilterAttenuation'], 30);
    expect(json['uvrDenoise'], true);
    expect(json['uvrDenoiseAttenuation'], 18);
    // A pipeline saved before UVR-DeNoise existed does not run it.
    expect(AudioRestorationParameters.fromJson(const {'enabled': true}).uvrDenoise, isFalse);
    expect(json.keys.toSet(), {
      'enabled', 'streamIndex', 'channelFix', 'stereoAlign', 'offsetMs', 'startWithPicture',
      'driftCorrection',
      'driftMaxPercent', 'declip', 'declick', 'declickThreshold', 'humRemoval',
      'humFrequency', 'humMethod', 'rumbleFilter', 'rumbleCutoffHz', 'denoise',
      'denoiseStrength', 'deepFilter', 'deepFilterAttenuation',
      'uvrDenoise', 'uvrDenoiseAttenuation',
      'loudnessNormalize', 'loudnessTarget', 'limiter', 'limiterCeilingDb',
    });
    for (final fix in ChannelFix.values) {
      final back = AudioRestorationParameters.fromJson(
          const AudioRestorationParameters(channelFix: ChannelFix.off)
              .copyWith(channelFix: fix)
              .toJson());
      expect(back.channelFix, fix);
    }
    expect(json['stereoAlign'], true);
    // A pipeline saved before alignment existed does not align.
    expect(AudioRestorationParameters.fromJson(const {'enabled': true}).stereoAlign, isFalse);
    // A pipeline saved before the hum method existed keeps the notches.
    expect(AudioRestorationParameters.fromJson(const {'humRemoval': true}).humMethod, HumMethod.notch);
    expect(AudioRestorationParameters.fromJson(const {'humMethod': 'later'}).humMethod, HumMethod.notch);
    for (final m in HumMethod.values) {
      expect(AudioRestorationParameters.fromJson(const AudioRestorationParameters().copyWith(humMethod: m).toJson()).humMethod, m);
    }
    // The pipeline carries it as "audio", which the worker's pipeline reads.
    final pipeline = const ProcessingPipeline(audio: _everything).toJson();
    expect((pipeline['audio'] as Map)['offsetMs'], -120);
    expect(ProcessingPipeline.fromJson(jsonDecode(jsonEncode(pipeline))).audio.toJson(),
        _everything.toJson());
  });

  test('the converter round-trips every field', () {
    final dynamic = ParameterConverter.fromAudioRestoration(_everything);
    expect(dynamic.filterId, 'audio_restoration');
    expect(ParameterConverter.toAudioRestoration(dynamic).toJson(), _everything.toJson());
    // And through a whole pipeline.
    final back = ParameterConverter.toPipeline(
        ParameterConverter.fromPipeline(const ProcessingPipeline(audio: _everything)));
    expect(back.audio.toJson(), _everything.toJson());
  });

  test('every converter value is a schema parameter with a valid value', () {
    final schema = FilterSchema.fromJson(jsonDecode(
            File('assets/filters/core/audio_restoration.json').readAsStringSync())
        as Map<String, dynamic>);
    final values = ParameterConverter.fromAudioRestoration(_everything).values;
    for (final entry in values.entries) {
      final def = schema.parameters[entry.key];
      expect(def, isNotNull, reason: '${entry.key} is not in the schema');
      if (def!.options != null) {
        expect(def.options, contains(entry.value), reason: entry.key);
      }
    }
    // Every visible schema parameter is something the converter sets.
    for (final id in schema.parameters.keys) {
      if (id == 'enabled' || id == 'method') continue;
      expect(values.containsKey(id), isTrue, reason: '$id is never converted');
    }
  });

  test('a pass switched on with nothing in it does nothing', () {
    const on = AudioRestorationParameters(enabled: true);
    expect(on.hasEffect, isFalse);
    expect(on.summary, 'Nothing selected');
    expect(const AudioRestorationParameters().summary, 'Off');
    expect(on.copyWith(offsetMs: 40).hasEffect, isTrue);
    expect(on.copyWith(offsetMs: 40).summary, 'Sync +40 ms');
    expect(_everything.summary, 'Align channels, Channels +12');
    expect(on.copyWith(uvrDenoise: true).hasEffect, isTrue);
    expect(on.copyWith(uvrDenoise: true).summary, 'UVR-DeNoise');
    expect(on.copyWith(stereoAlign: true).hasEffect, isTrue);
  });

  test('stereo alignment is opt-in only (task #151)', () {
    // No built-in preset ticks it (or switches the pass on at all).
    for (final preset in ProcessingPreset.builtInPresets()) {
      expect(preset.pipeline.audio.stereoAlign, isFalse, reason: preset.name);
      expect(preset.pipeline.audio.enabled, isFalse, reason: preset.name);
    }
    // The schema's default is off, and switching the pass on leaves it off.
    final schema = FilterSchema.fromJson(
        jsonDecode(File('assets/filters/core/audio_restoration.json').readAsStringSync()));
    expect(schema.parameters['stereoAlign']!.defaultValue, false);
    const off = ProcessingPipeline();
    expect(off.togglePass(PassType.audioRestoration, true).audio.stereoAlign, isFalse);
  });

  test('it is not a picture pass', () {
    const p = ProcessingPipeline(audio: _everything);
    expect(p.enabledPasses, isNot(contains(PassType.audioRestoration)));
    expect(p.isPassEnabled(PassType.audioRestoration), isTrue);
    expect(p.enabledPassCount - p.videoPassCount, 1);
    // Toggling keeps every setting.
    final off = p.togglePass(PassType.audioRestoration, false);
    expect(off.audio.enabled, isFalse);
    expect(off.togglePass(PassType.audioRestoration, true).audio.toJson(),
        _everything.toJson());
  });

  test('DeepFilterNet is offered when speech enhancement is switched on', () {
    expect(deepFilterChosen('audio_restoration', {'deepFilter': false}, {'deepFilter': true}), isTrue);
    expect(deepFilterChosen('audio_restoration', {'deepFilter': true}, {'deepFilter': true}), isFalse);
    expect(deepFilterChosen('audio_restoration', {}, {'denoise': true}), isFalse);
    expect(deepFilterChosen('noise_reduction', {}, {'deepFilter': true}), isFalse);
    expect(deepFilterNetAddonId, 'deepfilternet');
    expect(File('assets/addons/$deepFilterNetAddonId.json').existsSync(), isTrue);
  });

  test('UVR-DeNoise-Lite is offered when soundtrack noise removal is switched on', () {
    expect(uvrDenoiseChosen('audio_restoration', {'uvrDenoise': false}, {'uvrDenoise': true}), isTrue);
    expect(uvrDenoiseChosen('audio_restoration', {'uvrDenoise': true}, {'uvrDenoise': true}), isFalse);
    expect(uvrDenoiseChosen('audio_restoration', {}, {'deepFilter': true}), isFalse);
    expect(uvrDenoiseChosen('noise_reduction', {}, {'uvrDenoise': true}), isFalse);
    expect(uvrDenoiseAddonId, 'audio-uvr-denoise');
    final manifest = jsonDecode(File('assets/addons/$uvrDenoiseAddonId.json').readAsStringSync())
        as Map<String, dynamic>;
    // The prompt installs the AI runtime first, through `requires`.
    expect(manifest['requires'], ['ai-runtime']);
    // The model's default limit is the worker's, and no preset ticks it.
    final rust = File('../worker/src/models/audio_restoration_parameters.rs').readAsStringSync();
    final workerDefault =
        int.parse(RegExp(r'UVR_DENOISE_DEFAULT_ATTENUATION: u32 = (\d+);').firstMatch(rust)!.group(1)!);
    expect(workerDefault, 9, reason: 'the measured default (docs/reports/issue-164-uvr-denoise-addon)');
    expect(const AudioRestorationParameters().uvrDenoiseAttenuation, workerDefault);
    final schema = FilterSchema.fromJson(
        jsonDecode(File('assets/filters/core/audio_restoration.json').readAsStringSync()));
    expect(schema.parameters['uvrDenoiseAttenuation']!.defaultValue, workerDefault);
    expect(schema.parameters['uvrDenoise']!.defaultValue, false);
    for (final preset in ProcessingPreset.builtInPresets()) {
      expect(preset.pipeline.audio.uvrDenoise, isFalse, reason: preset.name);
    }
  });

  test('the audio phase is its own progress phase', () {
    const p = ProgressInfo(frame: 40, totalFrames: 100, fps: 0, eta: 0, phase: 'audio');
    expect(p.isAudioPhase, isTrue);
    expect(p.isEncodingPhase, isFalse);
  });
}
