import 'package:json_annotation/json_annotation.dart';
import 'package:uuid/uuid.dart';

import 'chroma_denoise_parameters.dart';
import 'chroma_fix_parameters.dart';
import 'color_correction_parameters.dart';
import 'crop_resize_parameters.dart';
import 'deband_parameters.dart';
import 'deblock_parameters.dart';
import 'dehalo_parameters.dart';
import 'descratch_parameters.dart';
import 'deflicker_parameters.dart';
import 'edge_repair_parameters.dart';
import 'encoding_settings.dart';
import 'noise_reduction_parameters.dart';
import 'qtgmc_parameters.dart';
import 'sharpen_parameters.dart';
import 'stabilize_parameters.dart';
import 'processing_pipeline.dart';
import 'spotless_parameters.dart';
import 'video_job.dart';

part 'processing_preset.g.dart';

/// What kind of choice a preset represents, which is how the preset menu groups
/// them.
///
/// Mixing "how hard should it try" with "what did you capture" in one flat list
/// makes both harder to pick from — they answer different questions.
enum PresetCategory {
  /// A quality/speed tier. Differs from its siblings only in effort, not in
  /// which problems it fixes.
  @JsonValue('quality')
  quality,

  /// Shaped for a kind of source: a VHS tape, a DVD, a film scan.
  @JsonValue('source')
  source,

  /// Anything the user saved themselves.
  @JsonValue('custom')
  custom,
}

/// A saved preset containing filter and encoding settings.
@JsonSerializable(explicitToJson: true)
class ProcessingPreset {
  /// Unique identifier for this preset.
  final String id;

  /// User-defined name for this preset.
  final String name;

  /// Optional description of what this preset is for.
  final String? description;

  /// The processing pipeline settings.
  final ProcessingPipeline pipeline;

  /// The encoding settings.
  final EncodingSettings encodingSettings;

  /// When this preset was created.
  final DateTime createdAt;

  /// Whether this is a built-in preset (read-only).
  final bool isBuiltIn;

  /// Which group this belongs to in the preset menu. Declared by each built-in
  /// factory rather than looked up from a list of ids elsewhere, so a new preset
  /// cannot silently land in the wrong group. Defaults to [PresetCategory.custom],
  /// which is right for anything a user saves and for presets saved before this
  /// field existed.
  final PresetCategory category;

  ProcessingPreset({
    String? id,
    required this.name,
    this.description,
    required this.pipeline,
    required this.encodingSettings,
    DateTime? createdAt,
    this.isBuiltIn = false,
    this.category = PresetCategory.custom,
  })  : id = id ?? const Uuid().v4(),
        createdAt = createdAt ?? DateTime.now();

  factory ProcessingPreset.fromJson(Map<String, dynamic> json) {
    final settings = json['encodingSettings'];
    final pipeline = json['pipeline'];
    if (settings is Map<String, dynamic> &&
        !settings.containsKey('trackSettingsVersion') &&
        pipeline is Map<String, dynamic>) {
      json['encodingSettings'] = {...settings, ...legacySubtitleDelivery(pipeline['subtitles'])};
    }
    return _$ProcessingPresetFromJson(json);
  }

  /// A preset saved before task #185 delivered only the generated subtitles,
  /// from the Subtitles pass's output, and kept the source's tracks in the
  /// video in every mode. As Output → Subtitles: a generated .srt alone
  /// becomes Both (source tracks stay in the video and also get files), a
  /// burn-in burns in the generated subtitles, and a file to burn in is
  /// [BurnInChoice.file]. Twin of the worker's `legacy_delivery`.
  static Map<String, dynamic> legacySubtitleDelivery(Object? subtitles) {
    if (subtitles is! Map || subtitles['enabled'] != true) return const {};
    final burnPath = (subtitles['burnInPath'] as String? ?? '').trim();
    final output = subtitles['output'] as String? ?? 'srt_file';
    final delivery = switch (output) {
      'embed' || 'burn_in' => SubtitleDelivery.inVideo,
      _ => SubtitleDelivery.both,
    };
    final burn = burnPath.isNotEmpty
        ? BurnInChoice.file
        : (output == 'burn_in' || output == 'burn_in_and_srt')
            ? BurnInChoice.generated
            : BurnInChoice.off;
    return {
      'subtitleDelivery': delivery.value,
      'burnIn': burn.value,
      if (burnPath.isNotEmpty) 'burnInFile': burnPath,
    };
  }
  Map<String, dynamic> toJson() => _$ProcessingPresetToJson(this);

