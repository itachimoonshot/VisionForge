import 'dart:io';
import 'dart:typed_data';

import 'package:camera/camera.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image/image.dart' as img;
import 'package:tflite_flutter/tflite_flutter.dart';

/// Normalized bounding box coordinates in `[0, 1]`.
class BBox {
  final double left;
  final double top;
  final double right;
  final double bottom;

  const BBox({
    required this.left,
    required this.top,
    required this.right,
    required this.bottom,
  });
}

/// Detection result containing normalized bounding box (`[0, 1]`) and class info.
class DetectionResult {
  final double x; // Center X (0-1)
  final double y; // Center Y (0-1)
  final double width; // Width (0-1)
  final double height; // Height (0-1)
  final double confidence;
  final int classId;
  final String className;

  String get label => className;
  Color get color => _getClassColor(classId);

  const DetectionResult({
    required this.x,
    required this.y,
    required this.width,
    required this.height,
    required this.confidence,
    required this.classId,
    required this.className,
  });

  /// Convert normalized center-xywh box to absolute pixel coordinates.
  Map<String, double> toAbsolute(int imageWidth, int imageHeight) {
    final left = ((x - width / 2) * imageWidth).clamp(0.0, imageWidth.toDouble());
    final top = ((y - height / 2) * imageHeight).clamp(0.0, imageHeight.toDouble());
    final right = ((x + width / 2) * imageWidth).clamp(0.0, imageWidth.toDouble());
    final bottom =
        ((y + height / 2) * imageHeight).clamp(0.0, imageHeight.toDouble());
    return {
      'left': left,
      'top': top,
      'right': right,
      'bottom': bottom,
    };
  }

  /// Normalized bounding box (`[0, 1]`).
  BBox get bbox => BBox(
        left: (x - width / 2).clamp(0.0, 1.0),
        top: (y - height / 2).clamp(0.0, 1.0),
        right: (x + width / 2).clamp(0.0, 1.0),
        bottom: (y + height / 2).clamp(0.0, 1.0),
      );

  static Color _getClassColor(int classId) {
    const colors = [
      Color(0xFFFF3838), Color(0xFFFF9D97), Color(0xFFFF701F), Color(0xFFFFB21D),
      Color(0xFFCFF231), Color(0xFF48F90A), Color(0xFF92CC17), Color(0xFF3DDB86),
      Color(0xFF1A9334), Color(0xFF00D4BB), Color(0xFF2C99A8), Color(0xFF00C2FF),
      Color(0xFF344593), Color(0xFF6473FF), Color(0xFF0018EC), Color(0xFF8438FF),
      Color(0xFF520085), Color(0xFFCB38FF), Color(0xFFFF95C8), Color(0xFFFF37C7),
    ];
    return colors[classId.abs() % colors.length];
  }

  @override
  String toString() {
    return 'DetectionResult(class: $className, conf: ${(confidence * 100).toStringAsFixed(1)}%)';
  }
}

/// YOLO inference service using TensorFlow Lite.
class YoloService {
  Interpreter? _interpreter;
  List<String> _labels = [];
  bool _isInitialized = false;

  // True when output shape is [1, 4+N, 8400] (YOLOv8/v11 column-major).
  // False when output shape is [1, 8400, 5+N] (YOLOv5 row-major).
  bool _isYolov8Format = false;

  /// Model input size read from the TFLite tensor at load time (fallback 640).
  int inputSize = 640;
  static const double confidenceThreshold = 0.5;
  static const double iouThreshold = 0.45;

  bool get isInitialized => _isInitialized;
  List<String> get labels => _labels;

  /// Initialize the YOLO model from a filesystem path.
  Future<void> initialize({
    required String modelPath,
    List<String>? labels,
  }) async {
    try {
      // Close any previously loaded interpreter to avoid leaking native memory.
      _interpreter?.close();
      _interpreter = null;
      _isInitialized = false;

      final options = InterpreterOptions()
        ..threads = Platform.numberOfProcessors.clamp(2, 4);
      _interpreter = Interpreter.fromFile(File(modelPath), options: options);

      final inputShape = _interpreter!.getInputTensor(0).shape;
      if (inputShape.length == 4 && inputShape[1] > 0) {
        inputSize = inputShape[1];
      }

      final outputShape = _interpreter!.getOutputTensor(0).shape;
      _isYolov8Format =
          outputShape.length == 3 && outputShape[1] < outputShape[2];

      if (labels != null) {
        _labels = labels;
      } else {
        _labels = await _loadLabelsFromFile(modelPath);
      }

      _isInitialized = true;
      debugPrint(
        'YOLO loaded (${_isYolov8Format ? "YOLOv8" : "YOLOv5"}, '
        'input=$inputShape, output=$outputShape, labels=${_labels.length})',
      );
    } catch (e) {
      debugPrint('Failed to initialize YOLO model: $e');
      rethrow;
    }
  }

