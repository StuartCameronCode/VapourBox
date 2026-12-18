import 'package:json_annotation/json_annotation.dart';

import 'anti_alias_parameters.dart';
import 'audio_restoration_parameters.dart';
import 'geometry_parameters.dart';
import 'deflicker_parameters.dart';
import 'descale_parameters.dart';
import 'colorize_parameters.dart';
import 'edge_repair_parameters.dart';
import 'face_restore_parameters.dart';
import 'frame_rate_parameters.dart';
import 'ghost_removal_parameters.dart';
import 'grain_parameters.dart';
import 'chroma_fix_parameters.dart';
import 'color_correction_parameters.dart';
import 'crop_resize_parameters.dart';
import 'deband_parameters.dart';
import 'deblock_parameters.dart';
import 'descratch_parameters.dart';
import 'spotless_parameters.dart';
import 'stabilize_parameters.dart';
import 'dehalo_parameters.dart';
import 'dynamic_parameters.dart';
import 'chroma_denoise_parameters.dart';
import 'noise_reduction_parameters.dart';
import 'parameter_converter.dart';
import 'qtgmc_parameters.dart';
import 'sharpen_parameters.dart';
import 'subtitle_parameters.dart';
import 'unblend_parameters.dart';

part 'processing_pipeline.g.dart';

/// Defines the type of each processing pass.
enum PassType {
  deinterlace,
  unblend,
  descratch,
  spotless,
  noiseReduction,
  chromaDenoise,
  dehalo,
  deblock,
  deband,
  sharpen,
  antiAlias,
  stabilize,
  geometry,
  grain,
  frameRate,
  deflicker,
  edgeRepair,
  ghostRemoval,
  descale,
  colorCorrection,
  chromaFixes,
  cropResize,
  faceRestore,
  colorize,
  audioRestoration,
  subtitles,
}

/// Extension to provide display names for pass types.
extension PassTypeExtension on PassType {
  String get displayName {
    switch (this) {
      case PassType.deinterlace:
        return 'Deinterlace';
      case PassType.descratch:
        return 'DeScratch';
      case PassType.spotless:
        return 'SpotLess';
      case PassType.noiseReduction:
        return 'Noise Reduction';
      case PassType.chromaDenoise:
        return 'Chroma Denoise';
      case PassType.dehalo:
        return 'Dehalo';
      case PassType.deblock:
        return 'Deblock';
      case PassType.deband:
        return 'Deband';
      case PassType.sharpen:
        return 'Sharpen';
      case PassType.antiAlias:
        return 'Anti-Aliasing';
      case PassType.stabilize:
        return 'Stabilize';
      case PassType.geometry:
        return 'Rotate / Flip';
      case PassType.grain:
        return 'Film Grain';
      case PassType.frameRate:
        return 'Frame Rate';
      case PassType.unblend:
        return 'Unblend (SRestore)';
      case PassType.deflicker:
        return 'Deflicker';
      case PassType.edgeRepair:
        return 'Edge Repair';
      case PassType.ghostRemoval:
        return 'Ghost Removal';
      case PassType.descale:
        return 'Descale';
      case PassType.colorCorrection:
        return 'Color Correction';
      case PassType.chromaFixes:
        return 'Chroma Fixes';
      case PassType.cropResize:
        return 'Crop / Resize';
      case PassType.faceRestore:
        return 'Face Restoration';
      case PassType.colorize:
        return 'Colourisation';
      case PassType.audioRestoration:
        return 'Audio Restoration';
      case PassType.subtitles:
        return 'Subtitle generation';
    }
  }

