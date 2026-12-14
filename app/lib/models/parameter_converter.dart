import 'chroma_denoise_parameters.dart';
import 'anti_alias_parameters.dart';
import 'geometry_parameters.dart';
import 'audio_restoration_parameters.dart';
import 'deflicker_parameters.dart';
import 'descale_parameters.dart';
import 'colorize_parameters.dart';
import 'face_restore_parameters.dart';
import 'edge_repair_parameters.dart';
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
import 'noise_reduction_parameters.dart';
import 'qtgmc_parameters.dart';
import 'processing_pipeline.dart';
import 'sharpen_parameters.dart';
import 'subtitle_parameters.dart';
import 'unblend_parameters.dart';

/// Converts typed parameter classes to DynamicParameters for schema-based processing.
class ParameterConverter {
  /// Convert QTGMC parameters to dynamic format.
  static DynamicParameters fromQTGMC(QTGMCParameters params) {
    String method;
    switch (params.method) {
      case DeinterlaceMethod.qtgmc:
        method = 'qtgmc';
        break;
      case DeinterlaceMethod.ivtc:
        method = 'ivtc';
        break;
      case DeinterlaceMethod.softTelecine:
        method = 'soft_telecine';
        break;
      case DeinterlaceMethod.bwdif:
        method = 'bwdif';
        break;
    }

    return DynamicParameters(
      filterId: 'deinterlace',
      enabled: params.enabled,
      values: {
        'method': method,
        'preset': params.preset.displayName,
        'tff': params.tff,
        'fpsDivisor': params.fpsDivisor,
        'bwdifEdeint': params.bwdifEdeint,
        // Null means "not set" in the model; surface the effective default so
        // the checkbox always reflects what the worker will actually do.
        'chromaUpsampleFix': params.chromaUpsampleFix ?? false,
        'highPrecision': params.highPrecision ?? false,
        'inputType': params.inputType,
        'tr0': params.tr0,
        'tr1': params.tr1,
        'tr2': params.tr2,
        'rep0': params.rep0,
        'rep1': params.rep1,
        'rep2': params.rep2,
        'repChroma': params.repChroma,
        'ediMode': params.ediMode,
        'ediQual': params.ediQual,
        'nnSize': params.nnSize,
        'nnNeurons': params.nnNeurons,
        'ediMaxD': params.ediMaxD,
        'chromaEdi': params.chromaEdi,
        'sharpness': params.sharpness,
        'sMode': params.sMode,
        'slMode': params.slMode,
        'slRad': params.slRad,
        'sOvs': params.sOvs,
        'svThin': params.svThin,
        'sbb': params.sbb,
        'srchClipPp': params.srchClipPp,
        'sourceMatch': params.sourceMatch,
        'matchPreset': params.matchPreset,
        'matchEdi': params.matchEdi,
        'matchPreset2': params.matchPreset2,
        'matchEdi2': params.matchEdi2,
        'matchTr2': params.matchTr2,
        'matchEnhance': params.matchEnhance,
        'lossless': params.lossless,
        'noiseProcess': params.noiseProcess,
        'ezDenoise': params.ezDenoise,
        'ezKeepGrain': params.ezKeepGrain,
        'noisePreset': params.noisePreset,
        'denoiser': params.denoiser,
        'fftThreads': params.fftThreads,
        'denoiseMc': params.denoiseMc,
        'noiseTr': params.noiseTr,
        'sigma': params.sigma,
        'chromaNoise': params.chromaNoise,
        'showNoise': params.showNoise,
        'grainRestore': params.grainRestore,
        'noiseRestore': params.noiseRestore,
        'noiseDeint': params.noiseDeint,
        'stabilizeNoise': params.stabilizeNoise,
        'chromaMotion': params.chromaMotion,
        'trueMotion': params.trueMotion,
        'blockSize': params.blockSize,
        'overlap': params.overlap,
        'search': params.search,
        'searchParam': params.searchParam,
        'pelSearch': params.pelSearch,
        'lambda': params.lambda,
        'lsad': params.lsad,
        'pNew': params.pNew,
        'pLevel': params.pLevel,
        'globalMotion': params.globalMotion,
        'dct': params.dct,
        'subPel': params.subPel,
        'subPelInterp': params.subPelInterp,
        'thSad1': params.thSad1,
        'thSad2': params.thSad2,
        'thScd1': params.thScd1,
        'thScd2': params.thScd2,
        'border': params.border,
        'precise': params.precise,
        'forceTr': params.forceTr,
        'opencl': params.opencl,
        'device': params.device,
        'ivtcOrder': params.ivtcOrder,
        'ivtcMode': params.ivtcMode,
        'ivtcCthresh': params.ivtcCthresh,
        'ivtcMi': params.ivtcMi,
        'ivtcBlockX': params.ivtcBlockX,
        'ivtcBlockY': params.ivtcBlockY,
        'ivtcCycle': params.ivtcCycle,
        'ivtcDupthresh': params.ivtcDupthresh,
        'ivtcScthresh': params.ivtcScthresh,
        'ivtcFixFades': params.ivtcFixFades,
        'ivtcFadeMode': params.ivtcFadeMode,
      },
    );
  }

  /// Convert noise reduction parameters to dynamic format.
  static DynamicParameters fromNoiseReduction(NoiseReductionParameters params) {
    String method;
    switch (params.method) {
      case NoiseReductionMethod.smDegrain:
        method = 'smdegrain';
        break;
      case NoiseReductionMethod.mcTemporalDenoise:
        method = 'mc_temporal_denoise';
        break;
      case NoiseReductionMethod.mcDegrainSharp:
        method = 'mcdegrainsharp';
        break;
      case NoiseReductionMethod.qtgmcBuiltin:
        method = 'qtgmc_builtin';
        break;
      case NoiseReductionMethod.dfttest:
        method = 'dfttest';
        break;
      case NoiseReductionMethod.fft3dFilter:
        method = 'fft3dfilter';
        break;
      case NoiseReductionMethod.tTempSmooth:
        method = 'ttempsmooth';
        break;
      case NoiseReductionMethod.fluxSmoothT:
        method = 'fluxsmooth_t';
        break;
      case NoiseReductionMethod.fluxSmoothSt:
        method = 'fluxsmooth_st';
        break;
      case NoiseReductionMethod.stPresso:
        method = 'stpresso';
        break;
      case NoiseReductionMethod.ctmf:
        method = 'ctmf';
        break;
      case NoiseReductionMethod.mClean:
        method = 'mclean';
        break;
      case NoiseReductionMethod.temporalDegrain2:
        method = 'temporal_degrain2';
        break;
      case NoiseReductionMethod.bm3d:
        method = 'bm3d';
        break;
      case NoiseReductionMethod.knlMeans:
        method = 'knlmeans';
        break;
      case NoiseReductionMethod.nlMeans:
        method = 'nlmeans';
        break;
    }

    return DynamicParameters(
      filterId: 'noise_reduction',
      enabled: params.enabled,
      values: {
        'mcleanStrength': params.mcleanStrength,
        'mcleanSharp': params.mcleanSharp,
        'mcleanRn': params.mcleanRn,
        'mcleanThsad': params.mcleanThsad,
        'mcleanChroma': params.mcleanChroma,
        'td2DegrainTr': params.td2DegrainTr,
        'td2GrainLevel': params.td2GrainLevel,
        'td2PostFft': params.td2PostFft,
        'td2PostSigma': params.td2PostSigma,
        'td2PostMix': params.td2PostMix,
        'td2ChromaMotion': params.td2ChromaMotion,
        'contraSharpen': params.contraSharpen,
        // 1-24, as the worker runs it (issue #312): 0 is Repair's unlimited
        // copy, which an older pipeline may still carry.
        'contraSharpenRep': params.contraSharpenRep.clamp(1, 24),
        'method': method,
        'smDegrainTr': params.smDegrainTr,
        'smDegrainThSAD': params.smDegrainThSAD,
        'smDegrainThSADC': params.smDegrainThSADC,
        'smDegrainRefine': params.smDegrainRefine,
        'smDegrainPrefilter': params.smDegrainPrefilter,
        'smDegrainThSCD1': params.smDegrainThSCD1,
        'mcTemporalPost': params.mcTemporalPost,
        'mcTemporalRadius': params.mcTemporalRadius,
        'mcTemporalProfile': params.mcTemporalProfile,
        'mcdsFrames': params.mcdsFrames,
        'mcdsBlur': params.mcdsBlur,
        'mcdsSharp': params.mcdsSharp,
        'mcdsBlurSearch': params.mcdsBlurSearch,
        'mcdsThSad': params.mcdsThSad,
        'mcdsPlane': params.mcdsPlane,
        'qtgmcEzDenoise': params.qtgmcEzDenoise,
        'qtgmcEzKeepGrain': params.qtgmcEzKeepGrain,
        'dfttestSigma': params.dfttestSigma,
        'dfttestTbsize': params.dfttestTbsize,
        'dfttestSbsize': params.dfttestSbsize,
        'fft3dSigma': params.fft3dSigma,
        'fft3dBt': params.fft3dBt,
        'fft3dSharpen': params.fft3dSharpen,
        'ttempMaxr': params.ttempMaxr,
        'ttempThresh': params.ttempThresh,
        'ttempMdiff': params.ttempMdiff,
        'ttempStrength': params.ttempStrength,
        'fluxTemporalThreshold': params.fluxTemporalThreshold,
        'fluxSpatialThreshold': params.fluxSpatialThreshold,
        'stpressoLimit': params.stpressoLimit,
        'stpressoBias': params.stpressoBias,
        'stpressoTthr': params.stpressoTthr,
        'ctmfRadius': params.ctmfRadius,
        'ctmfPlanes': params.ctmfPlanes,
        'bm3dSigma': params.bm3dSigma,
        'bm3dChromaSigma': params.bm3dChromaSigma,
        'bm3dRadius': params.bm3dRadius,
        'bm3dFinal': params.bm3dFinal,
        'bm3dProfile': params.bm3dProfile,
        'knlmH': params.knlmH,
        'knlmD': params.knlmD,
        'knlmA': params.knlmA,
        'knlmS': params.knlmS,
        'knlmChroma': params.knlmChroma,
      },
    );
  }

  /// Read an int that may have come back from the UI as a string.
  ///
  /// Enum dropdowns hand back the raw option value, and a numeric enum's
  /// options are strings in the schema (`["1", "16", "17", "18"]`), so the same
  /// parameter can arrive as `17` (from a converter) or `"17"` (after the user
  /// picks from the dropdown). A plain `as int?` cast throws on the latter.
  static int? _asInt(dynamic value) => switch (value) {
        num n => n.toInt(),
        String s => int.tryParse(s),
        _ => null,
      };

