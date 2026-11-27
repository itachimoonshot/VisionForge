import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';

import '../services/yolo_service.dart';

class _LocalModelEntry {
  final String id;
  final String label;
  final String path;

  const _LocalModelEntry({
    required this.id,
    required this.label,
    required this.path,
  });
}

class _ComparisonMetrics {
  final List<DetectionResult> detections;
  final double inferenceMs;

  const _ComparisonMetrics({
    required this.detections,
    required this.inferenceMs,
  });

  double get fps => inferenceMs > 0 ? 1000.0 / inferenceMs : 0.0;

  double get avgConfidence {
    if (detections.isEmpty) return 0.0;
    final sum = detections.fold<double>(0.0, (acc, d) => acc + d.confidence);
    return sum / detections.length;
  }
}

class ModelComparisonScreen extends StatefulWidget {
  const ModelComparisonScreen({super.key});

  @override
  State<ModelComparisonScreen> createState() => _ModelComparisonScreenState();
}

class _ModelComparisonScreenState extends State<ModelComparisonScreen> {
  List<_LocalModelEntry> _downloadedModels = [];
  bool _loadingModels = true;

  String? _model1Path;
  String? _model1Label;
  String? _model2Path;
  String? _model2Label;
  String? _testImagePath;

  bool _isComparing = false;
  String? _error;
  _ComparisonMetrics? _model1Results;
  _ComparisonMetrics? _model2Results;

  @override
  void initState() {
    super.initState();
    _loadLocalModels();
  }