  String get description {
    switch (this) {
      case PassType.deinterlace:
        return 'Deinterlace (QTGMC) or inverse telecine (IVTC)';
      case PassType.descratch:
        return 'Remove vertical scratches from scanned film';
      case PassType.spotless:
        return 'Remove dust, dirt, and temporal spots from film';
      case PassType.noiseReduction:
        return 'Reduce video noise and grain';
      case PassType.chromaDenoise:
        return 'Remove blotchy colour noise (CCD)';
      case PassType.dehalo:
        return 'Remove halo artifacts around edges';
      case PassType.deblock:
        return 'Remove compression block artifacts';
      case PassType.deband:
        return 'Remove color banding from gradients';
      case PassType.sharpen:
        return 'Sharpen edges and enhance detail';
      case PassType.antiAlias:
        return 'Smooth stair-stepping on diagonal edges';
      case PassType.stabilize:
        return 'Remove shake, gate weave and frame-height breathing';
      case PassType.geometry:
        return 'Rotate or mirror the picture';
      case PassType.grain:
        return 'Add film grain back after denoising';
      case PassType.frameRate:
        return 'Convert between PAL and NTSC, or to any frame rate';
      case PassType.unblend:
        return 'Recover the original frames of a blended frame-rate conversion';
      case PassType.deflicker:
        return 'Even out brightness pulsing between frames';
      case PassType.edgeRepair:
        return 'Rebuild the dirty rows and columns at the frame border';
      case PassType.ghostRemoval:
        return 'Remove the displaced echo RF and cable distribution leave behind';
      case PassType.descale:
        return "Undo a studio's upscale, then upscale again cleanly";
      case PassType.colorCorrection:
        return 'Adjust brightness, contrast, and colors';
      case PassType.chromaFixes:
        return 'Fix chroma bleeding and crawl artifacts';
      case PassType.cropResize:
        return 'Crop borders and resize output';
      case PassType.faceRestore:
        return 'Restore detail in blurry, low-resolution faces with AI';
      case PassType.colorize:
        return 'Colour black-and-white footage with AI';
      case PassType.audioRestoration:
        return 'Repair, clean and re-sync the soundtrack';
      case PassType.subtitles:
        return 'Generate subtitles from speech';
    }
  }
}

/// Container for all processing pass parameters.
/// Defines the complete video processing pipeline.
@JsonSerializable(explicitToJson: true)
class ProcessingPipeline {
  /// Deinterlacing pass parameters (QTGMC).
  final QTGMCParameters deinterlace;

  /// DeScratch pass parameters (scratch removal).
  final DeScratchParameters descratch;

  /// SpotLess pass parameters (spot/dirt removal).
  final SpotLessParameters spotless;

  /// Noise reduction pass parameters.
  final NoiseReductionParameters noiseReduction;

  /// Chroma denoise pass parameters (CCD).
  final ChromaDenoiseParameters chromaDenoise;

  /// Dehalo pass parameters.
  final DehaloParameters dehalo;

  /// Deblock pass parameters.
  final DeblockParameters deblock;

  /// Deband pass parameters (f3kdb).
  final DebandParameters deband;

  /// Sharpening pass parameters.
  final SharpenParameters sharpen;
  final AntiAliasParameters antiAlias;
  final StabilizeParameters stabilize;
  final GeometryParameters geometry;
  final GrainParameters grain;
  final FrameRateParameters frameRate;

  /// Unblend (SRestore), right after Deinterlace.
  final UnblendParameters unblend;
  final DeflickerParameters deflicker;
  final DescaleParameters descale;
  final EdgeRepairParameters edgeRepair;
  final GhostRemovalParameters ghostRemoval;

  /// Color correction pass parameters.
  final ColorCorrectionParameters colorCorrection;

  /// Chroma fix pass parameters.
  final ChromaFixParameters chromaFixes;

  /// Crop and resize pass parameters.
  final CropResizeParameters cropResize;

  /// Face restoration pass parameters (an add-on model).
  final FaceRestoreParameters faceRestore;

  /// Colourisation pass parameters (an add-on model).
  final ColorizeParameters colorize;
  /// Audio restoration (rendered by ffmpeg before the encode; not a
  /// VapourSynth pass, so not in [enabledPasses]).
  final AudioRestorationParameters audio;

  /// Subtitle generation pass parameters (Whisper AI).
  final SubtitleParameters subtitles;