  /// Schema method id for a [DehaloMethod].
  static String dehaloMethodId(DehaloMethod method) => switch (method) {
        DehaloMethod.dehaloAlpha => 'dehalo_alpha',
        DehaloMethod.fineDehalo => 'fine_dehalo',
        DehaloMethod.fineDehalo2 => 'fine_dehalo2',
        DehaloMethod.yahr => 'yahr',
        DehaloMethod.edgeCleaner => 'edge_cleaner',
        DehaloMethod.vinverse => 'vinverse',
        DehaloMethod.vinverse2 => 'vinverse2',
        DehaloMethod.hqDeringmod => 'hq_deringmod',
        DehaloMethod.vine => 'vine',
      };

  /// Convert chroma denoise (CCD) parameters to dynamic format.
  static DynamicParameters fromChromaDenoise(ChromaDenoiseParameters params) {
    return DynamicParameters(
      filterId: 'chroma_denoise',
      enabled: params.enabled,
      values: {
        'method': params.method == ChromaDenoiseMethod.cnr4 ? 'cnr4' : 'ccd',
        'threshold': params.threshold,
        'temporalRadius': params.temporalRadius,
        'pointsLow': params.pointsLow,
        'pointsMedium': params.pointsMedium,
        'pointsHigh': params.pointsHigh,
        if (params.scale != null) 'scale': params.scale,
        'cnr4Strength': params.cnr4Strength,
        'cnr4Sense': params.cnr4Sense,
        'cnr4Radius': params.cnr4Radius,
        'cnr4Tmode': params.cnr4Tmode,
        'cnr4Wmode': params.cnr4Wmode,
      },
      // Left off, scale is derived from the frame height at run time — which is
      // both the plugin's own behaviour and the only value that works on short
      // sources, so it should not start ticked.
      lastOptionalValues: {
        if (params.scale == null) 'scale': 1.0,
      },
    );
  }

  /// Convert dehalo parameters to dynamic format.
  static DynamicParameters fromDehalo(DehaloParameters params) {
    // Parameters added after the pass shipped are nullable: a null goes to
    // lastOptionalValues so its checkbox starts unticked and havsfunc's own
    // default applies, instead of the UI claiming every knob is in use.
    final values = <String, dynamic>{
      'method': dehaloMethodId(params.method),
      'rx': params.rx,
      'ry': params.ry,
      'darkStr': params.darkStr,
      'brightStr': params.brightStr,
      'lowThreshold': params.lowThreshold,
      'highThreshold': params.highThreshold,
      'yahrBlur': params.yahrBlur,
      'yahrDepth': params.yahrDepth,
      'vineStrength': params.vineStrength,
      'vineSharp': params.vineSharp,
      'vineSigma': params.vineSigma,
    };
    final lastOptional = <String, dynamic>{};

    void optional(String key, dynamic value, dynamic fallback) {
      if (value != null) {
        values[key] = value;
      } else {
        lastOptional[key] = fallback;
      }
    }

    // Fallbacks mirror havsfunc's defaults, so ticking a checkbox starts from
    // the value the filter would have used anyway.
    optional('lowSens', params.lowSens, 50);
    optional('highSens', params.highSens, 50);
    optional('superSample', params.superSample, 1.5);
    optional('limitLow', params.limitLow, 50);
    optional('limitHigh', params.limitHigh, 100);
    optional('contra', params.contra, 0.0);
    optional('excludeCloseEdges', params.excludeCloseEdges, true);
    optional('edgeProc', params.edgeProc, 0.0);
    optional('edgeStrength', params.edgeStrength, 10);
    optional('edgeRepair', params.edgeRepair, true);
    optional('edgeRepairMode', params.edgeRepairMode, 17);
    optional('edgeSmallMode', params.edgeSmallMode, 0);
    optional('edgeHotPixels', params.edgeHotPixels, false);
    optional('vinverseStrength', params.vinverseStrength, 2.7);
    optional('vinverseAmount', params.vinverseAmount, 255);
    optional('vinverseChroma', params.vinverseChroma, true);
    // HQDeringmod fallbacks mirror havsfunc's own defaults, so ticking a
    // checkbox starts from the value the filter would have used anyway.
    optional('deringMrad', params.deringMrad, 1);
    optional('deringMsmooth', params.deringMsmooth, 1);
    optional('deringMthr', params.deringMthr, 60);
    optional('deringThr', params.deringThr, 12.0);
    optional('deringDarkthr', params.deringDarkthr, 3.0);

    return DynamicParameters(
      filterId: 'dehalo',
      enabled: params.enabled,
      values: values,
      lastOptionalValues: lastOptional,
    );
  }

  /// Convert anti-aliasing parameters to dynamic format.
  static DynamicParameters fromAntiAlias(AntiAliasParameters params) {
    return DynamicParameters(
      filterId: 'anti_alias',
      enabled: params.enabled,
      values: {
        'method': params.method.value,
        'santiagStrh': params.santiagStrh,
        'santiagStrv': params.santiagStrv,
        'sangnomAa': params.sangnomAa,
      },
    );
  }

  /// Convert dynamic parameters to anti-aliasing parameters.
  static AntiAliasParameters toAntiAlias(DynamicParameters params) {
    final v = params.values;
    return AntiAliasParameters(
      enabled: params.enabled,
      method: AntiAliasMethod.values.firstWhere(
        (m) => m.value == v['method'],
        orElse: () => AntiAliasMethod.daa,
      ),
      santiagStrh: _asInt(v['santiagStrh']) ?? 1,
      santiagStrv: _asInt(v['santiagStrv']) ?? 1,
      sangnomAa: _asInt(v['sangnomAa']) ?? 48,
      // santiagType is not exposed: the worker pins it to nnedi3.
    );
  }

  /// Convert stabilisation parameters to dynamic format.
  static DynamicParameters fromStabilize(StabilizeParameters params) {
    return DynamicParameters(
      filterId: 'stabilize',
      enabled: params.enabled,
      values: {
        'method': 'stab',
        'weave': params.weave,
        'dxmax': params.dxmax,
        'dymax': params.dymax,
        'mirror': params.mirror,
        'pitchMode': params.pitchMode.value,
        'maxPitchDeviation': params.maxPitchDeviation,
        'smoothingRadius': params.smoothingRadius,
        'invertFactors': params.invertFactors,
        'pitchEdgeFill': params.pitchEdgeFill.value,
      },
    );
  }

  /// Convert dynamic parameters to stabilisation parameters.
  static StabilizeParameters toStabilize(DynamicParameters params) {
    final v = params.values;
    return StabilizeParameters(
      enabled: params.enabled,
      weave: v['weave'] as bool? ?? true,
      dxmax: _asInt(v['dxmax']) ?? 4,
      dymax: _asInt(v['dymax']) ?? 4,
      mirror: _asInt(v['mirror']) ?? 0,
      pitchMode: PitchMode.fromValue(v['pitchMode'] as String?),
      maxPitchDeviation: (v['maxPitchDeviation'] as num?)?.toDouble() ?? 1.0,
      smoothingRadius: _asInt(v['smoothingRadius']) ?? 10,
      invertFactors: v['invertFactors'] as bool? ?? false,
      pitchEdgeFill: EdgeFill.fromValue(v['pitchEdgeFill'] as String?),
    );
  }

  /// Convert rotate/flip parameters to dynamic format.
  static DynamicParameters fromGeometry(GeometryParameters params) {
    return DynamicParameters(
      filterId: 'geometry',
      enabled: params.enabled,
      values: {
        'method': 'transform',
        'rotation': params.rotation.name,
        'flipHorizontal': params.flipHorizontal,
        'flipVertical': params.flipVertical,
      },
    );
  }

  /// Convert dynamic parameters to rotate/flip parameters.
  static GeometryParameters toGeometry(DynamicParameters params) {
    final v = params.values;
    final name = v['rotation'] as String? ?? 'none';
    return GeometryParameters(
      enabled: params.enabled,
      rotation: Rotation.values.firstWhere(
        (r) => r.name == name,
        orElse: () => Rotation.none,
      ),
      flipHorizontal: v['flipHorizontal'] as bool? ?? false,
      flipVertical: v['flipVertical'] as bool? ?? false,
    );
  }

  /// Convert grain parameters to dynamic format.
  /// Convert frame rate parameters to dynamic format.
  /// Convert descale parameters to dynamic format.
  static DynamicParameters fromDescale(DescaleParameters params) {
    return DynamicParameters(
      filterId: 'descale',
      enabled: params.enabled,
      values: {
        'nativeHeight': params.nativeHeight,
        'nativeWidth': params.nativeWidth,
        'kernel': params.kernel.name,
        'bicubicB': params.bicubicB,
        'bicubicC': params.bicubicC,
        'lanczosTaps': params.lanczosTaps,
        'border': params.border.name,
        'protectDetail': params.protectDetail,
        'detailThreshold': params.detailThreshold,
      },
    );
  }

  /// Convert dynamic parameters to descale parameters.
  static DescaleParameters toDescale(DynamicParameters params) {
    final v = params.values;
    return DescaleParameters(
      enabled: params.enabled,
      nativeHeight: _asInt(v['nativeHeight']) ?? 720,
      nativeWidth: _asInt(v['nativeWidth']) ?? 0,
      kernel: DescaleKernel.values.firstWhere((k) => k.name == v['kernel'],
          orElse: () => DescaleKernel.bicubic),
      bicubicB: (v['bicubicB'] as num?)?.toDouble() ?? 0.0,
      bicubicC: (v['bicubicC'] as num?)?.toDouble() ?? 0.5,
      lanczosTaps: _asInt(v['lanczosTaps']) ?? 3,
      border: DescaleBorder.values.firstWhere((b) => b.name == v['border'],
          orElse: () => DescaleBorder.mirror),
      protectDetail: v['protectDetail'] as bool? ?? true,
      detailThreshold: (v['detailThreshold'] as num?)?.toDouble() ?? 4.0,
    );
  }

  /// Convert colourisation parameters to dynamic format. The model is the
  /// schema's method.
  static DynamicParameters fromColorize(ColorizeParameters params) {
    return DynamicParameters(
      filterId: 'colorize',
      enabled: params.enabled,
      values: {
        'method': params.model.value,
        'ddcolorRenderSize': params.ddcolorRenderSize,
        'deoldifyRenderFactor': params.deoldifyRenderFactor,
        'strength': params.strength,
        'temporalRadius': params.temporalRadius,
      },
    );
  }

