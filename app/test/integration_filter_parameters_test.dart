// Integration test: schema-driven parameter validation for non-deinterlace filters.
// Run headless via CI: flutter test test/integration_filter_parameters_test.dart
// Script-only (no encode) — runs in the per-push CI gate.
library;

// ignore_for_file: avoid_print — these tests print diagnostics to the test log.

import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:uuid/uuid.dart';

import 'package:vapourbox/models/anti_alias_parameters.dart';
import 'package:vapourbox/models/chroma_denoise_parameters.dart';
import 'package:vapourbox/models/grain_parameters.dart';
import 'package:vapourbox/models/geometry_parameters.dart';
import 'package:vapourbox/models/chroma_fix_parameters.dart';
import 'package:vapourbox/models/color_correction_parameters.dart';
import 'package:vapourbox/models/crop_resize_parameters.dart';
import 'package:vapourbox/models/deband_parameters.dart';
import 'package:vapourbox/models/deblock_parameters.dart';
import 'package:vapourbox/models/dehalo_parameters.dart';
import 'package:vapourbox/models/descale_parameters.dart';
import 'package:vapourbox/models/descratch_parameters.dart';
import 'package:vapourbox/models/dynamic_parameters.dart';
import 'package:vapourbox/models/encoding_settings.dart';
import 'package:vapourbox/models/colorize_parameters.dart';
import 'package:vapourbox/models/face_restore_parameters.dart';
import 'package:vapourbox/models/frame_rate_parameters.dart';
import 'package:vapourbox/models/filter_schema.dart';
import 'package:vapourbox/models/noise_reduction_parameters.dart';
import 'package:vapourbox/models/parameter_converter.dart';
import 'package:vapourbox/models/processing_pipeline.dart';
import 'package:vapourbox/models/qtgmc_parameters.dart';
import 'package:vapourbox/models/sharpen_parameters.dart';
import 'package:vapourbox/models/spotless_parameters.dart';
import 'package:vapourbox/models/stabilize_parameters.dart';
import 'package:vapourbox/models/unblend_parameters.dart';
import 'package:vapourbox/models/video_job.dart';

import 'package:vapourbox/services/manifest_addon.dart';

import 'support/gpu_expectations.dart';
import 'support/vfr_fixture.dart';
import 'support/script_generation.dart';
import 'support/worker_harness.dart';

// =============================================================================
// TEST CONFIGURATION
// =============================================================================
/// Thin shim over [WorkerHarness] so the test bodies keep their `TestConfig.*`
/// call sites while paths/env resolve cross-platform.
class TestConfig {
  static String get projectRoot => WorkerHarness.repoRoot;
  static String get inputFile => WorkerHarness.inputFile;
  static String get outputDir => '${WorkerHarness.outputDir}/filter_params';
  static String get workerPath => WorkerHarness.workerPath;
  static String get depsDir => WorkerHarness.depsDir;
}

// =============================================================================
// WORKER SCRIPT GENERATION (same as qtgmc_parameters_test.dart)
// =============================================================================
// generateScriptViaWorker: support/script_generation.dart (task #84).

// =============================================================================
// SCRIPT VALUE PARSER
// =============================================================================
/// Parse `ParamName=Value` from a function call in a .vpy script.
Map<String, String> parseFilterParams(String script, String functionCall) {
  final start = script.indexOf(functionCall);
  if (start == -1) return {};
  var depth = 0, end = start;
  for (var i = start; i < script.length; i++) {
    if (script[i] == '(') depth++;
    if (script[i] == ')') { depth--; if (depth == 0) { end = i; break; } }
  }
  final call = script.substring(start, end + 1);
  final params = <String, String>{};
  final re = RegExp(r'(\w+)\s*=\s*(.+?)\s*,?\s*$', multiLine: true);
  for (final m in re.allMatches(call)) {
    var value = m.group(2)!;
    if (value.endsWith(',')) value = value.substring(0, value.length - 1).trim();
    params[m.group(1)!] = value;
  }
  return params;
}

String toPythonValue(dynamic value, ParameterType type) {
  switch (type) {
    case ParameterType.boolean: return value == true ? 'True' : 'False';
    case ParameterType.integer: return (value as num).toInt().toString();
    case ParameterType.number:
      final d = (value as num).toDouble();
      return (d == d.roundToDouble() && !d.isInfinite) ? d.toStringAsFixed(1) : d.toString();
    case ParameterType.string:
    case ParameterType.enumType: return '"$value"';
  }
}

// =============================================================================
// HELPERS
// =============================================================================
FilterSchema loadSchema(String id) => FilterSchema.fromJson(jsonDecode(
    File('${TestConfig.projectRoot}/app/assets/filters/core/$id.json').readAsStringSync())
    as Map<String, dynamic>);

/// Validate script params against a schema method's optional params.
void validateParams({
  required Map<String, String> actual,
  required FilterSchema schema,
  required MethodDefinition method,
  required Map<String, dynamic> setValues,
  Map<String, String> dynParamKeys = const {},
  Set<String> conditionallyOmitted = const {},
  Map<String, String> vsNameOverrides = const {},
}) {
  final missing = <String>[], wrongValue = <String>[];
  for (final paramId in method.parameters) {
    final paramDef = schema.parameters[paramId];
    if (paramDef == null || paramDef.optional != true) continue;
    if (conditionallyOmitted.contains(paramId)) continue;
    final vsName = vsNameOverrides[paramId] ?? paramDef.getVsName(paramId);
    final dynKey = dynParamKeys[paramId] ?? paramId;
    final value = setValues[dynKey];
    if (value == null) continue;
    if (!actual.containsKey(vsName)) { missing.add('$vsName ($paramId)'); continue; }
    final expected = toPythonValue(value, paramDef.type);
    if (actual[vsName] != expected) wrongValue.add('$vsName: expected $expected, got ${actual[vsName]}');
  }
  if (missing.isNotEmpty) { print('  MISSING: $missing'); }
  if (wrongValue.isNotEmpty) { print('  WRONG: $wrongValue'); }
  expect(missing, isEmpty, reason: 'Missing params: ${missing.join(', ')}');
  expect(wrongValue, isEmpty, reason: 'Wrong values: ${wrongValue.join('; ')}');
}

VideoJob buildJob({
  required String testName,
  QTGMCParameters? deinterlace,
  NoiseReductionParameters? noiseReduction,
  DehaloParameters? dehalo,
  DeblockParameters? deblock,
  DebandParameters? deband,
  SharpenParameters? sharpen,
  ChromaFixParameters? chromaFixes,
  ColorCorrectionParameters? colorCorrection,
  DeScratchParameters? descratch,
  SpotLessParameters? spotless,
  CropResizeParameters? cropResize,
  ChromaDenoiseParameters? chromaDenoise,
  AntiAliasParameters? antiAlias,
  StabilizeParameters? stabilize,
  GeometryParameters? geometry,
  GrainParameters? grain,
  DescaleParameters? descale,
  FaceRestoreParameters? faceRestore,
  ColorizeParameters? colorize,
  String? pitchFactorsPath,
}) => VideoJob(
  id: const Uuid().v4(),
  inputPath: TestConfig.inputFile,
  outputPath: '${TestConfig.outputDir}/$testName.mkv',
  processingPipeline: ProcessingPipeline(
    deinterlace: deinterlace ?? const QTGMCParameters(enabled: false),
    descratch: descratch ?? const DeScratchParameters(),
    spotless: spotless ?? const SpotLessParameters(),
    noiseReduction: noiseReduction ?? const NoiseReductionParameters(),
    dehalo: dehalo ?? const DehaloParameters(),
    deblock: deblock ?? const DeblockParameters(),
    deband: deband ?? const DebandParameters(),
    sharpen: sharpen ?? const SharpenParameters(),
    chromaFixes: chromaFixes ?? const ChromaFixParameters(),
    colorCorrection: colorCorrection ?? const ColorCorrectionParameters(),
    cropResize: cropResize ?? const CropResizeParameters(),
    chromaDenoise: chromaDenoise ?? const ChromaDenoiseParameters(),
    antiAlias: antiAlias ?? const AntiAliasParameters(),
    stabilize: stabilize ?? const StabilizeParameters(),
    geometry: geometry ?? const GeometryParameters(),
    grain: grain ?? const GrainParameters(),
    descale: descale ?? const DescaleParameters(),
    faceRestore: faceRestore ?? const FaceRestoreParameters(),
    colorize: colorize ?? const ColorizeParameters(),
  ),
  encodingSettings: const EncodingSettings(
    codec: VideoCodec.h264, container: ContainerFormat.mkv, audioMode: AudioMode.none,
  ),
  startFrame: 10, endFrame: 30,
  pitchFactorsPath: pitchFactorsPath,
);

/// Map NR schema param IDs to converter keys (differ in casing for ThSAD/ThSADC).
String _nrKey(String id) => switch (id) {
  'smDegrainThSad' => 'smDegrainThSAD',
  'smDegrainThSadc' => 'smDegrainThSADC',
  _ => id,
};

