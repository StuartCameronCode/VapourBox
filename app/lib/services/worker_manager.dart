import 'dart:async';
import 'dart:convert';
import 'dart:io';


import '../models/ai_runtime_status.dart';
import '../models/progress_info.dart';
import '../models/gpu_plugin_status.dart';
import '../models/crop_detect_report.dart';
import '../models/native_res_report.dart';
import '../models/noise_halo_report.dart';
import '../models/video_job.dart';
import 'job_runner.dart';
import 'process_tree.dart';
import 'temp_directory_service.dart';
import 'tool_locator.dart';

/// Manages the worker process lifecycle and IPC.
class WorkerManager implements JobRunner {
  Process? _process;
  StreamSubscription<String>? _stdoutSubscription;
  StreamSubscription<String>? _stderrSubscription;

  /// Pending completion result from stdout (emitted after process exits).
  CompletionResult? _pendingCompletion;

  /// Last error message received (used to populate CompletionResult).
  String? _lastErrorMessage;

  /// Whether a completion has already been emitted for the current job.
  ///
  /// Exactly one completion event per job, no more and no less. Cancelling
  /// emits immediately and the process exit would otherwise emit again; a
  /// missing `complete` message would otherwise emit nothing at all and leave
  /// the UI on "processing" forever with the worker already gone — which is
  /// indistinguishable from the hang reported in #50.
  bool _completionEmitted = false;

  /// Which job the manager is currently running.
  ///
  /// Incremented by every [startJob]. Anything asynchronous that outlives a job
  /// — the exit handler, the tail of [cancel] — captures this and does nothing
  /// if it no longer matches, because by then it would be acting on someone
  /// else's job.
  ///
  /// This matters because cancelling now waits for the worker to genuinely exit,
  /// which can take seconds. Cancellation emits a completion, the queue advances
  /// and starts the next job on that event, and the tail of the *cancelling*
  /// call then ran `_cleanup()` — nulling `_process` and cancelling the new job's
  /// stdout subscription. The job ran to completion with nobody listening, so the
  /// progress dialog span forever with no updates.
  int _generation = 0;

  /// Whether the job identified by [_generation] is being cancelled.
  ///
  /// The exit handler is registered on `exitCode` before [cancel] awaits it, so
  /// it reports first. Without this it describes a deliberate cancellation as
  /// "Worker exited with code 143".
  bool _cancelRequested = false;

  /// Whether a started job still owes a [CompletionResult].
  ///
  /// `_completionEmitted` enforces "at most one" completion per job. This
  /// enforces the other half — "at least one" — which nothing did before, and
  /// whose absence is the hang: `cancel()` returned silently when there was no
  /// process, the viewmodel had already latched `_state = cancelling`, and with
  /// no event to retire that latch the UI sat with Start *and* Cancel disabled.
  bool _jobInFlight = false;

  /// Stream of progress updates from the worker.
  final _progressController = StreamController<ProgressInfo>.broadcast();
  @override
  Stream<ProgressInfo> get progressStream => _progressController.stream;

  /// Stream of log messages from the worker.
  final _logController = StreamController<LogMessage>.broadcast();
  @override
  Stream<LogMessage> get logStream => _logController.stream;

  /// Stream of completion events.
  final _completionController = StreamController<CompletionResult>.broadcast();
  @override
  Stream<CompletionResult> get completionStream => _completionController.stream;

  /// Whether the worker is currently running.
  @override
  bool get isRunning => _process != null;