  /// Convert dynamic parameters to colourisation parameters.
  static ColorizeParameters toColorize(DynamicParameters params) {
    final v = params.values;
    return ColorizeParameters(
      enabled: params.enabled,
      model: ColorizeModel.fromValue(v['method'] as String?),
      ddcolorRenderSize: _asInt(v['ddcolorRenderSize']) ?? 512,
      deoldifyRenderFactor: _asInt(v['deoldifyRenderFactor']) ?? 21,
      strength: (v['strength'] as num?)?.toDouble() ?? 1.0,
      temporalRadius: _asInt(v['temporalRadius']) ?? 2,
    );
  }

  /// Convert face restoration parameters to dynamic format.
  static DynamicParameters fromFaceRestore(FaceRestoreParameters params) {
    return DynamicParameters(
      filterId: 'face_restore',
      enabled: params.enabled,
      values: {
        'model': params.model.value,
        'strength': params.strength,
        'codeFormerFidelity': params.codeFormerFidelity,
        'detectionThreshold': params.detectionThreshold,
        'minFaceSize': params.minFaceSize,
        'maxFaces': params.maxFaces,
        'temporalSmoothing': params.temporalSmoothing,
      },
    );
  }

  /// Convert dynamic parameters to face restoration parameters.
  static FaceRestoreParameters toFaceRestore(DynamicParameters params) {
    final v = params.values;
    return FaceRestoreParameters(
      enabled: params.enabled,
      model: FaceRestoreModel.fromValue(v['model'] as String?),
      strength: (v['strength'] as num?)?.toDouble() ?? 0.8,
      codeFormerFidelity: (v['codeFormerFidelity'] as num?)?.toDouble() ?? 0.7,
      detectionThreshold: (v['detectionThreshold'] as num?)?.toDouble() ?? 0.8,
      minFaceSize: _asInt(v['minFaceSize']) ?? 32,
      maxFaces: _asInt(v['maxFaces']) ?? 8,
      temporalSmoothing: v['temporalSmoothing'] as bool? ?? true,
    );
  }

  /// Convert deflicker parameters to dynamic format.
  static DynamicParameters fromDeflicker(DeflickerParameters params) {
    return DynamicParameters(
      filterId: 'deflicker',
      enabled: params.enabled,
      values: {
        'method': params.method == DeflickerMethod.local ? 'local' : 'global',
        'strength': params.strength,
        'window': params.window,
        'localStrength': params.localStrength,
        'aggressive': params.aggressive,
      },
    );
  }

  /// Convert edge repair parameters to dynamic format.
  static DynamicParameters fromEdgeRepair(EdgeRepairParameters params) {
    return DynamicParameters(
      filterId: 'edge_repair',
      enabled: params.enabled,
      values: {
        'left': params.left,
        'right': params.right,
        'top': params.top,
        'bottom': params.bottom,
        'mode': params.mode,
      },
    );
  }

  /// Convert ghost removal parameters to dynamic format.
  ///
  /// The presets map to (mode, shift, intensity) triples the plugin accepts.
  /// A saved job carrying its own ghost list keeps it: `custom` is resolved
  /// back to whatever was stored rather than to a preset.
  static DynamicParameters fromGhostRemoval(GhostRemovalParameters params) {
    return DynamicParameters(
      filterId: 'ghost_removal',
      enabled: params.enabled,
      values: {'preset': ghostPresetFor(params.ghosts)},
    );
  }

  /// Named ghost presets. Mode 2 is luminance ghosting, which is what RF and
  /// cable echoes look like; the offsets are typical for SD line timing.
  static const Map<String, List<GhostSpec>> ghostPresets = {
    'light': [GhostSpec(mode: 2, shift: 4, intensity: 12)],
    'medium': [GhostSpec(mode: 2, shift: 6, intensity: 24)],
    'strong': [
      GhostSpec(mode: 2, shift: 6, intensity: 36),
      GhostSpec(mode: 1, shift: 12, intensity: 12),
    ],
  };

  static String ghostPresetFor(List<GhostSpec> ghosts) {
    for (final entry in ghostPresets.entries) {
      final preset = entry.value;
      if (preset.length != ghosts.length) continue;
      var same = true;
      for (var i = 0; i < preset.length; i++) {
        if (preset[i].mode != ghosts[i].mode ||
            preset[i].shift != ghosts[i].shift ||
            preset[i].intensity != ghosts[i].intensity) {
          same = false;
          break;
        }
      }
      if (same) return entry.key;
    }
    return ghosts.isEmpty ? 'light' : 'custom';
  }

  static DynamicParameters fromFrameRate(FrameRateParameters params) {
    return DynamicParameters(
      filterId: 'frame_rate',
      enabled: params.enabled,
      values: {
        // The enum names are the schema's method ids.
        'method': params.method.name,
        'target': params.target.name,
        'customFps': params.customFps,
        'blockSize': params.blockSize,
        'overlap': params.overlap,
      },
    );
  }

  static DynamicParameters fromUnblend(UnblendParameters params) {
    return DynamicParameters(
      filterId: 'unblend',
      enabled: params.enabled,
      values: {
        'target': params.target.name,
        'customFps': params.customFps,
      },
    );
  }

  static UnblendParameters toUnblend(DynamicParameters params) {
    final v = params.values;
    return UnblendParameters(
      enabled: params.enabled,
      target: FrameRateTarget.values.firstWhere(
        (t) => t.name == v['target'],
        orElse: () => FrameRateTarget.film23976,
      ),
      customFps: (v['customFps'] as num?)?.toDouble() ?? 24.0,
    );
  }

  static DynamicParameters fromGrain(GrainParameters params) {
    return DynamicParameters(
      filterId: 'grain',
      enabled: params.enabled,
      values: {
        'method': params.method == GrainMethod.grainFactory3
            ? 'grain_factory3'
            : 'add_grain',
        'var': params.var_,
        'uvar': params.uvar,
        'corr': params.corr,
        'constant': params.constant,
        'g1str': params.g1str,
        'g2str': params.g2str,
        'g3str': params.g3str,
        'tempAvg': params.tempAvg,
      },
    );
  }

  /// Convert dynamic parameters to grain parameters.
  /// Convert dynamic parameters to frame rate parameters.
  /// Convert dynamic parameters to deflicker parameters.
  static DeflickerParameters toDeflicker(DynamicParameters params) {
    final v = params.values;
    return DeflickerParameters(
      enabled: params.enabled,
      method: (v['method'] as String?) == 'local'
          ? DeflickerMethod.local
          : DeflickerMethod.global,
      strength: (v['strength'] as num?)?.toDouble() ?? 1.0,
      window: _asInt(v['window']) ?? 5,
      localStrength: _asInt(v['localStrength']) ?? 2,
      aggressive: v['aggressive'] as bool? ?? false,
    );
  }

  /// Convert dynamic parameters to edge repair parameters.
  static EdgeRepairParameters toEdgeRepair(DynamicParameters params) {
    final v = params.values;
    return EdgeRepairParameters(
      enabled: params.enabled,
      left: _asInt(v['left']) ?? 0,
      right: _asInt(v['right']) ?? 0,
      top: _asInt(v['top']) ?? 0,
      bottom: _asInt(v['bottom']) ?? 0,
      mode: v['mode'] as String? ?? 'fillmargins',
    );
  }

  /// Convert dynamic parameters to ghost removal parameters.
  static GhostRemovalParameters toGhostRemoval(
    DynamicParameters params, {
    List<GhostSpec> existing = const [],
  }) {
    final preset = params.values['preset'] as String? ?? 'light';
    // `custom` means "keep whatever the job already carried" — resolving it to
    // a preset would silently discard a hand-built ghost list.
    final ghosts = preset == 'custom'
        ? existing
        : (ghostPresets[preset] ?? ghostPresets['light']!);
    return GhostRemovalParameters(enabled: params.enabled, ghosts: ghosts);
  }

  static FrameRateParameters toFrameRate(DynamicParameters params) {
    final v = params.values;
    final target = FrameRateTarget.values.firstWhere(
      (t) => t.name == v['target'],
      orElse: () => FrameRateTarget.pal25,
    );
    return FrameRateParameters(
      enabled: params.enabled,
      method: FrameRateMethod.values.firstWhere(
        (m) => m.name == v['method'],
        orElse: () => FrameRateMethod.flowFps,
      ),
      target: target,
      customFps: (v['customFps'] as num?)?.toDouble() ?? 48.0,
      blockSize: _asInt(v['blockSize']) ?? 16,
      overlap: _asInt(v['overlap']) ?? 8,
    );
  }

  static GrainParameters toGrain(DynamicParameters params) {
    final v = params.values;
    return GrainParameters(
      enabled: params.enabled,
      method: v['method'] == 'grain_factory3'
          ? GrainMethod.grainFactory3
          : GrainMethod.addGrain,
      var_: (v['var'] as num?)?.toDouble() ?? 4.0,
      uvar: (v['uvar'] as num?)?.toDouble() ?? 0.0,
      corr: (v['corr'] as num?)?.toDouble() ?? 0.0,
      constant: v['constant'] as bool? ?? false,
      g1str: (v['g1str'] as num?)?.toDouble() ?? 4.0,
      g2str: (v['g2str'] as num?)?.toDouble() ?? 3.0,
      g3str: (v['g3str'] as num?)?.toDouble() ?? 2.0,
      tempAvg: _asInt(v['tempAvg']) ?? 0,
    );
  }

  /// Convert deblock parameters to dynamic format.
  static DynamicParameters fromDeblock(DeblockParameters params) {
    String method;
    switch (params.method) {
      case DeblockMethod.deblockQed:
        method = 'deblock_qed';
        break;
      case DeblockMethod.deblock:
        method = 'deblock';
        break;
      case DeblockMethod.dctFilter:
        method = 'dctfilter';
        break;
      case DeblockMethod.mpeg2stinx:
        method = 'mpeg2stinx';
        break;
    }

    return DynamicParameters(
      filterId: 'deblock',
      enabled: params.enabled,
      values: {
        'method': method,
        'quant1': params.quant1,
        'quant2': params.quant2,
        'aOffset1': params.aOffset1,
        'aOffset2': params.aOffset2,
        'dctCutoff': params.dctCutoff,
        'dctStrength': params.dctStrength,
        'dctPlanes': params.dctPlanes,
      },
    );
  }