// =============================================================================
// TESTS
// =============================================================================
void main() {
  setUpAll(() async {
    await WorkerHarness.ensureReady();
    await Directory(TestConfig.outputDir).create(recursive: true);
    print('Project root: ${TestConfig.projectRoot}');
  });

  group('Filter Parameters End-to-End', () {
    // --- NOISE REDUCTION (SMDegrain) ---
    // Issue #312: "Restore detail after denoising" and its mode, through the
    // panel's own values and the converter, reach ContraSharpening.
    test('noise_reduction: Restore detail (ContraSharpening) and its mode', () async {
      loadSchema('noise_reduction');
      final dyn = ParameterConverter.fromNoiseReduction(
        const NoiseReductionParameters(enabled: true),
      ).withValue('contraSharpen', true).withValue('contraSharpenRep', 7);
      final typed = ParameterConverter.toNoiseReduction(dyn);
      expect(typed.contraSharpen, isTrue);
      expect(typed.contraSharpenRep, 7);
      final script = await generateScriptViaWorker(
          buildJob(testName: 'nr_contra_sharpen', noiseReduction: typed));
      expect(script, contains('_nr_presharp_src = clip'));
      expect(script,
          contains('clip = haf.ContraSharpening(clip, _nr_presharp_src, rep=7)'));

      final off = await generateScriptViaWorker(buildJob(
          testName: 'nr_contra_sharpen_off',
          noiseReduction: ParameterConverter.toNoiseReduction(
              dyn.withValue('contraSharpen', false))));
      expect(off, isNot(contains('ContraSharpening(')));
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('noise_reduction: SMDegrain params', () async {
      final schema = loadSchema('noise_reduction');
      final method = schema.methods.firstWhere((m) => m.id == 'smdegrain');
      DynamicParameters dyn = ParameterConverter.fromNoiseReduction(
        const NoiseReductionParameters(enabled: true));
      for (final pid in method.parameters) {
        final p = schema.parameters[pid];
        if (p == null || p.optional != true) continue;
        dyn = dyn.withValue(_nrKey(pid), p.defaultValue);
      }
      final typed = ParameterConverter.toNoiseReduction(dyn);
      final job = buildJob(testName: 'nr_smdegrain', noiseReduction: typed);
      print('  Generating SMDegrain script...');
      final script = await generateScriptViaWorker(job);
      expect(script, contains('haf.SMDegrain('));
      final actual = parseFilterParams(script, 'haf.SMDegrain(');
      print('  Parsed ${actual.length} params');
      validateParams(
        actual: actual, schema: schema, method: method,
        dynParamKeys: { for (final pid in method.parameters) pid: _nrKey(pid) },
        setValues: ParameterConverter.fromNoiseReduction(typed).values,
        // thSADC omitted when == thSAD; prefilter omitted when == 2
        conditionallyOmitted: {'smDegrainThSadc', 'smDegrainPrefilter'},
      );
      print('  PASS');
    }, timeout: const Timeout(Duration(minutes: 2)));

    // --- DEHALO (DeHalo_alpha) ---
    test('dehalo: DeHalo_alpha params', () async {
      final schema = loadSchema('dehalo');
      final method = schema.methods.firstWhere((m) => m.id == 'dehalo_alpha');
      DynamicParameters dyn = ParameterConverter.fromDehalo(
        const DehaloParameters(enabled: true, method: DehaloMethod.dehaloAlpha));
      for (final pid in method.parameters) {
        final p = schema.parameters[pid];
        if (p == null || p.optional != true) continue;
        dyn = dyn.withValue(pid, p.defaultValue);
      }
      final typed = ParameterConverter.toDehalo(dyn);
      final job = buildJob(testName: 'dehalo_alpha', dehalo: typed);
      print('  Generating DeHalo_alpha script...');
      final script = await generateScriptViaWorker(job);
      expect(script, contains('haf.DeHalo_alpha('));
      final actual = parseFilterParams(script, 'haf.DeHalo_alpha(');
      print('  Parsed ${actual.length} params');
      validateParams(actual: actual, schema: schema, method: method,
        setValues: ParameterConverter.fromDehalo(typed).values);
      print('  PASS');
    }, timeout: const Timeout(Duration(minutes: 2)));

    // Issue #50: FineDehalo's masking limits, contra-sharpening and edge
    // processing were never exposed. Explicit non-default values, so a
    // parameter that silently fails to reach the script is visible.
    test('dehalo: FineDehalo advanced params', () async {
      loadSchema('dehalo'); // confirm schema parses
      final typed = const DehaloParameters(
        enabled: true,
        method: DehaloMethod.fineDehalo,
        limitLow: 60,
        limitHigh: 120,
        contra: 1.2,
        excludeCloseEdges: false,
        edgeProc: 0.5,
      );
      final job = buildJob(testName: 'dehalo_fine', dehalo: typed);
      print('  Generating FineDehalo script...');
      final script = await generateScriptViaWorker(job);
      expect(script, contains('haf.FineDehalo('));
      final actual = parseFilterParams(script, 'haf.FineDehalo(');
      print('  Parsed ${actual.length} params');
      expect(actual['thlimi'], '60');
      expect(actual['thlima'], '120');
      expect(actual['contra'], '1.2');
      expect(actual['excl'], 'False');
      expect(actual['edgeproc'], '0.5');
      print('  PASS');
    }, timeout: const Timeout(Duration(minutes: 2)));

    // The "ghost" half of issue #50: Vinverse removes the comb residue a
    // deinterlacer leaves behind.
    test('dehalo: Vinverse params', () async {
      loadSchema('dehalo');
      final typed = const DehaloParameters(
        enabled: true,
        method: DehaloMethod.vinverse,
        vinverseStrength: 3.5,
        vinverseAmount: 200,
        vinverseChroma: false,
      );
      final job = buildJob(testName: 'dehalo_vinverse', dehalo: typed);
      print('  Generating Vinverse script...');
      final script = await generateScriptViaWorker(job);
      expect(script, contains('haf.Vinverse('));
      final actual = parseFilterParams(script, 'haf.Vinverse(');
      print('  Parsed ${actual.length} params');
      expect(actual['sstr'], '3.5');
      expect(actual['amnt'], '200');
      expect(actual['chroma'], 'False');
      print('  PASS');
    }, timeout: const Timeout(Duration(minutes: 2)));

    // EdgeCleaner's repair/small-particle modes are numeric enums, so they
    // arrive from the UI as strings — the converter must coerce them to ints or
    // the script gets a quoted value VapourSynth rejects.
    test('dehalo: EdgeCleaner params (numeric enums from the UI)', () async {
      final schema = loadSchema('dehalo');
      var dyn = ParameterConverter.fromDehalo(const DehaloParameters(
          enabled: true, method: DehaloMethod.edgeCleaner));
      // Exactly what the dropdown widget stores: the raw option string.
      dyn = dyn.withValue('edgeStrength', 15);
      dyn = dyn.withValue('edgeRepairMode', schema.parameters['edgeRepairMode']!.options!.first);
      dyn = dyn.withValue('edgeSmallMode', '1');
      dyn = dyn.withValue('edgeHotPixels', true);
      final typed = ParameterConverter.toDehalo(dyn);

      final job = buildJob(testName: 'dehalo_edgecleaner', dehalo: typed);
      print('  Generating EdgeCleaner script...');
      final script = await generateScriptViaWorker(job);
      expect(script, contains('haf.EdgeCleaner('));
      final actual = parseFilterParams(script, 'haf.EdgeCleaner(');
      print('  Parsed ${actual.length} params');
      expect(actual['strength'], '15');
      expect(actual['rmode'], '1', reason: 'string option must be coerced to an int');
      expect(actual['smode'], '1');
      expect(actual['hot'], 'True');
      print('  PASS');
    }, timeout: const Timeout(Duration(minutes: 2)));


    // Issue #50: picking the EEDI3 upscale used to emit a Spline36 resize --
    // the template block was a placeholder. Assert the real call reaches the
    // script, in the push gate rather than only in the nightly encode.
    test('crop_resize: EEDI3 upscale emits eedi3m with its own parameters', () async {
      loadSchema('crop_resize'); // confirm schema parses
      final typed = const CropResizeParameters(
        enabled: true,
        useIntegerUpscale: true,
        upscaleMethod: UpscaleMethod.eedi3Rpow2,
        upscaleFactor: 2,
        upscaleNsize: 4,
        upscaleNeurons: 3,
        upscaleAlpha: 0.4,
        upscaleMdis: 30,
      );
      final job = buildJob(testName: 'upscale_eedi3', cropResize: typed);
      print('  Generating EEDI3 upscale script...');
      final script = await generateScriptViaWorker(job);
      expect(script, contains('core.eedi3m.EEDI3('));
      final actual = parseFilterParams(script, 'core.eedi3m.EEDI3(');
      print('  Parsed ${actual.length} params');
      expect(actual['alpha'], '0.4');
      expect(actual['mdis'], '30');
      // The nnedi3 sclip that guides it carries the nnedi3 controls. Match the
      // assignment, not a bare `_nnedi3(` — the helper's own `def _nnedi3(` line
      // appears earlier in the script and would be found first.
      final sclip = parseFilterParams(script, 'sclip = _nnedi3(');
      expect(sclip['nsize'], '4');
      expect(sclip['nns'], '3');
      // And the half-pixel dh shift is corrected per plane.
      expect(script, contains('_upscale_fix_shift'));
      print('  PASS');
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('crop_resize: kernel tuning only reaches the kernel that reads it', () async {
      loadSchema('crop_resize');
      final job = buildJob(
        testName: 'resize_lanczos_taps',
        cropResize: const CropResizeParameters(
          enabled: true,
          resizeEnabled: true,
          targetWidth: 640,
          targetHeight: 480,
          maintainAspect: false,
          kernel: ResizeKernel.lanczos,
          lanczosTaps: 4,
          bicubicB: 0.33,
          bicubicC: 0.33,
        ),
      );
      print('  Generating Lanczos resize script...');
      final script = await generateScriptViaWorker(job);
      expect(script, contains('core.resize.Lanczos('));
      final actual = parseFilterParams(script, 'core.resize.Lanczos(');
      // filter_param_a is a float in zimg, so an integer tap count is emitted
      // as 4.0 — zimg rounds it back to an int.
      expect(actual['filter_param_a'], '4.0', reason: 'taps go in filter_param_a');
      expect(actual.containsKey('filter_param_b'), isFalse,
          reason: "Bicubic's c must not leak into a Lanczos call");
      print('  PASS');
    }, timeout: const Timeout(Duration(minutes: 2)));

    // Issue #86: Add Borders. Starts from the panel's own dynamic values, so
    // the schema keys, the converter and the Rust field names are all on the
    // trip — a name mismatch anywhere and the canvas silently stays off.
    test('crop_resize: Add Borders pads to the canvas in the chosen colour', () async {
      final schema = loadSchema('crop_resize');
      for (final key in ['padEnabled', 'padWidth', 'padHeight', 'padColor', 'padCustomColor']) {
        expect(schema.parameters.containsKey(key), isTrue, reason: '$key missing from schema');
      }
      final dyn = ParameterConverter.fromCropResize(const CropResizeParameters(enabled: true))
          .withValues({
        'cropEnabled': true,
        'cropLeft': 8,
        'cropRight': 8,
        'padEnabled': true,
        'padWidth': 720,
        'padHeight': 480,
        'padColor': 'custom',
        'padCustomColor': '#204060',
      });
      final job = buildJob(
        testName: 'add_borders',
        cropResize: ParameterConverter.toCropResize(dyn),
      );
      print('  Generating Add Borders script...');
      final script = await generateScriptViaWorker(job);
      expect(script, contains('core.std.AddBorders('));
      expect(script, contains('color=list((32, 64, 96))'));
      expect(script, contains('_canvas_w = 720'));
      expect(script, contains('_canvas_h = 480'));
      // A canvas, not a resize: the picture is never rescaled to fill it.
      expect(script, isNot(contains('width=target_w')));
      print('  PASS');
    }, timeout: const Timeout(Duration(minutes: 2)));


    // App 1.7.0: BT.601 -> BT.709 when an SD source is resized to HD. From the
    // panel's own values, so the schema key, the converter and the Rust field
    // are all on the trip. The fixture is an untagged 720x576 capture, which
    // the worker reads as BT.601 (170m).
    test('crop_resize: Convert Colour to BT.709 converts SD resized to HD', () async {
      final schema = loadSchema('crop_resize');
      expect(schema.parameters['convertToBt709']?.options, ['auto', 'on', 'off']);
      Future<String> scriptFor(String mode, {int targetHeight = 1080}) async {
        final dyn = ParameterConverter.fromCropResize(const CropResizeParameters(enabled: true))
            .withValues({
          'resizeEnabled': true,
          'targetWidth': targetHeight * 16 ~/ 9,
          'targetHeight': targetHeight,
          'convertToBt709': mode,
        });
        final job = buildJob(
          testName: 'bt709_$mode$targetHeight',
          cropResize: ParameterConverter.toCropResize(dyn),
        );
        return generateScriptViaWorker(job);
      }

      const block = 'RemoveFrameProps(clip, props=["_Matrix", "_Range", "_ColorRange"])';
      final auto = await scriptFor('auto');
      expect(auto, contains(block));
      expect(auto, contains('matrix_in_s="170m"'));
      expect(auto, contains('matrix_s="709"'));
      expect(auto, contains('range_in_s="limited"'));
      // After the resize, so the conversion sees the HD picture.
      expect(auto.indexOf(block), greaterThan(auto.indexOf('core.resize.Spline36(\n    clip,\n    width=target_w')));
      expect(await scriptFor('off'), isNot(contains(block)));
      expect(await scriptFor('auto', targetHeight: 576), isNot(contains(block)),
          reason: 'an SD-sized output keeps BT.601 under Auto');
      expect(await scriptFor('on', targetHeight: 576), contains(block));
      print('  PASS');
    }, timeout: const Timeout(Duration(minutes: 2)));

    // Always with no crop or resize (forum #154/#155), by the panel's own
    // route: the pass starts switched off, the user picks Always, and editing
    // a value switches the pass on (enabledByEditFrom). It then converts the
    // SD picture at its own size, with no resize in the script.
    test('crop_resize: BT.709 Always converts with no crop or resize', () async {
      final off = ParameterConverter.fromCropResize(const CropResizeParameters())
          .withEnabled(false);
      expect(off.values['cropEnabled'], isFalse);
      expect(off.values['resizeEnabled'], isFalse);
      Future<String> scriptFor(String mode) async {
        // Auto is the default, so "choosing" it changes nothing; switch the
        // pass on by hand to test Auto with the pass on and no geometry.
        final edited = mode == 'auto'
            ? off.withEnabled(true)
            : off.withValue('convertToBt709', mode).enabledByEditFrom(off);
        final params = ParameterConverter.toCropResize(edited);
        expect(params.enabled, isTrue, reason: 'choosing an option switches the pass on');
        final job = buildJob(testName: 'bt709_nogeom_$mode', cropResize: params);
        return generateScriptViaWorker(job);
      }

      const block = 'RemoveFrameProps(clip, props=["_Matrix", "_Range", "_ColorRange"])';
      final on = await scriptFor('on');
      expect(on, contains(block));
      expect(on, contains('matrix_in_s="170m"'));
      expect(on, contains('matrix_s="709"'));
      expect(on, isNot(contains('width=target_w')), reason: 'no resize block without a resize');
      expect(await scriptFor('auto'), isNot(contains(block)),
          reason: 'Auto leaves an SD output alone');
      expect(await scriptFor('off'), isNot(contains(block)));
      print('  PASS');
    }, timeout: const Timeout(Duration(minutes: 2)));

    // Issue #50: temperature/tint white balance. U carries blue-yellow and V
    // carries red-cyan, so warm is -U/+V; a sign error here is invisible until
    // you look at the picture.
    test('color_correction: white balance offsets reach the script', () async {
      loadSchema('color_correction'); // confirm schema parses
      final job = buildJob(
        testName: 'white_balance',
        colorCorrection: const ColorCorrectionParameters(
          enabled: true,
          temperature: 40,
          tint: -20,
        ),
      );
      print('  Generating white balance script...');
      final script = await generateScriptViaWorker(job);
      // temperature 40 -> ±10 levels, tint -20 -> -5 on both planes.
      expect(script, contains('_wb_u = -15.0 * _wb_scale'));
      expect(script, contains('_wb_v = 5.0 * _wb_scale'));
      // Luma is copied by the empty expression rather than rewritten.
      expect(script, contains("['', 'x ' + repr(_wb_u) + ' +'"));
      print('  PASS');
    }, timeout: const Timeout(Duration(minutes: 2)));

    // Issue #253: automatic white balance reads the chroma means from frame
    // properties in one akarin expression, instead of building an expression
    // (an LLVM compile on akarin) per frame. Rust-side twin: test_271.
    test('color_correction: automatic colour builds no node per frame',
        () async {
      loadSchema('color_correction');
      final script = await generateScriptViaWorker(buildJob(
        testName: 'auto_colour',
        colorCorrection: const ColorCorrectionParameters(
          enabled: true,
          applyAutoLevels: true,
          applyAutoWhiteBalance: true,
          autoWhiteBalanceStrength: 0.8,
        ),
      ));
      expect(script, contains('clip = _auto_white(clip, 0.8)'));
      expect(script, contains('x._AwbUAverage'));
      expect(script, contains('x._AwbVAverage'));
      final white = script.substring(script.indexOf('def _auto_white('),
          script.indexOf('clip = _auto_white('));
      final akarin = white.indexOf('if _akarin_expr is not None:');
      final fallback = white.indexOf('su = core.std.PlaneStats(c, plane=1)');
      expect(akarin, greaterThan(0));
      expect(fallback, greaterThan(akarin));
      expect(white.substring(0, fallback), isNot(contains('FrameEval')),
          reason: 'the akarin path must evaluate nothing per frame');
      print('  PASS');
    }, timeout: const Timeout(Duration(minutes: 2)));


    // Issue #50: CCD chroma denoise, the pass that pulls in the zsmooth plugin.
    test('chroma_denoise: CCD params + derived scale', () async {
      loadSchema('chroma_denoise'); // confirm schema parses
      final job = buildJob(
        testName: 'chroma_denoise',
        chromaDenoise: const ChromaDenoiseParameters(
          enabled: true,
          threshold: 8.5,
          temporalRadius: 2,
          pointsHigh: true,
        ),
      );
      print('  Generating CCD script...');
      final script = await generateScriptViaWorker(job);
      expect(script, contains('core.zsmooth.CCD('));
      final actual = parseFilterParams(script, 'core.zsmooth.CCD(');
      print('  Parsed ${actual.length} params');
      expect(actual['threshold'], '8.5');
      expect(actual['temporal_radius'], '2');
      expect(actual['points'], '[True, True, True]');
      // CCD rejects a scale below 1.0, and its own automatic value is below 1.0
      // for anything shorter than 480 lines — so we derive it with a floor.
      expect(script, contains('max(1.0, clip.height / 480.0)'));
      // The other method must not also be emitted.
      expect(script, isNot(contains('core.zsmooth.Cnr4(')));
      print('  PASS');
    }, timeout: const Timeout(Duration(minutes: 2)));

    // Cnr4 — the second Chroma Denoise method. It targets colour that swims
    // between frames, where CCD targets blotches that sit still.
    test('chroma_denoise: Cnr4 needs SCDetect and a 4:1:1 guard', () async {
      final job = buildJob(
        testName: 'chroma_denoise_cnr4',
        chromaDenoise: const ChromaDenoiseParameters(
          enabled: true,
          method: ChromaDenoiseMethod.cnr4,
          cnr4Strength: 160,
          cnr4Sense: 50,
          cnr4Radius: 3,
        ),
      );
      print('  Generating Cnr4 script...');
      final script = await generateScriptViaWorker(job);
      expect(script, contains('core.zsmooth.Cnr4('));
      expect(script, isNot(contains('core.zsmooth.CCD(')));

      // scenechange defaults to True and needs frame properties this pipeline
      // never sets, so without SCDetect in front this fails EVERY job on every
      // platform. Measured against the bundled plugin.
      final cnr4At = script.indexOf('core.zsmooth.Cnr4(');
      expect(script.substring(0, cnr4At), contains('core.misc.SCDetect('),
          reason: 'Cnr4 without SCDetect fails at frame request, not at parse');

      // 4:1:1 is NTSC DV and pipe_source maps it natively; Cnr4 rejects it.
      expect(script.substring(0, cnr4At), contains('if clip.format.subsampling_w > 1:'));

      final actual = parseFilterParams(script, 'core.zsmooth.Cnr4(');
      expect(actual['radius'], '3');
      // One slider drives all three planes, preserving the plugin's own ratio
      // between luma and chroma rather than exposing three numbers.
      expect(actual['sense'], '[50, 67, 67]');
      expect(actual['str'], '[160, 213, 213]');
      print('  PASS');
    }, timeout: const Timeout(Duration(minutes: 2)));


    // Issue #50: MCDegrainSharp. The plane selector is a numeric enum, so it
    // arrives from the dropdown as a string and must be coerced — and the blur's
    // plane list has to agree with mvtools' plane selector.
    test('noise_reduction: MCDegrainSharp params', () async {
      final schema = loadSchema('noise_reduction');
      var dyn = ParameterConverter.fromNoiseReduction(const NoiseReductionParameters(
          enabled: true, method: NoiseReductionMethod.mcDegrainSharp));
      dyn = dyn.withValue('mcdsFrames', 3);
      dyn = dyn.withValue('mcdsThSad', 500);
      // Exactly what the dropdown widget stores: the raw option string.
      dyn = dyn.withValue('mcdsPlane', schema.parameters['mcdsPlane']!.options![3]);
      final typed = ParameterConverter.toNoiseReduction(dyn);
      expect(typed.mcdsPlane, 3, reason: 'string option must be coerced to an int');

      final job = buildJob(testName: 'mcdegrainsharp', noiseReduction: typed);
      print('  Generating MCDegrainSharp script...');
      final script = await generateScriptViaWorker(job);
      expect(script, contains('core.mv.Degrain3('));
      final actual = parseFilterParams(script, 'core.mv.Degrain3(');
      print('  Parsed ${actual.length} params');
      // mvtools spells it thsad here; mClean's call spells it thSAD. The parser
      // preserves case, so the two are not interchangeable.
      expect(actual['thsad'], '500');
      expect(actual['plane'], '3');
      // Blur/sharpen references must cover the same planes as the degrain.
      expect(script, contains('_mcds_planes = [1, 2]'));
      print('  PASS');
    }, timeout: const Timeout(Duration(minutes: 2)));

    // --- DEBLOCK (Deblock_QED) ---
    test('deblock: Deblock_QED params', () async {
      final schema = loadSchema('deblock');
      final method = schema.methods.firstWhere((m) => m.id == 'deblock_qed');
      DynamicParameters dyn = ParameterConverter.fromDeblock(
        const DeblockParameters(enabled: true, method: DeblockMethod.deblockQed));
      for (final pid in method.parameters) {
        final p = schema.parameters[pid];
        if (p == null || p.optional != true) continue;
        dyn = dyn.withValue(pid, p.defaultValue);
      }
      final typed = ParameterConverter.toDeblock(dyn);
      final job = buildJob(testName: 'deblock_qed', deblock: typed);
      print('  Generating Deblock_QED script...');
      final script = await generateScriptViaWorker(job);
      expect(script, contains('haf.Deblock_QED('));
      final actual = parseFilterParams(script, 'haf.Deblock_QED(');
      print('  Parsed ${actual.length} params');
      // Template uses aOff1/aOff2 but schema VS names are aOffset1/aOffset2
      validateParams(actual: actual, schema: schema, method: method,
        setValues: ParameterConverter.fromDeblock(typed).values,
        vsNameOverrides: {'aOffset1': 'aOff1', 'aOffset2': 'aOff2'});
      print('  PASS');
    }, timeout: const Timeout(Duration(minutes: 2)));

    // --- DEBAND (f3kdb) ---
    test('deband: f3kdb params', () async {
      final schema = loadSchema('deband');
      final method = schema.methods.firstWhere((m) => m.id == 'f3kdb');
      DynamicParameters dyn = ParameterConverter.fromDeband(
        const DebandParameters(enabled: true));
      for (final pid in method.parameters) {
        final p = schema.parameters[pid];
        if (p == null || p.optional != true) continue;
        dyn = dyn.withValue(pid, p.defaultValue);
      }
      final typed = ParameterConverter.toDeband(dyn);
      final job = buildJob(testName: 'deband_f3kdb', deband: typed);
      print('  Generating f3kdb script...');
      final script = await generateScriptViaWorker(job);
      expect(script, contains('core.neo_f3kdb.Deband('));
      final actual = parseFilterParams(script, 'core.neo_f3kdb.Deband(');
      print('  Parsed ${actual.length} params');
      validateParams(actual: actual, schema: schema, method: method,
        setValues: ParameterConverter.fromDeband(typed).values);
      print('  PASS');
    }, timeout: const Timeout(Duration(minutes: 2)));

    // --- SHARPEN (LSFmod) ---
    test('sharpen: LSFmod params', () async {
      final schema = loadSchema('sharpen');
      final method = schema.methods.firstWhere((m) => m.id == 'lsfmod');
      DynamicParameters dyn = ParameterConverter.fromSharpen(
        const SharpenParameters(enabled: true, method: SharpenMethod.lsfmod));
      for (final pid in method.parameters) {
        final p = schema.parameters[pid];
        if (p == null || p.optional != true) continue;
        dyn = dyn.withValue(pid, p.defaultValue);
      }
      final typed = ParameterConverter.toSharpen(dyn);
      final job = buildJob(testName: 'sharpen_lsfmod', sharpen: typed);
      print('  Generating LSFmod script...');
      final script = await generateScriptViaWorker(job);
      expect(script, contains('haf.LSFmod('));
      final actual = parseFilterParams(script, 'haf.LSFmod(');
      print('  Parsed ${actual.length} params');
      // Template uses lowercase overshoot/undershoot; schema VS names are capitalized
      validateParams(actual: actual, schema: schema, method: method,
        setValues: ParameterConverter.fromSharpen(typed).values,
        vsNameOverrides: {'overshoot': 'overshoot', 'undershoot': 'undershoot'});
      print('  PASS');
    }, timeout: const Timeout(Duration(minutes: 2)));

    // --- CHROMA FIXES (3 sub-filters) ---
    test('chroma_fixes: FixChromaBleedingMod + LUTDeCrawl + Vinverse', () async {
      loadSchema('chroma_fixes'); // confirm schema parses
      final typed = const ChromaFixParameters(
        enabled: true,
        applyChromaBleedingFix: true, chromaBleedCx: 4, chromaBleedCy: 4,
        chromaBleedCBlur: 0.7, chromaBleedStrength: 0.8,
        applyDeCrawl: true, deCrawlYThresh: 10, deCrawlCThresh: 10, deCrawlMaxDiff: 50,
        applyVinverse: true, vinverseSstr: 2.7, vinverseAmnt: 255,
      );
      final job = buildJob(testName: 'chroma_fixes', chromaFixes: typed);
      print('  Generating chroma_fixes script...');
      final script = await generateScriptViaWorker(job);

      // FixChromaBleedingMod (template maps cblur -> thr)
      expect(script, contains('haf.FixChromaBleedingMod('));
      final bleed = parseFilterParams(script, 'haf.FixChromaBleedingMod(');
      print('  FixChromaBleedingMod: ${bleed.length} params');
      expect(bleed['cx'], '4'); expect(bleed['cy'], '4');
      expect(bleed['thr'], '0.7'); expect(bleed['strength'], '0.8');

      // LUTDeCrawl
      expect(script, contains('haf.LUTDeCrawl('));
      final crawl = parseFilterParams(script, 'haf.LUTDeCrawl(');
      print('  LUTDeCrawl: ${crawl.length} params');
      expect(crawl['ythresh'], '10'); expect(crawl['cthresh'], '10');
      expect(crawl['maxdiff'], '50');

      // Vinverse
      expect(script, contains('haf.Vinverse('));
      final vinv = parseFilterParams(script, 'haf.Vinverse(');
      print('  Vinverse: ${vinv.length} params');
      expect(vinv['sstr'], '2.7'); expect(vinv['amnt'], '255');

      print('  PASS');
    }, timeout: const Timeout(Duration(minutes: 2)));

    // Chroma Fixes offers two ways to put the colour back where it belongs, and
    // they are alternatives: the automatic pass measures the misalignment and
    // corrects it, and it runs *before* the manual shift in the script, so both
    // together shift the picture twice. The panel hides the manual sliders while
    // automatic alignment is on (`visibleWhen: {applyAutoChroma: false}` in
    // chroma_fixes.json) and the worker drops the manual block to match. This is
    // the Dart-side half of test_150: the Rust test builds the struct directly,
    // so only this one can catch a `@JsonValue`/serde name drifting apart.
    test('chroma_fixes: automatic alignment supersedes the manual shift',
        () async {
      loadSchema('chroma_fixes');

      Future<String> scriptFor({required bool auto, required bool manual}) {
        return generateScriptViaWorker(buildJob(
          testName: 'chroma_align_auto_${auto}_manual_$manual',
          chromaFixes: ChromaFixParameters(
            enabled: true,
            applyAutoChroma: auto,
            applyChromaShift: manual,
            chromaShiftH: 2.5,
            chromaShiftV: -1.0,
          ),
        ));
      }

      final manualOnly = await scriptFor(auto: false, manual: true);
      expect(manualOnly, contains('_shift_h = 2.5'));
      expect(manualOnly, isNot(contains('_auto_chroma_fix(')));

      final autoOnly = await scriptFor(auto: true, manual: false);
      expect(autoOnly, contains('_auto_chroma_fix('));
      expect(autoOnly, isNot(contains('_shift_h =')));

      final both = await scriptFor(auto: true, manual: true);
      expect(both, contains('_auto_chroma_fix('),
          reason: 'automatic alignment must still run');
      expect(both, isNot(contains('_shift_h =')),
          reason: 'the manual shift must not be applied on top of a measured '
              'correction');

      print('  PASS');
    }, timeout: const Timeout(Duration(minutes: 2)));

    // --- COLOR CORRECTION (Tweak + Levels) ---
    test('color_correction: Tweak and Levels params', () async {
      loadSchema('color_correction'); // confirm schema parses
      // Non-default values required: Rust worker omits params at defaults.
      final typed = const ColorCorrectionParameters(
        enabled: true, brightness: 5.0, contrast: 1.2, hue: 10.0, saturation: 1.3,
        applyLevels: true, inputLow: 10, inputHigh: 240,
        outputLow: 5, outputHigh: 250, gamma: 0.9,
      );
      final job = buildJob(testName: 'color_correction', colorCorrection: typed);
      print('  Generating color_correction script...');
      final script = await generateScriptViaWorker(job);

      // Tweak. `bright` is an offset in sample units and carries the scale to
      // the clip's bit depth with it (adjust.Tweak adds it raw, so an unscaled
      // value is 4x weaker at 10-bit); cont/sat/hue are ratios and go through
      // as-is. See test_85 in worker/tests/filter_integration_test.rs.
      expect(script, contains('adjust.Tweak('));
      final tweak = parseFilterParams(script, 'adjust.Tweak(');
      print('  Tweak: ${tweak.length} params');
      expect(tweak['bright'], '5.0 * _tweak_bright_scale');
      expect(tweak['cont'], '1.2');
      expect(tweak['sat'], '1.3'); expect(tweak['hue'], '10.0');

      // Levels. std.Levels works in the clip's own sample range, so the 8-bit
      // values from the UI are scaled at run time (test_84).
      expect(script, contains('core.std.Levels('));
      final levels = parseFilterParams(script, 'core.std.Levels(');
      print('  Levels: ${levels.length} params');
      expect(levels['min_in'], '_levels_8bit(10)');
      expect(levels['max_in'], '_levels_8bit(240)');
      expect(levels['min_out'], '_levels_8bit(5)');
      expect(levels['max_out'], '_levels_8bit(250)');
      expect(levels['gamma'], '0.9');

      print('  PASS');
    }, timeout: const Timeout(Duration(minutes: 2)));

    // The Levels switch used to be a UI-only flag: the worker emitted the block
    // whenever a level differed from its default, so unticking it left the
    // adjustment running. And automatic levels measures and places black and
    // white before this block, so manual points on top graded an already-graded
    // picture. Rust-side twin: test_151.
    test('color_correction: levels honour their switch and yield to auto',
        () async {
      loadSchema('color_correction');

      Future<String> scriptFor({
        required bool applyLevels,
        required bool auto,
        double gamma = 1.0,
      }) {
        return generateScriptViaWorker(buildJob(
          testName: 'levels_${applyLevels}_auto_${auto}_g$gamma',
          colorCorrection: ColorCorrectionParameters(
            enabled: true,
            applyLevels: applyLevels,
            applyAutoLevels: auto,
            inputLow: 16,
            inputHigh: 235,
            gamma: gamma,
          ),
        ));
      }

      // _auto_levels calls std.Levels internally, so the manual block is
      // recognised by its own 8-bit scaling helper.
      const manualLevels = 'def _levels_8bit';

      expect(await scriptFor(applyLevels: true, auto: false),
          contains('min_in=_levels_8bit(16)'));

      expect(await scriptFor(applyLevels: false, auto: false),
          isNot(contains(manualLevels)),
          reason: 'unticking the switch must stop the adjustment');

      final autoOnly = await scriptFor(applyLevels: true, auto: true);
      expect(autoOnly, contains('_auto_levels('));
      expect(autoOnly, isNot(contains(manualLevels)),
          reason: 'the measured black and white points supersede the manual '
              'ones, leaving an identity mapping worth emitting as nothing');

      final autoWithGamma =
          await scriptFor(applyLevels: true, auto: true, gamma: 1.4);
      expect(autoWithGamma, contains('_auto_levels('));
      expect(autoWithGamma, contains('gamma=1.4'));
      expect(autoWithGamma, isNot(contains('min_in=_levels_8bit(16)')));

      print('  PASS');
    }, timeout: const Timeout(Duration(minutes: 2)));

    // --- FRAME CACHE (core.max_cache_size, issue #107) ---
    test('max cache size: written only when overridden', () async {
      final job = buildJob(testName: 'max_cache_default');
      print('  Generating script without the override...');
      final plain = await generateScriptViaWorker(job);
      expect(plain, isNot(contains('max_cache_size =')),
          reason: 'VapourSynth sizes its own cache unless told otherwise');
      expect(plain, isNot(contains('MAX_CACHE_SIZE')));

      print('  Generating script with a 6000 MB override...');
      final overridden = await generateScriptViaWorker(job.copyWith(
        encodingSettings:
            job.encodingSettings.copyWith(maxCacheSizeMb: 6000),
      ));
      expect(overridden, contains('core.max_cache_size = 6000'));
      print('  PASS');
    }, timeout: const Timeout(Duration(minutes: 2)));

    // --- PRORES OUTPUT FORMAT (effective_chroma_subsampling) ---
    test('ProRes: the script converts to the profile format, not the selection',
        () async {
      // ProRes stores 10-bit 4:2:2 (Proxy..HQ) or 10-bit 4:4:4 (4444/XQ)
      // whatever Color Format is selected; the worker converts to it in the
      // script, after the field marking, so an interlaced 4:2:0 source keeps
      // each field's chroma (docs/reports/2026-11-prores-script-chroma).
      final base = buildJob(testName: 'prores_format').copyWith(
        inputPixelFormat: 'yuv420p',
        detectedFieldOrder: FieldOrder.topFieldFirst,
      );
      for (final (codec, chroma, want) in [
        (VideoCodec.proresHQ, ChromaSubsampling.yuv420, 'vs.YUV422P10'),
        (VideoCodec.proresProxy, ChromaSubsampling.original, 'vs.YUV422P10'),
        (VideoCodec.prores4444, ChromaSubsampling.original, 'vs.YUV444P10'),
        (VideoCodec.prores4444Xq, ChromaSubsampling.yuv422, 'vs.YUV444P10'),
      ]) {
        final script = await generateScriptViaWorker(base.copyWith(
          outputPath: '${TestConfig.outputDir}/prores_format.mov',
          encodingSettings: EncodingSettings(
            codec: codec,
            container: ContainerFormat.mov,
            audioMode: AudioMode.none,
            chromaSubsampling: chroma,
          ),
        ));
        final ctx = '${codec.displayName} with ${chroma.label}';
        expect(script, contains('target_format = $want'), reason: ctx);
        expect('target_format = '.allMatches(script).length, 1, reason: ctx);
        expect(script, isNot(contains('vs.YUV420P8')), reason: ctx);
        expect(script.indexOf('core.std.SetFieldBased(clip, 2)'),
            allOf(isNonNegative, lessThan(script.indexOf('target_format = '))),
            reason: '$ctx: the conversion must follow the field marking');
      }
      print('  PASS');
    }, timeout: const Timeout(Duration(minutes: 2)));

    // --- DESCRATCH (core.descratch.DeScratch) ---
    test('descratch: DeScratch params', () async {
      loadSchema('descratch'); // confirm schema parses
      // Explicit non-default values so each one is distinguishable in the script.
      final typed = const DeScratchParameters(
        enabled: true, mindif: 6, asym: 8, maxgap: 4, maxwidth: 5,
        blurlen: 12, modeY: 1, modeU: 1,
      );
      final job = buildJob(testName: 'descratch', descratch: typed);
      print('  Generating DeScratch script...');
      final script = await generateScriptViaWorker(job);
      expect(script, contains('core.descratch.DeScratch('));
      final actual = parseFilterParams(script, 'core.descratch.DeScratch(');
      print('  Parsed ${actual.length} params');
      expect(actual['mindif'], '6');
      expect(actual['asym'], '8');
      expect(actual['maxgap'], '4');
      expect(actual['maxwidth'], '5');
      // Task #35: clamped in the script to what the clip's height allows.
      expect(actual['blurlen'], 'max(0, min(12, c.height // 2 - 1))');
      expect(actual['modey'], '1');
      expect(actual['modeu'], '1');
      // Task #29: one call site; 4:2:0 luma runs on a 4:2:2 carrier,
      // and the chroma gets its own call only with a chroma mode on.
      expect('core.descratch.DeScratch('.allMatches(script).length, 1);
      expect(script, contains('_ds_luma = _descratch(core.std.ShufflePlanes('));
      expect(script, contains('_ds_chroma = _descratch('));
      final off = await generateScriptViaWorker(buildJob(
          testName: 'descratch_modes_off',
          descratch: const DeScratchParameters(enabled: true)));
      expect(off, contains('_ds_luma = _descratch(core.std.ShufflePlanes('));
      expect(off, isNot(contains('_ds_chroma = _descratch(')));
      final wide = await generateScriptViaWorker(buildJob(
          testName: 'descratch_blurlen_200',
          descratch: const DeScratchParameters(enabled: true, blurlen: 200)));
      expect(parseFilterParams(wide, 'core.descratch.DeScratch(')['blurlen'],
          'max(0, min(200, c.height // 2 - 1))');
      print('  PASS');
    }, timeout: const Timeout(Duration(minutes: 2)));

    // --- VARIABLE FRAME RATE SOURCE (issue #137) ---
    test('vfr source: stored frames placed on the grid, gaps interpolated',
        () async {
      VideoJob vfrJob(String name, String input, FrameRateParameters fr) =>
          VideoJob(
            id: const Uuid().v4(),
            inputPath: input,
            outputPath: '${TestConfig.outputDir}/$name.mkv',
            processingPipeline: ProcessingPipeline(
              deinterlace: const QTGMCParameters(enabled: false),
              frameRate: fr,
            ),
            encodingSettings: const EncodingSettings(),
            totalFrames: VfrFixture.storedFrames,
            inputFrameRate: VfrFixture.fps,
            inputWidth: VfrFixture.width,
            inputHeight: VfrFixture.height,
            inputPixelFormat: 'yuv420p',
          );
      const flow = FrameRateParameters(
          enabled: true, target: FrameRateTarget.ntsc5994, blockSize: 32);
      final vfr = await VfrFixture.path();

      final script = await generateScriptViaWorker(vfrJob('vfr_flow', vfr, flow));
      // The pipe carries the stored frames; the block makes one per slot.
      expect(script, contains('num_frames=${VfrFixture.storedFrames}'));
      expect(script, contains('_vfr_slots = ${VfrFixture.slots}'));
      expect(script, contains('core.mv.FlowInter('));
      expect(script, contains('_vfr_super, isb=True, blksize=32'));
      final gaps = RegExp(r'_vfr_gaps = \{([^}]*)\}').firstMatch(script)!.group(1)!;
      expect(gaps.split(',').length, 49, reason: 'every dropped frame is a gap');
      expect(gaps, startsWith('152: 50'));

      // No synthesizing pass: gaps repeat, nothing is invented.
      final plain = await generateScriptViaWorker(
          vfrJob('vfr_plain', vfr, const FrameRateParameters()));
      expect(plain, contains('_vfr_slots = ${VfrFixture.slots}'));
      expect(plain, contains('_vfr_gaps = {}\n'));

      // A constant-rate source is untouched.
      final cfr = await generateScriptViaWorker(vfrJob('vfr_cfr',
          VfrFixture.groundTruth, const FrameRateParameters()));
      expect(cfr, isNot(contains('_vfr_')));
      print('  PASS');
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('frame rate: a custom target reaches the script as an exact fraction',
        () async {
      VideoJob customJob(String name, double fps, FrameRateMethod method) =>
          VideoJob(
            id: const Uuid().v4(),
            inputPath: TestConfig.inputFile,
            outputPath: '${TestConfig.outputDir}/$name.mkv',
            processingPipeline: ProcessingPipeline(
              deinterlace: const QTGMCParameters(enabled: false),
              frameRate: FrameRateParameters(
                enabled: true,
                target: FrameRateTarget.custom,
                customFps: fps,
                method: method,
              ),
            ),
            encodingSettings: const EncodingSettings(),
            inputFrameRate: 25.0,
          );

      final flow = await generateScriptViaWorker(
          customJob('fr_custom_flow', 48, FrameRateMethod.flowFps));
      expect(flow, contains('core.mv.FlowFPS('));
      expect(flow, contains('num=48, den=1,'));

      final ntsc = await generateScriptViaWorker(
          customJob('fr_custom_ntsc', 59.94, FrameRateMethod.duplicate));
      expect(ntsc, contains('haf.ChangeFPS(clip, 60000, 1001)'));
      print('  PASS');
    }, timeout: const Timeout(Duration(minutes: 2)));

    // --- UNBLEND (SRestore port) ---
    test('unblend: the target reaches the port, right after QTGMC', () async {
      loadSchema('unblend'); // confirm schema parses
      // Through the converter, as the panel does: the schema's values in.
      final typed = ParameterConverter.toUnblend(const DynamicParameters(
        filterId: 'unblend',
        enabled: true,
        values: {'target': 'film24', 'customFps': 24.0},
      ));
      final job = VideoJob(
        id: const Uuid().v4(),
        inputPath: TestConfig.inputFile,
        outputPath: '${TestConfig.outputDir}/unblend.mkv',
        processingPipeline: ProcessingPipeline(
          // small_clip is 29.97: double rate gives Unblend 59.94.
          deinterlace: const QTGMCParameters(enabled: true, tff: true),
          unblend: typed,
          noiseReduction: const NoiseReductionParameters(enabled: true),
        ),
        encodingSettings: const EncodingSettings(),
        inputFrameRate: 29.97,
      );
      final script = await generateScriptViaWorker(job);
      expect(script, contains('import srestore as _unb'));
      expect(script, contains('clip = _unb.unblend(clip, 24, 1, origin=0, window=48)'));
      expect(script, isNot(contains('haf.srestore(')));
      final qtgmc = script.indexOf('haf.QTGMC(');
      final unblend = script.indexOf('_unb.unblend(');
      final denoise = script.indexOf('PASS 5: NOISE REDUCTION');
      expect(qtgmc < unblend && unblend < denoise, isTrue,
          reason: 'Unblend must run between Deinterlace and Noise Reduction');

      // A target above the rate at the pass is refused, not scripted.
      final up = VideoJob(
        id: const Uuid().v4(),
        inputPath: TestConfig.inputFile,
        outputPath: '${TestConfig.outputDir}/unblend_up.mkv',
        processingPipeline: const ProcessingPipeline(
          deinterlace: QTGMCParameters(enabled: false),
          unblend: UnblendParameters(enabled: true, target: FrameRateTarget.ntsc2997),
        ),
        encodingSettings: const EncodingSettings(),
        inputFrameRate: 29.97,
      );
      await expectLater(generateScriptViaWorker(up), throwsA(isA<StateError>()
          .having((e) => e.message, 'message', contains('can only lower the frame rate'))));
      print('  PASS');
    }, timeout: const Timeout(Duration(minutes: 2)));

    // --- SPOTLESS (_SpotLess) ---
    test('spotless: SpotLess params', () async {
      loadSchema('spotless'); // confirm schema parses
      // chroma/blksize/overlap/pel set to non-defaults; rec toggled on.
      final typed = const SpotLessParameters(
        enabled: true, chroma: false, rec: true, blksize: 8, overlap: 4, pel: 1,
      );
      final job = buildJob(testName: 'spotless', spotless: typed);
      print('  Generating SpotLess script...');
      final script = await generateScriptViaWorker(job);
      expect(script, contains('_SpotLess('));
      final actual = parseFilterParams(script, '_SpotLess(');
      print('  Parsed ${actual.length} params');
      expect(actual['chroma'], 'False');
      expect(actual['rec'], 'True');
      expect(actual['blksize'], '8');
      expect(actual['overlap'], '4');
      expect(actual['pel'], '1');
      print('  PASS');
    }, timeout: const Timeout(Duration(minutes: 2)));


    // --- Filters added from the Hybrid gap analysis -----------------------
    //
    // Each of these was already installed in the deps bundle and merely
    // unexposed, so the risk here is not the plugin — it is the wiring. These
    // assert the parameters survive the whole trip (Dart typed model ->
    // converter -> job JSON -> Rust model -> generated .vpy), which is the part
    // that fails silently: a name mismatch anywhere and the filter runs with
    // its defaults while the UI shows the user's values.

    // Task #141: Sigma did nothing (havsfunc reads it only with pfMode=0)
    // and is gone; Post-denoise passes `post`, off (absent) at its default.
    test('noise reduction: MCTemporalDenoise post, no sigma', () async {
      final schema = loadSchema('noise_reduction');
      expect(schema.parameters.containsKey('mcTemporalSigma'), isFalse);
      expect(schema.parameters['mcTemporalPost']!.defaultValue, 0.0);
      for (final (post, expected) in [(0.0, null), (6.0, '6.0'), (2.5, '2.5')]) {
        // Through the panel's path: the converter's dynamic values.
        final dyn = ParameterConverter.fromNoiseReduction(const NoiseReductionParameters(
          enabled: true,
          method: NoiseReductionMethod.mcTemporalDenoise,
          mcTemporalProfile: 'high',
        )).withValue('mcTemporalPost', post);
        final typed = ParameterConverter.toNoiseReduction(dyn);
        final job = buildJob(testName: 'nr_mctd_post_$post', noiseReduction: typed);
        final script = await generateScriptViaWorker(job);
        expect(script, contains('haf.MCTemporalDenoise('));
        final actual = parseFilterParams(script, 'haf.MCTemporalDenoise(');
        expect(actual['settings'], '"high"');
        expect(actual.containsKey('sigma'), isFalse, reason: 'post=$post');
        expect(actual['post'], expected, reason: 'post=$post');
      }
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('noise reduction: DFTTest params', () async {
      loadSchema('noise_reduction');
      final typed = const NoiseReductionParameters(
        enabled: true,
        method: NoiseReductionMethod.dfttest,
        dfttestSigma: 12.5,
        dfttestTbsize: 5,
        dfttestSbsize: 12,
      );
      final job = buildJob(testName: 'nr_dfttest', noiseReduction: typed);
      print('  Generating DFTTest script...');
      final script = await generateScriptViaWorker(job);
      expect(script, contains('core.dfttest.DFTTest('));
      final actual = parseFilterParams(script, 'core.dfttest.DFTTest(');
      print('  Parsed ${actual.length} params');
      expect(actual['sigma'], '12.5');
      expect(actual['tbsize'], '5');
      expect(actual['sbsize'], '12');
      print('  PASS');
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('noise reduction: DFTTest temporal window is forced odd', () async {
      // An even tbsize is accepted by DFTTest but processes a window that isn't
      // centred on the current frame, so the worker rounds it down.
      final typed = const NoiseReductionParameters(
        enabled: true,
        method: NoiseReductionMethod.dfttest,
        dfttestTbsize: 6,
      );
      final job = buildJob(testName: 'nr_dfttest_even', noiseReduction: typed);
      final script = await generateScriptViaWorker(job);
      final actual = parseFilterParams(script, 'core.dfttest.DFTTest(');
      expect(actual['tbsize'], '5');
      print('  PASS');
    }, timeout: const Timeout(Duration(minutes: 2)));

    // mClean and TemporalDegrain2 both shipped with the script generator
    // removing their own template block before enabling it, so the pass ran and
    // emitted no denoiser at all. `test_149` in the Rust suite now enumerates
    // every method, but it builds the Rust struct directly — only going through
    // the worker binary proves the Dart enum's JsonValue and the Rust serde name
    // still agree.
    test('noise reduction: mClean reaches the script with its params', () async {
      loadSchema('noise_reduction');
      final typed = const NoiseReductionParameters(
        enabled: true,
        method: NoiseReductionMethod.mClean,
        mcleanStrength: 17,
        mcleanSharp: 9,
        mcleanRn: 11,
        mcleanThsad: 320,
      );
      final job = buildJob(testName: 'nr_mclean', noiseReduction: typed);
      final script = await generateScriptViaWorker(job);
      expect(script, contains('from mclean import mClean'));
      expect(script, contains('_mClean('));
      final actual = parseFilterParams(script, '_mClean(');
      expect(actual['strength'], '17');
      expect(actual['sharp'], '9');
      expect(actual['rn'], '11');
      expect(actual['thSAD'], '320');
      print('  PASS');
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('noise reduction: TemporalDegrain2 reaches the script with its params',
        () async {
      loadSchema('noise_reduction');
      final typed = const NoiseReductionParameters(
        enabled: true,
        method: NoiseReductionMethod.temporalDegrain2,
        td2DegrainTr: 2,
        td2GrainLevel: 1,
        td2PostFft: 3,
        td2PostMix: 40,
      );
      final job = buildJob(testName: 'nr_td2', noiseReduction: typed);
      final script = await generateScriptViaWorker(job);
      expect(script, contains('from temporaldegrain2 import TemporalDegrain2'));
      expect(script, contains('_TemporalDegrain2('));
      final actual = parseFilterParams(script, '_TemporalDegrain2(');
      expect(actual['degrainTR'], '2');
      expect(actual['grainLevel'], '1');
      // 4 and 5 abort the process rather than raising, so the clamp matters.
      expect(actual['postFFT'], '3');
      expect(actual['postMix'], '40');
      print('  PASS');
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('noise reduction: FFT3DFilter params', () async {
      loadSchema('noise_reduction');
      final typed = const NoiseReductionParameters(
        enabled: true,
        method: NoiseReductionMethod.fft3dFilter,
        fft3dSigma: 3.5,
        fft3dBt: 4,
        fft3dSharpen: 0.4,
      );
      final job = buildJob(testName: 'nr_fft3d', noiseReduction: typed);
      print('  Generating FFT3DFilter script...');
      final script = await generateScriptViaWorker(job);
      expect(script, contains('core.fft3dfilter.FFT3DFilter('));
      final actual = parseFilterParams(script, 'core.fft3dfilter.FFT3DFilter(');
      print('  Parsed ${actual.length} params');
      expect(actual['sigma'], '3.5');
      expect(actual['bt'], '4');
      expect(actual['sharpen'], '0.4');
      print('  PASS');
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('noise reduction: TTempSmooth params, mdiff held below thresh',
        () async {
      loadSchema('noise_reduction');
      // mdiff deliberately set above thresh: the plugin accepts that but it
      // silently disables the motion protection the parameter exists for.
      final typed = const NoiseReductionParameters(
        enabled: true,
        method: NoiseReductionMethod.tTempSmooth,
        ttempMaxr: 4,
        ttempThresh: 6,
        ttempMdiff: 9,
        ttempStrength: 3,
      );
      final job = buildJob(testName: 'nr_ttempsmooth', noiseReduction: typed);
      print('  Generating TTempSmooth script...');
      final script = await generateScriptViaWorker(job);
      expect(script, contains('core.ttmpsm.TTempSmooth('));
      final actual = parseFilterParams(script, 'core.ttmpsm.TTempSmooth(');
      print('  Parsed ${actual.length} params');
      expect(actual['maxr'], '4');
      expect(actual['thresh'], '6');
      expect(actual['mdiff'], '5', reason: 'clamped to thresh - 1');
      expect(actual['strength'], '3');
      print('  PASS');
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('noise reduction: BM3D params reach the 16-bit per-plane block',
        () async {
      loadSchema('noise_reduction');
      final typed = const NoiseReductionParameters(
        enabled: true,
        method: NoiseReductionMethod.bm3d,
        bm3dSigma: 4.5,
        bm3dChromaSigma: 2.0,
        bm3dRadius: 2,
        bm3dFinal: false,
        bm3dProfile: 'high',
      );
      // Through the converter, as the panel would hand it to the worker.
      final roundTripped = ParameterConverter.toNoiseReduction(
          ParameterConverter.fromNoiseReduction(typed));
      final job = buildJob(testName: 'nr_bm3d', noiseReduction: roundTripped);
      print('  Generating BM3D script...');
      final script = await generateScriptViaWorker(job);
      expect(script, contains('core.bm3d.VBasic('));
      expect(script, contains('_bm3d_radius = 2'));
      expect(script, contains('_bm3d_final = False'));
      expect(script, contains('_bm3d_profile = "high"'));
      expect(script, contains('_bm3d_sigmas = [4.50] + [2.00]'));
      expect(script, isNot(contains('core.knlm.KNLMeansCL(')));
      print('  PASS');
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('noise reduction: KNLMeans runs on the probed device, or is refused',
        () async {
      loadSchema('noise_reduction');
      final probe = await Process.run(
        WorkerHarness.workerPath,
        ['--probe-opencl'],
        environment: WorkerHarness.workerEnv,
        workingDirectory: File(WorkerHarness.workerPath).parent.path,
      );
      final caps = jsonDecode(const LineSplitter()
          .convert(probe.stdout.toString())
          .lastWhere((l) => l.trim().startsWith('{'))) as Map<String, dynamic>;
      print('  OpenCL probe: $caps');
      final job = buildJob(
        testName: 'nr_knlm',
        noiseReduction: const NoiseReductionParameters(
          enabled: true,
          method: NoiseReductionMethod.knlMeans,
          knlmH: 2.5,
          knlmD: 2,
        ),
      );
      final device = caps['knlmDevice'];
      if (device is String) {
        final script = await generateScriptViaWorker(job);
        expect(script, contains('channels="Y", device_type="$device")'));
        expect(script, contains('d=2, a=2, s=4, h=2.50'));
      } else {
        // No device here (headless CI): the job must be refused with the
        // probe's own message, which is also what the panel shows.
        expect(caps['knlmMessage'], isA<String>());
        final result = await WorkerHarness.runJob(job.toJson(), label: 'nr_knlm');
        expect(result.success, isFalse);
        expect('${result.error}\n${result.logs.join('\n')}',
            contains(caps['knlmMessage'] as String));
      }
      print('  PASS');
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('descale: kernel pair, native size and protection reach the script', () async {
      loadSchema('descale');
      const typed = DescaleParameters(
        enabled: true,
        nativeHeight: 540,
        kernel: DescaleKernel.lanczos,
        lanczosTaps: 4,
        protectDetail: true,
        detailThreshold: 6.5,
      );
      // Through the converter, as the panel would hand it to the worker.
      final roundTripped =
          ParameterConverter.toDescale(ParameterConverter.fromDescale(typed));
      final job = buildJob(testName: 'descale', descale: roundTripped);
      print('  Generating Descale script...');
      final script = await generateScriptViaWorker(job);
      expect(script, contains('_ds_h = 540'));
      expect(script, contains('return core.descale.Delanczos(c, w, h, taps=4, border_handling=0)'));
      expect(script, contains('return core.resize.Lanczos(c, w, h, filter_param_a=4)'));
      expect(script, contains('core.std.Binarize(_ds_error, 6.5 / 255.0)'));
      expect(script, contains('_nnedi3(_ds_up, field=1, dh=True'));
      print('  PASS');
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('face restoration: every setting reaches the script, or the job is refused',
        () async {
      // The models are add-ons of ~700 MB (base + CodeFormer), far too much
      // for a push-gate test to download. So: with
      // VAPOURBOX_ADDON_MIRROR set (the converted files in addon-staging),
      // install them the app's way and check the script; if they are already
      // installed, check the script; otherwise check the refusal, which is
      // what CI sees, and which names the add-ons and Settings → Add-ons.
      loadSchema('face_restore');
      const typed = FaceRestoreParameters(
        enabled: true,
        model: FaceRestoreModel.codeFormer,
        strength: 0.6,
        codeFormerFidelity: 0.5,
        detectionThreshold: 0.7,
        minFaceSize: 40,
        maxFaces: 3,
        temporalSmoothing: false,
      );
      // Through the converter, as the panel would hand it to the worker.
      final roundTripped =
          ParameterConverter.toFaceRestore(ParameterConverter.fromFaceRestore(typed));
      final job = buildJob(testName: 'face_restore', faceRestore: roundTripped);

      if (Platform.environment['VAPOURBOX_ADDON_MIRROR']?.isNotEmpty ?? false) {
        await WorkerHarness.ensureAddon('face-codeformer');
      }
      final manifests = {
        for (final m in AddonManifest.loadDirectory(
            Directory('${TestConfig.projectRoot}/app/assets/addons')))
          m.id: m,
      };
      final installed = ['ai-runtime', ...roundTripped.addonIds].every((id) =>
          ManifestAddonInstaller(manifests[id]!, WorkerHarness.platform)
              .isInstalled(WorkerHarness.addonsDirectory));

      if (installed) {
        print('  Generating Face Restoration script...');
        final script = await generateScriptViaWorker(job);
        expect(script, contains('import ai_runtime\n'));
        expect(script, contains('_face_restore.restore_faces('));
        expect(script, contains('face-codeformer-v0.1.0.onnx'));
        expect(script, contains('face-restoration-retinaface-r50.onnx'));
        expect(script, contains('face-restoration-bisenet.onnx'));
        expect(script, contains('model="codeformer"'));
        expect(script, contains('strength=0.600'));
        expect(script, contains('fidelity=0.500'));
        expect(script, contains('threshold=0.700'));
        expect(script, contains('min_face=40'));
        expect(script, contains('max_faces=3'));
        expect(script, contains('temporal_radius=0'));
      } else {
        print('  Face restoration add-ons not installed: checking the refusal');
        final result = await WorkerHarness.runJob(job.toJson(), label: 'face_restore');
        expect(result.success, isFalse);
        final text = '${result.error}\n${result.logs.join('\n')}';
        expect(text, contains('Face restoration needs'));
        expect(text, contains('Settings → Add-ons'));
      }
      print('  PASS');
    }, timeout: const Timeout(Duration(minutes: 5)));

    test('colourisation: every setting reaches the script, or the job is refused',
        () async {
      // The models are add-ons of 220 MB (DDColor) and 870 MB (DeOldify),
      // too much for a push-gate test to download. So, as for Face
      // Restoration: with VAPOURBOX_ADDON_MIRROR set, install the add-on the
      // app's way and check the script; if it is already installed, check the
      // script; otherwise check the refusal (what CI sees), which names the
      // add-on and Settings → Add-ons.
      loadSchema('colorize');
      const typed = ColorizeParameters(
        enabled: true,
        model: ColorizeModel.deoldify,
        ddcolorRenderSize: 384,
        deoldifyRenderFactor: 25,
        strength: 0.75,
        temporalRadius: 3,
      );
      // Through the converter, as the panel would hand it to the worker.
      final roundTripped =
          ParameterConverter.toColorize(ParameterConverter.fromColorize(typed));
      expect(roundTripped.toJson(), typed.toJson());
      final job = buildJob(testName: 'colorize', colorize: roundTripped);

      if (Platform.environment['VAPOURBOX_ADDON_MIRROR']?.isNotEmpty ?? false) {
        await WorkerHarness.ensureAddon('colorize-deoldify');
      }
      final manifests = {
        for (final m in AddonManifest.loadDirectory(
            Directory('${TestConfig.projectRoot}/app/assets/addons')))
          m.id: m,
      };
      final installed = ['ai-runtime', roundTripped.addonId].every((id) =>
          ManifestAddonInstaller(manifests[id]!, WorkerHarness.platform)
              .isInstalled(WorkerHarness.addonsDirectory));

      if (installed) {
        print('  Generating Colourisation script...');
        final script = await generateScriptViaWorker(job);
        expect(script, contains('import ai_runtime\n'));
        expect(script, contains('_colorize.colorize('));
        expect(script, contains('colorize-deoldify-video.onnx'));
        expect(script, contains('model="deoldify"'));
        expect(script, contains('render_size=400'));
        expect(script, contains('strength=0.750'));
        expect(script, contains('temporal_radius=3'));
      } else {
        print('  Colourisation add-on not installed: checking the refusal');
        final result = await WorkerHarness.runJob(job.toJson(), label: 'colorize');
        expect(result.success, isFalse);
        final text = '${result.error}\n${result.logs.join('\n')}';
        expect(text, contains('Colourisation needs'));
        expect(text, contains('Settings → Add-ons'));
      }
      print('  PASS');
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('sharpen: aWarpSharp2 params', () async {
      loadSchema('sharpen');
      final typed = const SharpenParameters(
        enabled: true,
        method: SharpenMethod.aWarpSharp2,
        warpDepth: 20,
        warpThresh: 100,
        warpBlur: 3,
        warpType: 1,
      );
      final job = buildJob(testName: 'sharpen_awarpsharp2', sharpen: typed);
      print('  Generating aWarpSharp2 script...');
      final script = await generateScriptViaWorker(job);
      expect(script, contains('core.warp.AWarpSharp2('));
      final actual = parseFilterParams(script, 'core.warp.AWarpSharp2(');
      print('  Parsed ${actual.length} params');
      expect(actual['depth'], '20');
      expect(actual['thresh'], '100');
      expect(actual['blur'], '3');
      expect(actual['type'], '1');
      // `chroma` is deliberately absent: this port accepts only 0 or 1 and
      // rejects anything else at script evaluation. The block first shipped with
      // Avisynth's chroma=4, which killed vspipe — caught by the heavy
      // end-to-end test, not by script generation, which is why this assertion
      // is here as well.
      expect(actual.containsKey('chroma'), isFalse);
      print('  PASS');
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('dehalo: HQDeringmod params', () async {
      loadSchema('dehalo');
      final typed = const DehaloParameters(
        enabled: true,
        method: DehaloMethod.hqDeringmod,
        deringMrad: 2,
        deringMsmooth: 2,
        deringMthr: 70,
        deringThr: 16.0,
        deringDarkthr: 4.0,
      );
      final job = buildJob(testName: 'dehalo_hqderingmod', dehalo: typed);
      print('  Generating HQDeringmod script...');
      final script = await generateScriptViaWorker(job);
      expect(script, contains('haf.HQDeringmod('));
      final actual = parseFilterParams(script, 'haf.HQDeringmod(');
      print('  Parsed ${actual.length} params');
      expect(actual['mrad'], '2');
      expect(actual['msmooth'], '2');
      expect(actual['mthr'], '70');
      // format_double emits a trailing .0 for whole numbers; assert the exact
      // text so a change in numeric formatting is visible rather than hidden by
      // a substring match.
      expect(actual['thr'], '16.0');
      expect(actual['darkthr'], '4.0');
      print('  PASS');
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('dehalo: HQDeringmod omits unset params so havsfunc defaults apply',
        () async {
      final typed = const DehaloParameters(
        enabled: true,
        method: DehaloMethod.hqDeringmod,
      );
      final job = buildJob(testName: 'dehalo_hqdering_defaults', dehalo: typed);
      final script = await generateScriptViaWorker(job);
      expect(script, contains('haf.HQDeringmod('));
      final actual = parseFilterParams(script, 'haf.HQDeringmod(');
      expect(actual, isEmpty,
          reason: 'passing our own values would override upstream tuning');
      print('  PASS');
    }, timeout: const Timeout(Duration(minutes: 2)));


    // --- Second batch: anti-aliasing, stabilisation, rainbow removal --------

    test('anti-alias: daa', () async {
      loadSchema('anti_alias');
      final job = buildJob(
        testName: 'aa_daa',
        antiAlias: const AntiAliasParameters(
          enabled: true,
          method: AntiAliasMethod.daa,
        ),
      );
      print('  Generating daa script...');
      final script = await generateScriptViaWorker(job);
      expect(script, contains('haf.daa('));
      expect(script, isNot(contains('haf.santiag(')));
      print('  PASS');
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('anti-alias: santiag params, interpolator pinned to nnedi3', () async {
      loadSchema('anti_alias');
      final job = buildJob(
        testName: 'aa_santiag',
        antiAlias: const AntiAliasParameters(
          enabled: true,
          method: AntiAliasMethod.santiag,
          santiagStrh: 2,
          santiagStrv: 3,
        ),
      );
      print('  Generating santiag script...');
      final script = await generateScriptViaWorker(job);
      expect(script, contains('haf.santiag('));
      final actual = parseFilterParams(script, 'haf.santiag(');
      print('  Parsed ${actual.length} params');
      expect(actual['strh'], '2');
      expect(actual['strv'], '3');
      // eedi2 and sangnom are not in the deps bundle; naming one would fail at
      // script evaluation rather than degrade.
      expect(actual['type'], '"nnedi3"');
      print('  PASS');
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('stabilize: Stab params', () async {
      loadSchema('stabilize');
      final job = buildJob(
        testName: 'stabilize',
        stabilize: const StabilizeParameters(
          enabled: true,
          dxmax: 6,
          dymax: 8,
          mirror: 3,
        ),
      );
      print('  Generating Stab script...');
      final script = await generateScriptViaWorker(job);
      expect(script, contains('_stab_weave('));
      final actual = parseFilterParams(script, '_stab_weave(');
      print('  Parsed ${actual.length} params');
      expect(actual['dxmax'], '6');
      expect(actual['dymax'], '8');
      expect(actual['mirror'], '3');
      // Stab(clp, dxmax, dymax, mirror) — there is no `range` argument, and
      // passing one is a TypeError at script evaluation.
      expect(actual.containsKey('range'), isFalse);
      // Pitch correction is off by default: no extra module, no extra call.
      expect(script, isNot(contains('_stab_correct_pitch(')));
      print('  PASS');
    }, timeout: const Timeout(Duration(minutes: 2)));

    // --- STABILIZE pitch correction (issue #150) ---
    test('stabilize: auto pitch params', () async {
      loadSchema('stabilize'); // confirm schema parses
      const typed = StabilizeParameters(
        enabled: true, dxmax: 6, dymax: 2, pitchMode: PitchMode.auto,
        maxPitchDeviation: 1.5, smoothingRadius: 12, pitchEdgeFill: EdgeFill.black,
      );
      final script = await generateScriptViaWorker(
          buildJob(testName: 'stabilize_auto', stabilize: typed));
      final weave = parseFilterParams(script, '_stab_weave(');
      expect(weave['dxmax'], '6');
      expect(weave['dymax'], '2');
      expect(script, contains('_stab_correct_pitch('));
      final actual = parseFilterParams(script, '_stab_correct_pitch(');
      expect(actual['mode'], '"auto"');
      expect(actual['max_deviation_pct'], '1.5');
      expect(actual['radius'], '12');
      expect(actual['black'], 'True');
      expect(actual.containsKey('factors_path'), isFalse);
      expect(script.indexOf('_stab_weave('), lessThan(script.indexOf('_stab_correct_pitch(')));
      print('  PASS');
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('stabilize: file pitch reads the job\'s factor file at the trim offset', () async {
      final factors = File('${Directory.systemTemp.path}/vb_stab_${const Uuid().v4()}.pitch.txt');
      await factors.writeAsString('# reel 1\n1.001\n0.999\n1.0005\n');
      try {
        const typed = StabilizeParameters(
          enabled: true, weave: false, pitchMode: PitchMode.file, invertFactors: true,
        );
        final script = await generateScriptViaWorker(buildJob(
            testName: 'stabilize_file', stabilize: typed, pitchFactorsPath: factors.path));
        expect(script, isNot(contains('_stab_weave(')));
        final actual = parseFilterParams(script, '_stab_correct_pitch(');
        expect(actual['mode'], '"file"');
        expect(actual['invert'], 'True');
        // buildJob trims from frame 10: the lookup must start there.
        expect(actual['frame_offset'], '10');
        expect(actual['factors_path'], startsWith('r"'));
        print('  PASS');
      } finally {
        await factors.delete();
      }
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('chroma_fixes: LUTDeRainbow with its 10-bit guard', () async {
      loadSchema('chroma_fixes');
      final job = buildJob(
        testName: 'derainbow',
        chromaFixes: const ChromaFixParameters(
          enabled: true,
          applyDeRainbow: true,
          deRainbowCThresh: 12,
          deRainbowYThresh: 14,
        ),
      );
      print('  Generating LUTDeRainbow script...');
      final script = await generateScriptViaWorker(job);
      expect(script, contains('haf.LUTDeRainbow('));
      final actual = parseFilterParams(script, 'haf.LUTDeRainbow(');
      print('  Parsed ${actual.length} params');
      expect(actual['cthresh'], '12');
      expect(actual['ythresh'], '14');
      // Same 8-10 bit limit as LUTDeCrawl, verified by probing the bundle.
      // Above it, only the filter's change is applied at full depth (task #37).
      expect(script, contains("_pf.run_within(clip, 'havsfunc.LUTDeRainbow', _derainbow, label='LUTDeRainbow')"));
      print('  PASS');
    }, timeout: const Timeout(Duration(minutes: 2)));


    // --- Third batch: needs the fluxsmooth plugin (deps 1.9.0) --------------

    test('noise reduction: FluxSmoothT params', () async {
      loadSchema('noise_reduction');
      final job = buildJob(
        testName: 'nr_flux_t',
        noiseReduction: const NoiseReductionParameters(
          enabled: true,
          method: NoiseReductionMethod.fluxSmoothT,
          fluxTemporalThreshold: 9,
        ),
      );
      print('  Generating FluxSmoothT script...');
      final script = await generateScriptViaWorker(job);
      expect(script, contains('core.flux.SmoothT('));
      expect(script, isNot(contains('core.flux.SmoothST(')));
      final actual = parseFilterParams(script, 'core.flux.SmoothT(');
      expect(actual['temporal_threshold'], '9');
      print('  PASS');
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('noise reduction: FluxSmoothST params', () async {
      final job = buildJob(
        testName: 'nr_flux_st',
        noiseReduction: const NoiseReductionParameters(
          enabled: true,
          method: NoiseReductionMethod.fluxSmoothSt,
          fluxTemporalThreshold: 9,
          fluxSpatialThreshold: 11,
        ),
      );
      print('  Generating FluxSmoothST script...');
      final script = await generateScriptViaWorker(job);
      expect(script, contains('core.flux.SmoothST('));
      final actual = parseFilterParams(script, 'core.flux.SmoothST(');
      expect(actual['temporal_threshold'], '9');
      expect(actual['spatial_threshold'], '11');
      print('  PASS');
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('noise reduction: STPresso params', () async {
      final job = buildJob(
        testName: 'nr_stpresso',
        noiseReduction: const NoiseReductionParameters(
          enabled: true,
          method: NoiseReductionMethod.stPresso,
          stpressoLimit: 5,
          stpressoBias: 30,
          stpressoTthr: 16,
        ),
      );
      print('  Generating STPresso script...');
      final script = await generateScriptViaWorker(job);
      expect(script, contains('haf.STPresso('));
      final actual = parseFilterParams(script, 'haf.STPresso(');
      expect(actual['limit'], '5');
      expect(actual['bias'], '30');
      expect(actual['tthr'], '16');
      print('  PASS');
    }, timeout: const Timeout(Duration(minutes: 2)));


    // --- Batch four -------------------------------------------------------

    test('noise reduction: CTMF, with its pinned memsize and pinned dispatch',
        () async {
      loadSchema('noise_reduction');
      final job = buildJob(
        testName: 'nr_ctmf',
        noiseReduction: const NoiseReductionParameters(
          enabled: true,
          method: NoiseReductionMethod.ctmf,
          ctmfRadius: 4,
          ctmfPlanes: 0,
        ),
      );
      print('  Generating CTMF script...');
      final script = await generateScriptViaWorker(job);
      expect(script, contains('core.ctmf.CTMF('));
      final actual = parseFilterParams(script, 'core.ctmf.CTMF(');
      expect(actual['radius'], '4');
      // CTMF rejects 9-bit, but no 9-bit clip reaches it: pixel_format.rs
      // decodes a 9-bit source as 10-bit (task #31), so the block carries no
      // guard of its own.
      expect(script, isNot(contains('bits_per_sample == 9')));
      // At the plugin default, 16-bit radius 3 measures 0.79 fps against 42
      // here, for bit-identical output.
      expect(actual['memsize'], '16777216');
      // CTMF r5's AVX-512 kernel for 8-bit input crashes the process — vspipe
      // dies with an access violation and prints nothing, so the failure
      // arrives as ffmpeg reading an empty pipe, naming no filter. `opt=0` is
      // the plugin's own auto-detect and is what selects AVX-512, so the worker
      // always pins a level it has confirmed the CPU can run (2 = SSE2 or
      // 3 = AVX2, which are bit-identical to each other).
      expect(actual['opt'], anyOf('2', '3'),
          reason: 'CTMF must be pinned to SSE2 or AVX2');
      expect(script, isNot(contains('opt=0')),
          reason: 'auto-detect is what picks the AVX-512 kernel that crashes');
      expect(script, isNot(contains('opt=4')));
      print('  PASS');
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('deblock: DCTFilter builds exactly eight finite factors', () async {
      loadSchema('deblock');
      final job = buildJob(
        testName: 'deblock_dctfilter',
        deblock: const DeblockParameters(
          enabled: true,
          method: DeblockMethod.dctFilter,
          dctCutoff: 5,
          dctStrength: 0.6,
        ),
      );
      print('  Generating DCTFilter script...');
      final script = await generateScriptViaWorker(job);
      expect(script, contains('core.dctf.DCTFilter('));

      final start = script.indexOf('factors=[') + 'factors=['.length;
      final end = script.indexOf(']', start);
      final factors = script.substring(start, end).split(',');
      expect(factors.length, 8, reason: 'the plugin requires exactly 8');
      for (final f in factors) {
        final value = double.parse(f.trim());
        expect(value, inInclusiveRange(0.0, 1.0));
        expect(value.isFinite, isTrue,
            reason: 'the plugin accepts NaN and blackens the frame');
      }
      print('  PASS');
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('deblock: interlaced output is deblocked per field', () async {
      // Deinterlacing off + a detected field order: every method runs on each
      // field through plugin_formats.per_field (issue #330;
      // docs/reports/2026-11-deblock-order).
      loadSchema('deblock');
      // mpeg2stinx is a cross-field filter and always takes the whole frame
      // (asserted in its own test below).
      for (final method
          in DeblockMethod.values.where((m) => m != DeblockMethod.mpeg2stinx)) {
        final job = buildJob(
          testName: 'deblock_per_field_${method.name}',
          deblock: DeblockParameters(enabled: true, method: method),
        ).copyWith(detectedFieldOrder: FieldOrder.bottomFieldFirst);
        final script = await generateScriptViaWorker(job);
        final def = script.indexOf('def _per_field_deblock(clip):');
        final run = script.indexOf(
            "clip = _pf.per_field(clip, _per_field_deblock, tff=False, label='Deblock')");
        expect(def, greaterThan(0), reason: '$method: not wrapped');
        expect(run, greaterThan(def), reason: '$method: not run per field');
        final call = switch (method) {
          DeblockMethod.deblockQed => 'haf.Deblock_QED(',
          DeblockMethod.deblock => 'core.deblock.Deblock(',
          DeblockMethod.dctFilter => 'core.dctf.DCTFilter(',
          DeblockMethod.mpeg2stinx => throw StateError('excluded above'),
        };
        final at = script.indexOf(call);
        expect(at > def && at < run, isTrue,
            reason: '$method: the filter must run on the separated fields');
      }
      // Without a field order the source is treated as progressive.
      final progressive = await generateScriptViaWorker(buildJob(
        testName: 'deblock_whole_frame',
        deblock: const DeblockParameters(enabled: true),
      ));
      expect(progressive, contains('haf.Deblock_QED('));
      expect(progressive, isNot(contains('per_field')));
      print('  PASS');
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('interlaced output: vertical passes run per field (issue #330)',
        () async {
      // Noise Reduction and Sharpen stand for the eight wrapped passes
      // (test_279 covers them all): with Deinterlace off and a detected
      // order, each pass's block becomes a function run per field; without
      // an order the script has no trace of the wrapper.
      loadSchema('noise_reduction');
      loadSchema('sharpen');
      final job = buildJob(
        testName: 'per_field_nr_sharpen',
        noiseReduction: const NoiseReductionParameters(enabled: true),
        sharpen: const SharpenParameters(enabled: true),
      );
      final interlaced = await generateScriptViaWorker(
          job.copyWith(detectedFieldOrder: FieldOrder.topFieldFirst));
      for (final (fn, label) in [
        ('noise_reduction', 'Noise Reduction'),
        ('sharpen', 'Sharpen'),
      ]) {
        expect(interlaced, contains('def _per_field_$fn(clip):'));
        expect(interlaced,
            contains("clip = _pf.per_field(clip, _per_field_$fn, tff=True, label='$label')"));
      }
      // SMDegrain's own function, indented once more into the wrapper.
      expect(interlaced, contains('\n        clip = haf.SMDegrain(\n'));
      final progressive = await generateScriptViaWorker(job);
      expect(progressive, contains('haf.SMDegrain('));
      expect(progressive, isNot(contains('per_field')));
      print('  PASS');
    }, timeout: const Timeout(Duration(minutes: 2)));

    // --- deps 1.16.0: SangNom, vszip NLMeans, vs-jetpack ports (app 1.7.0) ---

    test('anti-alias: SangNom AA, strength reaching both axes', () async {
      loadSchema('anti_alias');
      final job = buildJob(
        testName: 'aa_sangnom',
        antiAlias: const AntiAliasParameters(
          enabled: true,
          method: AntiAliasMethod.sangnom,
          sangnomAa: 72,
        ),
      );
      final script = await generateScriptViaWorker(job);
      expect(script, contains('core.sangnom.SangNom(_aa, order=1, aa=72)'));
      expect(script,
          contains('core.sangnom.SangNom(core.std.Transpose(_aa), order=1, aa=72)'));
      expect(script, isNot(contains('haf.santiag(')));
      expect(script, isNot(contains('haf.daa(')));
      print('  PASS');
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('noise reduction: NLMeans (CPU) uses the KNLMeans settings, no OpenCL',
        () async {
      loadSchema('noise_reduction');
      final job = buildJob(
        testName: 'nr_nlm_cpu',
        noiseReduction: const NoiseReductionParameters(
          enabled: true,
          method: NoiseReductionMethod.nlMeans,
          knlmH: 2.5,
          knlmD: 2,
          knlmChroma: false,
        ),
      );
      // No OpenCL involved (test_201 checks it runs where KNLMeans is refused).
      final script = await generateScriptViaWorker(job);
      expect(script,
          contains('core.vszip.NLMeans(clip, d=2, a=2, s=4, h=2.50, channels="Y")'));
      expect(script, contains('    if False:'));
      expect(script, isNot(contains('core.knlm.KNLMeansCL(')));
      print('  PASS');
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('dehalo: vine params reach the ported block', () async {
      loadSchema('dehalo');
      final job = buildJob(
        testName: 'dehalo_vine',
        dehalo: const DehaloParameters(
          enabled: true,
          method: DehaloMethod.vine,
          vineStrength: 20.0,
          vineSharp: 0.75,
          vineSigma: 1.5,
        ),
      );
      final script = await generateScriptViaWorker(job);
      expect(script, contains('_vine_strength = 20.000'));
      expect(script, contains('_vine_sharp = 0.750'));
      expect(script, contains('_vine_sigma = 1.500'));
      expect(script, contains('core.vszip.NLMeans(_vine_y, d=0, a=2, s=0, h=_vine_strength)'));
      expect(script, isNot(contains('haf.DeHalo_alpha(')));
      print('  PASS');
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('deblock: mpeg2stinx takes the whole frame with the detected order',
        () async {
      loadSchema('deblock');
      final job = buildJob(
        testName: 'deblock_mpeg2stinx',
        deblock: const DeblockParameters(
            enabled: true, method: DeblockMethod.mpeg2stinx),
      ).copyWith(detectedFieldOrder: FieldOrder.bottomFieldFirst);
      final script = await generateScriptViaWorker(job);
      expect(script, contains('_stx_tff = False'));
      expect(script,
          contains('clip = core.std.SetFieldBased(core.std.Merge(_stx_1, _stx_2), 0)'));
      expect(script, isNot(contains('per_field')),
          reason: 'mpeg2stinx is a cross-field filter: never per field');
      print('  PASS');
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('ivtc: fade fix follows field matching, in the chosen mode', () async {
      loadSchema('deinterlace');
      for (final (fix, mode) in [(true, 'match'), (false, 'average')]) {
        final job = buildJob(
          testName: 'ivtc_fades_$fix',
          deinterlace: QTGMCParameters(
            enabled: true,
            method: DeinterlaceMethod.ivtc,
            tff: true,
            ivtcFixFades: fix,
            ivtcFadeMode: mode,
          ),
        );
        final script = await generateScriptViaWorker(job);
        if (fix) {
          final vfm = script.indexOf('core.vivtc.VFM(');
          final at = script.indexOf('_fade_fields = core.std.SeparateFields(');
          final decimate = script.indexOf('core.vivtc.VDecimate(');
          expect(at, greaterThan(vfm));
          expect(at, lessThan(decimate));
          expect(script, contains("if 'match' == 'average' else min(a, b)"));
        } else {
          expect(script, isNot(contains('_fade_fields')));
        }
      }
      print('  PASS');
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('grain: AddGrain params are not depth-scaled', () async {
      loadSchema('grain');
      final job = buildJob(
        testName: 'grain_add',
        grain: const GrainParameters(
          enabled: true,
          var_: 9.0,
          uvar: 2.0,
          constant: true,
        ),
      );
      print('  Generating AddGrain script...');
      final script = await generateScriptViaWorker(job);
      expect(script, contains('core.grain.Add('));
      final actual = parseFilterParams(script, 'core.grain.Add(');
      // `var` is already in 8-bit units and the plugin rescales internally, so
      // applying the _levels_8bit() treatment would quadruple grain at 10-bit.
      // format_double emits a trailing .0; assert the exact text so a change
      // in numeric formatting is visible rather than hidden.
      expect(actual['var'], '9.0');
      expect(actual['uvar'], '2.0');
      expect(actual['constant'], 'True');
      print('  PASS');
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('geometry: rotation restores the source pixel format', () async {
      loadSchema('geometry');
      final job = buildJob(
        testName: 'geometry_rotate',
        geometry: const GeometryParameters(
          enabled: true,
          rotation: Rotation.cw90,
          flipHorizontal: true,
        ),
      );
      print('  Generating rotate script...');
      final script = await generateScriptViaWorker(job);
      expect(script, contains('core.std.Turn90('));
      expect(script, contains('core.std.FlipHorizontal('));
      expect(script, isNot(contains('core.std.FlipVertical(')));
      // A quarter turn makes 4:2:2 into 4:4:0, which ffmpeg rejects outright,
      // and 4:1:1 into a format with no y4m identifier at all.
      expect(script, contains('_geom_src_format'));
      print('  PASS');
    }, timeout: const Timeout(Duration(minutes: 2)));


    test('color: SmoothLevels scales to the clip depth and pins useDB',
        () async {
      loadSchema('color_correction');
      final job = buildJob(
        testName: 'color_smooth_levels',
        colorCorrection: const ColorCorrectionParameters(
          enabled: true,
          applyLevels: true,
          smoothLevels: true,
          inputLow: 16,
          inputHigh: 235,
        ),
      );
      print('  Generating SmoothLevels script...');
      final script = await generateScriptViaWorker(job);
      expect(script, contains('haf.SmoothLevels('));
      // Same trap as std.Levels: SmoothLevels reads its levels in the clip's
      // own range, so they are scaled in-script from clip.format.
      expect(script, contains('input_low=_levels_8bit(16)'));
      expect(script, contains('input_high=_levels_8bit(235)'));
      // havsfunc calls core.f3kdb.Deband; this bundle ships neo_f3kdb, so the
      // default useDB=True fails on every format.
      expect(script, contains('useDB=False'));
      expect(script, isNot(contains('clip = core.std.Levels(')));
      print('  PASS');
    }, timeout: const Timeout(Duration(minutes: 2)));


    // --- Batch five: needs bifrost + retinex (deps 1.9.0) -------------------

    test('chroma_fixes: Bifrost at the source depth (task #60)', () async {
      loadSchema('chroma_fixes');
      final job = buildJob(
        testName: 'chroma_bifrost',
        chromaFixes: const ChromaFixParameters(
          enabled: true,
          applyBifrost: true,
          bifrostLumaThresh: 12.0,
          bifrostVariation: 3,
          bifrostInterlaced: false,
        ),
      );
      print('  Generating Bifrost script...');
      final script = await generateScriptViaWorker(job);
      expect(script, contains('core.bifrost.Bifrost('));
      final actual = parseFilterParams(script, 'core.bifrost.Bifrost(');
      expect(actual['variation'], '3');
      expect(actual['interlaced'], 'False');
      // v4.0 runs at every depth (task #60). The call stays inside run_within
      // for the plugin's frame-size limit (plugin_formats.py).
      expect(script, contains("_pf.run_within(clip, 'bifrost.Bifrost', _bifrost, label='Bifrost')"));
      print('  PASS');
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('chroma_fixes: DeDot with its 8-bit guard', () async {
      loadSchema('chroma_fixes');
      final job = buildJob(
        testName: 'chroma_dedot',
        chromaFixes: const ChromaFixParameters(
          enabled: true,
          applyDedot: true,
          dedotLuma2d: 31,
          dedotLumaT: 22,
          dedotChromaT1: 17,
          dedotChromaT2: 7,
        ),
      );
      print('  Generating DeDot script...');
      final script = await generateScriptViaWorker(job);
      expect(script, contains('core.dedot.Dedot('));
      final actual = parseFilterParams(script, 'core.dedot.Dedot(');
      expect(actual['luma_2d'], '31');
      expect(actual['luma_t'], '22');
      expect(actual['chroma_t1'], '17');
      expect(actual['chroma_t2'], '7');
      // 8-bit only; a deeper source gets only its change applied at full depth
      // (task #37).
      expect(script, contains("_pf.run_within(clip, 'dedot.Dedot', _dedot, label='Dedot')"));
      print('  PASS');
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('color: shadow detail runs on luma only', () async {
      loadSchema('color_correction');
      final job = buildJob(
        testName: 'color_shadow_detail',
        colorCorrection: const ColorCorrectionParameters(
          enabled: true,
          applyShadowDetail: true,
          shadowSigma: 120.0,
        ),
      );
      print('  Generating shadow detail script...');
      final script = await generateScriptViaWorker(job);
      expect(script, contains('core.retinex.MSRCP('));
      // MSRCP rejects subsampled formats and every source here is one, so the
      // luma plane is processed alone rather than round-tripping via 4:4:4.
      expect(script, contains('colorfamily=vs.GRAY'));
      print('  PASS');
    }, timeout: const Timeout(Duration(minutes: 2)));

    // --- needs vszip (issue #90) ---------------------------------------------

    test('color: local contrast reaches vszip.CLAHE on luma, deciding at 8-bit',
        () async {
      loadSchema('color_correction');
      final job = buildJob(
        testName: 'color_local_contrast',
        colorCorrection: const ColorCorrectionParameters(
          enabled: true,
          applyLocalContrast: true,
          localContrastStrength: 0.65,
          localContrastTiles: 6,
        ),
      );
      print('  Generating local contrast script...');
      final script = await generateScriptViaWorker(job);
      expect(script, contains('clip = _local_contrast(clip, 0.65, 6)'));
      expect(script, contains('core.vszip.CLAHE('));
      // vszip equalizes every plane it is given, so luma goes in alone.
      expect(script,
          contains('y = core.std.ShufflePlanes(c, planes=0, colorfamily=vs.GRAY)'));
      // Its limit is a whole count per histogram bin, which a deep histogram
      // can't scale to: it decides on an 8-bit copy and only its change is
      // applied at the clip's depth (task #56 F7).
      expect(script, contains("_pf.change_at(y, vs.core.get_video_format(vs.GRAY8), _clahe"));
      expect(script, isNot(contains('content_bits')));
      // Strength blends over a fixed limit rather than being the limit.
      expect(script, contains('    limit_8bit = 2\n'));
      expect(script, contains('work = core.std.Merge(y, work, weight=amount)'));
      print('  PASS');
    }, timeout: const Timeout(Duration(minutes: 2)));

    // --- IVTC (core.vivtc.VFM + VDecimate) high-bit-depth guard ---
    // VFM only accepts 8-bit YUV/GRAY, so IVTC on a 10-bit source (e.g. ProRes
    // 422, yuv422p10le) must run field matching on an 8-bit metrics copy while
    // emitting full-depth pixels via clip2. Assert that wiring is in the script.
    test('ivtc: VFM/VDecimate 8-bit guard + clip2', () async {
      final job = buildJob(
        testName: 'ivtc_guard',
        deinterlace: const QTGMCParameters(
          enabled: true, method: DeinterlaceMethod.ivtc, tff: true,
        ),
      );
      print('  Generating IVTC script...');
      final script = await generateScriptViaWorker(job);
      expect(script, contains('bits_per_sample == 8'));
      expect(script, contains('core.vivtc.VFM(_ivtc_metrics'));
      expect(script, contains('clip2=_ivtc_src'));
      expect(script, contains('core.vivtc.VDecimate(clip'));
      print('  PASS');
    }, timeout: const Timeout(Duration(minutes: 2)));

    // --- Bwdif + NNEDI3 (task #81) ---
    // znedi3 (x86) refuses a 4:2:0 frame 2 mod 4 high without dh; the edeint
    // goes through _nnedi3(), which pads it through the 'nnedi3.nnedi3'
    // contract.
    test('bwdif: high-quality interpolation goes through the padded _nnedi3()', () async {
      final job = buildJob(
        testName: 'bwdif_edeint',
        deinterlace: const QTGMCParameters(
          enabled: true, method: DeinterlaceMethod.bwdif, bwdifEdeint: true, tff: true,
        ),
      );
      final script = await generateScriptViaWorker(job);
      expect(script, contains('_bwdif_edi = _nnedi3(clip, field=3, dh=False)'));
      expect(script, contains('core.bwdif.Bwdif(clip, field=3, edeint=_bwdif_edi)'));
      expect(script, contains("_pf.run_within(clip, 'nnedi3.nnedi3', _nnedi3_plugin"));
    }, timeout: const Timeout(Duration(minutes: 2)));

    // --- Soft Telecine (issue #108) ---
    // The method left Bwdif's block in the script with `{{BWDIF_FIELD}}` raw,
    // which vspipe reports as a Python SyntaxError on every source.
    test('soft telecine: VDecimate only, no other method\'s block', () async {
      // Soft Telecine decimates only at a pulldown rate (issue #174). The
      // fixture is 25 fps, which a job without a rate now gets from the
      // worker's source model (task #50), so the job declares one.
      final job = buildJob(
        testName: 'soft_telecine',
        deinterlace: const QTGMCParameters(
          enabled: true, method: DeinterlaceMethod.softTelecine,
        ),
      ).copyWith(inputFrameRate: 30000 / 1001);
      print('  Generating soft telecine script...');
      final script = await generateScriptViaWorker(job);
      expect(script, contains('core.vivtc.VDecimate(clip)'));
      expect(script, isNot(contains('core.bwdif.Bwdif(')));
      expect(script, isNot(contains('core.vivtc.VFM(')));
      expect(script, isNot(contains('haf.QTGMC(')));
      expect(script, isNot(contains('{{BWDIF_')));
      expect(script, isNot(contains('{{#DEINT')));
      // Task #33: film frames are progressive, so nothing marks them
      // field-based (a later resize would resample their chroma per field).
      expect(script, isNot(contains('SetFieldBased(clip, 2)')));
      expect(script, isNot(contains('SetFieldBased(clip, 1)')));
      print('  PASS');
    }, timeout: const Timeout(Duration(minutes: 2)));

    // --- AI upscale strength (1.7.0) ---
    // Below 1 the network's result is blended with a Spline36 upscale of the
    // same frame in one std.Merge; at 1 nothing is added. Needs VSNCNN to run
    // here (the worker refuses an AI job it cannot run), so it follows the
    // GPU rule: tagged `gpu` (left out on the GPU-less CI runners), skipped
    // without Vulkan unless VAPOURBOX_EXPECT_VULKAN=1.
    test('crop_resize: AI strength blends a Spline36 upscale into the AI result', () async {
      if (!await requireGpuPlugin('--probe-upscale')) return;
      // Real-ESRGAN's anime model is an add-on (deps 1.16.0 on).
      await WorkerHarness.ensureAddon('upscale-anime');
      CropResizeParameters crop(double strength) => ParameterConverter.toCropResize(
          ParameterConverter.fromCropResize(CropResizeParameters(
              enabled: true,
              useIntegerUpscale: true,
              upscaleMethod: UpscaleMethod.realEsrgan,
              aiStrength: strength)));
      final blended = await generateScriptViaWorker(
          buildJob(testName: 'ai_strength', cropResize: crop(0.7)));
      expect(blended, contains('core.ncnn.Model(_ai_rgb, network_path=_ai_model'));
      expect(blended, contains('clip = core.std.Merge(core.resize.Spline36(_ai_src, '
          'width=clip.width, height=clip.height), clip, weight=0.700)'));
      final full = await generateScriptViaWorker(
          buildJob(testName: 'ai_strength_full', cropResize: crop(1.0)));
      expect(full, isNot(contains('core.std.Merge(core.resize.Spline36(_ai_src')));
      expect(full, isNot(contains('AI_STRENGTH')));
    }, timeout: const Timeout(Duration(minutes: 2)), tags: ['gpu']);

    // --- Add-on AI upscalers (1.7.0) ---
    // Real-ESRGAN General (4x only: resampled to 2x after the network, the
    // denoise variant on request) and Live Action SPAN (2x only: twice for
    // 4x), each from the upscale-general add-on's directory. Installs the
    // add-on (11 MB) with the app's own installer, so a dead link or changed
    // hash fails here.
    test('crop_resize: add-on upscalers load their models with their factor rules', () async {
      if (!await requireGpuPlugin('--probe-upscale')) return;
      await WorkerHarness.ensureAddon('upscale-general');
      // The models the script runs, by file name, each checked to come from
      // the add-on's own directory.
      List<String> models(String script) {
        final line = RegExp(r'for _ai_model in \[(.*)\]:').firstMatch(script)!.group(1)!;
        final names = <String>[];
        for (final m in RegExp(r"'([^']*)'").allMatches(line)) {
          final path = m.group(1)!.replaceAll(r'\\', '/');
          expect(path, contains('upscale-general/'), reason: path);
          names.add(path.split('/').last);
        }
        return names;
      }

      Future<String> script(UpscaleMethod m, int factor, {bool denoise = false}) =>
          generateScriptViaWorker(buildJob(
              testName: 'addon_upscale_${m.name}_$factor',
              cropResize: CropResizeParameters(
                  enabled: true,
                  useIntegerUpscale: true,
                  upscaleMethod: m,
                  upscaleFactor: factor,
                  generalDenoise: denoise)));
      final general2 = await script(UpscaleMethod.realEsrganGeneral, 2);
      expect(models(general2), ['upscale-realesr-general-x4v3.onnx']);
      expect(general2, contains('_ai_rgb = core.resize.Spline36(_ai_rgb, width=_ai_rgb.width * 2 // _ai_scale'));
      final general4 = await script(UpscaleMethod.realEsrganGeneral, 4, denoise: true);
      expect(models(general4), ['upscale-realesr-general-wdn-x4v3.onnx']);
      expect(general4, isNot(contains('// _ai_scale')));
      final span4 = await script(UpscaleMethod.liveAction, 4);
      expect(models(span4), List.filled(2, '2xLiveActionV1_SPAN_490000.onnx'));
      expect(span4, isNot(contains('// _ai_scale')));
    }, timeout: const Timeout(Duration(minutes: 5)), tags: ['gpu']);
  });

  // Issue #177: each Strength step, chosen as the panel chooses it (the
  // schema's preset values through the converter), reaches the script.
  group('Strength steps (issue #177)', () {
    const keywords = {
      'smDegrainTr': 'tr', 'smDegrainThSAD': 'thSAD',
      'mcTemporalProfile': 'settings', 'mcTemporalPost': 'post', 'mcTemporalRadius': 'radius',
      'qtgmcEzDenoise': 'EZDenoise',
      'mcleanStrength': 'strength', 'mcleanThsad': 'thSAD', 'mcleanRn': 'rn', 'mcleanSharp': 'sharp',
      'strength': 'strength', 'overshoot': 'overshoot', 'undershoot': 'undershoot',
      'casSharpness': 'sharpness', 'warpDepth': 'depth',
    };
    String literal(Object v) => switch (v) {
          String s => '"$s"',
          double d when d == d.roundToDouble() => d.toStringAsFixed(1),
          _ => '$v',
        };

    for (final filter in ['noise_reduction', 'sharpen']) {
      final schema = loadSchema(filter);
      for (final preset in schema.parameterPresets!.values.where((p) => p.label == 'Strength')) {
        final method = (preset.visibleWhen!['method'] as List).single as String;
        for (final step in ['Light', 'Strong', 'Very strong']) {
          test('$filter $method $step', () async {
            final enabled = filter == 'noise_reduction'
                ? ParameterConverter.fromNoiseReduction(
                    const NoiseReductionParameters(enabled: true))
                : ParameterConverter.fromSharpen(const SharpenParameters(enabled: true));
            final dyn = enabled.withValues({'method': method, ...preset.options[step]!});
            final job = filter == 'noise_reduction'
                ? buildJob(
                    testName: 'strength_${method}_$step',
                    // QTGMC's built-in denoiser exists only with deinterlacing on.
                    deinterlace: method == 'qtgmc_builtin'
                        ? const QTGMCParameters(enabled: true, tff: true)
                        : null,
                    noiseReduction: ParameterConverter.toNoiseReduction(dyn))
                : buildJob(
                    testName: 'strength_${method}_$step',
                    sharpen: ParameterConverter.toSharpen(dyn));
            final script = await generateScriptViaWorker(job);
            for (final MapEntry(key: id, value: v) in preset.options[step]!.entries) {
              final kw = keywords[id];
              if (kw == null) continue; // thSADC (only when it differs), keep grain
              expect(script, contains('$kw=${literal(v)}'), reason: '$method $step $id');
            }
          });
        }
      }
    }
  });
}