  const ProcessingPipeline({
    this.deinterlace = const QTGMCParameters(),
    this.descratch = const DeScratchParameters(),
    this.spotless = const SpotLessParameters(),
    this.noiseReduction = const NoiseReductionParameters(),
    this.chromaDenoise = const ChromaDenoiseParameters(),
    this.dehalo = const DehaloParameters(),
    this.deblock = const DeblockParameters(),
    this.deband = const DebandParameters(),
    this.sharpen = const SharpenParameters(),
    this.antiAlias = const AntiAliasParameters(),
    this.stabilize = const StabilizeParameters(),
    this.geometry = const GeometryParameters(),
    this.grain = const GrainParameters(),
    this.frameRate = const FrameRateParameters(),
    this.unblend = const UnblendParameters(),
    this.deflicker = const DeflickerParameters(),
    this.descale = const DescaleParameters(),
    this.edgeRepair = const EdgeRepairParameters(),
    this.ghostRemoval = const GhostRemovalParameters(),
    this.colorCorrection = const ColorCorrectionParameters(),
    this.chromaFixes = const ChromaFixParameters(),
    this.cropResize = const CropResizeParameters(),
    this.faceRestore = const FaceRestoreParameters(),
    this.colorize = const ColorizeParameters(),
    this.audio = const AudioRestorationParameters(),
    this.subtitles = const SubtitleParameters(),
  });

  /// Create a pipeline from legacy QTGMC-only parameters.
  factory ProcessingPipeline.fromLegacy(QTGMCParameters qtgmcParams) {
    return ProcessingPipeline(
      deinterlace: qtgmcParams,
      // Other passes disabled by default when migrating from legacy
      descratch: const DeScratchParameters(enabled: false),
      spotless: const SpotLessParameters(enabled: false),
      noiseReduction: const NoiseReductionParameters(enabled: false),
      chromaDenoise: const ChromaDenoiseParameters(enabled: false),
      dehalo: const DehaloParameters(enabled: false),
      deblock: const DeblockParameters(enabled: false),
      deband: const DebandParameters(enabled: false),
      sharpen: const SharpenParameters(enabled: false),
      antiAlias: const AntiAliasParameters(enabled: false),
      stabilize: const StabilizeParameters(enabled: false),
      geometry: const GeometryParameters(enabled: false),
      grain: const GrainParameters(enabled: false),
      frameRate: const FrameRateParameters(enabled: false),
      unblend: const UnblendParameters(enabled: false),
      deflicker: const DeflickerParameters(enabled: false),
      descale: const DescaleParameters(enabled: false),
      edgeRepair: const EdgeRepairParameters(enabled: false),
      ghostRemoval: const GhostRemovalParameters(enabled: false),
      colorCorrection: const ColorCorrectionParameters(enabled: false),
      chromaFixes: const ChromaFixParameters(enabled: false),
      cropResize: const CropResizeParameters(enabled: false),
      faceRestore: const FaceRestoreParameters(enabled: false),
      colorize: const ColorizeParameters(enabled: false),
      audio: const AudioRestorationParameters(enabled: false),
      subtitles: const SubtitleParameters(enabled: false),
    );
  }