  ProcessingPreset copyWith({
    String? id,
    String? name,
    String? description,
    ProcessingPipeline? pipeline,
    EncodingSettings? encodingSettings,
    DateTime? createdAt,
    bool? isBuiltIn,
    PresetCategory? category,
  }) {
    return ProcessingPreset(
      id: id ?? this.id,
      name: name ?? this.name,
      description: description ?? this.description,
      pipeline: pipeline ?? this.pipeline,
      encodingSettings: encodingSettings ?? this.encodingSettings,
      createdAt: createdAt ?? this.createdAt,
      isBuiltIn: isBuiltIn ?? this.isBuiltIn,
      category: category ?? this.category,
    );
  }

  /// Built-in preset: Fast (quick processing, lower quality).
  static ProcessingPreset builtInFast() {
    return ProcessingPreset(
      id: 'builtin-fast',
      name: 'Fast',
      description: 'Quick processing with lower quality settings',
      pipeline: ProcessingPipeline(
        // Bwdif rather than a cheaper QTGMC: measured 622 fps against QTGMC
        // Fast's 150. Until now this tier was only a faster QTGMC, which is
        // not what "Fast" should mean. The QTGMC preset is kept so that
        // switching method in the UI lands somewhere sensible.
        deinterlace: QTGMCParameters(
          enabled: true,
          method: DeinterlaceMethod.bwdif,
          preset: QTGMCPreset.faster,
        ),
      ),
      encodingSettings: EncodingSettings(
        encoderPreset: 'fast',
        quality: 20,
      ),
      isBuiltIn: true,
      category: PresetCategory.quality,
    );
  }

  /// Built-in preset: Balanced (good quality/speed tradeoff).
  static ProcessingPreset builtInBalanced() {
    return ProcessingPreset(
      id: 'builtin-balanced',
      name: 'Balanced',
      description: 'Good balance between quality and processing speed',
      pipeline: ProcessingPipeline(
        deinterlace: QTGMCParameters(
          enabled: true,
          preset: QTGMCPreset.slow,
        ),
      ),
      encodingSettings: EncodingSettings(
        encoderPreset: 'medium',
        quality: 18,
      ),
      isBuiltIn: true,
      category: PresetCategory.quality,
    );
  }

  /// Built-in preset: High Quality (best quality, slower).
  static ProcessingPreset builtInHighQuality() {
    return ProcessingPreset(
      id: 'builtin-high-quality',
      name: 'High Quality',
      description: 'Maximum quality with slower processing',
      pipeline: ProcessingPipeline(
        deinterlace: QTGMCParameters(
          enabled: true,
          preset: QTGMCPreset.slower,
          sourceMatch: 3,
          lossless: 2,
        ),
      ),
      encodingSettings: EncodingSettings(
        encoderPreset: 'slow',
        quality: 16,
      ),
      isBuiltIn: true,
      category: PresetCategory.quality,
    );
  }

  /// Built-in preset: VHS Cleanup.
  static ProcessingPreset builtInVhsCleanup() {
    return ProcessingPreset(
      id: 'builtin-vhs-cleanup',
      name: 'VHS Cleanup',
      description: 'Optimized for VHS tape cleanup',
      pipeline: ProcessingPipeline(
        deinterlace: QTGMCParameters(
          enabled: true,
        ),
        noiseReduction: NoiseReductionParameters(
          enabled: true,
          preset: NoiseReductionPreset.custom,
          method: NoiseReductionMethod.smDegrain,
          smDegrainTr: 2,
          smDegrainThSAD: 300,
          smDegrainThSADC: 150,
          smDegrainRefine: true,
          smDegrainPrefilter: 2,
        ),
        // CCD is the filter the restoration community reaches for first on
        // tape, and it was shipping unused: chroma noise on VHS is a different
        // failure from the luma grain SMDegrain handles, so one does not cover
        // the other.
        chromaDenoise: ChromaDenoiseParameters(
          enabled: true,
          threshold: 5.0,
        ),
        // Dot crawl along sharp colour edges is the signature composite-capture
        // artefact, and nothing in this preset touched it.
        chromaFixes: ChromaFixParameters(
          enabled: true,
          preset: ChromaFixPreset.custom,
          applyDedot: true,
        ),
        dehalo: DehaloParameters(
          enabled: true,
          method: DehaloMethod.dehaloAlpha,
          rx: 3.0,
          ry: 3.0,
        ),
        // Composite captures are soft, and LSFmod is the sharpener that suits
        // them because it is built not to add halos — which matters here more
        // than usual, since the dehalo pass above has just removed some.
        // Modest strength: this runs after a denoise, and sharpening a denoised
        // picture hard is how tape captures end up looking artificial. The
        // Strength step Light (issue #177): it was strength 80 / overshoot 1,
        // which the probe found barely changed a picture; Light restores more
        // of a slight softening at a lower strength, and stays under the halo
        // threshold.
        sharpen: SharpenParameters(
          enabled: true,
          method: SharpenMethod.lsfmod,
          strength: 50,
          overshoot: 8,
          undershoot: 8,
        ),
        // Dirty edge rows are near-universal on tape, and cropping them away
        // throws picture away with them. Two rows all round is the common case;
        // the counts move in twos, which is what keeps chroma aligned.
        edgeRepair: EdgeRepairParameters(
          enabled: true,
          left: 2,
          right: 2,
          top: 2,
          bottom: 2,
        ),
      ),
      encodingSettings: EncodingSettings(
        codec: VideoCodec.ffv1,
        container: ContainerFormat.mkv,
        encoderPreset: 'medium',
        quality: 18,
      ),
      isBuiltIn: true,
      category: PresetCategory.source,
    );
  }