  /// Convert descratch parameters to dynamic format.
  /// All parameters are optional and default to off (not passed to VapourSynth).
  static DynamicParameters fromDeScratch(DeScratchParameters params) {
    return DynamicParameters(
      filterId: 'descratch',
      enabled: params.enabled,
      values: {},
      lastOptionalValues: {
        'mindif': params.mindif,
        'asym': params.asym,
        'maxgap': params.maxgap,
        'maxwidth': params.maxwidth,
        'minwidth': params.minwidth,
        'minlen': params.minlen,
        'maxlen': params.maxlen,
        'maxangle': params.maxangle,
        'blurlen': params.blurlen,
        'keep': params.keep,
        'border': params.border,
        'modeY': params.modeY,
        'modeU': params.modeU,
        'modeV': params.modeV,
        'mindifUV': params.mindifUV,
      },
    );
  }

  /// Convert spotless parameters to dynamic format.
  /// All parameters are optional and default to off (not passed to VapourSynth).
  static DynamicParameters fromSpotLess(SpotLessParameters params) {
    return DynamicParameters(
      filterId: 'spotless',
      enabled: params.enabled,
      values: {
        'method': params.method == SpotLessMethod.removeDirt
            ? 'removeDirt'
            : 'spotless',
        'rdGmthreshold': params.rdGmthreshold,
        'rdNoise': params.rdNoise,
        'rdNoisy': params.rdNoisy,
        'rdDist': params.rdDist,
        'rdPostDenoise': params.rdPostDenoise,},
      lastOptionalValues: {
        'chroma': params.chroma,
        'rec': params.rec,
        'blksize': params.blksize,
        'overlap': params.overlap,
        'pel': params.pel,
      },
    );
  }

  /// Convert deband parameters to dynamic format.
  static DynamicParameters fromDeband(DebandParameters params) {
    return DynamicParameters(
      filterId: 'deband',
      enabled: params.enabled,
      values: {
        'method': 'f3kdb',
        'range': params.range,
        'y': params.y,
        'cb': params.cb,
        'cr': params.cr,
        'grainY': params.grainY,
        'grainC': params.grainC,
        'dynamicGrain': params.dynamicGrain,
        'outputDepth': params.outputDepth,
      },
    );
  }

  /// Convert sharpen parameters to dynamic format.
  static DynamicParameters fromSharpen(SharpenParameters params) {
    String method;
    switch (params.method) {
      case SharpenMethod.lsfmod:
        method = 'lsfmod';
        break;
      case SharpenMethod.cas:
        method = 'cas';
        break;
      case SharpenMethod.aWarpSharp2:
        method = 'awarpsharp2';
        break;
    }

    return DynamicParameters(
      filterId: 'sharpen',
      enabled: params.enabled,
      values: {
        'method': method,
        'strength': params.strength,
        'overshoot': params.overshoot,
        'undershoot': params.undershoot,
        'softEdge': params.softEdge,
        'casSharpness': params.casSharpness,
        'warpDepth': params.warpDepth,
        'warpThresh': params.warpThresh,
        'warpBlur': params.warpBlur,
        'warpType': params.warpType,
      },
    );
  }

  /// Convert color correction parameters to dynamic format.
  static DynamicParameters fromColorCorrection(ColorCorrectionParameters params) {
    return DynamicParameters(
      filterId: 'color_correction',
      enabled: params.enabled,
      values: {
        'applyAutoLevels': params.applyAutoLevels,
        'autoLevelsBlack': params.autoLevelsBlack,
        'autoLevelsWhite': params.autoLevelsWhite,
        'autoLevelsStrength': params.autoLevelsStrength,
        'applyAutoWhiteBalance': params.applyAutoWhiteBalance,
        'autoWhiteBalanceStrength': params.autoWhiteBalanceStrength,
        'method': 'tweak',
        'brightness': params.brightness,
        'contrast': params.contrast,
        'hue': params.hue,
        'saturation': params.saturation,
        'coring': params.coring,
        'applyLevels': params.applyLevels,
        'smoothLevels': params.smoothLevels,
        'applyShadowDetail': params.applyShadowDetail,
        'shadowSigma': params.shadowSigma,
        'applyLocalContrast': params.applyLocalContrast,
        'localContrastStrength': params.localContrastStrength,
        'localContrastTiles': params.localContrastTiles,
        'inputLow': params.inputLow,
        'inputHigh': params.inputHigh,
        'outputLow': params.outputLow,
        'outputHigh': params.outputHigh,
        'gamma': params.gamma,
        'temperature': params.temperature,
        'tint': params.tint,
      },
    );
  }

  /// Convert chroma fix parameters to dynamic format.
  static DynamicParameters fromChromaFixes(ChromaFixParameters params) {
    return DynamicParameters(
      filterId: 'chroma_fixes',
      enabled: params.enabled,
      values: {
        'applyAutoChroma': params.applyAutoChroma,
        'autoChromaMaxShift': params.autoChromaMaxShift,
        'autoChromaAccuracy': params.autoChromaAccuracy,
        'autoChromaReferenceFrame': params.autoChromaReferenceFrame,
        'applyDedot': params.applyDedot,
        'dedotLuma2d': params.dedotLuma2d,
        'dedotLumaT': params.dedotLumaT,
        'dedotChromaT1': params.dedotChromaT1,
        'dedotChromaT2': params.dedotChromaT2,
        'applyChromaShift': params.applyChromaShift,
        'chromaShiftH': params.chromaShiftH,
        'chromaShiftV': params.chromaShiftV,
        'applyChromaBleedingFix': params.applyChromaBleedingFix,
        'chromaBleedCx': params.chromaBleedCx,
        'chromaBleedCy': params.chromaBleedCy,
        'chromaBleedCBlur': params.chromaBleedCBlur,
        'chromaBleedStrength': params.chromaBleedStrength,
        'applyDeCrawl': params.applyDeCrawl,
        'applyDeRainbow': params.applyDeRainbow,
        'applyBifrost': params.applyBifrost,
        'bifrostLumaThresh': params.bifrostLumaThresh,
        'bifrostVariation': params.bifrostVariation,
        'bifrostInterlaced': params.bifrostInterlaced,
        'deRainbowCThresh': params.deRainbowCThresh,
        'deRainbowYThresh': params.deRainbowYThresh,
        'deCrawlYThresh': params.deCrawlYThresh,
        'deCrawlCThresh': params.deCrawlCThresh,
        'deCrawlMaxDiff': params.deCrawlMaxDiff,
        'applyVinverse': params.applyVinverse,
        'vinverseSstr': params.vinverseSstr,
        'vinverseAmnt': params.vinverseAmnt,
      },
    );
  }

  /// Convert crop resize parameters to dynamic format.
  static DynamicParameters fromCropResize(CropResizeParameters params) {
    final values = <String, dynamic>{
      'cropEnabled': params.cropEnabled,
      'cropLeft': params.cropLeft,
      'cropRight': params.cropRight,
      'cropTop': params.cropTop,
      'cropBottom': params.cropBottom,
      'resizeEnabled': params.resizeEnabled,
      'targetWidth': params.targetWidth,
      'targetHeight': params.targetHeight,
      'kernel': params.kernel.name,
      'maintainAspect': params.maintainAspect,
      'pixelAspect': params.pixelAspect.name,
      'padToAspect': params.padToAspect,
      'padEnabled': params.padEnabled,
      // A canvas that was never set shows the PAL DVD size, as the resize
      // target shows 1080p — so ticking Add Borders does something at once.
      'padWidth': params.padWidth ?? 720,
      'padHeight': params.padHeight ?? 576,
      'padColor': params.padColor.name,
      'padCustomColor': params.padCustomColor ?? '#000000',
      'useIntegerUpscale': params.useIntegerUpscale,
      'upscaleMethod': params.upscaleMethod.name,
      'upscaleFactor': params.upscaleFactor,
      'cuganNoise': params.cuganNoise,
      'animejanaiModel': params.animejanaiModel,
      'animejanaiSharp': params.animejanaiSharp,
      'generalDenoise': params.generalDenoise,
      'aiStrength': params.aiStrength,
      'convertToBt709': params.convertToBt709.name,
    };
    // Kernel tuning and the nnedi3/EEDI3 controls start unticked, so the
    // plugin's own default applies until the user opts in. Fallbacks are those
    // defaults, so ticking a box changes nothing until the value is moved.
    final lastOptional = <String, dynamic>{};
    void optional(String key, dynamic value, dynamic fallback) {
      if (value != null) {
        values[key] = value;
      } else {
        lastOptional[key] = fallback;
      }
    }

    optional('customSar', params.customSar, '10:11');
    optional('displayAspect', params.displayAspect, '16:9');
    optional('bicubicB', params.bicubicB, 0.0);
    optional('bicubicC', params.bicubicC, 0.5);
    optional('lanczosTaps', params.lanczosTaps, 3);
    optional('upscaleNsize', params.upscaleNsize, 6);
    optional('upscaleNeurons', params.upscaleNeurons, 1);
    optional('upscaleQual', params.upscaleQual, 1);
    optional('upscaleEtype', params.upscaleEtype, 0);
    optional('upscalePscrn', params.upscalePscrn, 2);
    optional('upscaleAlpha', params.upscaleAlpha, 0.2);
    optional('upscaleBeta', params.upscaleBeta, 0.25);
    optional('upscaleGamma', params.upscaleGamma, 20.0);
    optional('upscaleNrad', params.upscaleNrad, 2);
    optional('upscaleMdis', params.upscaleMdis, 20);

    return DynamicParameters(
      filterId: 'crop_resize',
      enabled: params.enabled,
      values: values,
      lastOptionalValues: lastOptional,
    );
  }

  /// Convert subtitle parameters to dynamic format.
  static DynamicParameters fromSubtitles(SubtitleParameters params) {
    return DynamicParameters(
      filterId: 'subtitles',
      enabled: params.enabled,
      values: {
        'burnInPath': params.burnInPath,
        'method': 'whisper',
        'model': params.model.value,
        'output': params.output.value,
        'language': params.language ?? 'auto',
      },
    );
  }

  /// The schema's option values for the audio restoration enums (the same
  /// strings the worker reads).
  static const channelFixValues = {
    ChannelFix.off: 'off',
    ChannelFix.auto: 'auto',
    ChannelFix.leftOnly: 'leftOnly',
    ChannelFix.rightOnly: 'rightOnly',
    ChannelFix.mix: 'mix',
  };
  static const humFrequencyValues = {
    HumFrequency.auto: 'auto',
    HumFrequency.hz50: '50',
    HumFrequency.hz60: '60',
  };
  static const humMethodValues = {
    HumMethod.notch: 'notch',
    HumMethod.tracking: 'tracking',
  };