  /// Try to load labels from a `.txt` file next to the model file.
  Future<List<String>> _loadLabelsFromFile(String modelPath) async {
    final base = modelPath.replaceAll(RegExp(r'\.[^.]+$'), '');
    for (final candidate in [
      '$base.txt',
      '${File(modelPath).parent.path}/labels.txt',
    ]) {
      final f = File(candidate);
      if (await f.exists()) {
        final lines = await f.readAsLines();
        final loaded =
            lines.map((l) => l.trim()).where((l) => l.isNotEmpty).toList();
        if (loaded.isNotEmpty) {
          return loaded;
        }
      }
    }
    return [];
  }

  /// Alias for [initialize].
  Future<void> loadModel(String modelPath, {List<String>? labels}) {
    return initialize(modelPath: modelPath, labels: labels);
  }

  /// Compute clockwise rotation degrees needed on Android so raw sensor frames
  /// match the upright [CameraPreview] orientation.
  ///
  /// On iOS, `camera_avfoundation` already orients BGRA frames via
  /// `AVCaptureConnection.videoOrientation`, so callers should pass `0`.
  static int computeAndroidRotationDegrees({
    required int sensorOrientation,
    required DeviceOrientation deviceOrientation,
    required CameraLensDirection lensDirection,
  }) {
    final deviceDegrees = switch (deviceOrientation) {
      DeviceOrientation.portraitUp => 0,
      DeviceOrientation.landscapeLeft => 90,
      DeviceOrientation.portraitDown => 180,
      DeviceOrientation.landscapeRight => 270,
    };
    if (lensDirection == CameraLensDirection.front) {
      return (sensorOrientation + deviceDegrees) % 360;
    }
    return (sensorOrientation - deviceDegrees + 360) % 360;
  }

  /// Alias for [detectFromCamera].
  Future<List<DetectionResult>> detectObjects(
    CameraImage cameraImage, {
    double? confidenceThreshold,
    int rotationDegrees = 0,
  }) {
    return detectFromCamera(
      cameraImage,
      confidenceThreshold: confidenceThreshold,
      rotationDegrees: rotationDegrees,
    );
  }

  /// Run inference on a camera frame.
  Future<List<DetectionResult>> detectFromCamera(
    CameraImage cameraImage, {
    double? confidenceThreshold,
    int rotationDegrees = 0,
  }) async {
    if (!_isInitialized || _interpreter == null) {
      throw Exception('YOLO model not initialized');
    }

    try {
      var image = _convertCameraImage(cameraImage);
      if (image == null) return [];

      final normalizedRotation = ((rotationDegrees % 360) + 360) % 360;
      if (normalizedRotation != 0) {
        image = img.copyRotate(image, angle: normalizedRotation);
      }

      final resized = img.copyResize(
        image,
        width: inputSize,
        height: inputSize,
        interpolation: img.Interpolation.linear,
      );

      final input = _preprocessImage(resized);
      final output = await _runInference(input);
      return postprocessOutput(
        output,
        confidenceThreshold ?? YoloService.confidenceThreshold,
        isYolov8Format: _isYolov8Format,
        inputSize: inputSize,
        labels: _labels,
      );
    } catch (e) {
      debugPrint('Detection error: $e');
      return [];
    }
  }

  /// Run inference on an image file on disk.
  Future<List<DetectionResult>> detectFromFile(
    String imagePath, {
    double? confidenceThreshold,
  }) async {
    if (!_isInitialized || _interpreter == null) {
      throw Exception('YOLO model not initialized');
    }

    final bytes = await File(imagePath).readAsBytes();
    final image = img.decodeImage(bytes);
    if (image == null) throw Exception('Failed to decode image: $imagePath');

    final resized = img.copyResize(
      image,
      width: inputSize,
      height: inputSize,
      interpolation: img.Interpolation.linear,
    );

    final input = _preprocessImage(resized);
    final output = await _runInference(input);
    return postprocessOutput(
      output,
      confidenceThreshold ?? YoloService.confidenceThreshold,
      isYolov8Format: _isYolov8Format,
      inputSize: inputSize,
      labels: _labels,
    );
  }

  img.Image? _convertCameraImage(CameraImage cameraImage) {
    try {
      if (cameraImage.format.group == ImageFormatGroup.yuv420) {
        return _convertYUV420ToImage(cameraImage);
      } else if (cameraImage.format.group == ImageFormatGroup.bgra8888) {
        return _convertBGRA8888ToImage(cameraImage);
      }
      return null;
    } catch (e) {
      debugPrint('Error converting camera image: $e');
      return null;
    }
  }