  /// Built-in preset: DVD IVTC.
  static ProcessingPreset builtInDvdIvtc() {
    return ProcessingPreset(
      id: 'builtin-dvd-ivtc',
      name: 'DVD IVTC',
      description: 'Inverse telecine for NTSC DVD sources (29.97i \u2192 23.976p)',
      pipeline: ProcessingPipeline(
        deinterlace: QTGMCParameters(
          enabled: true,
          method: DeinterlaceMethod.ivtc,
          ivtcOrder: 1, // TFF (standard for DVD)
          ivtcMode: 1,
          ivtcCycle: 5,
        ),
      ),
      encodingSettings: EncodingSettings(
        encoderPreset: 'medium',
        quality: 18,
      ),
      isBuiltIn: true,
      category: PresetCategory.source,
    );
  }

  /// Built-in preset: PAL DVD / digital broadcast (576i MPEG-2).
  ///
  /// Named for the source rather than the technique, which is the point: the
  /// user knows what they fed in, not which denoiser it wants. MPEG-2 at DVD and
  /// broadcast bitrates blocks visibly, so this pairs deinterlacing with a
  /// deblock and deliberately leaves denoising off — the picture is usually
  /// clean, and denoising it costs detail for nothing.
  static ProcessingPreset builtInPalDvd() {
    return ProcessingPreset(
      id: 'builtin-pal-dvd',
      name: 'PAL DVD / Broadcast',
      description: 'Interlaced 576i MPEG-2: deinterlace and deblock, no denoise',
      pipeline: ProcessingPipeline(
        deinterlace: QTGMCParameters(
          enabled: true,
          preset: QTGMCPreset.slow,
        ),
        deblock: DeblockParameters(
          enabled: true,
          method: DeblockMethod.deblockQed,
        ),
      ),
      encodingSettings: EncodingSettings(
        encoderPreset: 'medium',
        quality: 18,
      ),
      isBuiltIn: true,
      category: PresetCategory.source,
    );
  }

  /// Built-in preset: DV camcorder tape (DV/DVCAM, interlaced).
  ///
  /// DV's heavily subsampled chroma (4:1:1 on NTSC, 4:2:0 on PAL) misaligns and
  /// bleeds, so the chroma work matters more here than the noise work. Noise is
  /// light rather than off: DV tape is grainier than a DVD but far cleaner than
  /// VHS.
  static ProcessingPreset builtInDvCamcorder() {
    return ProcessingPreset(
      id: 'builtin-dv-camcorder',
      name: 'DV Camcorder Tape',
      description: 'Interlaced DV: deinterlace, fix chroma alignment, light denoise',
      pipeline: ProcessingPipeline(
        deinterlace: QTGMCParameters(
          enabled: true,
          preset: QTGMCPreset.slow,
          chromaUpsampleFix: true,
        ),
        // fromPreset, not `preset:` — the enum on its own is only a label, and
        // passing it without the matching values leaves every threshold at its
        // default, i.e. "light" would denoise exactly as hard as "moderate".
        noiseReduction:
            NoiseReductionParameters.fromPreset(NoiseReductionPreset.light),
        chromaFixes: ChromaFixParameters(
          enabled: true,
          preset: ChromaFixPreset.custom,
          applyChromaBleedingFix: true,
          // DV's problem is chroma alignment above all, and measuring it beats
          // asking the user to guess it on a slider.
          applyAutoChroma: true,
        ),
        // DV's chroma is heavily subsampled and noisy with it, and the light
        // luma denoise above deliberately leaves it alone. Gentler than the VHS
        // setting: DV chroma is misaligned more than it is dirty.
        chromaDenoise: ChromaDenoiseParameters(
          enabled: true,
          threshold: 3.0,
        ),
      ),
      encodingSettings: EncodingSettings(
        encoderPreset: 'medium',
        quality: 18,
      ),
      isBuiltIn: true,
      category: PresetCategory.source,
    );
  }