  /// Convert audio restoration parameters to dynamic format.
  static DynamicParameters fromAudioRestoration(AudioRestorationParameters params) {
    return DynamicParameters(
      filterId: 'audio_restoration',
      enabled: params.enabled,
      values: {
        'streamIndex': params.streamIndex,
        'channelFix': channelFixValues[params.channelFix],
        'stereoAlign': params.stereoAlign,
        'offsetMs': params.offsetMs,
        'startWithPicture': params.startWithPicture,
        'driftCorrection': params.driftCorrection,
        'driftMaxPercent': params.driftMaxPercent,
        'declip': params.declip,
        'declick': params.declick,
        'declickThreshold': params.declickThreshold,
        'humRemoval': params.humRemoval,
        'humFrequency': humFrequencyValues[params.humFrequency],
        'humMethod': humMethodValues[params.humMethod],
        'rumbleFilter': params.rumbleFilter,
        'rumbleCutoffHz': params.rumbleCutoffHz,
        'denoise': params.denoise,
        'denoiseStrength': params.denoiseStrength,
        'deepFilter': params.deepFilter,
        'deepFilterAttenuation': params.deepFilterAttenuation,
        'uvrDenoise': params.uvrDenoise,
        'uvrDenoiseAttenuation': params.uvrDenoiseAttenuation,
        'loudnessNormalize': params.loudnessNormalize,
        'loudnessTarget': params.loudnessTarget,
        'limiter': params.limiter,
        'limiterCeilingDb': params.limiterCeilingDb,
      },
    );
  }

  /// Convert dynamic parameters to audio restoration parameters.
  static AudioRestorationParameters toAudioRestoration(DynamicParameters params) {
    final v = params.values;
    const d = AudioRestorationParameters();
    T pick<T>(Map<T, String> table, Object? value, T fallback) => table.entries
        .firstWhere((e) => e.value == value, orElse: () => MapEntry(fallback, ''))
        .key;
    return AudioRestorationParameters(
      enabled: params.enabled,
      streamIndex: _asInt(v['streamIndex']) ?? d.streamIndex,
      channelFix: pick(channelFixValues, v['channelFix'], d.channelFix),
      stereoAlign: v['stereoAlign'] as bool? ?? d.stereoAlign,
      offsetMs: _asInt(v['offsetMs']) ?? d.offsetMs,
      startWithPicture: v['startWithPicture'] as bool? ?? d.startWithPicture,
      driftCorrection: v['driftCorrection'] as bool? ?? d.driftCorrection,
      driftMaxPercent: (v['driftMaxPercent'] as num?)?.toDouble() ?? d.driftMaxPercent,
      declip: v['declip'] as bool? ?? d.declip,
      declick: v['declick'] as bool? ?? d.declick,
      declickThreshold: (v['declickThreshold'] as num?)?.toDouble() ?? d.declickThreshold,
      humRemoval: v['humRemoval'] as bool? ?? d.humRemoval,
      humFrequency: pick(humFrequencyValues, v['humFrequency'], d.humFrequency),
      humMethod: pick(humMethodValues, v['humMethod'], d.humMethod),
      rumbleFilter: v['rumbleFilter'] as bool? ?? d.rumbleFilter,
      rumbleCutoffHz: _asInt(v['rumbleCutoffHz']) ?? d.rumbleCutoffHz,
      denoise: v['denoise'] as bool? ?? d.denoise,
      denoiseStrength: (v['denoiseStrength'] as num?)?.toDouble() ?? d.denoiseStrength,
      deepFilter: v['deepFilter'] as bool? ?? d.deepFilter,
      deepFilterAttenuation: _asInt(v['deepFilterAttenuation']) ?? d.deepFilterAttenuation,
      uvrDenoise: v['uvrDenoise'] as bool? ?? d.uvrDenoise,
      uvrDenoiseAttenuation: _asInt(v['uvrDenoiseAttenuation']) ?? d.uvrDenoiseAttenuation,
      loudnessNormalize: v['loudnessNormalize'] as bool? ?? d.loudnessNormalize,
      loudnessTarget: (v['loudnessTarget'] as num?)?.toDouble() ?? d.loudnessTarget,
      limiter: v['limiter'] as bool? ?? d.limiter,
      limiterCeilingDb: (v['limiterCeilingDb'] as num?)?.toDouble() ?? d.limiterCeilingDb,
    );
  }

  /// Convert a full processing pipeline to a dynamic pipeline.
  static DynamicPipeline fromPipeline(ProcessingPipeline pipeline) {
    return DynamicPipeline(
      filters: {
        'deinterlace': fromQTGMC(pipeline.deinterlace),
        'descratch': fromDeScratch(pipeline.descratch),
        'spotless': fromSpotLess(pipeline.spotless),
        'noise_reduction': fromNoiseReduction(pipeline.noiseReduction),
        'anti_alias': fromAntiAlias(pipeline.antiAlias),
        'stabilize': fromStabilize(pipeline.stabilize),
        'geometry': fromGeometry(pipeline.geometry),
        'grain': fromGrain(pipeline.grain),
        'frame_rate': fromFrameRate(pipeline.frameRate),
        'unblend': fromUnblend(pipeline.unblend),
        'deflicker': fromDeflicker(pipeline.deflicker),
        'descale': fromDescale(pipeline.descale),
        'edge_repair': fromEdgeRepair(pipeline.edgeRepair),
        'ghost_removal': fromGhostRemoval(pipeline.ghostRemoval),
        'chroma_denoise': fromChromaDenoise(pipeline.chromaDenoise),
        'dehalo': fromDehalo(pipeline.dehalo),
        'deblock': fromDeblock(pipeline.deblock),
        'deband': fromDeband(pipeline.deband),
        'sharpen': fromSharpen(pipeline.sharpen),
        'color_correction': fromColorCorrection(pipeline.colorCorrection),
        'chroma_fixes': fromChromaFixes(pipeline.chromaFixes),
        'crop_resize': fromCropResize(pipeline.cropResize),
        'face_restore': fromFaceRestore(pipeline.faceRestore),
        'colorize': fromColorize(pipeline.colorize),
        'audio_restoration': fromAudioRestoration(pipeline.audio),
        'subtitles': fromSubtitles(pipeline.subtitles),
      },
    );
  }

  // ============================================================
  // Reverse conversions: DynamicParameters -> typed parameters
  // ============================================================

  /// Convert dynamic parameters to QTGMC parameters.
  static QTGMCParameters toQTGMC(DynamicParameters params) {
    final v = params.values;
    final presetStr = v['preset'] as String? ?? 'Slower';
    final methodStr = v['method'] as String? ?? 'qtgmc';
    DeinterlaceMethod method;
    switch (methodStr) {
      case 'ivtc':
        method = DeinterlaceMethod.ivtc;
        break;
      case 'soft_telecine':
        method = DeinterlaceMethod.softTelecine;
        break;
      case 'bwdif':
        method = DeinterlaceMethod.bwdif;
        break;
      default:
        method = DeinterlaceMethod.qtgmc;
    }

    return QTGMCParameters(
      enabled: params.enabled,
      method: method,
      preset: QTGMCPreset.values.firstWhere(
        (p) => p.displayName == presetStr || p.name == presetStr.toLowerCase(),
        orElse: () => QTGMCPreset.slower,
      ),
      tff: v['tff'] as bool?,
      fpsDivisor: v['fpsDivisor'] as int?,
      bwdifEdeint: v['bwdifEdeint'] as bool? ?? false,
      chromaUpsampleFix: v['chromaUpsampleFix'] as bool?,
      highPrecision: v['highPrecision'] as bool?,
      inputType: v['inputType'] as int?,
      tr0: v['tr0'] as int?,
      tr1: v['tr1'] as int?,
      tr2: v['tr2'] as int?,
      rep0: v['rep0'] as int?,
      rep1: v['rep1'] as int?,
      rep2: v['rep2'] as int?,
      repChroma: v['repChroma'] as bool?,
      ediMode: v['ediMode'] as String?,
      ediQual: v['ediQual'] as int?,
      nnSize: v['nnSize'] as int?,
      nnNeurons: v['nnNeurons'] as int?,
      ediMaxD: v['ediMaxD'] as int?,
      chromaEdi: v['chromaEdi'] as String?,
      sharpness: (v['sharpness'] as num?)?.toDouble(),
      sMode: v['sMode'] as int?,
      slMode: v['slMode'] as int?,
      slRad: v['slRad'] as int?,
      sOvs: v['sOvs'] as int?,
      svThin: (v['svThin'] as num?)?.toDouble(),
      sbb: v['sbb'] as int?,
      srchClipPp: v['srchClipPp'] as int?,
      sourceMatch: v['sourceMatch'] as int?,
      matchPreset: v['matchPreset'] as String?,
      matchEdi: v['matchEdi'] as String?,
      matchPreset2: v['matchPreset2'] as String?,
      matchEdi2: v['matchEdi2'] as String?,
      matchTr2: v['matchTr2'] as int?,
      matchEnhance: (v['matchEnhance'] as num?)?.toDouble(),
      lossless: v['lossless'] as int?,
      noiseProcess: v['noiseProcess'] as int?,
      ezDenoise: (v['ezDenoise'] as num?)?.toDouble(),
      ezKeepGrain: (v['ezKeepGrain'] as num?)?.toDouble(),
      noisePreset: v['noisePreset'] as String?,
      denoiser: v['denoiser'] as String?,
      fftThreads: v['fftThreads'] as int?,
      denoiseMc: v['denoiseMc'] as bool?,
      noiseTr: v['noiseTr'] as int?,
      sigma: (v['sigma'] as num?)?.toDouble(),
      chromaNoise: v['chromaNoise'] as bool?,
      showNoise: (v['showNoise'] as num?)?.toDouble(),
      grainRestore: (v['grainRestore'] as num?)?.toDouble(),
      noiseRestore: (v['noiseRestore'] as num?)?.toDouble(),
      noiseDeint: v['noiseDeint'] as String?,
      stabilizeNoise: v['stabilizeNoise'] as bool?,
      chromaMotion: v['chromaMotion'] as bool?,
      trueMotion: v['trueMotion'] as bool?,
      blockSize: v['blockSize'] as int?,
      overlap: v['overlap'] as int?,
      search: v['search'] as int?,
      searchParam: v['searchParam'] as int?,
      pelSearch: v['pelSearch'] as int?,
      lambda: v['lambda'] as int?,
      lsad: v['lsad'] as int?,
      pNew: v['pNew'] as int?,
      pLevel: v['pLevel'] as int?,
      globalMotion: v['globalMotion'] as bool?,
      dct: v['dct'] as int?,
      subPel: v['subPel'] as int?,
      subPelInterp: v['subPelInterp'] as int?,
      thSad1: v['thSad1'] as int?,
      thSad2: v['thSad2'] as int?,
      thScd1: v['thScd1'] as int?,
      thScd2: v['thScd2'] as int?,
      border: v['border'] as bool?,
      precise: v['precise'] as bool?,
      forceTr: v['forceTr'] as int?,
      opencl: v['opencl'] as bool?,
      device: v['device'] as int?,
      ivtcOrder: v['ivtcOrder'] as int?,
      ivtcMode: v['ivtcMode'] as int?,
      ivtcCthresh: v['ivtcCthresh'] as int?,
      ivtcMi: v['ivtcMi'] as int?,
      ivtcBlockX: v['ivtcBlockX'] as int?,
      ivtcBlockY: v['ivtcBlockY'] as int?,
      ivtcCycle: v['ivtcCycle'] as int?,
      ivtcDupthresh: (v['ivtcDupthresh'] as num?)?.toDouble(),
      ivtcScthresh: (v['ivtcScthresh'] as num?)?.toDouble(),
      ivtcFixFades: v['ivtcFixFades'] as bool? ?? false,
      ivtcFadeMode: v['ivtcFadeMode'] as String? ?? 'average',
    );
  }

