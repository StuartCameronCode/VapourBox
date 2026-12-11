import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../widgets/comparison_divider.dart';
import '../../widgets/comparison_view_mode.dart';

/// The timed preview's picture (task #169). The clip's frame holds the
/// original on its left half and the processed picture on its right, so one
/// decoder keeps them in step; this draws [video] (that whole frame) once or
/// twice, each copy clipped to the half it shows:
///
/// - Original / Processed: that half, fitted to the box;
/// - Split: both halves over each other, the original left of the divider.
class VideoComparisonView extends StatefulWidget {
  const VideoComparisonView({
    super.key,
    required this.video,
    required this.frameAspect,
    required this.viewMode,
  });

  /// Builds the whole two-picture frame, filling the box it is given. Called
  /// once per copy shown.
  final Widget Function(Key key) video;

  /// The whole frame's display aspect, or null while unknown (16:9 halves
  /// are assumed).
  final double? frameAspect;

  final ComparisonViewMode viewMode;

  @override
  State<VideoComparisonView> createState() => _VideoComparisonViewState();
}

class _VideoComparisonViewState extends State<VideoComparisonView> {
  double _divider = 0.5;

  @override
  Widget build(BuildContext context) {
    final half = (widget.frameAspect ?? 32 / 9) / 2;
    return LayoutBuilder(builder: (context, constraints) {
      final boxW = constraints.maxWidth;
      final boxH = constraints.maxHeight;
      var w = boxW;
      var h = w / half;
      if (h > boxH) {
        h = boxH;
        w = h * half;
      }
      final left = (boxW - w) / 2;
      final top = (boxH - h) / 2;
      final split = widget.viewMode == ComparisonViewMode.split;

      Widget halfOf({required bool right, required Key key}) => SizedBox(
            width: w,
            height: h,
            child: ClipRect(
              child: OverflowBox(
                alignment: right ? Alignment.centerRight : Alignment.centerLeft,
                minWidth: 2 * w,
                maxWidth: 2 * w,
                minHeight: h,
                maxHeight: h,
                child: widget.video(key),
              ),
            ),
          );

      return Stack(
        children: [
          const Positioned.fill(child: ColoredBox(color: Colors.black)),
          if (widget.viewMode != ComparisonViewMode.original)
            Positioned(
              left: left,
              top: top,
              child: halfOf(right: true, key: const ValueKey('processed-half')),
            ),
          if (widget.viewMode != ComparisonViewMode.processed)
            Positioned(
              left: left,
              top: top,
              child: ClipRect(
                clipper: ComparisonSplitClipper(dividerPosition: split ? _divider : 1),
                child: halfOf(right: false, key: const ValueKey('original-half')),
              ),
            ),
          if (widget.viewMode != ComparisonViewMode.processed)
            const Positioned(left: 12, top: 12, child: ComparisonLabel('Original')),
          if (widget.viewMode != ComparisonViewMode.original)
            const Positioned(right: 12, top: 12, child: ComparisonLabel('Processed')),
          if (split) ...[
            Positioned(
              key: const Key('timed-preview-divider'),
              left: (left + w * _divider - ComparisonDividerLine.width / 2)
                  .clamp(left, math.max(left, left + w - ComparisonDividerLine.width)),
              top: top,
              height: h,
              child: const ComparisonDividerLine(),
            ),
            Positioned(
              left: (left + w * _divider - ComparisonDividerHandle.size / 2)
                  .clamp(left, math.max(left, left + w - ComparisonDividerHandle.size)),
              top: top + (h - ComparisonDividerHandle.size) / 2,
              child: const ComparisonDividerHandle(),
            ),
            Positioned(
              left: left,
              top: top,
              width: w,
              height: h,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onHorizontalDragUpdate: (d) => setState(
                    () => _divider = (_divider + d.delta.dx / w).clamp(0.0, 1.0)),
                onTapDown: (d) => setState(
                    () => _divider = (d.localPosition.dx / w).clamp(0.0, 1.0)),
                onDoubleTap: () => setState(() => _divider = 0.5),
              ),
            ),
          ],
        ],
      );
    });
  }
}