  /// Starts a deinterlacing job.
  ///
  /// Creates a temporary JSON config file and spawns the worker process.
  @override
  Future<void> startJob(VideoJob job) async {
    if (_process != null) {
      throw StateError('Worker is already running');
    }

    _completionEmitted = false;
    _cancelRequested = false;
    _jobInFlight = true;
    final generation = ++_generation;

    final toolLocator = ToolLocator.instance;
    final workerPath = toolLocator.workerPath;
    if (workerPath == null) {
      throw Exception('Worker executable not found');
    }

    // Write job config to temp file
    final configFile = File(
      await TempDirectoryService.instance.filePath('vapourbox_job_${job.id}.json'),
    );
    await configFile.writeAsString(jsonEncode(job.toJson()));
    // Created by [cancel]: the worker cancels when it appears (task #148).
    final cancelFile = File('${configFile.path}.cancel');
    await cancelFile.delete().catchError((_) => cancelFile);
    _cancelFile = cancelFile;

    try {
      // Start worker process
      _process = await Process.start(
        workerPath,
        ['--config', configFile.path, '--cancel-file', cancelFile.path],
        environment: toolLocator.workerEnvironment,
        workingDirectory: File(workerPath).parent.path,
      );


      // Listen to stdout for JSON messages. The job's result is the
      // `complete` line, so the exit handler waits for stdout to close
      // before reading it (task #165).
      final stdoutClosed = Completer<void>();
      void closed([Object? _]) {
        if (!stdoutClosed.isCompleted) stdoutClosed.complete();
      }
      _stdoutSubscription = _process!.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen(_handleStdoutLine, onDone: closed, onError: closed);

      // Listen to stderr for error output
      _stderrSubscription = _process!.stderr
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen(_handleStderrLine);

      // Wait for process to exit, and for the last of its stdout.
      exitAfterOutput(_process!.exitCode, stdoutClosed.future).then((exitCode) {
        // Clean up config file — safe regardless of whose job this is.
        configFile.delete().catchError((_) => configFile);
        cancelFile.delete().catchError((_) => cancelFile);

        // A newer job has since started; reporting its completion or tearing
        // down its plumbing here would strand it silently.
        if (generation != _generation) return;

        // A cancelled job MUST report as cancelled, and that has to override
        // `_pendingCompletion` rather than merely fill in for it.
        //
        // The worker sends `complete(false)` on its way out of a cancellation
        // too (main.rs), and `_handleStdoutLine` builds that into a
        // CompletionResult with no `cancelled` flag — so it defaults to false.
        // Since `_pendingCompletion` is therefore always set, putting the flag
        // in a `??` fallback left it permanently unreachable: cancelling looked
        // exactly like a failure.
        //
        // That is not cosmetic. `_handleQueueItemCompletion` stops the queue on
        // `cancelled`, but on a plain failure it marks the item failed and calls
        // `_processNextItem()` — so a cancel silently started the next job and
        // left `_isQueueProcessing` true, and the UI sat on "processing" with a
        // spinner and no progress.
        _emitCompletion(completionFor(
          cancelRequested: _cancelRequested,
          pending: _pendingCompletion,
          lastError: _lastErrorMessage,
          exitCode: exitCode,
        ));

        _cleanup();
      });
    } catch (e) {
      await configFile.delete().catchError((_) => configFile);
      _cleanup();
      rethrow;
    }
  }

