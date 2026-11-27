import 'package:camera/camera.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yolo_vision_app/services/yolo_service.dart';

void main() {
  group('DetectionResult coordinates', () {
    test('toAbsolute scales normalized [0,1] coords to full canvas size', () {
      const det = DetectionResult(
        x: 0.5,
        y: 0.5,
        width: 0.4,
        height: 0.2,
        confidence: 0.9,
        classId: 0,
        className: 'bolt',
      );

      final abs = det.toAbsolute(1000, 500);
      expect(abs['left'], closeTo(300.0, 1e-6));
      expect(abs['right'], closeTo(700.0, 1e-6));
      expect(abs['top'], closeTo(200.0, 1e-6));
      expect(abs['bottom'], closeTo(300.0, 1e-6));
    });

    test('bbox clamps to [0, 1]', () {
      const det = DetectionResult(
        x: 0.05,
        y: 0.95,
        width: 0.3,
        height: 0.3,
        confidence: 0.8,
        classId: 1,
        className: 'nut',
      );
      expect(det.bbox.left, 0.0);
      expect(det.bbox.bottom, 1.0);
    });
  });

  group('YoloService postprocessing & NMS', () {
    test('parses YOLOv8 normalized output and applies NMS', () {
      // [4 + 2 classes][3 detections]
      final output = <List<double>>[
        [0.5, 0.51, 0.15], // cx
        [0.5, 0.50, 0.15], // cy
        [0.2, 0.20, 0.10], // w
        [0.2, 0.20, 0.10], // h
        [0.90, 0.70, 0.10], // class 0 score
        [0.10, 0.10, 0.85], // class 1 score
      ];

      final results = YoloService.postprocessOutput(
        output,
        0.5,
        isYolov8Format: true,
        inputSize: 640,
        labels: const ['gear', 'shaft'],
      );

      // Detection 1 overlaps strongly with Detection 0 and should be suppressed.
      expect(results.length, 2);
      expect(results[0].className, 'gear');
      expect(results[0].confidence, closeTo(0.90, 1e-6));
      expect(results[1].className, 'shaft');
      expect(results[1].confidence, closeTo(0.85, 1e-6));
    });

    test('normalizes pixel-space YOLOv8 output using inputSize', () {
      final output = <List<double>>[
        [160.0], // cx = 160 / 320 = 0.5
        [80.0], // cy = 80 / 320 = 0.25
        [64.0], // w  = 64 / 320 = 0.2
        [32.0], // h  = 32 / 320 = 0.1
        [0.92], // class 0
      ];

      final results = YoloService.postprocessOutput(
        output,
        0.5,
        isYolov8Format: true,
        inputSize: 320,
        labels: const ['bracket'],
      );

      expect(results.length, 1);
      expect(results[0].x, closeTo(0.5, 1e-6));
      expect(results[0].y, closeTo(0.25, 1e-6));
      expect(results[0].width, closeTo(0.2, 1e-6));
      expect(results[0].height, closeTo(0.1, 1e-6));
    });

    test('parses YOLOv5 row-major output with objectness multiplication', () {
      final output = <List<double>>[
        [0.4, 0.4, 0.2, 0.2, 0.8, 0.1, 0.9], // 0.8 * 0.9 = 0.72 -> class 1
        [0.7, 0.7, 0.2, 0.2, 0.4, 0.9, 0.1], // obj 0.4 < 0.5 -> filtered
      ];

      final results = YoloService.postprocessOutput(
        output,
        0.5,
        isYolov8Format: false,
        labels: const ['hole', 'boss'],
      );

      expect(results.length, 1);
      expect(results[0].classId, 1);
      expect(results[0].className, 'boss');
      expect(results[0].confidence, closeTo(0.72, 1e-6));
    });

    test('calculateIoU handles disjoint, identical, and zero-area boxes', () {
      const a = DetectionResult(
        x: 0.5,
        y: 0.5,
        width: 0.2,
        height: 0.2,
        confidence: 0.9,
        classId: 0,
        className: 'a',
      );
      const disjoint = DetectionResult(
        x: 0.1,
        y: 0.1,
        width: 0.1,
        height: 0.1,
        confidence: 0.9,
        classId: 0,
        className: 'b',
      );
      const zero = DetectionResult(
        x: 0.5,
        y: 0.5,
        width: 0.0,
        height: 0.0,
        confidence: 0.9,
        classId: 0,
        className: 'z',
      );

      expect(YoloService.calculateIoU(a, a), closeTo(1.0, 1e-6));
      expect(YoloService.calculateIoU(a, disjoint), 0.0);
      expect(YoloService.calculateIoU(zero, zero), 0.0);
    });

    test('computeAndroidRotationDegrees maps back and front sensors accurately', () {
      expect(
        YoloService.computeAndroidRotationDegrees(
          sensorOrientation: 90,
          deviceOrientation: DeviceOrientation.portraitUp,
          lensDirection: CameraLensDirection.back,
        ),
        90,
      );
      expect(
        YoloService.computeAndroidRotationDegrees(
          sensorOrientation: 90,
          deviceOrientation: DeviceOrientation.landscapeLeft,
          lensDirection: CameraLensDirection.back,
        ),
        0,
      );
      expect(
        YoloService.computeAndroidRotationDegrees(
          sensorOrientation: 270,
          deviceOrientation: DeviceOrientation.portraitUp,
          lensDirection: CameraLensDirection.front,
        ),
        270,
      );
      expect(
        YoloService.computeAndroidRotationDegrees(
          sensorOrientation: 270,
          deviceOrientation: DeviceOrientation.landscapeLeft,
          lensDirection: CameraLensDirection.front,
        ),
        0,
      );
    });
  });
}
