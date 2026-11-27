import 'dart:async';
import 'dart:io';

import 'package:camera/camera.dart';
import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../services/yolo_service.dart';
import '../widgets/detection_overlay.dart';

class DetectionScreen extends StatefulWidget {
  final VoidCallback? onOpenModelsTab;

  const DetectionScreen({super.key, this.onOpenModelsTab});

  @override
  State<DetectionScreen> createState() => DetectionScreenState();
}

class DetectionScreenState extends State<DetectionScreen>
    with WidgetsBindingObserver {
  CameraController? _cameraController;
  List<CameraDescription>? _cameras;
  bool _isInitialized = false;
  bool _isDetecting = false;
  bool _isTabVisible = false;
  bool _permissionPermanentlyDenied = false;
  String? _error;

  // Detection state (synced with SettingsScreen SharedPreferences keys)
  List<DetectionResult> _detections = [];
  double _confidenceThreshold = 0.5;
  bool _highQualityCamera = true;
  int _fps = 0;
  DateTime? _lastFrameTime;

  @visibleForTesting
  double get confidenceThreshold => _confidenceThreshold;

  @visibleForTesting
  bool get highQualityCamera => _highQualityCamera;

  @visibleForTesting
  String? get activeModelPath => _activeModelPath;

  @visibleForTesting
  String? get activeModelName => _activeModelName;

  // YOLO service
  YoloService? _yoloService;
  String? _activeModelPath;
  String? _activeModelName;
  bool _streaming = false;
  int _initGeneration = 0;
  YoloService? _pendingDisposeYolo;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused) {
      // Stop streaming while backgrounded without clearing _isTabVisible so
      // returning to the foreground resumes detection when on the Detect tab.
      _stopStreamOnly();
    } else if (state == AppLifecycleState.resumed && _isTabVisible) {
      resumeDetection();
    }
  }

  /// Resolve the active model's file path from the CURRENT app container.
  Future<String?> _resolveActiveModelPath() async {
    final prefs = await SharedPreferences.getInstance();
    final id = prefs.getString('active_model_id');
    _activeModelName = prefs.getString('active_model_name');
    if (id != null && id.isNotEmpty) {
      final dir = await getApplicationDocumentsDirectory();
      return '${dir.path}/models/$id/model.tflite';
    }
    return prefs.getString('active_model_path');
  }

  Future<void> _loadDetectionPreferences() async {
    final prefs = await SharedPreferences.getInstance();
    final conf = prefs.getDouble('confidenceThreshold') ?? 0.5;
    final hq = prefs.getBool('highQualityCamera') ?? true;
    _confidenceThreshold = conf.clamp(0.1, 0.95);
    _highQualityCamera = hq;
  }

  Future<void> reloadActiveModel() async {
    final gen = ++_initGeneration;
    await _loadDetectionPreferences();
    final path = await _resolveActiveModelPath();
    if (gen != _initGeneration || !mounted) return;

    final targetPreset =
        _highQualityCamera ? ResolutionPreset.high : ResolutionPreset.medium;

    final presetChanged = _cameraController != null &&
        _cameraController!.resolutionPreset != targetPreset;

    if (_isInitialized && path == _activeModelPath && !presetChanged) {
      setState(() {});
      _startStream();
      return;
    }

    await _teardownCameraAndModel();
    if (gen != _initGeneration || !mounted) return;

    setState(() {
      _isInitialized = false;
      _error = null;
      _permissionPermanentlyDenied = false;
    });
    await _initializeCamera(resolvedPath: path, generation: gen);
  }

  Future<void> _stopStreamOnly() async {
    if (!_streaming || _cameraController == null) return;
    try {
      await _cameraController!.stopImageStream();
    } catch (_) {}
    _streaming = false;
  }

  Future<void> _teardownCameraAndModel() async {
    await _stopStreamOnly();
    final controller = _cameraController;
    _cameraController = null;
    await controller?.dispose();

    final yolo = _yoloService;
    _yoloService = null;
    if (yolo != null) {
      if (_isDetecting) {
        // Defer closing the native TFLite interpreter until the active frame finishes.
        _pendingDisposeYolo = yolo;
      } else {
        yolo.dispose();
      }
    }
  }

  Future<void> _initializeCamera({
    String? resolvedPath,
    int? generation,
  }) async {
    final gen = generation ?? _initGeneration;
    try {
      // Request runtime camera permission via permission_handler.
      final permissionStatus = await Permission.camera.request();
      if (gen != _initGeneration || !mounted) return;
      if (!permissionStatus.isGranted) {
        setState(() {
          _permissionPermanentlyDenied = permissionStatus.isPermanentlyDenied;
          _error = permissionStatus.isPermanentlyDenied
              ? 'Camera permission is permanently denied. Enable it in system settings to run live detection.'
              : 'Camera permission is required for live object detection.';
        });
        return;
      }

      _cameras = await availableCameras();
      if (gen != _initGeneration || !mounted) return;
      if (_cameras == null || _cameras!.isEmpty) {
        setState(() {
          _error = 'No cameras found on this device.';
        });
        return;
      }

      _activeModelPath = resolvedPath ?? await _resolveActiveModelPath();
      if (gen != _initGeneration || !mounted) return;
      final exists =
          _activeModelPath != null && File(_activeModelPath!).existsSync();
      if (!exists) {
        setState(() {
          _error = 'No active model available.\n'
              'Open the Models tab, download a model, and tap "Set Active".';
        });
        return;
      }

      final yolo = YoloService();
      await yolo.loadModel(_activeModelPath!);
      if (gen != _initGeneration || !mounted) {
        yolo.dispose();
        return;
      }

      final preset =
          _highQualityCamera ? ResolutionPreset.high : ResolutionPreset.medium;
      final controller = CameraController(
        _cameras![0],
        preset,
        enableAudio: false,
        imageFormatGroup: Platform.isIOS
            ? ImageFormatGroup.bgra8888
            : ImageFormatGroup.yuv420,
      );

      await controller.initialize();
      if (gen != _initGeneration || !mounted) {
        yolo.dispose();
        await controller.dispose();
        return;
      }

      _yoloService = yolo;
      _cameraController = controller;
      _startStream();
      setState(() {
        _isInitialized = true;
        _error = null;
      });
    } catch (e) {
      if (gen != _initGeneration || !mounted) return;
      setState(() {
        _error = 'Camera initialization failed: $e';
      });
    }
  }

  void _startStream() {
    if (_streaming ||
        _cameraController == null ||
        !_cameraController!.value.isInitialized) {
      return;
    }
    _cameraController!.startImageStream((CameraImage image) {
      if (!_isDetecting && _yoloService != null) {
        _isDetecting = true;
        _runDetection(image);
      }
    });
    _streaming = true;
  }

  /// Pause camera stream + inference when the Detect tab is offstage.
  Future<void> pauseDetection() async {
    _isTabVisible = false;
    _initGeneration++;
    await _stopStreamOnly();
  }

  /// Resume when entering the Detect tab — always checks if the active model
  /// or camera/confidence settings changed while away.
  Future<void> resumeDetection() async {
    _isTabVisible = true;
    await reloadActiveModel();
  }

  Future<void> _runDetection(CameraImage image) async {
    try {
      final yolo = _yoloService;
      final controller = _cameraController;
      if (yolo == null || !yolo.isInitialized || controller == null) return;

      final now = DateTime.now();
      int? newFps;
      if (_lastFrameTime != null) {
        final elapsed = now.difference(_lastFrameTime!).inMilliseconds;
        if (elapsed > 0) {
          newFps = (1000 / elapsed).round();
        }
      }
      _lastFrameTime = now;

      final rotationDegrees = Platform.isAndroid
          ? YoloService.computeAndroidRotationDegrees(
              sensorOrientation: controller.description.sensorOrientation,
              deviceOrientation: controller.value.deviceOrientation,
              lensDirection: controller.description.lensDirection,
            )
          : 0;

      final results = await yolo.detectObjects(
        image,
        confidenceThreshold: _confidenceThreshold,
        rotationDegrees: rotationDegrees,
      );

      if (!mounted) return;
      setState(() {
        if (newFps != null) _fps = newFps;
        _detections = results;
      });
    } catch (e) {
      debugPrint('Detection error: $e');
    } finally {
      _isDetecting = false;
      final deferred = _pendingDisposeYolo;
      if (deferred != null) {
        _pendingDisposeYolo = null;
        deferred.dispose();
      }
    }
  }

  Future<void> _updateConfidenceThreshold(double value) async {
    setState(() => _confidenceThreshold = value);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble('confidenceThreshold', value);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _cameraController?.dispose();
    _yoloService?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Live Detection'),
        actions: [
          IconButton(
            icon: const Icon(Icons.tune),
            tooltip: 'Detection Info',
            onPressed: _showSettings,
          ),
        ],
      ),
      body: _error != null
          ? _buildError()
          : !_isInitialized
              ? (_isTabVisible
                  ? const Center(child: CircularProgressIndicator())
                  : const SizedBox.shrink())
              : _buildDetectionView(),
    );
  }

  Widget _buildError() {
    final scheme = Theme.of(context).colorScheme;
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(Icons.error_outline, size: 64, color: scheme.error),
            const SizedBox(height: 16),
            Text(
              _error!,
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.bodyLarge,
            ),
            const SizedBox(height: 24),
            Wrap(
              spacing: 12,
              runSpacing: 8,
              alignment: WrapAlignment.center,
              children: [
                if (_permissionPermanentlyDenied)
                  FilledButton.icon(
                    onPressed: openAppSettings,
                    icon: const Icon(Icons.settings),
                    label: const Text('Open App Settings'),
                  ),
                FilledButton.icon(
                  onPressed: reloadActiveModel,
                  icon: const Icon(Icons.refresh),
                  label: const Text('Retry'),
                ),
                if (widget.onOpenModelsTab != null)
                  OutlinedButton.icon(
                    onPressed: widget.onOpenModelsTab,
                    icon: const Icon(Icons.dataset),
                    label: const Text('Open Models'),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildDetectionView() {
    final scheme = Theme.of(context).colorScheme;

    return Column(
      children: [
        Expanded(
          child: Stack(
            children: [
              // CameraPreview handles portrait/landscape aspect ratio internally
              // and stacks its child with StackFit.expand over the exact preview rect.
              Center(
                child: CameraPreview(
                  _cameraController!,
                  child: LayoutBuilder(
                    builder: (_, constraints) => DetectionOverlay(
                      detections: _detections,
                      previewSize: constraints.biggest,
                    ),
                  ),
                ),
              ),
              Positioned(
                top: 16,
                right: 16,
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 6,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.black.withValues(alpha: 0.7),
                    borderRadius: BorderRadius.circular(20),
                  ),
                  child: Text(
                    '$_fps FPS',
                    style: const TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
              ),
              Positioned(
                top: 16,
                left: 16,
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 6,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.black.withValues(alpha: 0.7),
                    borderRadius: BorderRadius.circular(20),
                  ),
                  child: Text(
                    '${_detections.length} objects',
                    style: const TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
        Container(
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            color: scheme.surfaceContainerLow,
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.1),
                blurRadius: 8,
                offset: const Offset(0, -2),
              ),
            ],
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  const Text(
                    'Confidence:',
                    style: TextStyle(fontWeight: FontWeight.bold),
                  ),
                  const SizedBox(width: 8),
                  Text('${(_confidenceThreshold * 100).toInt()}%'),
                  Expanded(
                    child: Slider(
                      value: _confidenceThreshold,
                      min: 0.1,
                      max: 0.95,
                      divisions: 17,
                      onChanged: _updateConfidenceThreshold,
                    ),
                  ),
                ],
              ),
              if (_detections.isNotEmpty) ...[
                const Divider(),
                const Text(
                  'Detections:',
                  style: TextStyle(fontWeight: FontWeight.bold),
                ),
                const SizedBox(height: 8),
                SizedBox(
                  height: 76,
                  child: ListView.builder(
                    scrollDirection: Axis.horizontal,
                    itemCount: _detections.length,
                    itemBuilder: (context, index) {
                      final detection = _detections[index];
                      return Card(
                        margin: const EdgeInsets.only(right: 8),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 8,
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              Text(
                                detection.label,
                                style: const TextStyle(
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                              Text(
                                '${(detection.confidence * 100).toInt()}%',
                                style: Theme.of(context).textTheme.bodySmall,
                              ),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }

  void _showSettings() {
    final modelDisplay = _activeModelName ??
        _activeModelPath?.split(Platform.pathSeparator).last ??
        'None';
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Detection Info'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.model_training),
              title: const Text('Active Model'),
              subtitle: Text(modelDisplay),
              trailing: const Icon(Icons.chevron_right),
              onTap: () {
                Navigator.of(ctx).pop();
                widget.onOpenModelsTab?.call();
              },
            ),
            ListTile(
              leading: const Icon(Icons.speed),
              title: const Text('Performance'),
              subtitle: Text(
                '$_fps FPS · ${_highQualityCamera ? "High" : "Medium"} camera',
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }
}