  /// Probe GPU capabilities by running the worker with `--probe-opencl` and
  /// parsing its JSON output (`{"opencl": bool, "knlm": bool}`).
  ///
  /// - `opencl`: a usable OpenCL device for the QTGMC NNEDI3CL path.
  /// - `knlm`: the knlmeanscl denoiser specifically (a DISTINCT probe —
  ///   KNLMeansCL can fail where NNEDI3CL succeeds).
  /// - `knlmMessage`: why the KNLMeans noise-reduction method cannot run, or
  ///   null when it can (it runs on whichever device the worker found, which is
  ///   not the question `knlm` answers).
  ///
  /// Both default to `false` if the worker can't be found, fails, or doesn't
  /// report the field — callers treat that as "warn the user", the safe default.
  static Future<({bool opencl, bool knlm, String? knlmMessage})>
      probeGpuCapabilities() async {
    const none = (
      opencl: false,
      knlm: false,
      knlmMessage: 'VapourBox could not check for an OpenCL device, which '
          'KNLMeans needs. NLMeans (CPU) is the same filter run on the '
          'processor.',
    );
    final toolLocator = ToolLocator.instance;
    final workerPath = toolLocator.workerPath;
    if (workerPath == null) return none;

    try {
      final result = await Process.run(
        workerPath,
        ['--probe-opencl'],
        environment: toolLocator.workerEnvironment,
        workingDirectory: File(workerPath).parent.path,
      );
      if (result.exitCode != 0) return none;
      // The worker prints a single JSON line; tolerate extra log lines.
      for (final line in const LineSplitter().convert(result.stdout.toString())) {
        final trimmed = line.trim();
        if (trimmed.isEmpty) continue;
        try {
          final decoded = jsonDecode(trimmed);
          if (decoded is Map && decoded['opencl'] is bool) {
            return (
              opencl: decoded['opencl'] as bool,
              knlm: decoded['knlm'] == true,
              knlmMessage: decoded['knlmDevice'] is String
                  ? null
                  : (decoded['knlmMessage'] as String? ?? none.knlmMessage),
            );
          }
        } catch (_) {
          // Not the JSON line; keep scanning.
        }
      }
      return none;
    } catch (_) {
      return none;
    }
  }

  /// Ask the worker whether a GPU feature (RIFE, AI upscaling) runs here
  /// (`--probe-rife` / `--probe-upscale`). The first call after a boot
  /// initialises the GPU, so it takes a second or two; a positive answer is
  /// cached by the worker.
  ///
  /// Never throws: a worker that can't be run or answers with something
  /// unreadable is reported as [GpuPluginStatus.unknown], which tells the user
  /// to restart rather than claiming the feature works.
  static Future<GpuPluginStatus> probeGpuPlugin(GpuPlugin plugin) async {
    final toolLocator = ToolLocator.instance;
    final workerPath = toolLocator.workerPath;
    if (workerPath == null) return GpuPluginStatus.unknown(plugin);

    try {
      final result = await Process.run(
        workerPath,
        [plugin.probeFlag],
        environment: toolLocator.workerEnvironment,
        workingDirectory: File(workerPath).parent.path,
      );
      if (result.exitCode != 0) return GpuPluginStatus.unknown(plugin);
      for (final line in const LineSplitter().convert(result.stdout.toString())) {
        final trimmed = line.trim();
        if (trimmed.isEmpty) continue;
        try {
          final decoded = jsonDecode(trimmed);
          if (decoded is Map<String, dynamic> && decoded['available'] is bool) {
            return GpuPluginStatus.fromJson(plugin, decoded);
          }
        } catch (_) {
          // Not the JSON line; keep scanning.
        }
      }
      return GpuPluginStatus.unknown(plugin);
    } catch (_) {
      return GpuPluginStatus.unknown(plugin);
    }
  }

  /// Ask the worker whether the AI runtime add-on runs here, and on which
  /// execution provider (`--probe-ai-runtime`). The first call after a boot
  /// (or after installing the add-on) imports ONNX Runtime and runs a test
  /// model, so it takes a few seconds; a positive answer is cached by the
  /// worker. Never throws: an unreadable answer is [AiRuntimeStatus.unknown].
  static Future<AiRuntimeStatus> probeAiRuntime() async {
    final toolLocator = ToolLocator.instance;
    final workerPath = toolLocator.workerPath;
    if (workerPath == null) return const AiRuntimeStatus.unknown();
    try {
      final result = await Process.run(
        workerPath,
        ['--probe-ai-runtime'],
        environment: toolLocator.workerEnvironment,
        workingDirectory: File(workerPath).parent.path,
      );
      if (result.exitCode != 0) return const AiRuntimeStatus.unknown();
      for (final line in const LineSplitter().convert(result.stdout.toString())) {
        try {
          final decoded = jsonDecode(line.trim());
          if (decoded is Map<String, dynamic> && decoded['available'] is bool) {
            return AiRuntimeStatus.fromJson(decoded);
          }
        } catch (_) {
          // Not the JSON line; keep scanning.
        }
      }
      return const AiRuntimeStatus.unknown();
    } catch (_) {
      return const AiRuntimeStatus.unknown();
    }
  }