  /// Get the ordered list of enabled passes.
  List<PassType> get enabledPasses {
    final passes = <PassType>[];
    // Order: deinterlace, damage, noise, dehalo, deblock, deband, anti-alias,
    // chroma, color, stabilize, rotate, crop + resize, then sharpen, grain,
    // frame rate.
    if (deinterlace.enabled) {
      passes.add(PassType.deinterlace);
    }
    // Unblend reads the blends exactly as the deinterlacer leaves them, so
    // nothing that averages, sharpens or resizes frames may come before it.
    if (unblend.enabled) {
      passes.add(PassType.unblend);
    }
    // Edge repair precedes every spatial filter, or denoising and sharpening
    // smear the bad rows inward; and precedes the resize, or resampling spreads
    // them. Ghost removal follows it and precedes the denoise, so the denoiser
    // does not average the echo into the picture. Deflicker follows
    // deinterlacing (field-doubled frames break its temporal comparisons) and
    // precedes the dirt and denoise passes, which assume a stable exposure.
    if (edgeRepair.hasEffect) {
      passes.add(PassType.edgeRepair);
    }
    if (ghostRemoval.hasEffect) {
      passes.add(PassType.ghostRemoval);
    }
    if (deflicker.enabled) {
      passes.add(PassType.deflicker);
    }
    if (descratch.enabled) {
      passes.add(PassType.descratch);
    }
    if (spotless.enabled) {
      passes.add(PassType.spotless);
    }
    // Descale needs the studio's upscale exactly as it was: before any denoise,
    // deblock or sharpen changes the picture it inverts.
    if (descale.enabled) {
      passes.add(PassType.descale);
    }
    if (noiseReduction.enabled) {
      passes.add(PassType.noiseReduction);
    }
    // Chroma noise is removed with the rest of the denoising, before the
    // deband/sharpen steps that would otherwise amplify it.
    if (chromaDenoise.enabled) {
      passes.add(PassType.chromaDenoise);
    }
    if (dehalo.enabled) {
      passes.add(PassType.dehalo);
    }
    if (deblock.enabled) {
      passes.add(PassType.deblock);
    }
    if (deband.enabled) {
      passes.add(PassType.deband);
    }
    // Anti-aliasing before sharpening: sharpening stair-stepped edges makes
    // the stepping more visible, not less.
    if (antiAlias.enabled) {
      passes.add(PassType.antiAlias);
    }
    if (chromaFixes.enabled) {
      passes.add(PassType.chromaFixes);
    }
    // Colourisation follows the cleanup and Chroma Fixes (whose repairs are
    // to the chroma it replaces) and precedes Colour Correction, so the result
    // can be graded.
    if (colorize.enabled) {
      passes.add(PassType.colorize);
    }
    if (colorCorrection.enabled) {
      passes.add(PassType.colorCorrection);
    }
    // Stabilisation shifts the picture within the frame, so it runs last
    // before framing — a crop can then remove the edges it exposes.
    if (stabilize.enabled) {
      passes.add(PassType.stabilize);
    }
    // Rotation swaps width and height, so it settles before any framing
    // decision. It also follows deinterlacing: fields run horizontally, so
    // turning a still-interlaced clip shears them.
    if (geometry.hasEffect) {
      passes.add(PassType.geometry);
    }
    // Crop and resize are one pass and run together, crop first. The crop used
    // to run ahead of everything else, which meant it could not remove the
    // edges Stabilize exposes (issue #109). Listed whenever it is on, not only
    // when it crops or resizes: it also upscales, pads, squares pixels and
    // converts BT.601 to BT.709 at any size, and [isSubtitleOnly] reads this
    // list. In step with the worker's `enabled_passes`.
    if (cropResize.enabled) {
      passes.add(PassType.cropResize);
    }
    // Faces are restored at the delivered resolution, after the resize, and
    // before the sharpening and grain that would otherwise act on the face
    // the restorer is about to replace.
    if (faceRestore.enabled) {
      passes.add(PassType.faceRestore);
    }
    // Sharpening follows the resize (issue #109), so it works on the delivered
    // pixels: sharpened earlier, a downscale softens the edges again and an
    // upscale enlarges the halos. It still follows anti-aliasing, and precedes
    // the grain it would otherwise exaggerate.
    if (sharpen.enabled) {
      passes.add(PassType.sharpen);
    }
    // Grain goes last of the video passes: added before the resize it is
    // resampled away, before the deband it is smoothed away.
    if (grain.hasEffect) {
      passes.add(PassType.grain);
    }
    // Genuinely last: it resamples the timeline, so anything after it would
    // be working on invented frames rather than photographed ones.
    if (frameRate.enabled) {
      passes.add(PassType.frameRate);
    }

    return passes;
  }

