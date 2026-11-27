import 'package:flutter/material.dart';

import '../services/yolo_service.dart';

/// Widget that renders normalized `[0, 1]` YOLO detection bounding boxes
/// accurately scaled over the camera preview.
class DetectionOverlay extends StatelessWidget {
  final List<DetectionResult> detections;
  final Size previewSize;
  final bool showLabels;
  final bool showConfidence;

  const DetectionOverlay({
    super.key,
    required this.detections,
    required this.previewSize,
    this.showLabels = true,
    this.showConfidence = true,
  });

  @override
  Widget build(BuildContext context) {
    return CustomPaint(
      painter: DetectionPainter(
        detections: detections,
        previewSize: previewSize,
        showLabels: showLabels,
        showConfidence: showConfidence,
      ),
      size: previewSize,
    );
  }
}

/// Custom painter for drawing normalized detection boxes on any canvas size.
class DetectionPainter extends CustomPainter {
  final List<DetectionResult> detections;
  final Size previewSize;
  final bool showLabels;
  final bool showConfidence;

  DetectionPainter({
    required this.detections,
    required this.previewSize,
    required this.showLabels,
    required this.showConfidence,
  });

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 0 || size.height <= 0) return;
    for (final detection in detections) {
      _drawDetection(canvas, size, detection);
    }
  }

  void _drawDetection(Canvas canvas, Size size, DetectionResult detection) {
    final coords = detection.toAbsolute(
      size.width.round(),
      size.height.round(),
    );

    final left = coords['left']!;
    final top = coords['top']!;
    final right = coords['right']!;
    final bottom = coords['bottom']!;
    final color = detection.color;

    final boxPaint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.5;

    final rect = Rect.fromLTRB(left, top, right, bottom);
    canvas.drawRect(rect, boxPaint);

    if (showLabels || showConfidence) {
      final label = _buildLabel(detection);
      final textPainter = TextPainter(
        text: TextSpan(
          text: label,
          style: const TextStyle(
            color: Colors.white,
            fontSize: 13,
            fontWeight: FontWeight.bold,
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();

      const padding = 4.0;
      final labelW = textPainter.width + padding * 2;
      final labelH = textPainter.height + padding * 2;

      // Place label above box unless that overflows the top edge.
      final labelTop = (top - labelH >= 0) ? top - labelH : top;
      final labelLeft =
          left.clamp(0.0, (size.width - labelW).clamp(0.0, size.width));

      final labelRect = Rect.fromLTWH(labelLeft, labelTop, labelW, labelH);
      canvas.drawRect(
        labelRect,
        Paint()
          ..color = color
          ..style = PaintingStyle.fill,
      );

      textPainter.paint(
        canvas,
        Offset(labelLeft + padding, labelTop + padding),
      );
    }

    _drawCornerMarkers(canvas, rect, color);
  }

  void _drawCornerMarkers(Canvas canvas, Rect rect, Color color) {
    final markerLength =
        (rect.shortestSide * 0.25).clamp(6.0, 16.0);
    final markerPaint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3.5
      ..strokeCap = StrokeCap.round;

    // Top-left
    canvas.drawLine(
      Offset(rect.left, rect.top),
      Offset(rect.left + markerLength, rect.top),
      markerPaint,
    );
    canvas.drawLine(
      Offset(rect.left, rect.top),
      Offset(rect.left, rect.top + markerLength),
      markerPaint,
    );

    // Top-right
    canvas.drawLine(
      Offset(rect.right, rect.top),
      Offset(rect.right - markerLength, rect.top),
      markerPaint,
    );
    canvas.drawLine(
      Offset(rect.right, rect.top),
      Offset(rect.right, rect.top + markerLength),
      markerPaint,
    );

    // Bottom-left
    canvas.drawLine(
      Offset(rect.left, rect.bottom),
      Offset(rect.left + markerLength, rect.bottom),
      markerPaint,
    );
    canvas.drawLine(
      Offset(rect.left, rect.bottom),
      Offset(rect.left, rect.bottom - markerLength),
      markerPaint,
    );

    // Bottom-right
    canvas.drawLine(
      Offset(rect.right, rect.bottom),
      Offset(rect.right - markerLength, rect.bottom),
      markerPaint,
    );
    canvas.drawLine(
      Offset(rect.right, rect.bottom),
      Offset(rect.right, rect.bottom - markerLength),
      markerPaint,
    );
  }

  String _buildLabel(DetectionResult detection) {
    final parts = <String>[];
    if (showLabels) parts.add(detection.className);
    if (showConfidence) {
      parts.add('${(detection.confidence * 100).toStringAsFixed(0)}%');
    }
    return parts.join(' ');
  }

  @override
  bool shouldRepaint(DetectionPainter oldDelegate) {
    return detections != oldDelegate.detections ||
        previewSize != oldDelegate.previewSize ||
        showLabels != oldDelegate.showLabels ||
        showConfidence != oldDelegate.showConfidence;
  }
}

/// Detection statistics badge widget.
class DetectionStats extends StatelessWidget {
  final List<DetectionResult> detections;
  final double fps;
  final String? error;

  const DetectionStats({
    super.key,
    required this.detections,
    required this.fps,
    this.error,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.7),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.speed, color: _getFpsColor(), size: 16),
              const SizedBox(width: 6),
              Text(
                'FPS: ${fps.toStringAsFixed(1)}',
                style: TextStyle(
                  color: _getFpsColor(),
                  fontSize: 14,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.analytics_outlined, color: Colors.white, size: 16),
              const SizedBox(width: 6),
              Text(
                'Detections: ${detections.length}',
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 14,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ],
          ),
          if (error != null) ...[
            const SizedBox(height: 6),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(Icons.error_outline, color: Colors.red, size: 16),
                const SizedBox(width: 6),
                Flexible(
                  child: Text(
                    error!,
                    style: const TextStyle(color: Colors.red, fontSize: 12),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  Color _getFpsColor() {
    if (fps >= 20) return Colors.green;
    if (fps >= 10) return Colors.orange;
    return Colors.red;
  }
}