  /// Find the resolution and kernel [job]'s video was upscaled from
  /// (`--detect-native`). Decodes a few frames and tries every height and the
  /// common kernels, so it takes from about half a minute (an 8+ core Apple
  /// Silicon Mac) to several minutes (a 4-core Intel Mac) on 1080p. Never
  /// throws: a failure comes back as [NativeResReport.failed].
  static Future<NativeResReport> detectNativeResolution(VideoJob job) async {
    final toolLocator = ToolLocator.instance;
    final workerPath = toolLocator.workerPath;
    if (workerPath == null) {
      return const NativeResReport.failed('The VapourBox worker could not be found.');
    }
    final config = File(await TempDirectoryService.instance
        .filePath('detect_native_${job.id}.json'));
    try {
      await config.writeAsString(jsonEncode(job.toJson()));
      final result = await Process.run(
        workerPath,
        ['--detect-native', '--config', config.path],
        environment: toolLocator.workerEnvironment,
        workingDirectory: File(workerPath).parent.path,
      );
      for (final line in const LineSplitter().convert(result.stdout.toString()).reversed) {
        final trimmed = line.trim();
        if (!trimmed.startsWith('{')) continue;
        try {
          return NativeResReport.fromJson(jsonDecode(trimmed) as Map<String, dynamic>);
        } catch (_) {
          // Not the JSON line; keep scanning.
        }
      }
      return NativeResReport.failed('The analysis did not report a result: ${result.stderr}');
    } catch (e) {
      return NativeResReport.failed('$e');
    } finally {
      if (await config.exists()) await config.delete();
    }
  }

  /// Measure the black borders, blanking and head-switching band at the
  /// edges of [job]'s video (`--detect-crop`, app 1.7.0). Decodes a couple of
  /// dozen frames, so it takes a second or two. Never throws: a failure comes
  /// back as [CropDetectReport.failed].
  static Future<CropDetectReport> detectCrop(VideoJob job) async {
    final toolLocator = ToolLocator.instance;
    final workerPath = toolLocator.workerPath;
    if (workerPath == null) {
      return const CropDetectReport.failed('The VapourBox worker could not be found.');
    }
    final config = File(await TempDirectoryService.instance
        .filePath('detect_crop_${job.id}.json'));
    try {
      await config.writeAsString(jsonEncode(job.toJson()));
      final result = await Process.run(
        workerPath,
        ['--detect-crop', '--config', config.path],
        environment: toolLocator.workerEnvironment,
        workingDirectory: File(workerPath).parent.path,
      );
      for (final line in const LineSplitter().convert(result.stdout.toString()).reversed) {
        final trimmed = line.trim();
        if (!trimmed.startsWith('{')) continue;
        try {
          return CropDetectReport.fromJson(jsonDecode(trimmed) as Map<String, dynamic>);
        } catch (_) {
          // Not the JSON line; keep scanning.
        }
      }
      return CropDetectReport.failed('The analysis did not report a result: ${result.stderr}');
    } catch (e) {
      return CropDetectReport.failed('$e');
    } finally {
      if (await config.exists()) await config.delete();
    }
  }