  /// Convert dynamic parameters to noise reduction parameters.
  static NoiseReductionParameters toNoiseReduction(DynamicParameters params) {
    final v = params.values;
    final methodStr = v['method'] as String? ?? 'smdegrain';
    NoiseReductionMethod method;
    switch (methodStr) {
      case 'mc_temporal_denoise':
        method = NoiseReductionMethod.mcTemporalDenoise;
        break;
      case 'mcdegrainsharp':
        method = NoiseReductionMethod.mcDegrainSharp;
        break;
      case 'qtgmc_builtin':
        method = NoiseReductionMethod.qtgmcBuiltin;
        break;
      case 'dfttest':
        method = NoiseReductionMethod.dfttest;
        break;
      case 'fft3dfilter':
        method = NoiseReductionMethod.fft3dFilter;
        break;
      case 'ttempsmooth':
        method = NoiseReductionMethod.tTempSmooth;
        break;
      case 'fluxsmooth_t':
        method = NoiseReductionMethod.fluxSmoothT;
        break;
      case 'fluxsmooth_st':
        method = NoiseReductionMethod.fluxSmoothSt;
        break;
      case 'stpresso':
        method = NoiseReductionMethod.stPresso;
        break;
      case 'ctmf':
        method = NoiseReductionMethod.ctmf;
        break;
      case 'mclean':
        method = NoiseReductionMethod.mClean;
        break;
      case 'temporal_degrain2':
        method = NoiseReductionMethod.temporalDegrain2;
        break;
      case 'bm3d':
        method = NoiseReductionMethod.bm3d;
        break;
      case 'knlmeans':
        method = NoiseReductionMethod.knlMeans;
        break;
      case 'nlmeans':
        method = NoiseReductionMethod.nlMeans;
        break;
      default:
        method = NoiseReductionMethod.smDegrain;
    }

    return NoiseReductionParameters(
      mcleanStrength: _asInt(v['mcleanStrength']) ?? 20,
      mcleanSharp: _asInt(v['mcleanSharp']) ?? 10,
      mcleanRn: _asInt(v['mcleanRn']) ?? 14,
      mcleanThsad: _asInt(v['mcleanThsad']) ?? 400,
      mcleanChroma: v['mcleanChroma'] as bool? ?? true,
      td2DegrainTr: _asInt(v['td2DegrainTr']) ?? 1,
      td2GrainLevel: _asInt(v['td2GrainLevel']) ?? 2,
      td2PostFft: _asInt(v['td2PostFft']) ?? 0,
      td2PostSigma: (v['td2PostSigma'] as num?)?.toDouble() ?? 1.0,
      td2PostMix: _asInt(v['td2PostMix']) ?? 0,
      td2ChromaMotion: v['td2ChromaMotion'] as bool? ?? true,
      contraSharpen: v['contraSharpen'] as bool? ?? false,
      contraSharpenRep: _asInt(v['contraSharpenRep']) ?? 13,
      enabled: params.enabled,
      preset: params.enabled ? NoiseReductionPreset.custom : NoiseReductionPreset.off,
      method: method,
      smDegrainTr: v['smDegrainTr'] as int? ?? 2,
      smDegrainThSAD: v['smDegrainThSAD'] as int? ?? 300,
      smDegrainThSADC: v['smDegrainThSADC'] as int? ?? 150,
      smDegrainRefine: v['smDegrainRefine'] as bool? ?? true,
      smDegrainPrefilter: v['smDegrainPrefilter'] as int? ?? 2,
      smDegrainThSCD1: v['smDegrainThSCD1'] as int? ?? 400,
      mcTemporalPost: (v['mcTemporalPost'] as num?)?.toDouble() ?? 0.0,
      mcTemporalRadius: v['mcTemporalRadius'] as int? ?? 2,
      mcdsFrames: _asInt(v['mcdsFrames']) ?? 2,
      mcdsBlur: (v['mcdsBlur'] as num?)?.toDouble() ?? 0.3,
      mcdsSharp: (v['mcdsSharp'] as num?)?.toDouble() ?? 0.3,
      mcdsBlurSearch: v['mcdsBlurSearch'] as bool? ?? true,
      mcdsThSad: _asInt(v['mcdsThSad']) ?? 400,
      mcdsPlane: _asInt(v['mcdsPlane']) ?? 4,
      mcTemporalProfile: v['mcTemporalProfile'] as String? ?? 'medium',
      qtgmcEzDenoise: (v['qtgmcEzDenoise'] as num?)?.toDouble() ?? 5.0,
      qtgmcEzKeepGrain: (v['qtgmcEzKeepGrain'] as num?)?.toDouble() ?? 0.0,
      dfttestSigma: (v['dfttestSigma'] as num?)?.toDouble() ?? 8.0,
      dfttestTbsize: _asInt(v['dfttestTbsize']) ?? 3,
      dfttestSbsize: _asInt(v['dfttestSbsize']) ?? 16,
      fft3dSigma: (v['fft3dSigma'] as num?)?.toDouble() ?? 2.0,
      fft3dBt: _asInt(v['fft3dBt']) ?? 3,
      fft3dSharpen: (v['fft3dSharpen'] as num?)?.toDouble() ?? 0.0,
      ttempMaxr: _asInt(v['ttempMaxr']) ?? 3,
      ttempThresh: _asInt(v['ttempThresh']) ?? 4,
      ttempMdiff: _asInt(v['ttempMdiff']) ?? 2,
      ttempStrength: _asInt(v['ttempStrength']) ?? 2,
      fluxTemporalThreshold: _asInt(v['fluxTemporalThreshold']) ?? 7,
      fluxSpatialThreshold: _asInt(v['fluxSpatialThreshold']) ?? 7,
      stpressoLimit: _asInt(v['stpressoLimit']) ?? 3,
      stpressoBias: _asInt(v['stpressoBias']) ?? 24,
      stpressoTthr: _asInt(v['stpressoTthr']) ?? 12,
      ctmfRadius: _asInt(v['ctmfRadius']) ?? 2,
      ctmfPlanes: _asInt(v['ctmfPlanes']) ?? 2,
      bm3dSigma: (v['bm3dSigma'] as num?)?.toDouble() ?? 3.0,
      bm3dChromaSigma: (v['bm3dChromaSigma'] as num?)?.toDouble() ?? 0.0,
      bm3dRadius: _asInt(v['bm3dRadius']) ?? 1,
      bm3dFinal: v['bm3dFinal'] as bool? ?? true,
      bm3dProfile: v['bm3dProfile'] as String? ?? 'np',
      knlmH: (v['knlmH'] as num?)?.toDouble() ?? 1.2,
      knlmD: _asInt(v['knlmD']) ?? 1,
      knlmA: _asInt(v['knlmA']) ?? 2,
      knlmS: _asInt(v['knlmS']) ?? 4,
      knlmChroma: v['knlmChroma'] as bool? ?? true,
    );
  }

  /// Convert dynamic parameters to chroma denoise (CCD) parameters.
  static ChromaDenoiseParameters toChromaDenoise(DynamicParameters params) {
    final v = params.values;
    return ChromaDenoiseParameters(
      enabled: params.enabled,
      method: (v['method'] as String?) == 'cnr4'
          ? ChromaDenoiseMethod.cnr4
          : ChromaDenoiseMethod.ccd,
      threshold: (v['threshold'] as num?)?.toDouble() ?? 4.0,
      temporalRadius: _asInt(v['temporalRadius']) ?? 0,
      pointsLow: v['pointsLow'] as bool? ?? true,
      pointsMedium: v['pointsMedium'] as bool? ?? true,
      pointsHigh: v['pointsHigh'] as bool? ?? false,
      // Absent means "derive from the frame height".
      scale: (v['scale'] as num?)?.toDouble(),
      cnr4Strength: _asInt(v['cnr4Strength']) ?? 192,
      cnr4Sense: _asInt(v['cnr4Sense']) ?? 35,
      cnr4Radius: _asInt(v['cnr4Radius']) ?? 2,
      cnr4Tmode: _asInt(v['cnr4Tmode']) ?? 0,
      cnr4Wmode: _asInt(v['cnr4Wmode']) ?? 0,
    );
  }

