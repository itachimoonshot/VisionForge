import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../providers/auth_provider.dart';
import '../services/api_service.dart';

class TrainingResultsScreen extends StatefulWidget {
  final String jobId;
  final String jobName;

  const TrainingResultsScreen({
    super.key,
    required this.jobId,
    required this.jobName,
  });

  @override
  State<TrainingResultsScreen> createState() => _TrainingResultsScreenState();
}

class _TrainingResultsScreenState extends State<TrainingResultsScreen> {
  final _api = ApiService();

  Map<String, dynamic>? _job;
  Map<String, dynamic>? _model;
  bool _isLoading = true;
  String? _error;

  bool _isDownloading = false;
  double _downloadProgress = 0;
  String _downloadStage = '';

  @override
  void initState() {
    super.initState();
    _loadResults();
  }

  Future<void> _loadResults() async {
    setState(() {
      _isLoading = true;
      _error = null;
    });

    try {
      final token =
          Provider.of<AuthProvider>(context, listen: false).accessToken;
      if (token == null) {
        throw const ApiException('Not authenticated', statusCode: 401);
      }

      final job = await _api.getJob(token, widget.jobId);
      Map<String, dynamic>? model;
      try {
        model = await _api.getModel(token, widget.jobId);
      } catch (_) {}

      if (!mounted) return;
      setState(() {
        _job = job;
        _model = model;
        _isLoading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.toString();
        _isLoading = false;
      });
    }
  }

  Map<String, dynamic> get _metricsJson {
    final raw = _job?['metrics_json'];
    return raw is Map ? Map<String, dynamic>.from(raw) : const {};
  }

  Map<String, dynamic> get _metricsMap {
    final modelMetrics = _model?['metrics'];
    if (modelMetrics is Map) return Map<String, dynamic>.from(modelMetrics);
    final nested = _metricsJson['metrics'];
    if (nested is Map) return Map<String, dynamic>.from(nested);
    return _metricsJson;
  }

  double? _readMetric(List<String> keys) {
    for (final k in keys) {
      final v = _metricsMap[k];
      if (v is num) return v.toDouble();
    }
    return null;
  }

  int get _epochsCompleted {
    final m = _model?['epochs_completed'] ?? _metricsJson['epochs_completed'];
    if (m is num) return m.toInt();
    final cfg = _job?['config_json'];
    if (cfg is Map && cfg['epochs'] is num) {
      return (cfg['epochs'] as num).toInt();
    }
    return 0;
  }

  int? get _bestEpoch {
    final v = _model?['best_epoch'] ?? _metricsJson['best_epoch'];
    return v is num ? v.toInt() : null;
  }

  int get _trainingTimeSeconds {
    final v = _model?['training_time_seconds'] ??
        _metricsJson['training_time_seconds'];
    return v is num ? v.round() : 0;
  }

  int get _trainedImgsz {
    final cfg = _job?['config_json'];
    if (cfg is Map && cfg['imgsz'] is num) {
      return (cfg['imgsz'] as num).toInt();
    }
    return 640;
  }

  List<String> get _classNames {
    final names = _model?['class_names'] ?? _metricsJson['class_names'];
    if (names is List) return names.map((e) => e.toString()).toList();
    return const [];
  }

  String get _modelSize {
    final size = _model?['model_size'] ??
        _metricsJson['model_size'] ??
        (_job?['config_json'] is Map
            ? (_job!['config_json'] as Map)['model']
            : null);
    return size?.toString() ?? 'YOLO';
  }

  Future<void> _downloadBestModel() async {
    final token =
        Provider.of<AuthProvider>(context, listen: false).accessToken;
    if (token == null) return;

    setState(() {
      _isDownloading = true;
      _downloadProgress = 0.05;
      _downloadStage = 'Exporting to TFLite…';
    });

    try {
      final docsDir = await getApplicationDocumentsDirectory();
      final modelDir = '${docsDir.path}/models/${widget.jobId}';
      final tflitePath = await _api.downloadTFLitePackage(
        token,
        widget.jobId,
        modelDir,
        imgsz: _trainedImgsz,
        onProgress: (stage, received, total) {
          if (!mounted) return;
          setState(() {
            if (stage == 'exporting') {
              _downloadStage = 'Exporting to TFLite on server…';
              _downloadProgress = 0.1;
            } else {
              _downloadStage = 'Downloading model…';
              _downloadProgress =
                  total > 0 ? 0.1 + 0.9 * (received / total) : 0.5;
            }
          });
        },
      );

      if (!mounted) return;
      setState(() => _isDownloading = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: const Text('TFLite model downloaded'),
          action: SnackBarAction(
            label: 'Set Active',
            onPressed: () async {
              final prefs = await SharedPreferences.getInstance();
              await prefs.setString('active_model_id', widget.jobId);
              await prefs.setString('active_model_path', tflitePath);
              await prefs.setString('active_model_name', widget.jobName);
              if (mounted) {
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(
                    content: Text('Model activated for Live Detection'),
                  ),
                );
              }
            },
          ),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      setState(() => _isDownloading = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Download failed: $e')),
      );
    }
  }