  /// Measure how noisy [job]'s video is and how strongly its edges ring
  /// (`--detect-noise-halo`, app 1.7.0), for the pass list's suggestions.
  /// Decodes a couple of dozen frame pairs, so it takes a few seconds; run in
  /// the background. Never throws: a failure comes back as
  /// [NoiseHaloReport.failed], which suggests nothing.
  static Future<NoiseHaloReport> detectNoiseHalo(VideoJob job) async {
    final toolLocator = ToolLocator.instance;
    final workerPath = toolLocator.workerPath;
    if (workerPath == null) {
      return const NoiseHaloReport.failed('The VapourBox worker could not be found.');
    }
    final config = File(await TempDirectoryService.instance
        .filePath('detect_noise_halo_${job.id}.json'));
    try {
      await config.writeAsString(jsonEncode(job.toJson()));
      final result = await Process.run(
        workerPath,
        ['--detect-noise-halo', '--config', config.path],
        environment: toolLocator.workerEnvironment,
        workingDirectory: File(workerPath).parent.path,
      );
      for (final line in const LineSplitter().convert(result.stdout.toString()).reversed) {
        final trimmed = line.trim();
        if (!trimmed.startsWith('{')) continue;
        try {
          return NoiseHaloReport.fromJson(jsonDecode(trimmed) as Map<String, dynamic>);
        } catch (_) {
          // Not the JSON line; keep scanning.
        }
      }
      return NoiseHaloReport.failed('The analysis did not report a result: ${result.stderr}');
    } catch (e) {
      return NoiseHaloReport.failed('$e');
    } finally {
      if (await config.exists()) await config.delete();
    }
  }

  /// How long to let the worker shut itself down before forcing it.
  ///
  /// This MUST comfortably exceed the worker's cancellation poll interval
  /// (`progress_interval`, 500ms in `pipeline_executor.rs`), because SIGTERM
  /// only sets an atomic flag there — the actual teardown happens the next time
  /// the progress loop comes round, and only then does it get to kill vspipe
  /// and ffmpeg and reap them.
  ///
  /// It used to be exactly 500ms, i.e. precisely the poll interval, so the
  /// worker essentially never won the race: it was SIGKILLed before reaching the
  /// check. SIGKILL cannot be caught, so `PipelineExecutor::terminate()` (and its
  /// `Drop`) never ran and vspipe/ffmpeg were reparented to init — left encoding
  /// a cancelled job at full tilt, still writing to the output file, while the UI
  /// reported "Job cancelled by user". Observed in the wild: three orphans at
  /// ~670% CPU eleven minutes after a cancel, output past 320MB.
  ///
  /// It must also exceed the worker's `PARTIAL_FINISH_GRACE` (10 s in
  /// `pipeline_executor.rs`), the time a cancelled encode's encoder gets to
  /// finish the partial output so it plays (task #148): forcing the worker
  /// sooner kills the encoder mid-trailer.
  static const Duration _shutdownGrace = Duration(seconds: 20);

  /// The file whose creation asks the running worker to cancel
  /// (`--cancel-file`, task #148).
  File? _cancelFile;

  /// How long to wait for a SIGKILLed process to actually disappear.
  static const Duration _forceKillGrace = Duration(seconds: 3);