  /// Built-in preset: 8mm / Super 8 film scan.
  ///
  /// A film scan is already progressive, so deinterlacing is off — running it
  /// would only soften the picture. What film has instead is physical damage,
  /// which is what DeScratch and SpotLess are for. Encodes to FFV1 because a
  /// scan is usually a master, not a delivery copy.
  static ProcessingPreset builtInFilmScan() {
    return ProcessingPreset(
      id: 'builtin-film-scan',
      name: '8mm / Super 8 Film Scan',
      description:
          'Progressive film scan: dust, scratches and grain — no deinterlacing',
      pipeline: ProcessingPipeline(
        // Explicitly off, and it has to be: QTGMCParameters defaults to
        // `enabled: true`, so a preset that simply omits deinterlacing gets it
        // anyway — which on a progressive scan just softens the picture.
        deinterlace: QTGMCParameters(enabled: false),
        descratch: DeScratchParameters(enabled: true),
        spotless: SpotLessParameters(enabled: true),
        noiseReduction:
            NoiseReductionParameters.fromPreset(NoiseReductionPreset.moderate),
        // Gate weave is the first thing anyone notices on a cine scan, and this
        // pass shipped for exactly this source while no preset used it. The
        // pipeline already runs Stabilize last before Crop/Resize, so the thin
        // empty edges it exposes can be cropped afterwards.
        stabilize: StabilizeParameters(enabled: true),
        // Brightness pulsing is the other half of what a cine scan suffers
        // from, and the whole-frame method removes about 83% of it.
        deflicker: DeflickerParameters(enabled: true),
      ),
      encodingSettings: EncodingSettings(
        codec: VideoCodec.ffv1,
        container: ContainerFormat.mkv,
        encoderPreset: 'medium',
        quality: 18,
      ),
      isBuiltIn: true,
      category: PresetCategory.source,
    );
  }

  /// Built-in preset: anime DVD (telecined film, drawn line art).
  ///
  /// Telecined, so it wants IVTC rather than deinterlacing. Line art shows the
  /// two faults live action mostly hides: halos from the broadcast chain's
  /// sharpening, and banding across the large flat colour areas.
  static ProcessingPreset builtInAnimeDvd() {
    return ProcessingPreset(
      id: 'builtin-anime-dvd',
      name: 'Anime DVD',
      description: 'Telecined line art: inverse telecine, dehalo and deband',
      pipeline: ProcessingPipeline(
        deinterlace: QTGMCParameters(
          enabled: true,
          method: DeinterlaceMethod.ivtc,
          ivtcOrder: 1,
          ivtcMode: 1,
          ivtcCycle: 5,
        ),
        dehalo: DehaloParameters(
          enabled: true,
          method: DehaloMethod.fineDehalo,
        ),
        deband: DebandParameters(enabled: true),
        // Composite-mastered anime discs are notorious for rainbowing on fine
        // line art. LUTDeRainbow shipped for this and was used by nothing.
        chromaFixes: ChromaFixParameters(
          enabled: true,
          preset: ChromaFixPreset.custom,
          applyDeRainbow: true,
          // Complementary rather than redundant: measured, each reaches a crawl
          // geometry the other leaves alone.
          applyDedot: true,
        ),
      ),
      encodingSettings: EncodingSettings(
        encoderPreset: 'medium',
        quality: 18,
      ),
      isBuiltIn: true,
      category: PresetCategory.source,
    );
  }