  /// Get count of enabled passes (includes audio restoration and subtitles).
  int get enabledPassCount {
    var count = 0;
    if (deinterlace.enabled) count++;
    if (descratch.enabled) count++;
    if (spotless.enabled) count++;
    if (noiseReduction.enabled) count++;
    if (chromaDenoise.enabled) count++;
    if (dehalo.enabled) count++;
    if (deblock.enabled) count++;
    if (deband.enabled) count++;
    if (sharpen.enabled) count++;
    if (antiAlias.enabled) count++;
    if (stabilize.enabled) count++;
    if (geometry.hasEffect) count++;
    if (grain.hasEffect) count++;
    if (frameRate.enabled) count++;
    if (unblend.enabled) count++;
    if (deflicker.enabled) count++;
    if (descale.enabled) count++;
    if (edgeRepair.hasEffect) count++;
    if (ghostRemoval.hasEffect) count++;
    if (colorCorrection.enabled) count++;
    if (chromaFixes.enabled) count++;
    if (cropResize.enabled) count++;
    if (faceRestore.enabled) count++;
    if (colorize.enabled) count++;
    if (audio.enabled) count++;
    if (subtitles.enabled) count++;
    return count;
  }

  /// Whether a job only transcribes: subtitles on, and nothing that touches
  /// the picture or the soundtrack. The worker then skips the encode entirely,
  /// so a pass missing from [enabledPasses] would be silently dropped. The one
  /// test, used for both the job and its output path.
  bool get isSubtitleOnly =>
      subtitles.enabled && enabledPasses.isEmpty && !audio.hasEffect;

  /// Get count of enabled video processing passes (excludes audio
  /// restoration and subtitles).
  int get videoPassCount {
    var count = 0;
    if (deinterlace.enabled) count++;
    if (descratch.enabled) count++;
    if (spotless.enabled) count++;
    if (noiseReduction.enabled) count++;
    if (chromaDenoise.enabled) count++;
    if (dehalo.enabled) count++;
    if (deblock.enabled) count++;
    if (deband.enabled) count++;
    if (sharpen.enabled) count++;
    if (antiAlias.enabled) count++;
    if (stabilize.enabled) count++;
    if (geometry.hasEffect) count++;
    if (grain.hasEffect) count++;
    if (frameRate.enabled) count++;
    if (unblend.enabled) count++;
    if (deflicker.enabled) count++;
    if (descale.enabled) count++;
    if (edgeRepair.hasEffect) count++;
    if (ghostRemoval.hasEffect) count++;
    if (colorCorrection.enabled) count++;
    if (chromaFixes.enabled) count++;
    if (cropResize.enabled) count++;
    if (faceRestore.enabled) count++;
    if (colorize.enabled) count++;
    return count;
  }

  /// Check if a specific pass is enabled.
  bool isPassEnabled(PassType pass) {
    switch (pass) {
      case PassType.deinterlace:
        return deinterlace.enabled;
      case PassType.descratch:
        return descratch.enabled;
      case PassType.spotless:
        return spotless.enabled;
      case PassType.noiseReduction:
        return noiseReduction.enabled;
      case PassType.chromaDenoise:
        return chromaDenoise.enabled;
      case PassType.dehalo:
        return dehalo.enabled;
      case PassType.deblock:
        return deblock.enabled;
      case PassType.deband:
        return deband.enabled;
      case PassType.sharpen:
        return sharpen.enabled;
      case PassType.antiAlias:
        return antiAlias.enabled;
      case PassType.stabilize:
        return stabilize.enabled;
      case PassType.geometry:
        return geometry.hasEffect;
      case PassType.grain:
        return grain.hasEffect;
      case PassType.frameRate:
        return frameRate.enabled;
      case PassType.unblend:
        return unblend.enabled;
      case PassType.deflicker:
        return deflicker.enabled;
      case PassType.descale:
        return descale.enabled;
      case PassType.edgeRepair:
        return edgeRepair.hasEffect;
      case PassType.ghostRemoval:
        return ghostRemoval.hasEffect;
      case PassType.colorCorrection:
        return colorCorrection.enabled;
      case PassType.chromaFixes:
        return chromaFixes.enabled;
      case PassType.cropResize:
        return cropResize.enabled;
      case PassType.faceRestore:
        return faceRestore.enabled;
      case PassType.colorize:
        return colorize.enabled;
      case PassType.audioRestoration:
        return audio.enabled;
      case PassType.subtitles:
        return subtitles.enabled;
    }
  }

