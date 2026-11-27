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

  // YOLO service
  YoloService? _yoloService;
  String? _activeModelPath;
  String? _activeModelName;
  bool _streaming = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused) {
      pauseDetection();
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
    await _loadDetectionPreferences();
    final path = await _resolveActiveModelPath();
    final targetPreset =
        _highQualityCamera ? ResolutionPreset.high : ResolutionPreset.medium;

    final presetChanged = _cameraController != null &&
        _cameraController!.resolutionPreset != targetPreset;

    if (_isInitialized && path == _activeModelPath && !presetChanged) {
      _startStream();
      return;
    }

    await _teardownCameraAndModel();

    if (mounted) {
      setState(() {
        _isInitialized = false;
        _error = null;
        _permissionPermanentlyDenied = false;
      });
    }
    await _initializeCamera(resolvedPath: path);
  }

  Future<void> _teardownCameraAndModel() async {
    if (_streaming && _cameraController != null) {
      try {
        await _cameraController!.stopImageStream();
      } catch (_) {}
    }
    _streaming = false;
    await _cameraController?.dispose();
    _cameraController = null;
    _yoloService?.dispose();
    _yoloService = null;
  }

  Future<void> _initializeCamera({String? resolvedPath}) async {
    try {
      // Request runtime camera permission via permission_handler.
      final permissionStatus = await Permission.camera.request();
      if (!permissionStatus.isGranted) {
        if (!mounted) return;
        setState(() {
          _permissionPermanentlyDenied = permissionStatus.isPermanentlyDenied;
          _error = permissionStatus.isPermanentlyDenied
              ? 'Camera permission is permanently denied. Enable it in system settings to run live detection.'
              : 'Camera permission is required for live object detection.';
        });
        return;
      }

      _cameras = await availableCameras();
      if (_cameras == null || _cameras!.isEmpty) {
        if (!mounted) return;
        setState(() {
          _error = 'No cameras found on this device.';
        });
        return;
      }

      _activeModelPath = resolvedPath ?? await _resolveActiveModelPath();
      final exists =
          _activeModelPath != null && File(_activeModelPath!).existsSync();
      if (!exists) {
        if (!mounted) return;
        setState(() {
          _error = 'No active model available.\n'
              'Open the Models tab, download a model, and tap "Set Active".';
        });
        return;
      }

      _yoloService = YoloService();
      await _yoloService!.loadModel(_activeModelPath!);

      final preset =
          _highQualityCamera ? ResolutionPreset.high : ResolutionPreset.medium;
      _cameraController = CameraController(
        _cameras![0],
        preset,
        enableAudio: false,
      );

      await _cameraController!.initialize();
      if (!mounted) {
        await _teardownCameraAndModel();
        return;
      }

      _startStream();
      setState(() {
        _isInitialized = true;
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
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

  /// Pause camera stream + inference when the Detect tab is offstage or app is backgrounded.
  Future<void> pauseDetection() async {
    _isTabVisible = false;
    if (!_streaming || _cameraController == null) return;
    try {
      await _cameraController!.stopImageStream();
    } catch (_) {}
    _streaming = false;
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
      if (yolo == null || !yolo.isInitialized) return;

      final now = DateTime.now();
      int? newFps;
      if (_lastFrameTime != null) {
        final elapsed = now.difference(_lastFrameTime!).inMilliseconds;
        if (elapsed > 0) {
          newFps = (1000 / elapsed).round();
        }
      }
      _lastFrameTime = now;

      final results = await yolo.detectObjects(
        image,
        confidenceThreshold: _confidenceThreshold,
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
      child: Padding(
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
    final previewSize = _cameraController!.value.previewSize ?? const Size(640, 480);

    return Column(
      children: [
        Expanded(
          child: Stack(
            children: [
              Center(
                child: AspectRatio(
                  aspectRatio: _cameraController!.value.aspectRatio,
                  child: CameraPreview(_cameraController!),
                ),
              ),
              Center(
                child: AspectRatio(
                  aspectRatio: _cameraController!.value.aspectRatio,
                  child: DetectionOverlay(
                    detections: _detections,
                    previewSize: Size(previewSize.height, previewSize.width),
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