  /// Cancels the current job.
  ///
  /// Waits for the worker to genuinely exit rather than assuming it has, so its
  /// children are torn down by the worker itself. Only escalates to SIGKILL if
  /// it is still alive after [_shutdownGrace].
  @override
  Future<void> cancel() async {
    // Hold a local reference: `_cleanup()` nulls the field, and the old code
    // tested `_process != null` *before* that ran, so its "force kill if still
    // running" check was never actually false.
    final process = _process;
    // Which job this call is cancelling. Everything after the await below is
    // conditional on it still being the current one.
    final generation = _generation;
    _cancelRequested = true;


    if (process == null) {
      // Nothing to signal — the job finished microseconds ago, `startJob` threw,
      // or we are still inside `preparingJob` and the process does not exist
      // yet. That last case is reachable from the UI: `canCancel` includes
      // `preparingJob`, so the Cancel button is live before there is anything to
      // cancel.
      //
      // The caller has already moved the UI into `cancelling`, so returning
      // silently here is what stranded it: `cancelling` is neither `idle` nor in
      // `canCancel`, leaving Start and Cancel both disabled with no way back.
      // Report the cancellation so the latch can be retired.
      if (_jobInFlight) {
        _emitCompletion(const CompletionResult(
          success: false,
          cancelled: true,
          errorMessage: 'Job cancelled by user',
        ));
        _cleanup();
      }
      return;
    }

    // Ask the worker first, by its cancel file (task #148): on Windows that
    // is the only way to reach it without forcing it, and a forced worker
    // leaves the encoder no time to finish the partial output.
    try {
      await _cancelFile?.writeAsString('cancel');
    } on FileSystemException {
      // Fall through to the signal / forced kill below.
    }

    // The whole tree: a process group on Unix (SIGTERM, which the worker and
    // ffmpeg both treat as "finish up"), taskkill /T /F on Windows, both
    // inside ProcessTree. The worker still tears its own pipeline down when
    // it gets the chance, but that only covers the children it tracks, and
    // it cannot run at all if it is forced below — so do not rely on it
    // alone. On Windows the forced kill waits for the grace below instead.
    if (!Platform.isWindows) {
      await ProcessTree.killTree(process);
    }

    // Wait for the process to actually exit. `exitCode` completes once it has
    // been reaped, so this is a real observation rather than a guess.
    var exited = true;
    try {
      await process.exitCode.timeout(_shutdownGrace);
    } on TimeoutException {
      exited = false;
    }

    if (!exited) {
      // Genuinely wedged. Forcing it here orphans the children — the same
      // failure described above — but by now the alternative is a job that
      // never stops at all, so take the lesser problem and say so.
      await ProcessTree.killTree(process, ProcessSignal.sigkill);
      try {
        await process.exitCode.timeout(_forceKillGrace);
      } on TimeoutException {
        // Nothing further we can do from here.
      }
    }

    // Waiting above can take seconds, and cancelling emits a completion that
    // the queue acts on by starting the next job. If that has happened, this
    // call must not touch anything: `_cleanup()` would null `_process` and
    // cancel the new job's stdout subscription, leaving it running with nobody
    // listening and the progress dialog spinning forever.
    if (generation != _generation) return;

    _cleanup();

    _emitCompletion(CompletionResult(
      success: false,
      errorMessage: exited
          ? 'Job cancelled by user'
          : 'Job cancelled by user (the worker had to be forced, so stray '
              'ffmpeg/vspipe processes may still be running)',
      cancelled: true,
    ));
  }

  /// What to report when the worker exits.
  ///
  /// Pulled out as a pure function because getting it wrong is invisible from
  /// inside the app: every value is plausible, nothing throws, and the only
  /// symptom is the queue behaving as though a cancelled job had failed.
  ///
  /// A cancelled job MUST report `cancelled`, and that has to override [pending]
  /// rather than merely fill in for it. The worker sends `complete(false)` on its
  /// way out of a cancellation too, and `_handleStdoutLine` turns that into a
  /// CompletionResult with no `cancelled` flag — so it defaults to false. Since
  /// [pending] is therefore always set, an earlier attempt at this put the flag
  /// in a `??` fallback, where it was permanently unreachable and cancelling
  /// still looked exactly like a failure.
  ///
  /// The consequence is in `_handleQueueItemCompletion`: it stops the queue on
  /// `cancelled`, but on a plain failure it marks the item failed and calls
  /// `_processNextItem()`. So a cancel silently started the next job, left
  /// `_isQueueProcessing` true, and the UI sat on "processing" with a spinner
  /// and no progress.
  // Public so it can be unit-tested directly; not part of the intended API.
  static CompletionResult completionFor({
    required bool cancelRequested,
    required CompletionResult? pending,
    required String? lastError,
    required int exitCode,
  }) {
    // Cancellation is observed two ways, and either is sufficient.
    //
    // `cancelRequested` is what the app asked for. Exit 130 is what the worker
    // actually did (`worker/src/main.rs` returns it once the cancel flag is
    // seen). Taking both means a cancellation initiated anywhere — including a
    // SIGINT the app never issued — is still reported as one, rather than being
    // inferred solely from a flag the app sets for itself.
    if (cancelRequested || exitCode == 130) {
      return const CompletionResult(
        success: false,
        cancelled: true,
        errorMessage: 'Job cancelled by user',
      );
    }
    // The worker reports `complete` on success and failure alike, so `pending`
    // is normally set. If it isn't, the exit still has to be reported.
    return pending ??
        CompletionResult(
          success: false,
          errorMessage: lastError ??
              (exitCode == 0
                  ? 'Worker exited without reporting a result'
                  : 'Worker exited with code $exitCode'),
        );
  }