  /// Get summary string for a specific pass.
  String getPassSummary(PassType pass) {
    switch (pass) {
      case PassType.deinterlace:
        if (!deinterlace.enabled) return 'Off';
        if (deinterlace.method == DeinterlaceMethod.ivtc) return 'IVTC';
        return deinterlace.preset.displayName;
      case PassType.descratch:
        return descratch.summary;
      case PassType.spotless:
        return spotless.summary;
      case PassType.noiseReduction:
        return noiseReduction.summary;
      case PassType.chromaDenoise:
        return chromaDenoise.summary;
      case PassType.dehalo:
        return dehalo.summary;
      case PassType.deblock:
        return deblock.summary;
      case PassType.deband:
        return deband.summary;
      case PassType.sharpen:
        return sharpen.summary;
      case PassType.antiAlias:
        return antiAlias.summary;
      case PassType.stabilize:
        return stabilize.summary;
      case PassType.geometry:
        return geometry.summary;
      case PassType.grain:
        return grain.summary;
      case PassType.frameRate:
        return frameRate.summary;
      case PassType.unblend:
        return unblend.summary;
      case PassType.deflicker:
        return deflicker.summary;
      case PassType.descale:
        return descale.summary;
      case PassType.edgeRepair:
        return edgeRepair.summary;
      case PassType.ghostRemoval:
        return ghostRemoval.summary;
      case PassType.colorCorrection:
        return colorCorrection.summary;
      case PassType.chromaFixes:
        return chromaFixes.summary;
      case PassType.cropResize:
        return cropResize.summary;
      case PassType.faceRestore:
        return faceRestore.summary;
      case PassType.colorize:
        return colorize.summary;
      case PassType.audioRestoration:
        return audio.summary;
      case PassType.subtitles:
        return subtitles.summary;
    }
  }

  ProcessingPipeline copyWith({
    QTGMCParameters? deinterlace,
    DeScratchParameters? descratch,
    SpotLessParameters? spotless,
    NoiseReductionParameters? noiseReduction,
    ChromaDenoiseParameters? chromaDenoise,
    DehaloParameters? dehalo,
    DeblockParameters? deblock,
    DebandParameters? deband,
    SharpenParameters? sharpen,
    AntiAliasParameters? antiAlias,
    StabilizeParameters? stabilize,
    GeometryParameters? geometry,
    GrainParameters? grain,
    FrameRateParameters? frameRate,
    UnblendParameters? unblend,
    DeflickerParameters? deflicker,
    DescaleParameters? descale,
    EdgeRepairParameters? edgeRepair,
    GhostRemovalParameters? ghostRemoval,
    ColorCorrectionParameters? colorCorrection,
    ChromaFixParameters? chromaFixes,
    CropResizeParameters? cropResize,
    FaceRestoreParameters? faceRestore,
    ColorizeParameters? colorize,
    AudioRestorationParameters? audio,
    SubtitleParameters? subtitles,
  }) {
    return ProcessingPipeline(
      deinterlace: deinterlace ?? this.deinterlace,
      descratch: descratch ?? this.descratch,
      spotless: spotless ?? this.spotless,
      noiseReduction: noiseReduction ?? this.noiseReduction,
      chromaDenoise: chromaDenoise ?? this.chromaDenoise,
      dehalo: dehalo ?? this.dehalo,
      deblock: deblock ?? this.deblock,
      deband: deband ?? this.deband,
      sharpen: sharpen ?? this.sharpen,
      antiAlias: antiAlias ?? this.antiAlias,
      stabilize: stabilize ?? this.stabilize,
      geometry: geometry ?? this.geometry,
      grain: grain ?? this.grain,
      frameRate: frameRate ?? this.frameRate,
      unblend: unblend ?? this.unblend,
      deflicker: deflicker ?? this.deflicker,
      descale: descale ?? this.descale,
      edgeRepair: edgeRepair ?? this.edgeRepair,
      ghostRemoval: ghostRemoval ?? this.ghostRemoval,
      colorCorrection: colorCorrection ?? this.colorCorrection,
      chromaFixes: chromaFixes ?? this.chromaFixes,
      cropResize: cropResize ?? this.cropResize,
      faceRestore: faceRestore ?? this.faceRestore,
      colorize: colorize ?? this.colorize,
      audio: audio ?? this.audio,
      subtitles: subtitles ?? this.subtitles,
    );
  }

