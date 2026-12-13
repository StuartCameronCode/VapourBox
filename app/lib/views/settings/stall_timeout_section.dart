import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../services/stall_timeout_service.dart';

/// Settings -> General -> Stalled Jobs (issue #314): whether the worker stops
/// an encode that makes no progress, and after how many minutes.
///
/// The value reaches the worker on each encode job (`VideoJob.stallTimeoutSecs`);
/// `VAPOURBOX_STALL_TIMEOUT_SECS` still overrides it there.
class StallTimeoutSection extends StatefulWidget {
  const StallTimeoutSection({super.key, this.service});

  /// Defaults to [StallTimeoutService.instance]; tests pass their own.
  final StallTimeoutService? service;

  @override
  State<StallTimeoutSection> createState() => _StallTimeoutSectionState();
}

class _StallTimeoutSectionState extends State<StallTimeoutSection> {
  late final StallTimeoutService _service =
      widget.service ?? StallTimeoutService.instance;
  late final TextEditingController _minutes =
      TextEditingController(text: '${_service.minutes}');
  final FocusNode _focus = FocusNode();

  @override
  void initState() {
    super.initState();
    // Commit when the field loses focus, not only on Enter.
    _focus.addListener(() {
      if (!_focus.hasFocus) _commitMinutes();
    });
  }

  @override
  void dispose() {
    // Closing Settings while the field still has focus disposes it before
    // the focus change is delivered, so save a typed value here too.
    final typed = int.tryParse(_minutes.text.trim());
    if (_service.enabled && typed != null) {
      final clamped = StallTimeoutService.clampMinutes(typed);
      if (clamped != _service.minutes) _service.setMinutes(clamped);
    }
    _minutes.dispose();
    _focus.dispose();
    super.dispose();
  }

  Future<void> _setEnabled(bool value) async {
    await _service.setEnabled(value);
    if (mounted) setState(() {});
  }

  Future<void> _commitMinutes() async {
    final typed = int.tryParse(_minutes.text.trim());
    if (typed == null) {
      // Not a number: put the current value back rather than guess.
      _minutes.text = '${_service.minutes}';
      return;
    }
    final clamped = StallTimeoutService.clampMinutes(typed);
    // Leaving the field unchanged saves nothing: an untouched setting keeps
    // sending null, the worker's default.
    if (clamped != _service.minutes) {
      await _service.setMinutes(clamped);
    }
    if (!mounted) return;
    if (_minutes.text != '$clamped') _minutes.text = '$clamped';
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final enabled = _service.enabled;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SwitchListTile(
          key: const ValueKey('stallTimeoutSwitch'),
          contentPadding: EdgeInsets.zero,
          title: const Text('Stop a job that makes no progress'),
          value: enabled,
          onChanged: _setEnabled,
        ),
        Row(
          children: [
            Text('After', style: theme.textTheme.bodyMedium),
            const SizedBox(width: 8),
            SizedBox(
              width: 80,
              child: TextField(
                key: const ValueKey('stallTimeoutMinutes'),
                controller: _minutes,
                focusNode: _focus,
                enabled: enabled,
                keyboardType: TextInputType.number,
                inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                textAlign: TextAlign.end,
                decoration: const InputDecoration(
                  isDense: true,
                  border: OutlineInputBorder(),
                ),
                onSubmitted: (_) => _commitMinutes(),
              ),
            ),
            const SizedBox(width: 8),
            Text('minutes without a new frame',
                style: theme.textTheme.bodyMedium),
          ],
        ),
        const SizedBox(height: 8),
        Text(
          'A job whose decoder, VapourSynth or encoder stops moving is ended '
          'with an error instead of hanging. Raise the limit if long jobs on '
          'a slow network drive, or with very slow filters, are stopped while '
          'still working. Turned off, a stuck job waits until you cancel it. '
          'Takes effect for the next job.',
          style: theme.textTheme.bodySmall?.copyWith(
            color: theme.colorScheme.onSurface.withValues(alpha: 0.6),
          ),
        ),
      ],
    );
  }
}