  /// Convert YUV420 to RGB while respecting `planes[0].bytesPerRow` stride
  /// padding on Android devices (and handling 2-plane NV12/NV21 buffers safely).
  img.Image _convertYUV420ToImage(CameraImage cameraImage) {
    final int width = cameraImage.width;
    final int height = cameraImage.height;
    final img.Image image = img.Image(width: width, height: height);

    if (cameraImage.planes.length < 2) {
      return image;
    }

    final yPlane = cameraImage.planes[0];
    final uPlane = cameraImage.planes[1];
    final bool hasThirdPlane = cameraImage.planes.length >= 3;
    final vPlane = hasThirdPlane ? cameraImage.planes[2] : uPlane;

    final int yRowStride = yPlane.bytesPerRow;
    final int yPixelStride = yPlane.bytesPerPixel ?? 1;
    final int uvRowStride = uPlane.bytesPerRow;
    final int uvPixelStride = uPlane.bytesPerPixel ?? (hasThirdPlane ? 1 : 2);
    final int yLen = yPlane.bytes.length;
    final int uLen = uPlane.bytes.length;
    final int vLen = vPlane.bytes.length;

    for (int y = 0; y < height; y++) {
      final int yRowOffset = y * yRowStride;
      final int uvRowOffset = (y >> 1) * uvRowStride;
      for (int x = 0; x < width; x++) {
        final int yIndex = yRowOffset + x * yPixelStride;
        final int uvIndex = uvRowOffset + (x >> 1) * uvPixelStride;
        final int vIndex = hasThirdPlane ? uvIndex : uvIndex + 1;

        if (yIndex >= yLen || uvIndex >= uLen || vIndex >= vLen) {
          continue;
        }

        final yp = yPlane.bytes[yIndex];
        final up = uPlane.bytes[uvIndex];
        final vp = vPlane.bytes[vIndex];

        final int r = (yp + vp * 1436 / 1024 - 179).round().clamp(0, 255);
        final int g = (yp - up * 46549 / 131072 + 44 - vp * 93604 / 131072 + 91)
            .round()
            .clamp(0, 255);
        final int b = (yp + up * 1814 / 1024 - 227).round().clamp(0, 255);

        image.setPixelRgb(x, y, r, g, b);
      }
    }

    return image;
  }

  img.Image _convertBGRA8888ToImage(CameraImage cameraImage) {
    final plane = cameraImage.planes[0];
    return img.Image.fromBytes(
      width: cameraImage.width,
      height: cameraImage.height,
      bytes: plane.bytes.buffer,
      bytesOffset: plane.bytes.offsetInBytes,
      numChannels: 4,
      rowStride: plane.bytesPerRow,
      order: img.ChannelOrder.bgra,
    );
  }

  Float32List _preprocessImage(img.Image image) {
    final input = Float32List(1 * inputSize * inputSize * 3);
    int pixelIndex = 0;

    for (int y = 0; y < inputSize; y++) {
      for (int x = 0; x < inputSize; x++) {
        final pixel = image.getPixel(x, y);
        input[pixelIndex++] = pixel.r / 255.0;
        input[pixelIndex++] = pixel.g / 255.0;
        input[pixelIndex++] = pixel.b / 255.0;
      }
    }

    return input;
  }

  Future<List<List<double>>> _runInference(Float32List input) async {
    final inputTensor = input.reshape([1, inputSize, inputSize, 3]);

    final outputShape = _interpreter!.getOutputTensor(0).shape;
    final dim1 = outputShape[1];
    final dim2 = outputShape[2];

    final output = List.generate(
      1,
      (_) => List.generate(dim1, (_) => List<double>.filled(dim2, 0.0)),
    );

    _interpreter!.run(inputTensor, output);

    return output[0];
  }