  /// Toggle a pass on or off.
  ProcessingPipeline togglePass(PassType pass, bool enabled) {
    switch (pass) {
      case PassType.deinterlace:
        return copyWith(
          deinterlace: deinterlace.copyWith(enabled: enabled),
        );
      case PassType.descratch:
        return copyWith(
          descratch: descratch.copyWith(enabled: enabled),
        );
      case PassType.spotless:
        return copyWith(
          spotless: spotless.copyWith(enabled: enabled),
        );
      case PassType.chromaDenoise:
        return copyWith(
          chromaDenoise: chromaDenoise.copyWith(enabled: enabled),
        );
      case PassType.noiseReduction:
        return copyWith(
          noiseReduction: noiseReduction.copyWith(enabled: enabled),
        );
      case PassType.dehalo:
        return copyWith(
          dehalo: dehalo.copyWith(enabled: enabled),
        );
      case PassType.deblock:
        return copyWith(
          deblock: deblock.copyWith(enabled: enabled),
        );
      case PassType.deband:
        return copyWith(
          deband: deband.copyWith(enabled: enabled),
        );
      case PassType.sharpen:
        return copyWith(
          sharpen: sharpen.copyWith(enabled: enabled),
        );
      case PassType.antiAlias:
        return copyWith(
          antiAlias: antiAlias.copyWith(enabled: enabled),
        );
      case PassType.stabilize:
        return copyWith(
          stabilize: stabilize.copyWith(enabled: enabled),
        );
      case PassType.geometry:
        return copyWith(
          geometry: geometry.copyWith(enabled: enabled),
        );
      case PassType.grain:
        return copyWith(
          grain: grain.copyWith(enabled: enabled),
        );
      case PassType.frameRate:
        return copyWith(
          frameRate: frameRate.copyWith(enabled: enabled),
        );
      case PassType.unblend:
        return copyWith(unblend: unblend.copyWith(enabled: enabled));
      case PassType.deflicker:
        return copyWith(deflicker: deflicker.copyWith(enabled: enabled));
      case PassType.descale:
        return copyWith(descale: descale.copyWith(enabled: enabled));
      case PassType.edgeRepair:
        return copyWith(edgeRepair: edgeRepair.copyWith(enabled: enabled));
      case PassType.ghostRemoval:
        return copyWith(
          ghostRemoval: ghostRemoval.copyWith(enabled: enabled),
        );
      case PassType.colorCorrection:
        return copyWith(
          colorCorrection: colorCorrection.copyWith(enabled: enabled),
        );
      case PassType.chromaFixes:
        return copyWith(
          chromaFixes: chromaFixes.copyWith(enabled: enabled),
        );
      case PassType.cropResize:
        return copyWith(
          cropResize: cropResize.copyWith(enabled: enabled),
        );
      case PassType.faceRestore:
        return copyWith(faceRestore: faceRestore.copyWith(enabled: enabled));
      case PassType.colorize:
        return copyWith(colorize: colorize.copyWith(enabled: enabled));
      case PassType.audioRestoration:
        return copyWith(audio: audio.copyWith(enabled: enabled));
      case PassType.subtitles:
        return copyWith(
          subtitles: subtitles.copyWith(enabled: enabled),
        );
    }
  }

  /// Convert to a dynamic pipeline for schema-based processing.
  DynamicPipeline toDynamicPipeline() {
    return ParameterConverter.fromPipeline(this);
  }

  factory ProcessingPipeline.fromJson(Map<String, dynamic> json) =>
      _$ProcessingPipelineFromJson(json);

  Map<String, dynamic> toJson() => _$ProcessingPipelineToJson(this);
}