  Future<void> _copySummary() async {
    final summary = {
      'job_id': widget.jobId,
      'model_size': _modelSize,
      'imgsz': _trainedImgsz,
      'epochs_completed': _epochsCompleted,
      if (_bestEpoch != null) 'best_epoch': _bestEpoch,
      'training_time_seconds': _trainingTimeSeconds,
      'class_names': _classNames,
      'metrics': _metricsMap,
    };
    await Clipboard.setData(
      ClipboardData(text: const JsonEncoder.withIndent('  ').convert(summary)),
    );
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('Training metrics copied to clipboard')),
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.jobName),
        actions: [
          IconButton(
            icon: const Icon(Icons.refresh),
            onPressed: _loadResults,
            tooltip: 'Refresh',
          ),
        ],
      ),
      body: _isLoading
          ? const Center(child: CircularProgressIndicator())
          : _error != null
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(Icons.error_outline, size: 64, color: scheme.error),
                        const SizedBox(height: 16),
                        Text('Error: $_error', textAlign: TextAlign.center),
                        const SizedBox(height: 16),
                        FilledButton(
                          onPressed: _loadResults,
                          child: const Text('Retry'),
                        ),
                      ],
                    ),
                  ),
                )
              : _buildResultsView(),
    );
  }

  Widget _buildResultsView() {
    if (_job == null) {
      return const Center(child: Text('No results available'));
    }

    final map50 = _readMetric(['mAP50', 'map50', 'metrics/mAP50(B)']);
    final map5095 = _readMetric(['mAP50-95', 'map50_95', 'metrics/mAP50-95(B)']);
    final precision = _readMetric(['precision', 'metrics/precision(B)']);
    final recall = _readMetric(['recall', 'metrics/recall(B)']);

    String pct(double? v) =>
        v != null ? '${(v * 100).toStringAsFixed(1)}%' : '—';

    return SingleChildScrollView(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Summary Card
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      const Icon(
                        Icons.check_circle,
                        color: Colors.green,
                        size: 32,
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'Training Completed',
                              style: Theme.of(context).textTheme.titleLarge,
                            ),
                            Text(
                              '$_modelSize · $_epochsCompleted epochs · ${_formatDuration(_trainingTimeSeconds)}',
                              style: Theme.of(context).textTheme.bodySmall,
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  const Divider(height: 24),
                  Row(
                    children: [
                      Expanded(
                        child: _buildMetricTile('mAP@50', pct(map50), Colors.blue),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: _buildMetricTile(
                          'mAP@50-95',
                          pct(map5095),
                          Colors.purple,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Expanded(
                        child: _buildMetricTile(
                          'Precision',
                          pct(precision),
                          Colors.green,
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: _buildMetricTile(
                          'Recall',
                          pct(recall),
                          Colors.orange,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Expanded(
                        child: _buildMetricTile(
                          'Input Size',
                          '${_trainedImgsz}px',
                          Colors.teal,
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: _buildMetricTile(
                          'Best Epoch',
                          _bestEpoch != null ? '$_bestEpoch' : '—',
                          Colors.amber,
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 16),

          // Visual metric bars
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Validation Breakdown',
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  const SizedBox(height: 12),
                  _metricBar('mAP@50', map50, Colors.blue),
                  _metricBar('mAP@50-95', map5095, Colors.purple),
                  _metricBar('Precision', precision, Colors.green),
                  _metricBar('Recall', recall, Colors.orange),
                ],
              ),
            ),
          ),
          const SizedBox(height: 16),

          // Trained classes
          if (_classNames.isNotEmpty) ...[
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Trained Classes (${_classNames.length})',
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                    const SizedBox(height: 12),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: _classNames
                          .asMap()
                          .entries
                          .map(
                            (e) => Chip(
                              avatar: CircleAvatar(
                                child: Text(
                                  '${e.key}',
                                  style: const TextStyle(fontSize: 11),
                                ),
                              ),
                              label: Text(e.value),
                              visualDensity: VisualDensity.compact,
                            ),
                          )
                          .toList(),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 16),
          ],

          if (_isDownloading) ...[
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(_downloadStage),
                    const SizedBox(height: 8),
                    LinearProgressIndicator(value: _downloadProgress),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 16),
          ],

          // Real actions
          Row(
            children: [
              Expanded(
                child: FilledButton.icon(
                  style: FilledButton.styleFrom(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 14,
                    ),
                  ),
                  onPressed: _isDownloading ? null : _downloadBestModel,
                  icon: const Icon(Icons.download, size: 18),
                  label: const Text(
                    'Download TFLite',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 14,
                    ),
                  ),
                  onPressed: _copySummary,
                  icon: const Icon(Icons.copy, size: 18),
                  label: const Text(
                    'Copy Summary',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _metricBar(String label, double? value, Color color) {
    final clamped = (value ?? 0.0).clamp(0.0, 1.0);
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(label),
              Text(
                value != null ? '${(value * 100).toStringAsFixed(1)}%' : '—',
                style: const TextStyle(fontWeight: FontWeight.w600),
              ),
            ],
          ),
          const SizedBox(height: 4),
          ClipRRect(
            borderRadius: BorderRadius.circular(4),
            child: LinearProgressIndicator(
              value: value != null ? clamped : 0,
              minHeight: 8,
              color: color,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildMetricTile(String label, String value, Color color) {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: color.withValues(alpha: 0.35)),
      ),
      child: Column(
        children: [
          Text(
            value,
            style: TextStyle(
              fontSize: 22,
              fontWeight: FontWeight.bold,
              color: color,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            label,
            style: TextStyle(
              fontSize: 12,
              color: color.withValues(alpha: 0.9),
            ),
          ),
        ],
      ),
    );
  }

  String _formatDuration(int seconds) {
    if (seconds <= 0) return '—';
    final hours = seconds ~/ 3600;
    final minutes = (seconds % 3600) ~/ 60;
    final secs = seconds % 60;
    if (hours > 0) return '${hours}h ${minutes}m ${secs}s';
    if (minutes > 0) return '${minutes}m ${secs}s';
    return '${secs}s';
  }
}
