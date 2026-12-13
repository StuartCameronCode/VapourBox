import 'package:flutter/material.dart';

/// The pieces of the Original | Processed split shared by the still preview
/// (`BeforeAfterComparisonWidget`) and the timed preview's player window
/// (task #169), so the two look and behave alike.

/// The divider's line (3 px), drawn over video.
class ComparisonDividerLine extends StatelessWidget {
  const ComparisonDividerLine({super.key});

  static const double width = 3;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: width,
      decoration: BoxDecoration(
        color: Colors.white,
        boxShadow: [
          BoxShadow(color: Colors.black.withValues(alpha: 0.5), blurRadius: 4),
        ],
      ),
    );
  }
}

/// The divider's round drag handle.
class ComparisonDividerHandle extends StatelessWidget {
  const ComparisonDividerHandle({super.key});

  static const double size = 40;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: Colors.white,
        shape: BoxShape.circle,
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.3),
            blurRadius: 4,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: const Icon(Icons.drag_handle, color: Colors.black54, size: 20),
    );
  }
}

/// Clips to the part left of the divider ([dividerPosition], 0-1).
class ComparisonSplitClipper extends CustomClipper<Rect> {
  final double dividerPosition;

  ComparisonSplitClipper({required this.dividerPosition});

  @override
  Rect getClip(Size size) =>
      Rect.fromLTWH(0, 0, size.width * dividerPosition, size.height);

  @override
  bool shouldReclip(ComparisonSplitClipper oldClipper) =>
      oldClipper.dividerPosition != dividerPosition;
}

/// The "Original" / "Processed" corner label.
class ComparisonLabel extends StatelessWidget {
  const ComparisonLabel(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.6),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Text(
        text,
        style: const TextStyle(
          color: Colors.white,
          fontSize: 12,
          fontWeight: FontWeight.w500,
        ),
      ),
    );
  }
}