  /// Get all built-in presets.
  ///
  /// Ordered so the source-shaped presets come after the three quality tiers:
  /// a user who knows what they captured should be able to find it by name.
  /// Built-in preset: dim or night-time video from a phone or camera.
  ///
  /// Footage like this is almost always progressive, so deinterlacing is off.
  /// It is also noisy, and lifting local contrast amplifies noise along with
  /// detail, so the luma and chroma noise come down first; the pipeline runs
  /// both denoisers before Color Correction. CLAHE at its default strength is
  /// the whole lift — measured on a darkened clip it takes mean luma from 28 to
  /// 43 (8-bit levels) without a global curve, so lamps and windows are not
  /// blown out the way a gamma lift would blow them (issue #90).
  static ProcessingPreset builtInLowLight() {
    return ProcessingPreset(
      id: 'builtin-low-light',
      name: 'Low-Light Phone / Camera Video',
      description:
          'Dim, noisy progressive footage: denoise, then lift local contrast',
      pipeline: ProcessingPipeline(
        deinterlace: QTGMCParameters(enabled: false),
        noiseReduction:
            NoiseReductionParameters.fromPreset(NoiseReductionPreset.light),
        chromaDenoise: ChromaDenoiseParameters(enabled: true),
        colorCorrection: ColorCorrectionParameters(
          enabled: true,
          applyLocalContrast: true,
          // Low-light footage is the case for a firmer lift than the 0.3
          // default; 0.5 raised a dark test frame's mean luma from 34 to 46.
          localContrastStrength: 0.5,
        ),
      ),
      encodingSettings: EncodingSettings(
        encoderPreset: 'medium',
        quality: 18,
      ),
      isBuiltIn: true,
      category: PresetCategory.source,
    );
  }

  /// Built-in preset: an SD tape capture made into an HD file for YouTube or
  /// a TV (app 1.7.0).
  ///
  /// The tape cleanup of [builtInVhsCleanup], kept lighter, then the three
  /// things an SD capture needs before an HD screen shows it properly: square
  /// pixels (a TV or YouTube stretches anamorphic SD unpredictably), an NNEDI3
  /// doubling resized to 1080 lines (a plain resize from 576 lines is soft),
  /// and BT.709 colour — an HD-sized picture left in BT.601 is decoded as 709
  /// by many players, which shifts greens and reds. Light CAS after the
  /// upscale, on the delivered pixels. H.264 at CRF 17 in 8-bit 4:2:0 MP4 with
  /// AAC: what every TV, browser and upload service plays, which a 4:2:2
  /// capture-card source would otherwise not be.
  static ProcessingPreset builtInSdTapeToHd() {
    return ProcessingPreset(
      id: 'builtin-sd-tape-to-hd',
      name: 'SD Tape \u2192 HD (YouTube / TV)',
      description:
          'VHS / Hi8 / DV capture: deinterlace, clean up, upscale to 1080 lines in BT.709',
      pipeline: ProcessingPipeline(
        deinterlace: QTGMCParameters(
          enabled: true,
          preset: QTGMCPreset.slow,
        ),
        // fromPreset: the enum alone is only a label.
        noiseReduction:
            NoiseReductionParameters.fromPreset(NoiseReductionPreset.light),
        chromaDenoise: ChromaDenoiseParameters(
          enabled: true,
          threshold: 4.0,
        ),
        cropResize: CropResizeParameters(
          enabled: true,
          preset: CropResizePreset.custom,
          // Cropping stays off: how much a tape needs is measured per source
          // (Crop & Resize's Detect). These are the panel's own starting
          // values, so ticking Enable Cropping shows what it always shows.
          cropLeft: 8,
          cropRight: 8,
          cropTop: 4,
          cropBottom: 4,
          pixelAspect: PixelAspectMode.square,
          useIntegerUpscale: true,
          upscaleMethod: UpscaleMethod.nnedi3Rpow2,
          upscaleFactor: 2,
          resizeEnabled: true,
          // A box: 4:3 lands at 1440x1080, 16:9 at 1920x1080.
          targetWidth: 1920,
          targetHeight: 1080,
          kernel: ResizeKernel.spline36,
          maintainAspect: true,
          // Auto would convert here too (the output is 1080 lines); stated, so
          // the preset says what its name promises whatever the default.
          convertToBt709: Bt709Conversion.on,
        ),
        // The Strength step Light (issue #177; it was 0.3, between steps).
        sharpen: SharpenParameters(
          enabled: true,
          method: SharpenMethod.cas,
          casSharpness: 0.4,
        ),
      ),
      encodingSettings: EncodingSettings(
        codec: VideoCodec.h264,
        container: ContainerFormat.mp4,
        encoderPreset: 'slow',
        quality: 17,
        chromaSubsampling: ChromaSubsampling.yuv420,
        audioMode: AudioMode.convert,
        audioCodec: AudioCodec.aac,
        audioCodecAuto: false,
      ),
      isBuiltIn: true,
      category: PresetCategory.source,
    );
  }

  static List<ProcessingPreset> builtInPresets() {
    return [
      builtInFast(),
      builtInBalanced(),
      builtInHighQuality(),
      builtInVhsCleanup(),
      builtInSdTapeToHd(),
      builtInDvCamcorder(),
      builtInPalDvd(),
      builtInDvdIvtc(),
      builtInAnimeDvd(),
      builtInFilmScan(),
      builtInLowLight(),
    ];
  }
}