  /// Emit [result] unless this job has already reported one.
  void _emitCompletion(CompletionResult result) {
    if (_completionEmitted || _completionController.isClosed) {
      return;
    }
    _completionEmitted = true;
    _jobInFlight = false;
    _completionController.add(result);
  }

  void _handleStdoutLine(String line) {
    if (line.trim().isEmpty) return;

    try {
      final json = jsonDecode(line) as Map<String, dynamic>;
      final message = WorkerMessage.fromJson(json);

      if (message.isProgress) {
        final progress = message.toProgressInfo();
        if (progress != null) {
          _progressController.add(progress);
        }
      } else if (message.isLog) {
        _logController.add(LogMessage(
          level: LogLevel.fromString(message.level ?? 'info'),
          message: message.message ?? '',
        ));
      } else if (message.isError) {
        _lastErrorMessage = message.message ?? 'Unknown error';
        _logController.add(LogMessage(
          level: LogLevel.error,
          message: _lastErrorMessage!,
        ));
      } else if (message.isComplete) {
        // Store completion result - will be emitted after process exits
        _pendingCompletion = CompletionResult(
          success: message.success ?? false,
          outputPath: message.outputPath,
          errorMessage: (message.success != true) ? _lastErrorMessage : null,
        );
      }
    } catch (e) {
      // Not JSON, treat as log message
      _logController.add(LogMessage(
        level: LogLevel.debug,
        message: line,
      ));
    }
  }

  void _handleStderrLine(String line) {
    if (line.trim().isEmpty) return;

    _logController.add(LogMessage(
      level: LogLevel.warning,
      message: line,
    ));
  }

  void _cleanup() {
    _stdoutSubscription?.cancel();
    _stdoutSubscription = null;
    _stderrSubscription?.cancel();
    _stderrSubscription = null;
    _process = null;
    _pendingCompletion = null;
    _lastErrorMessage = null;
  }

  /// How long [exitAfterOutput] waits for stdout to close after the worker
  /// has exited. A grandchild that inherited the pipe can hold it open; the
  /// result is then read from what arrived.
  static const stdoutDrainLimit = Duration(seconds: 5);

  /// The worker's exit code, once its stdout has closed too (or
  /// [limit] after the exit, whichever is first).
  ///
  /// `Process.exitCode` does not wait for the stdout listener: it can
  /// complete while the `complete` line is still in the pipe, and on Windows
  /// it did, so a successful encode was reported as "Worker exited without
  /// reporting a result" (task #165; the test harness hit it as "Worker
  /// exited with code 0").
  // Public so it can be unit-tested directly; not part of the intended API.
  static Future<int> exitAfterOutput(Future<int> exitCode, Future<void> stdoutClosed,
      {Duration limit = stdoutDrainLimit}) async {
    final code = await exitCode;
    await stdoutClosed.timeout(limit, onTimeout: () {});
    return code;
  }

  /// Disposes of resources.
  @override
  void dispose() {
    cancel();
    _progressController.close();
    _logController.close();
    _completionController.close();
  }
}

/// A log message from the worker.
class LogMessage {
  final LogLevel level;
  final String message;
  final DateTime timestamp;

  LogMessage({
    required this.level,
    required this.message,
    DateTime? timestamp,
  }) : timestamp = timestamp ?? DateTime.now();
}

/// Result of a completed job.
class CompletionResult {
  final bool success;
  final String? outputPath;
  final String? errorMessage;
  final bool cancelled;

  const CompletionResult({
    required this.success,
    this.outputPath,
    this.errorMessage,
    this.cancelled = false,
  });
}
