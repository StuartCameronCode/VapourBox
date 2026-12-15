import '../services/field_order_detector.dart' show VideoInfo;
import 'crop_resize_parameters.dart';
import 'frame_rate_parameters.dart';
import 'processing_pipeline.dart';
import 'qtgmc_parameters.dart';
import 'unblend_parameters.dart';

/// A note about how an enabled pass interacts with the rest of the pipeline.
class PassAdvice {
  /// The pass the note is shown against.
  final PassType pass;

  final String message;

  const PassAdvice(this.pass, this.message);
}

/// Advice about combinations of passes, as opposed to the settings of any one
/// pass.
///
/// At a dozen-odd passes the complexity that actually costs users is not the
/// length of the list, it is *interaction*: two denoisers stacked until the
/// picture is plastic, sharpening that puts back the halos Dehalo just removed,
/// sharpening that exaggerates the grain Deband added. None of that is
/// an error — every combination here produces a valid render — so none of it can
/// be caught by validation. It has to be said out loud at the point the user is
/// looking.
///
/// Three rules, so this stays advice and not nagging:
///
/// - **Only ever advisory.** Nothing here blocks a job, disables a control or
///   changes a value. A user who wants a stacked denoise is entitled to one; the
///   app's job is to make sure they meant it.
/// - **Only fires on enabled passes.** Advice about a pass nobody has turned on
///   is noise.
/// - **Says what to do, not just what is wrong.** "Dehalo runs before Sharpen"
///   is a fact; the useful half is that sharpening can put the halos back.
/// - **Never states an order the pipeline does not have.** Every "runs
///   before/after" below is pinned against `enabledPasses` in
///   `pass_advice_test.dart`, because a wrong one reads as a design flaw in the
///   app rather than as a typo (issue #109).
///
/// Pass order is fixed (see `PassListPanel.stages` and `script_generator.rs`),
/// which is what makes the ordering advice statable at all: Sharpen genuinely
/// always runs after Noise Reduction, so there is no case to qualify.
///
/// [info] is the selected video, when there is one: advice that depends on the
/// source (the Frame Rate target against the rate the pass receives) is
/// silent without it.
List<PassAdvice> adviseOn(ProcessingPipeline pipeline, {VideoInfo? info}) {
  final advice = <PassAdvice>[];

  bool on(PassType pass) => pipeline.isPassEnabled(pass);

  // --- Stacked denoisers ---
  // Both are motion-compensated temporal denoisers over luma. Running both
  // rarely removes more noise than turning one up, and the second pass has
  // nothing left to lock its motion search onto.
  if (on(PassType.noiseReduction) && on(PassType.chromaDenoise)) {
    // Not a conflict: these split luma and chroma, which is a normal and good
    // combination. Deliberately silent.
  }

  // --- Sharpening after the denoiser ---
  // Deliberately silent, and asserted so in pass_advice_test.dart. Sharpen runs
  // *after* Noise Reduction — after every clean-up pass and the resize, in
  // fact, with only Grain and Frame Rate behind it — which is the order a
  // restoration chain wants: there is nothing to warn about. This used to claim
  // the reverse and told users the denoiser would undo their sharpening
  // (issue #109) — it never did.

  // --- Deband after grain ---
  // Deband runs after the denoiser but the f3kdb grain it adds back is applied
  // within the same pass, so this is about the sharpener that follows it in
  // spirit rather than in fact: sharpening exaggerates the synthetic grain.
  if (on(PassType.deband) && on(PassType.sharpen)) {
    advice.add(const PassAdvice(
      PassType.deband,
      'Sharpening exaggerates the grain Deband adds to hide banding. If the '
      'result looks gritty, lower the grain here rather than the sharpening.',
    ));
  }

  // --- Dehalo before sharpening ---
  if (on(PassType.dehalo) && on(PassType.sharpen)) {
    advice.add(const PassAdvice(
      PassType.sharpen,
      'Dehalo removes the bright outlines that sharpening creates, and it runs '
      'first — so sharpening here can put back exactly what Dehalo took out.',
    ));
  }

  // --- IVTC plus a frame-rate assumption ---
  // Both change the frame rate, in incompatible ways.
  if (pipeline.deinterlace.enabled &&
      pipeline.deinterlace.method == DeinterlaceMethod.ivtc &&
      pipeline.deinterlace.fpsDivisor != null &&
      pipeline.deinterlace.fpsDivisor != 1) {
    advice.add(const PassAdvice(
      PassType.deinterlace,
      'Inverse telecine already sets the output frame rate. The FPS divisor '
      'applies to QTGMC deinterlacing, not IVTC, and will be ignored.',
    ));
  }

  // --- Deinterlacing a pass that needs fields, with nothing to deinterlace ---
  // Vinverse and DeCrawl exist to clean up what deinterlacing leaves behind, so
  // enabling them without it is usually a mistake — though not always, since a
  // source can arrive already (badly) deinterlaced.
  if (on(PassType.chromaFixes) &&
      !pipeline.deinterlace.enabled &&
      (pipeline.chromaFixes.applyVinverse || pipeline.chromaFixes.applyDeCrawl)) {
    advice.add(const PassAdvice(
      PassType.chromaFixes,
      'Vinverse and dot-crawl removal clean up artifacts left by '
      'deinterlacing, which is switched off. Useful on a source that was '
      'already deinterlaced badly, otherwise it has nothing to do.',
    ));
  }

  // --- Unblend without a double-rate deinterlace ---
  // The detector finds clean frames among the deinterlacer's output, one per
  // field. Asserted in pass_advice_test.dart.
  if (on(PassType.unblend)) {
    final d = pipeline.deinterlace;
    if (!d.enabled) {
      advice.add(const PassAdvice(
        PassType.unblend,
        'Deinterlace is off. On interlaced video Unblend needs it on, at double '
        'rate: the blends are between fields, and only a deinterlaced picture '
        'shows them as frames. Leave it off only for video that is already '
        'progressive.',
      ));
    } else if (d.method == DeinterlaceMethod.ivtc ||
        d.method == DeinterlaceMethod.softTelecine) {
      advice.add(const PassAdvice(
        PassType.unblend,
        'Inverse telecine already restores film frames from a 3:2 pulldown, '
        'which repeats fields rather than blending them. Unblend is for '
        'conversions that blended frames; use Deinterlace at double rate with it '
        'instead.',
      ));
    } else if ((d.fpsDivisor ?? 1) != 1) {
      advice.add(const PassAdvice(
        PassType.unblend,
        'Deinterlace is set to single rate, which keeps one frame per pair of '
        'fields and throws away half of the clean frames Unblend looks for. '
        'Set it to double rate.',
      ));
    }
  }

  // --- A Frame Rate target at (or near) the rate the pass receives ---
  // The target defaults to 25 fps whatever the source (task #139, issue #177).
  // At the rate the pass already receives it converts nothing (RIFE and Repeat
  // frames pass every real frame through); within a few percent it is a real
  // conversion, but motion looks no smoother. The rate is the one at the pass,
  // after Deinterlace and Unblend: a 25i source deinterlaced at double rate
  // reaches it at 50, where a 25 target is a halving and says nothing here.
  if (on(PassType.frameRate) && info != null && info.frameRate > 0) {
    final input = frameRateInputFps(
        pipeline.deinterlace, pipeline.unblend, info.frameRate,
        softTelecineDecimates: info.softTelecineDecimates);
    final target = pipeline.frameRate.targetFps;
    switch (frameRateCloseness(target, input)) {
      case FrameRateCloseness.equal:
        advice.add(PassAdvice(
          PassType.frameRate,
          'The target, ${_fps(target)} fps, is the rate this pass already '
          'receives, so there is nothing to convert: the output has the same '
          'frames as the input (RIFE and Repeat frames pass them through '
          'unchanged). For smoother motion choose a higher rate, 50 or 59.94 '
          'fps or Custom (48 for film), or switch the pass off.',
        ));
        break;
      case FrameRateCloseness.close:
        final percent = ((target - input).abs() / input * 100);
        advice.add(PassAdvice(
          PassType.frameRate,
          'The target, ${_fps(target)} fps, is within '
          '${percent.toStringAsFixed(1)}% of the rate this pass receives '
          '(${_fps(input)} fps). That suits matching a delivery standard, but '
          'motion will not look smoother: most output frames sit close to a '
          'real one. For smoother motion choose 50 or 59.94 fps, or Custom '
          '(48 for film).',
        ));
        break;
      case FrameRateCloseness.far:
        break;
    }
  }

  // --- Levels set by hand on top of levels set automatically ---
  // Automatic levels measures the picture and places black and white itself,
  // and it runs first — so the manual input/output points are dropped (the
  // panel hides them) and only gamma survives. Said out loud, because a preset
  // can carry both and the user would otherwise see neither the sliders nor a
  // reason for their absence.
  if (on(PassType.colorCorrection) &&
      pipeline.colorCorrection.applyAutoLevels &&
      pipeline.colorCorrection.applyLevels) {
    advice.add(const PassAdvice(
      PassType.colorCorrection,
      'Levels are being set automatically, so the input and output points here '
      'are not used — the automatic pass has already placed black and white. '
      'Gamma still applies, and switching automatic levels off brings the '
      'sliders back.',
    ));
  }

  // --- White balance by hand after white balance by measurement ---
  // Unlike the levels pair these compose legitimately: the automatic pass
  // neutralises the cast and the sliders then offset the result deliberately
  // ("neutral, but a little warmer"). Worth saying which order they happen in,
  // not worth preventing.
  if (on(PassType.colorCorrection) &&
      pipeline.colorCorrection.applyAutoWhiteBalance &&
      (pipeline.colorCorrection.temperature != 0 ||
          pipeline.colorCorrection.tint != 0)) {
    advice.add(const PassAdvice(
      PassType.colorCorrection,
      'Temperature and tint are applied after the automatic white balance, so '
      'they shift the corrected picture rather than the original.',
    ));
  }

  // --- A manual chroma shift that automatic alignment has superseded ---
  // The two are alternatives, and the panel hides the manual sliders while
  // automatic alignment is on — so a preset or saved job that set both leaves
  // the user no way to see that their hand-set shift is not being used.
  // ChromaFixParameters.effectiveApplyChromaShift is what decides.
  if (on(PassType.chromaFixes) &&
      pipeline.chromaFixes.applyAutoChroma &&
      pipeline.chromaFixes.applyChromaShift) {
    advice.add(const PassAdvice(
      PassType.chromaFixes,
      'Colour alignment is being measured automatically, so the manual Y/C '
      'delay shift saved with this preset is not applied — correcting a '
      'measured shift again by hand would double it. Switch automatic '
      'alignment off to go back to the sliders.',
    ));
  }

  // --- Chroma Denoise before Colourisation ---
  // Colourisation keeps only the luma and predicts the colour from it, so
  // the colour Chroma Denoise cleaned (which runs first) is thrown away.
  if (on(PassType.colorize) && on(PassType.chromaDenoise)) {
    advice.add(const PassAdvice(
      PassType.chromaDenoise,
      'Colourisation runs after this and replaces the colour with its own, '
      'predicted from the brightness alone, so the colour cleaned here does '
      'not reach the result. Turn Chroma Denoise off to save time.',
    ));
  }

  // --- An AI upscale after a double-rate deinterlace ---
  // The networks run at a few frames a second, and double-rate
  // deinterlacing hands them two frames per source frame (task #179: QTGMC
  // + SPAN 2x on a PAL capture made ~2.7 frames a second on an M1 Pro, and
  // a 5 s timed preview took ~97 s). Said, never changed.
  final d = pipeline.deinterlace;
  if (on(PassType.cropResize) &&
      pipeline.cropResize.useIntegerUpscale &&
      aiUpscaleMethods.contains(pipeline.cropResize.upscaleMethod) &&
      d.enabled &&
      d.method != DeinterlaceMethod.ivtc &&
      d.method != DeinterlaceMethod.softTelecine &&
      (d.fpsDivisor ?? 1) == 1) {
    advice.add(const PassAdvice(
      PassType.cropResize,
      'AI upscaling runs at a few frames a second, and Deinterlace is at '
      'double rate, so it upscales two frames for every source frame: '
      'previews and encodes will run well below real time. Single-rate '
      'deinterlacing halves the work, at the cost of smooth motion.',
    ));
  }

  // --- Rotating interlaced material destroys it ---
  // Fields are stored as alternating horizontal lines. A quarter turn puts them
  // in alternating COLUMNS, where no deinterlacer can find them: measured,
  // std.SeparateFields on a turned clip returns two "fields" that each still
  // contain both, interleaved. It is not a quality trade-off, it is
  // unrecoverable — and _FieldBased still claims the clip is fine afterwards.
  if (on(PassType.geometry) &&
      pipeline.geometry.rotation.swapsAxes &&
      !pipeline.deinterlace.enabled) {
    advice.add(const PassAdvice(
      PassType.geometry,
      'Rotating an interlaced source by a quarter turn destroys the field '
      'structure permanently — the comb ends up in columns, where no '
      'deinterlacer can separate it. If this source is interlaced, turn '
      'Deinterlace on: it runs first, so the rotation then happens to '
      'progressive frames.',
    ));
  }

  return advice;
}

/// The upscale methods that run a neural network (on the GPU).
const aiUpscaleMethods = {
  UpscaleMethod.realEsrgan,
  UpscaleMethod.realCugan,
  UpscaleMethod.animeJanai,
  UpscaleMethod.realEsrganGeneral,
  UpscaleMethod.liveAction,
  UpscaleMethod.realEsrganPlus,
};

/// A rate to three decimals, trailing zeros dropped: 25, 23.976, 29.97.
String _fps(double v) {
  final s = v.toStringAsFixed(3);
  return s.replaceFirst(RegExp(r'0+$'), '').replaceFirst(RegExp(r'\.$'), '');
}

/// The advice for one pass, or null when there is none.
String? adviceFor(PassType pass, ProcessingPipeline pipeline,
    {VideoInfo? info}) {
  final matches = adviseOn(pipeline, info: info)
      .where((a) => a.pass == pass)
      .map((a) => a.message);
  return matches.isEmpty ? null : matches.join('\n\n');
}