  /// Convert dynamic parameters to dehalo parameters.
  static DehaloParameters toDehalo(DynamicParameters params) {
    final v = params.values;
    final methodStr = v['method'] as String? ?? 'dehalo_alpha';
    final method = switch (methodStr) {
      'fine_dehalo' => DehaloMethod.fineDehalo,
      'fine_dehalo2' => DehaloMethod.fineDehalo2,
      'yahr' => DehaloMethod.yahr,
      'edge_cleaner' => DehaloMethod.edgeCleaner,
      'vinverse' => DehaloMethod.vinverse,
      'vinverse2' => DehaloMethod.vinverse2,
      'hq_deringmod' => DehaloMethod.hqDeringmod,
      'vine' => DehaloMethod.vine,
      _ => DehaloMethod.dehaloAlpha,
    };

    return DehaloParameters(
      enabled: params.enabled,
      method: method,
      rx: (v['rx'] as num?)?.toDouble() ?? 2.0,
      ry: (v['ry'] as num?)?.toDouble() ?? 2.0,
      darkStr: (v['darkStr'] as num?)?.toDouble() ?? 1.0,
      brightStr: (v['brightStr'] as num?)?.toDouble() ?? 1.0,
      // Absent (checkbox off) stays null so the script omits it entirely.
      lowSens: (v['lowSens'] as num?)?.toInt(),
      highSens: (v['highSens'] as num?)?.toInt(),
      superSample: (v['superSample'] as num?)?.toDouble(),
      lowThreshold: v['lowThreshold'] as int? ?? 80,
      highThreshold: v['highThreshold'] as int? ?? 128,
      limitLow: (v['limitLow'] as num?)?.toInt(),
      limitHigh: (v['limitHigh'] as num?)?.toInt(),
      contra: (v['contra'] as num?)?.toDouble(),
      excludeCloseEdges: v['excludeCloseEdges'] as bool?,
      edgeProc: (v['edgeProc'] as num?)?.toDouble(),
      yahrBlur: v['yahrBlur'] as int? ?? 2,
      yahrDepth: v['yahrDepth'] as int? ?? 32,
      edgeStrength: (v['edgeStrength'] as num?)?.toInt(),
      edgeRepair: v['edgeRepair'] as bool?,
      edgeRepairMode: _asInt(v['edgeRepairMode']),
      edgeSmallMode: _asInt(v['edgeSmallMode']),
      edgeHotPixels: v['edgeHotPixels'] as bool?,
      vinverseStrength: (v['vinverseStrength'] as num?)?.toDouble(),
      vinverseAmount: (v['vinverseAmount'] as num?)?.toInt(),
      vinverseChroma: v['vinverseChroma'] as bool?,
      deringMrad: _asInt(v['deringMrad']),
      deringMsmooth: _asInt(v['deringMsmooth']),
      deringMthr: _asInt(v['deringMthr']),
      deringThr: (v['deringThr'] as num?)?.toDouble(),
      deringDarkthr: (v['deringDarkthr'] as num?)?.toDouble(),
      vineStrength: (v['vineStrength'] as num?)?.toDouble() ?? 16.0,
      vineSharp: (v['vineSharp'] as num?)?.toDouble() ?? 0.5,
      vineSigma: (v['vineSigma'] as num?)?.toDouble() ?? 1.0,
    );
  }

  /// Convert dynamic parameters to deblock parameters.
  static DeblockParameters toDeblock(DynamicParameters params) {
    final v = params.values;
    final methodStr = v['method'] as String? ?? 'deblock_qed';
    DeblockMethod method;
    switch (methodStr) {
      case 'deblock':
        method = DeblockMethod.deblock;
        break;
      case 'dctfilter':
        method = DeblockMethod.dctFilter;
        break;
      case 'mpeg2stinx':
        method = DeblockMethod.mpeg2stinx;
        break;
      default:
        method = DeblockMethod.deblockQed;
    }

    return DeblockParameters(
      enabled: params.enabled,
      method: method,
      quant1: v['quant1'] as int? ?? 24,
      quant2: v['quant2'] as int? ?? 26,
      aOffset1: v['aOffset1'] as int? ?? 1,
      aOffset2: v['aOffset2'] as int? ?? 1,
      dctCutoff: _asInt(v['dctCutoff']) ?? 5,
      // Guarded on the Rust side too, but a NaN here would reach a plugin whose
      // own range check lets it through and blackens the frame.
      dctStrength: (v['dctStrength'] as num?)?.toDouble() ?? 0.6,
      dctPlanes: _asInt(v['dctPlanes']) ?? 0,
    );
  }

  /// Convert dynamic parameters to descratch parameters.
  static DeScratchParameters toDeScratch(DynamicParameters params) {
    final v = params.values;
    return DeScratchParameters(
      enabled: params.enabled,
      mindif: v['mindif'] as int? ?? 5,
      asym: v['asym'] as int? ?? 10,
      maxgap: v['maxgap'] as int? ?? 3,
      maxwidth: v['maxwidth'] as int? ?? 3,
      minwidth: v['minwidth'] as int? ?? 1,
      minlen: v['minlen'] as int? ?? 100,
      maxlen: v['maxlen'] as int? ?? 2048,
      maxangle: v['maxangle'] as int? ?? 5,
      blurlen: v['blurlen'] as int? ?? 15,
      keep: v['keep'] as int? ?? 100,
      border: v['border'] as int? ?? 2,
      modeY: _asInt(v['modeY']) ?? 1,
      modeU: _asInt(v['modeU']) ?? 0,
      modeV: _asInt(v['modeV']) ?? 0,
      mindifUV: v['mindifUV'] as int? ?? 0,
    );
  }

  /// Convert dynamic parameters to spotless parameters.
  static SpotLessParameters toSpotLess(DynamicParameters params) {
    final v = params.values;
    return SpotLessParameters(
      method: (params.values['method'] as String?) == 'removeDirt'
          ? SpotLessMethod.removeDirt
          : SpotLessMethod.spotless,
      rdGmthreshold: _asInt(params.values['rdGmthreshold']) ?? 70,
      rdNoise: _asInt(params.values['rdNoise']) ?? 50,
      rdNoisy: _asInt(params.values['rdNoisy']) ?? 12,
      rdDist: _asInt(params.values['rdDist']) ?? 1,
      rdPostDenoise: params.values['rdPostDenoise'] as bool? ?? false,
      enabled: params.enabled,
      chroma: v['chroma'] as bool? ?? true,
      rec: v['rec'] as bool? ?? false,
      blksize: v['blksize'] as int? ?? 16,
      overlap: v['overlap'] as int? ?? 8,
      pel: _asInt(v['pel']) ?? 2,
    );
  }

  /// Convert dynamic parameters to deband parameters.
  static DebandParameters toDeband(DynamicParameters params) {
    final v = params.values;
    return DebandParameters(
      enabled: params.enabled,
      range: v['range'] as int? ?? 15,
      y: v['y'] as int? ?? 32,
      cb: v['cb'] as int? ?? 32,
      cr: v['cr'] as int? ?? 32,
      grainY: v['grainY'] as int? ?? 24,
      grainC: v['grainC'] as int? ?? 24,
      dynamicGrain: v['dynamicGrain'] as bool? ?? true,
      outputDepth: v['outputDepth'] as int? ?? 16,
    );
  }

  /// Convert dynamic parameters to sharpen parameters.
  static SharpenParameters toSharpen(DynamicParameters params) {
    final v = params.values;
    final methodStr = v['method'] as String? ?? 'lsfmod';
    SharpenMethod method;
    switch (methodStr) {
      case 'cas':
        method = SharpenMethod.cas;
        break;
      case 'awarpsharp2':
        method = SharpenMethod.aWarpSharp2;
        break;
      default:
        method = SharpenMethod.lsfmod;
    }

    return SharpenParameters(
      enabled: params.enabled,
      method: method,
      strength: v['strength'] as int? ?? 100,
      overshoot: v['overshoot'] as int? ?? 1,
      undershoot: v['undershoot'] as int? ?? 1,
      softEdge: v['softEdge'] as int? ?? 0,
      casSharpness: (v['casSharpness'] as num?)?.toDouble() ?? 0.5,
      warpDepth: _asInt(v['warpDepth']) ?? 16,
      warpThresh: _asInt(v['warpThresh']) ?? 128,
      warpBlur: _asInt(v['warpBlur']) ?? 2,
      warpType: _asInt(v['warpType']) ?? 0,
    );
  }

  /// Convert dynamic parameters to color correction parameters.
  static ColorCorrectionParameters toColorCorrection(DynamicParameters params) {
    final v = params.values;
    return ColorCorrectionParameters(
      applyAutoLevels: v['applyAutoLevels'] as bool? ?? false,
      autoLevelsBlack: _asInt(v['autoLevelsBlack']) ?? 16,
      autoLevelsWhite: _asInt(v['autoLevelsWhite']) ?? 235,
      autoLevelsStrength: (v['autoLevelsStrength'] as num?)?.toDouble() ?? 1.0,
      applyAutoWhiteBalance: v['applyAutoWhiteBalance'] as bool? ?? false,
      autoWhiteBalanceStrength: (v['autoWhiteBalanceStrength'] as num?)?.toDouble() ?? 1.0,
      enabled: params.enabled,
      brightness: (v['brightness'] as num?)?.toDouble() ?? 0.0,
      contrast: (v['contrast'] as num?)?.toDouble() ?? 1.0,
      hue: (v['hue'] as num?)?.toDouble() ?? 0.0,
      saturation: (v['saturation'] as num?)?.toDouble() ?? 1.0,
      coring: v['coring'] as bool? ?? false,
      applyLevels: v['applyLevels'] as bool? ?? false,
      smoothLevels: v['smoothLevels'] as bool? ?? false,
      applyShadowDetail: v['applyShadowDetail'] as bool? ?? false,
      shadowSigma: (v['shadowSigma'] as num?)?.toDouble() ?? 100.0,
      applyLocalContrast: v['applyLocalContrast'] as bool? ?? false,
      localContrastStrength:
          (v['localContrastStrength'] as num?)?.toDouble() ?? 0.3,
      localContrastTiles: _asInt(v['localContrastTiles']) ?? 8,
      inputLow: v['inputLow'] as int? ?? 0,
      inputHigh: v['inputHigh'] as int? ?? 255,
      outputLow: v['outputLow'] as int? ?? 0,
      outputHigh: v['outputHigh'] as int? ?? 255,
      gamma: (v['gamma'] as num?)?.toDouble() ?? 1.0,
      temperature: (v['temperature'] as num?)?.toDouble() ?? 0.0,
      tint: (v['tint'] as num?)?.toDouble() ?? 0.0,
    );
  }