  /// Postprocess raw YOLO output tensor into normalized `[0, 1]` detections.
  ///
  /// Handles both:
  /// - YOLOv8/v11: `output[4+classes][detections]` (column-major, no objectness)
  /// - YOLOv5:     `output[detections][5+classes]` (row-major, col 4 = objectness)
  /// Also normalizes pixel-space coordinates (`> 1.5`) by dividing by [inputSize].
  static List<DetectionResult> postprocessOutput(
    List<List<double>> output,
    double threshold, {
    required bool isYolov8Format,
    int inputSize = 640,
    List<String> labels = const [],
    double iouThreshold = YoloService.iouThreshold,
  }) {
    if (output.isEmpty || output[0].isEmpty) return [];

    final List<DetectionResult> detections = [];

    if (isYolov8Format) {
      final int numFeatures = output.length;
      final int numDetections = output[0].length;
      final int numClasses = numFeatures - 4;
      if (numClasses <= 0) return [];

      for (int d = 0; d < numDetections; d++) {
        int bestClass = 0;
        double bestScore = output[4][d];
        for (int c = 1; c < numClasses; c++) {
          final s = output[4 + c][d];
          if (s > bestScore) {
            bestScore = s;
            bestClass = c;
          }
        }

        if (bestScore < threshold) continue;

        final norm = _normalizeBox(
          output[0][d],
          output[1][d],
          output[2][d],
          output[3][d],
          inputSize,
        );

        detections.add(
          DetectionResult(
            x: norm.$1,
            y: norm.$2,
            width: norm.$3,
            height: norm.$4,
            confidence: bestScore,
            classId: bestClass,
            className:
                bestClass < labels.length ? labels[bestClass] : 'class_$bestClass',
          ),
        );
      }
    } else {
      for (final det in output) {
        if (det.length < 6) continue;
        final objectness = det[4];
        if (objectness < threshold) continue;

        int bestClass = 0;
        double bestProb = det[5];
        for (int i = 6; i < det.length; i++) {
          if (det[i] > bestProb) {
            bestProb = det[i];
            bestClass = i - 5;
          }
        }

        final finalConf = objectness * bestProb;
        if (finalConf < threshold) continue;

        final norm = _normalizeBox(det[0], det[1], det[2], det[3], inputSize);

        detections.add(
          DetectionResult(
            x: norm.$1,
            y: norm.$2,
            width: norm.$3,
            height: norm.$4,
            confidence: finalConf,
            classId: bestClass,
            className:
                bestClass < labels.length ? labels[bestClass] : 'class_$bestClass',
          ),
        );
      }
    }

    return nonMaximumSuppression(detections, iouThreshold: iouThreshold);
  }

  /// Normalize pixel-space `[0, inputSize]` boxes into `[0, 1]` if needed.
  static (double, double, double, double) _normalizeBox(
    double x,
    double y,
    double w,
    double h,
    int inputSize,
  ) {
    final isPixelSpace = x > 1.5 || y > 1.5 || w > 1.5 || h > 1.5;
    if (isPixelSpace && inputSize > 0) {
      return (
        (x / inputSize).clamp(0.0, 1.0),
        (y / inputSize).clamp(0.0, 1.0),
        (w / inputSize).clamp(0.0, 1.0),
        (h / inputSize).clamp(0.0, 1.0),
      );
    }
    return (
      x.clamp(0.0, 1.0),
      y.clamp(0.0, 1.0),
      w.clamp(0.0, 1.0),
      h.clamp(0.0, 1.0),
    );
  }

  /// Apply Non-Maximum Suppression to remove overlapping boxes.
  static List<DetectionResult> nonMaximumSuppression(
    List<DetectionResult> detections, {
    double iouThreshold = YoloService.iouThreshold,
  }) {
    final remaining = List<DetectionResult>.from(detections)
      ..sort((a, b) => b.confidence.compareTo(a.confidence));

    final List<DetectionResult> result = [];

    while (remaining.isNotEmpty) {
      final current = remaining.removeAt(0);
      result.add(current);

      remaining.removeWhere((detection) {
        final iou = calculateIoU(current, detection);
        return iou > iouThreshold;
      });
    }

    return result;
  }

  /// Calculate Intersection over Union (IoU) between two detections.
  static double calculateIoU(DetectionResult a, DetectionResult b) {
    final aLeft = a.x - a.width / 2;
    final aTop = a.y - a.height / 2;
    final aRight = a.x + a.width / 2;
    final aBottom = a.y + a.height / 2;

    final bLeft = b.x - b.width / 2;
    final bTop = b.y - b.height / 2;
    final bRight = b.x + b.width / 2;
    final bBottom = b.y + b.height / 2;

    final interLeft = aLeft > bLeft ? aLeft : bLeft;
    final interTop = aTop > bTop ? aTop : bTop;
    final interRight = aRight < bRight ? aRight : bRight;
    final interBottom = aBottom < bBottom ? aBottom : bBottom;

    if (interRight <= interLeft || interBottom <= interTop) return 0.0;

    final interArea = (interRight - interLeft) * (interBottom - interTop);
    final aArea = a.width * a.height;
    final bArea = b.width * b.height;
    final unionArea = aArea + bArea - interArea;
    if (unionArea <= 0) return 0.0;

    return interArea / unionArea;
  }

  void dispose() {
    _interpreter?.close();
    _interpreter = null;
    _isInitialized = false;
  }
}