  Future<void> _loadLocalModels() async {
    try {
      final docs = await getApplicationDocumentsDirectory();
      final modelsDir = Directory('${docs.path}/models');
      final entries = <_LocalModelEntry>[];

      if (await modelsDir.exists()) {
        await for (final entity in modelsDir.list()) {
          if (entity is Directory) {
            final tflite = File('${entity.path}/model.tflite');
            if (await tflite.exists()) {
              final id = entity.path.split(Platform.pathSeparator).last;
              final shortId = id.length > 8 ? id.substring(0, 8) : id;
              entries.add(
                _LocalModelEntry(
                  id: id,
                  label: 'Model $shortId',
                  path: tflite.path,
                ),
              );
            }
          }
        }
      }

      if (!mounted) return;
      setState(() {
        _downloadedModels = entries;
        if (_model1Path == null && entries.isNotEmpty) {
          _model1Path = entries[0].path;
          _model1Label = entries[0].label;
        }
        if (_model2Path == null && entries.length >= 2) {
          _model2Path = entries[1].path;
          _model2Label = entries[1].label;
        }
        _loadingModels = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _loadingModels = false);
    }
  }

  Future<void> _selectModel(int modelNumber) async {
    if (_downloadedModels.isNotEmpty) {
      final chosen = await showModalBottomSheet<_LocalModelEntry?>(
        context: context,
        showDragHandle: true,
        builder: (ctx) => SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                title: Text(
                  'Select Model $modelNumber',
                  style: Theme.of(ctx).textTheme.titleMedium,
                ),
              ),
              ..._downloadedModels.map(
                (entry) => ListTile(
                  leading: const Icon(Icons.memory),
                  title: Text(entry.label),
                  subtitle: Text(entry.id),
                  onTap: () => Navigator.pop(ctx, entry),
                ),
              ),
              const Divider(),
              ListTile(
                leading: const Icon(Icons.folder_open),
                title: const Text('Pick .tflite file from device…'),
                onTap: () => Navigator.pop(
                  ctx,
                  const _LocalModelEntry(
                    id: '__browse__',
                    label: '',
                    path: '',
                  ),
                ),
              ),
            ],
          ),
        ),
      );

      if (chosen == null) return;
      if (chosen.id != '__browse__') {
        if (!mounted) return;
        setState(() {
          if (modelNumber == 1) {
            _model1Path = chosen.path;
            _model1Label = chosen.label;
          } else {
            _model2Path = chosen.path;
            _model2Label = chosen.label;
          }
        });
        return;
      }
    }

    final result = await FilePicker.platform.pickFiles(
      type: FileType.any,
      dialogTitle: 'Select Model $modelNumber (.tflite)',
    );
    if (result == null || result.files.single.path == null) return;
    final path = result.files.single.path!;
    if (!path.toLowerCase().endsWith('.tflite')) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Please select a .tflite model file for on-device comparison.'),
          ),
        );
      }
      return;
    }

    if (!mounted) return;
    setState(() {
      final fileName = path.split(Platform.pathSeparator).last;
      if (modelNumber == 1) {
        _model1Path = path;
        _model1Label = fileName;
      } else {
        _model2Path = path;
        _model2Label = fileName;
      }
    });
  }

  Future<void> _selectTestImage() async {
    final result = await FilePicker.platform.pickFiles(
      type: FileType.image,
      dialogTitle: 'Select Test Image',
    );

    if (result != null && result.files.single.path != null && mounted) {
      setState(() {
        _testImagePath = result.files.single.path;
      });
    }
  }

  Future<_ComparisonMetrics> _benchmarkModel(
    String modelPath,
    String imagePath,
  ) async {
    final yolo = YoloService();
    try {
      await yolo.loadModel(modelPath);
      final sw = Stopwatch()..start();
      final detections = await yolo.detectFromFile(
        imagePath,
        confidenceThreshold: 0.25,
      );
      sw.stop();
      return _ComparisonMetrics(
        detections: detections,
        inferenceMs: sw.elapsedMicroseconds / 1000.0,
      );
    } finally {
      yolo.dispose();
    }
  }

  Future<void> _runComparison() async {
    if (_model1Path == null || _model2Path == null || _testImagePath == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Select both TFLite models and a test image first.'),
        ),
      );
      return;
    }

    setState(() {
      _isComparing = true;
      _error = null;
      _model1Results = null;
      _model2Results = null;
    });

    try {
      final res1 = await _benchmarkModel(_model1Path!, _testImagePath!);
      final res2 = await _benchmarkModel(_model2Path!, _testImagePath!);

      if (!mounted) return;
      setState(() {
        _model1Results = res1;
        _model2Results = res2;
        _isComparing = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = 'Comparison failed: $e';
        _isComparing = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Model Comparison'),
      ),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Card(
              color: scheme.primaryContainer,
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Row(
                  children: [
                    Icon(Icons.compare_arrows, color: scheme.onPrimaryContainer),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Text(
                        'Run real on-device TFLite inference for two models on the same image to compare latency and detections.',
                        style: TextStyle(color: scheme.onPrimaryContainer),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            if (!_loadingModels && _downloadedModels.length < 2) ...[
              const SizedBox(height: 12),
              Card(
                color: scheme.tertiaryContainer,
                child: Padding(
                  padding: const EdgeInsets.all(12),
                  child: Row(
                    children: [
                      Icon(
                        Icons.info_outline,
                        color: scheme.onTertiaryContainer,
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Text(
                          'Download at least two TFLite models in the Models tab (or browse local .tflite files) to compare them side by side.',
                          style: TextStyle(color: scheme.onTertiaryContainer),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
            const SizedBox(height: 20),

            Row(
              children: [
                Expanded(
                  child: _buildModelCard(
                    'Model 1',
                    _model1Label ??
                        _model1Path?.split(Platform.pathSeparator).last,
                    () => _selectModel(1),
                    Colors.blue,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: _buildModelCard(
                    'Model 2',
                    _model2Label ??
                        _model2Path?.split(Platform.pathSeparator).last,
                    () => _selectModel(2),
                    Colors.purple,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 20),

            Card(
              child: Padding(
                padding: const EdgeInsets.all(14),
                child: Row(
                  children: [
                    const Icon(Icons.image, color: Colors.green),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            _testImagePath != null
                                ? _testImagePath!
                                    .split(Platform.pathSeparator)
                                    .last
                                : 'No test image selected',
                            style: Theme.of(context).textTheme.titleSmall,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          const SizedBox(height: 2),
                          Text(
                            'Pick an image to run inference on',
                            style: Theme.of(context).textTheme.bodySmall,
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    FilledButton.tonalIcon(
                      style: FilledButton.styleFrom(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 10,
                        ),
                      ),
                      onPressed: _selectTestImage,
                      icon: const Icon(Icons.folder_open, size: 18),
                      label: const Text('Browse'),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 20),

            if (_error != null) ...[
              Card(
                color: scheme.errorContainer,
                child: Padding(
                  padding: const EdgeInsets.all(12),
                  child: Text(
                    _error!,
                    style: TextStyle(color: scheme.onErrorContainer),
                  ),
                ),
              ),
              const SizedBox(height: 16),
            ],

            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                onPressed: _isComparing ? null : _runComparison,
                icon: _isComparing
                    ? const SizedBox(
                        width: 20,
                        height: 20,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.play_arrow),
                label: Text(
                  _isComparing ? 'Running Inference…' : 'Run Comparison',
                ),
              ),
            ),
            const SizedBox(height: 28),

            if (_model1Results != null && _model2Results != null) ...[
              Text(
                'Comparison Results',
                style: Theme.of(context).textTheme.titleLarge,
              ),
              const SizedBox(height: 16),
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: _buildMetricsCard(
                      _model1Label ?? 'Model 1',
                      _model1Results!,
                      Colors.blue,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: _buildMetricsCard(
                      _model2Label ?? 'Model 2',
                      _model2Results!,
                      Colors.purple,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 20),
              _buildSummaryCard(),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildModelCard(
    String title,
    String? label,
    VoidCallback onTap,
    Color color,
  ) {
    return Card(
      color: label != null ? color.withValues(alpha: 0.1) : null,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          children: [
            Icon(
              label != null ? Icons.check_circle : Icons.memory,
              size: 40,
              color: label != null ? color : Colors.grey,
            ),
            const SizedBox(height: 10),
            Text(
              title,
              style: TextStyle(
                fontWeight: FontWeight.bold,
                color: label != null ? color : null,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              label ?? 'Not selected',
              style: const TextStyle(fontSize: 12),
              textAlign: TextAlign.center,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
            const SizedBox(height: 12),
            FilledButton.tonalIcon(
              onPressed: onTap,
              icon: const Icon(Icons.folder_open, size: 16),
              label: const Text('Select'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildMetricsCard(
    String title,
    _ComparisonMetrics results,
    Color color,
  ) {
    return Card(
      color: color.withValues(alpha: 0.08),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              title,
              style: TextStyle(
                fontWeight: FontWeight.bold,
                fontSize: 15,
                color: color,
              ),
              overflow: TextOverflow.ellipsis,
            ),
            const Divider(height: 20),
            _buildMetricRow('Detections', '${results.detections.length}'),
            _buildMetricRow(
              'Inference',
              '${results.inferenceMs.toStringAsFixed(1)} ms',
            ),
            _buildMetricRow('FPS', results.fps.toStringAsFixed(1)),
            _buildMetricRow(
              'Avg Conf',
              '${(results.avgConfidence * 100).toStringAsFixed(0)}%',
            ),
            const SizedBox(height: 10),
            const Text(
              'Detected Objects:',
              style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12),
            ),
            const SizedBox(height: 6),
            if (results.detections.isEmpty)
              const Text('None', style: TextStyle(fontSize: 12))
            else
              ...results.detections.take(8).map(
                    (det) => Padding(
                      padding: const EdgeInsets.only(bottom: 4),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Expanded(
                            child: Text(
                              det.className,
                              style: const TextStyle(fontSize: 12),
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          Text(
                            '${(det.confidence * 100).toInt()}%',
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.bold,
                              color: color,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
          ],
        ),
      ),
    );
  }

  Widget _buildMetricRow(String label, String value) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text(label, style: const TextStyle(fontSize: 12)),
          Text(
            value,
            style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold),
          ),
        ],
      ),
    );
  }

  Widget _buildSummaryCard() {
    final m1 = _model1Results!;
    final m2 = _model2Results!;
    final faster = m1.inferenceMs <= m2.inferenceMs
        ? (_model1Label ?? 'Model 1')
        : (_model2Label ?? 'Model 2');
    final fasterColor =
        m1.inferenceMs <= m2.inferenceMs ? Colors.blue : Colors.purple;

    return Card(
      color: fasterColor.withValues(alpha: 0.1),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Row(
          children: [
            Icon(Icons.speed, size: 40, color: fasterColor),
            const SizedBox(width: 16),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Faster on this device',
                    style: TextStyle(
                      fontSize: 12,
                      color: fasterColor.withValues(alpha: 0.8),
                    ),
                  ),
                  Text(
                    faster,
                    style: TextStyle(
                      fontSize: 20,
                      fontWeight: FontWeight.bold,
                      color: fasterColor,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    'Model 1: ${m1.inferenceMs.toStringAsFixed(1)} ms (${m1.detections.length} dets) · '
                    'Model 2: ${m2.inferenceMs.toStringAsFixed(1)} ms (${m2.detections.length} dets)',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