  /// Convert dynamic parameters to chroma fix parameters.
  static ChromaFixParameters toChromaFixes(DynamicParameters params) {
    final v = params.values;
    return ChromaFixParameters(
      applyAutoChroma: v['applyAutoChroma'] as bool? ?? false,
      autoChromaMaxShift: _asInt(v['autoChromaMaxShift']) ?? 2,
      autoChromaAccuracy: (v['autoChromaAccuracy'] as num?)?.toDouble() ?? 0.25,
      autoChromaReferenceFrame: _asInt(v['autoChromaReferenceFrame']) ?? 0,
      applyDedot: v['applyDedot'] as bool? ?? false,
      dedotLuma2d: _asInt(v['dedotLuma2d']) ?? 20,
      dedotLumaT: _asInt(v['dedotLumaT']) ?? 20,
      dedotChromaT1: _asInt(v['dedotChromaT1']) ?? 15,
      dedotChromaT2: _asInt(v['dedotChromaT2']) ?? 5,
      enabled: params.enabled,
      applyChromaShift: v['applyChromaShift'] as bool? ?? false,
      chromaShiftH: (v['chromaShiftH'] as num?)?.toDouble() ?? 0.0,
      chromaShiftV: (v['chromaShiftV'] as num?)?.toDouble() ?? 0.0,
      applyChromaBleedingFix: v['applyChromaBleedingFix'] as bool? ?? false,
      chromaBleedCx: v['chromaBleedCx'] as int? ?? 4,
      chromaBleedCy: v['chromaBleedCy'] as int? ?? 4,
      chromaBleedCBlur: (v['chromaBleedCBlur'] as num?)?.toDouble() ?? 0.7,
      chromaBleedStrength: (v['chromaBleedStrength'] as num?)?.toDouble() ?? 0.8,
      applyDeCrawl: v['applyDeCrawl'] as bool? ?? false,
      applyDeRainbow: v['applyDeRainbow'] as bool? ?? false,
      applyBifrost: v['applyBifrost'] as bool? ?? false,
      bifrostLumaThresh: (v['bifrostLumaThresh'] as num?)?.toDouble() ?? 10.0,
      bifrostVariation: _asInt(v['bifrostVariation']) ?? 5,
      bifrostInterlaced: v['bifrostInterlaced'] as bool? ?? true,
      deRainbowCThresh: _asInt(v['deRainbowCThresh']) ?? 10,
      deRainbowYThresh: _asInt(v['deRainbowYThresh']) ?? 10,
      deCrawlYThresh: v['deCrawlYThresh'] as int? ?? 10,
      deCrawlCThresh: v['deCrawlCThresh'] as int? ?? 10,
      deCrawlMaxDiff: v['deCrawlMaxDiff'] as int? ?? 50,
      applyVinverse: v['applyVinverse'] as bool? ?? false,
      vinverseSstr: (v['vinverseSstr'] as num?)?.toDouble() ?? 2.7,
      vinverseAmnt: v['vinverseAmnt'] as int? ?? 255,
    );
  }

  /// Convert dynamic parameters to crop resize parameters.
  static CropResizeParameters toCropResize(DynamicParameters params) {
    final v = params.values;
    return CropResizeParameters(
      enabled: params.enabled,
      cropEnabled: v['cropEnabled'] as bool? ?? false,
      cropLeft: v['cropLeft'] as int? ?? 0,
      cropRight: v['cropRight'] as int? ?? 0,
      cropTop: v['cropTop'] as int? ?? 0,
      cropBottom: v['cropBottom'] as int? ?? 0,
      resizeEnabled: v['resizeEnabled'] as bool? ?? false,
      targetWidth: v['targetWidth'] as int? ?? 1920,
      targetHeight: v['targetHeight'] as int? ?? 1080,
      kernel: ResizeKernel.values.firstWhere(
        (k) => k.name.toLowerCase() == (v['kernel'] as String? ?? 'spline36').toLowerCase(),
        orElse: () => ResizeKernel.spline36,
      ),
      maintainAspect: v['maintainAspect'] as bool? ?? true,
      pixelAspect: PixelAspectMode.values.firstWhere(
        (m) => m.name == (v['pixelAspect'] as String? ?? 'preserve'),
        orElse: () => PixelAspectMode.preserve,
      ),
      // Absent (checkbox off) means "use the source's own aspect".
      customSar: v['customSar'] as String?,
      displayAspect: v['displayAspect'] as String?,
      padToAspect: v['padToAspect'] as bool? ?? false,
      padEnabled: v['padEnabled'] as bool? ?? false,
      padWidth: _asInt(v['padWidth']) ?? 720,
      padHeight: _asInt(v['padHeight']) ?? 576,
      padColor: BorderColor.values.firstWhere(
        (c) => c.name == (v['padColor'] as String? ?? 'black'),
        orElse: () => BorderColor.black,
      ),
      padCustomColor: v['padCustomColor'] as String?,
      useIntegerUpscale: v['useIntegerUpscale'] as bool? ?? false,
      upscaleMethod: UpscaleMethod.values.firstWhere(
        (m) => m.name.toLowerCase() == (v['upscaleMethod'] as String? ?? 'nnedi3Rpow2').toLowerCase(),
        orElse: () => UpscaleMethod.nnedi3Rpow2,
      ),
      upscaleFactor: _asInt(v['upscaleFactor']) ?? 2,
      cuganNoise: v['cuganNoise'] as String? ?? 'conservative',
      animejanaiModel: v['animejanaiModel'] as String? ?? 'compact',
      animejanaiSharp: v['animejanaiSharp'] as bool? ?? false,
      generalDenoise: v['generalDenoise'] as bool? ?? false,
      aiStrength: (v['aiStrength'] as num?)?.toDouble() ?? 1.0,
      convertToBt709: Bt709Conversion.values.firstWhere(
        (m) => m.name == (v['convertToBt709'] as String? ?? 'auto'),
        orElse: () => Bt709Conversion.auto,
      ),
      // Absent (checkbox off) stays null so the script omits it entirely.
      bicubicB: (v['bicubicB'] as num?)?.toDouble(),
      bicubicC: (v['bicubicC'] as num?)?.toDouble(),
      lanczosTaps: _asInt(v['lanczosTaps']),
      upscaleNsize: _asInt(v['upscaleNsize']),
      upscaleNeurons: _asInt(v['upscaleNeurons']),
      upscaleQual: _asInt(v['upscaleQual']),
      upscaleEtype: _asInt(v['upscaleEtype']),
      upscalePscrn: _asInt(v['upscalePscrn']),
      upscaleAlpha: (v['upscaleAlpha'] as num?)?.toDouble(),
      upscaleBeta: (v['upscaleBeta'] as num?)?.toDouble(),
      upscaleGamma: (v['upscaleGamma'] as num?)?.toDouble(),
      upscaleNrad: _asInt(v['upscaleNrad']),
      upscaleMdis: _asInt(v['upscaleMdis']),
    );
  }

  /// Convert dynamic parameters to subtitle parameters.
  static SubtitleParameters toSubtitles(DynamicParameters params) {
    final v = params.values;
    final modelStr = v['model'] as String? ?? 'medium';
    final outputStr = v['output'] as String? ?? 'srt_file';
    final languageStr = v['language'] as String? ?? 'auto';

    return SubtitleParameters(
      burnInPath: v['burnInPath'] as String? ?? '',
      enabled: params.enabled,
      model: WhisperModel.values.firstWhere(
        (m) => m.value == modelStr,
        orElse: () => WhisperModel.medium,
      ),
      output: SubtitleOutput.values.firstWhere(
        (o) => o.value == outputStr,
        orElse: () => SubtitleOutput.srtFile,
      ),
      language: languageStr == 'auto' ? null : languageStr,
    );
  }

  /// Convert a dynamic pipeline to a processing pipeline.
  static ProcessingPipeline toPipeline(DynamicPipeline dynamic) {
    return ProcessingPipeline(
      deinterlace: dynamic.get('deinterlace') != null
          ? toQTGMC(dynamic.get('deinterlace')!)
          : const QTGMCParameters(),
      noiseReduction: dynamic.get('noise_reduction') != null
          ? toNoiseReduction(dynamic.get('noise_reduction')!)
          : const NoiseReductionParameters(),
      antiAlias: dynamic.get('anti_alias') != null
          ? toAntiAlias(dynamic.get('anti_alias')!)
          : const AntiAliasParameters(),
      stabilize: dynamic.get('stabilize') != null
          ? toStabilize(dynamic.get('stabilize')!)
          : const StabilizeParameters(),
      geometry: dynamic.get('geometry') != null
          ? toGeometry(dynamic.get('geometry')!)
          : const GeometryParameters(),
      deflicker: dynamic.get('deflicker') != null
          ? toDeflicker(dynamic.get('deflicker')!)
          : const DeflickerParameters(),
      descale: dynamic.get('descale') != null
          ? toDescale(dynamic.get('descale')!)
          : const DescaleParameters(),
      faceRestore: dynamic.get('face_restore') != null
          ? toFaceRestore(dynamic.get('face_restore')!)
          : const FaceRestoreParameters(),
      colorize: dynamic.get('colorize') != null
          ? toColorize(dynamic.get('colorize')!)
          : const ColorizeParameters(),
      edgeRepair: dynamic.get('edge_repair') != null
          ? toEdgeRepair(dynamic.get('edge_repair')!)
          : const EdgeRepairParameters(),
      ghostRemoval: dynamic.get('ghost_removal') != null
          ? toGhostRemoval(dynamic.get('ghost_removal')!)
          : const GhostRemovalParameters(),
      frameRate: dynamic.get('frame_rate') != null
          ? toFrameRate(dynamic.get('frame_rate')!)
          : const FrameRateParameters(),
      unblend: dynamic.get('unblend') != null
          ? toUnblend(dynamic.get('unblend')!)
          : const UnblendParameters(),
      grain: dynamic.get('grain') != null
          ? toGrain(dynamic.get('grain')!)
          : const GrainParameters(),
      chromaDenoise: dynamic.get('chroma_denoise') != null
          ? toChromaDenoise(dynamic.get('chroma_denoise')!)
          : const ChromaDenoiseParameters(),
      dehalo: dynamic.get('dehalo') != null
          ? toDehalo(dynamic.get('dehalo')!)
          : const DehaloParameters(),
      deblock: dynamic.get('deblock') != null
          ? toDeblock(dynamic.get('deblock')!)
          : const DeblockParameters(),
      descratch: dynamic.get('descratch') != null
          ? toDeScratch(dynamic.get('descratch')!)
          : const DeScratchParameters(),
      spotless: dynamic.get('spotless') != null
          ? toSpotLess(dynamic.get('spotless')!)
          : const SpotLessParameters(),
      deband: dynamic.get('deband') != null
          ? toDeband(dynamic.get('deband')!)
          : const DebandParameters(),
      sharpen: dynamic.get('sharpen') != null
          ? toSharpen(dynamic.get('sharpen')!)
          : const SharpenParameters(),
      colorCorrection: dynamic.get('color_correction') != null
          ? toColorCorrection(dynamic.get('color_correction')!)
          : const ColorCorrectionParameters(),
      chromaFixes: dynamic.get('chroma_fixes') != null
          ? toChromaFixes(dynamic.get('chroma_fixes')!)
          : const ChromaFixParameters(),
      cropResize: dynamic.get('crop_resize') != null
          ? toCropResize(dynamic.get('crop_resize')!)
          : const CropResizeParameters(),
      audio: dynamic.get('audio_restoration') != null
          ? toAudioRestoration(dynamic.get('audio_restoration')!)
          : const AudioRestorationParameters(),
      subtitles: dynamic.get('subtitles') != null
          ? toSubtitles(dynamic.get('subtitles')!)
          : const SubtitleParameters(),
    );
  }
}
