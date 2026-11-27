import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../providers/auth_provider.dart';
import '../services/api_service.dart';
import 'model_comparison_screen.dart';
import 'training_results_screen.dart';

class ModelsScreen extends StatefulWidget {
  const ModelsScreen({super.key});

  @override
  State<ModelsScreen> createState() => ModelsScreenState();
}

class ModelsScreenState extends State<ModelsScreen> {
  List<Map<String, dynamic>> _models = [];
  Set<String> _downloadedIds = {};
  bool _isLoading = true;
  String? _error;
  final Map<String, double> _downloadProgress = {};
  final Map<String, String> _downloadStage = {};
  String? _activeModelId;
  String? _activeModelName;

  @override
  void initState() {
    super.initState();
    _loadActiveModel();
    _loadModels();
  }

  /// Called by [AppShell] when returning to the Models tab.
  Future<void> refreshModels() async {
    await _loadActiveModel();
    await _loadModels();
  }

  Future<void> _loadActiveModel() async {
    final prefs = await SharedPreferences.getInstance();
    if (!mounted) return;
    setState(() {
      _activeModelId = prefs.getString('active_model_id');
      _activeModelName = prefs.getString('active_model_name');
    });
  }

  Future<void> _setActiveModel(
    String modelId,
    String modelPath,
    String displayName,
  ) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('active_model_id', modelId);
    await prefs.setString('active_model_path', modelPath);
    await prefs.setString('active_model_name', displayName);

    if (!mounted) return;
    setState(() {
      _activeModelId = modelId;
      _activeModelName = displayName;
    });

    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('Active detection model: $displayName'),
      ),
    );
  }

  String _modelDisplayName(Map<String, dynamic> model) {
    final size = model['model_size']?.toString() ?? 'YOLO';
    final numClasses = model['num_classes']?.toString() ?? '?';
    final id = model['id']?.toString() ?? '';
    final shortId = id.length > 8 ? id.substring(0, 8) : id;
    return 'YOLO $size · $numClasses classes · $shortId';
  }

  List<String> _modelClasses(Map<String, dynamic> model) {
    final names = model['class_names'];
    if (names is List) return names.map((e) => '$e').toList();
    return const [];
  }

  double _modelAccuracy(Map<String, dynamic> model) {
    final metrics = model['metrics'];
    if (metrics is Map) {
      final mAP50 = metrics['mAP50'] ?? metrics['map50'];
      if (mAP50 is num) return mAP50.toDouble();
    }
    return 0.0;
  }

  String _modelCreatedAt(Map<String, dynamic> model) {
    final raw = model['created_at']?.toString() ?? '';
    if (raw.length >= 10) return raw.substring(0, 10);
    return raw;
  }

  Future<void> _scanDownloadedModels(List<Map<String, dynamic>> models) async {
    try {
      final docs = await getApplicationDocumentsDirectory();
      final found = <String>{};
      for (final m in models) {
        final id = m['id']?.toString() ?? '';
        if (id.isEmpty) continue;
        if (File('${docs.path}/models/$id/model.tflite').existsSync()) {
          found.add(id);
        }
      }
      if (!mounted) return;
      setState(() => _downloadedIds = found);
    } catch (_) {
      // Non-fatal: still display remote models if local storage scan is unavailable.
    }
  }

  Future<void> _loadModels() async {
    if (mounted) {
      setState(() {
        _isLoading = _models.isEmpty;
        _error = null;
      });
    }

    try {
      final authProvider = Provider.of<AuthProvider>(context, listen: false);
      final token = authProvider.accessToken;
      if (token == null) {
        throw const ApiException('Not authenticated', statusCode: 401);
      }

      final models = await ApiService().getModels(token);
      await _scanDownloadedModels(models);

      if (!mounted) return;
      setState(() {
        _models = models;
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

  Future<String> _modelDirPath(String modelId) async {
    final directory = await getApplicationDocumentsDirectory();
    return '${directory.path}/models/$modelId';
  }

  Future<String> _modelTflitePath(String modelId) async {
    return '${await _modelDirPath(modelId)}/model.tflite';
  }

  Future<void> _downloadModel(Map<String, dynamic> model) async {
    final modelId = model['id']?.toString() ?? '';
    final displayName = _modelDisplayName(model);
    if (modelId.isEmpty) return;

    try {
      final authProvider = Provider.of<AuthProvider>(context, listen: false);
      final token = authProvider.accessToken;
      if (token == null) {
        throw const ApiException('Not authenticated', statusCode: 401);
      }

      final modelDir = await _modelDirPath(modelId);
      final apiService = ApiService();

      // Try to read trained imgsz from job config so export matches training.
      int imgsz = 640;
      try {
        final job = await apiService.getJob(token, modelId);
        final cfg = job['config_json'];
        if (cfg is Map && cfg['imgsz'] is num) {
          imgsz = (cfg['imgsz'] as num).toInt();
        }
      } catch (_) {}

      if (!mounted) return;
      setState(() {
        _downloadProgress[modelId] = 0.0;
        _downloadStage[modelId] = 'exporting';
      });

      final tflitePath = await apiService.downloadTFLitePackage(
        token,
        modelId,
        modelDir,
        imgsz: imgsz,
        onProgress: (stage, received, total) {
          if (!mounted) return;
          setState(() {
            _downloadStage[modelId] = stage;
            if (stage == 'exporting') {
              _downloadProgress[modelId] = 0.05;
            } else if (total > 0) {
              _downloadProgress[modelId] = 0.1 + 0.9 * (received / total);
            }
          });
        },
      );

      if (!mounted) return;
      setState(() {
        _downloadProgress.remove(modelId);
        _downloadStage.remove(modelId);
        _downloadedIds = {..._downloadedIds, modelId};
      });

      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: const Text('TFLite model downloaded'),
          action: SnackBarAction(
            label: 'Set Active',
            onPressed: () => _setActiveModel(modelId, tflitePath, displayName),
          ),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _downloadProgress.remove(modelId);
        _downloadStage.remove(modelId);
      });

      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Download failed: $e'),
          backgroundColor: Theme.of(context).colorScheme.error,
        ),
      );
    }
  }

  Future<void> _deleteLocalModel(String modelId, String displayName) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Remove Local Download'),
        content: Text(
          'Delete the on-device files for "$displayName"? You can re-download it later from the server.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(ctx).colorScheme.error,
              foregroundColor: Theme.of(ctx).colorScheme.onError,
            ),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Delete Local'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    final dir = Directory(await _modelDirPath(modelId));
    if (await dir.exists()) {
      await dir.delete(recursive: true);
    }

    if (_activeModelId == modelId) {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove('active_model_id');
      await prefs.remove('active_model_path');
      await prefs.remove('active_model_name');
    }

    if (!mounted) return;
    setState(() {
      _downloadedIds = _downloadedIds.where((id) => id != modelId).toSet();
      if (_activeModelId == modelId) {
        _activeModelId = null;
        _activeModelName = null;
      }
    });

    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('Removed local model files')),
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final activeBannerTitle = _activeModelName ??
        (_activeModelId != null
            ? _models
                .where((m) => m['id']?.toString() == _activeModelId)
                .map(_modelDisplayName)
                .firstOrNull
            : null) ??
        _activeModelId ??
        'Unknown';

    return Scaffold(
      appBar: AppBar(
        title: const Text('My Models'),
        actions: [
          IconButton(
            icon: const Icon(Icons.compare_arrows),
            onPressed: () {
              Navigator.of(context).push(
                MaterialPageRoute(
                  builder: (_) => const ModelComparisonScreen(),
                ),
              );
            },
            tooltip: 'Compare Models',
          ),
          IconButton(
            icon: const Icon(Icons.refresh),
            onPressed: _loadModels,
            tooltip: 'Refresh',
          ),
        ],
      ),
      body: Column(
        children: [
          if (_activeModelId != null)
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: scheme.primaryContainer,
                border: Border(
                  bottom: BorderSide(color: scheme.outlineVariant),
                ),
              ),
              child: Row(
                children: [
                  Icon(Icons.check_circle, color: scheme.onPrimaryContainer),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'Active Detection Model',
                          style: TextStyle(
                            fontWeight: FontWeight.bold,
                            color: scheme.onPrimaryContainer,
                          ),
                        ),
                        Text(
                          activeBannerTitle,
                          style: TextStyle(
                            fontSize: 12,
                            color: scheme.onPrimaryContainer,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          Expanded(
            child: _isLoading
                ? const Center(child: CircularProgressIndicator())
                : _error != null && _models.isEmpty
                    ? Center(
                        child: Padding(
                          padding: const EdgeInsets.all(24),
                          child: Column(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              Icon(
                                Icons.error_outline,
                                size: 64,
                                color: scheme.error,
                              ),
                              const SizedBox(height: 16),
                              Text('Error: $_error', textAlign: TextAlign.center),
                              const SizedBox(height: 16),
                              FilledButton(
                                onPressed: _loadModels,
                                child: const Text('Retry'),
                              ),
                            ],
                          ),
                        ),
                      )
                    : _models.isEmpty
                        ? Center(
                            child: Padding(
                              padding: const EdgeInsets.all(24),
                              child: Column(
                                mainAxisAlignment: MainAxisAlignment.center,
                                children: [
                                  Icon(
                                    Icons.cloud_off,
                                    size: 64,
                                    color: scheme.outline,
                                  ),
                                  const SizedBox(height: 16),
                                  const Text('No trained models yet'),
                                  const SizedBox(height: 8),
                                  Text(
                                    'Start a training job in a project to create a model.',
                                    textAlign: TextAlign.center,
                                    style: Theme.of(context).textTheme.bodySmall,
                                  ),
                                ],
                              ),
                            ),
                          )
                        : RefreshIndicator(
                            onRefresh: _loadModels,
                            child: ListView.builder(
                              padding: const EdgeInsets.all(16),
                              itemCount: _models.length,
                              itemBuilder: (context, index) {
                                final model = _models[index];
                                final modelId = model['id']?.toString() ?? '';
                                final modelName = _modelDisplayName(model);
                                final accuracy = _modelAccuracy(model);
                                final createdAt = _modelCreatedAt(model);
                                final isDownloading =
                                    _downloadProgress.containsKey(modelId);
                                final progress =
                                    _downloadProgress[modelId] ?? 0.0;
                                final downloadStage = _downloadStage[modelId];
                                final isActive = modelId == _activeModelId;
                                final isDownloaded =
                                    _downloadedIds.contains(modelId);

                                return Card(
                                  margin: const EdgeInsets.only(bottom: 12),
                                  color: isActive
                                      ? scheme.secondaryContainer
                                      : null,
                                  child: Column(
                                    children: [
                                      ListTile(
                                        leading: CircleAvatar(
                                          backgroundColor: isActive
                                              ? scheme.primary
                                              : scheme.surfaceContainerHighest,
                                          foregroundColor: isActive
                                              ? scheme.onPrimary
                                              : scheme.onSurface,
                                          child: Icon(
                                            isActive
                                                ? Icons.check_circle
                                                : (isDownloaded
                                                    ? Icons.offline_pin
                                                    : Icons.cloud_outlined),
                                          ),
                                        ),
                                        title: Text(modelName),
                                        subtitle: Column(
                                          crossAxisAlignment:
                                              CrossAxisAlignment.start,
                                          children: [
                                            const SizedBox(height: 4),
                                            Wrap(
                                              spacing: 6,
                                              runSpacing: 4,
                                              children: [
                                                _statusBadge(
                                                  context,
                                                  isDownloaded
                                                      ? 'Downloaded'
                                                      : 'Cloud only',
                                                  isDownloaded
                                                      ? scheme.primaryContainer
                                                      : scheme
                                                          .surfaceContainerHighest,
                                                  isDownloaded
                                                      ? scheme
                                                          .onPrimaryContainer
                                                      : scheme.onSurfaceVariant,
                                                ),
                                                if (isActive)
                                                  _statusBadge(
                                                    context,
                                                    'ACTIVE',
                                                    scheme.primary,
                                                    scheme.onPrimary,
                                                  ),
                                              ],
                                            ),
                                            const SizedBox(height: 4),
                                            Text(
                                              'mAP@50: ${(accuracy * 100).toStringAsFixed(1)}% · $createdAt',
                                              style: Theme.of(context)
                                                  .textTheme
                                                  .bodySmall,
                                            ),
                                            if (_modelClasses(model)
                                                .isNotEmpty) ...[
                                              const SizedBox(height: 6),
                                              Wrap(
                                                spacing: 4,
                                                runSpacing: 4,
                                                children: _modelClasses(model)
                                                    .map(
                                                      (c) => Chip(
                                                        label: Text(
                                                          c,
                                                          style:
                                                              const TextStyle(
                                                            fontSize: 11,
                                                          ),
                                                        ),
                                                        materialTapTargetSize:
                                                            MaterialTapTargetSize
                                                                .shrinkWrap,
                                                        visualDensity:
                                                            VisualDensity
                                                                .compact,
                                                        padding:
                                                            EdgeInsets.zero,
                                                      ),
                                                    )
                                                    .toList(),
                                              ),
                                            ],
                                          ],
                                        ),
                                        onTap: () async {
                                          await Navigator.of(context).push(
                                            MaterialPageRoute(
                                              builder: (_) =>
                                                  TrainingResultsScreen(
                                                jobId: modelId,
                                                jobName: modelName,
                                              ),
                                            ),
                                          );
                                          if (mounted) {
                                            refreshModels();
                                          }
                                        },
                                        trailing: isDownloading
                                            ? SizedBox(
                                                width: 60,
                                                child: FittedBox(
                                                  fit: BoxFit.scaleDown,
                                                  child: Column(
                                                    mainAxisSize:
                                                        MainAxisSize.min,
                                                    mainAxisAlignment:
                                                        MainAxisAlignment.center,
                                                    children: [
                                                      SizedBox(
                                                        width: 22,
                                                        height: 22,
                                                        child:
                                                            CircularProgressIndicator(
                                                          strokeWidth: 2.5,
                                                          value: progress > 0
                                                              ? progress
                                                              : null,
                                                        ),
                                                      ),
                                                      const SizedBox(height: 3),
                                                      Text(
                                                        downloadStage ==
                                                                'exporting'
                                                            ? 'Export…'
                                                            : '${(progress * 100).toInt()}%',
                                                        style: const TextStyle(
                                                          fontSize: 10,
                                                        ),
                                                      ),
                                                    ],
                                                  ),
                                                ),
                                              )
                                            : Row(
                                                mainAxisSize: MainAxisSize.min,
                                                children: [
                                                  if (!isDownloaded)
                                                    IconButton(
                                                      icon: const Icon(
                                                        Icons.download,
                                                      ),
                                                      onPressed: () =>
                                                          _downloadModel(model),
                                                      tooltip:
                                                          'Download TFLite Model',
                                                    )
                                                  else ...[
                                                    if (!isActive)
                                                      IconButton(
                                                        icon: const Icon(
                                                          Icons
                                                              .play_circle_outline,
                                                        ),
                                                        onPressed: () async {
                                                          final messenger =
                                                              ScaffoldMessenger
                                                                  .of(context);
                                                          final filePath =
                                                              await _modelTflitePath(
                                                            modelId,
                                                          );
                                                          if (File(filePath)
                                                              .existsSync()) {
                                                            await _setActiveModel(
                                                              modelId,
                                                              filePath,
                                                              modelName,
                                                            );
                                                          } else {
                                                            messenger
                                                                .showSnackBar(
                                                              const SnackBar(
                                                                content: Text(
                                                                  'Download model first',
                                                                ),
                                                              ),
                                                            );
                                                          }
                                                        },
                                                        tooltip:
                                                            'Set as Active',
                                                      ),
                                                    IconButton(
                                                      icon: const Icon(
                                                        Icons.delete_outline,
                                                      ),
                                                      onPressed: () =>
                                                          _deleteLocalModel(
                                                        modelId,
                                                        modelName,
                                                      ),
                                                      tooltip:
                                                          'Remove Local Download',
                                                    ),
                                                  ],
                                                ],
                                              ),
                                      ),
                                      if (isDownloading)
                                        Padding(
                                          padding: const EdgeInsets.fromLTRB(
                                            16,
                                            0,
                                            16,
                                            12,
                                          ),
                                          child: Column(
                                            crossAxisAlignment:
                                                CrossAxisAlignment.start,
                                            children: [
                                              Text(
                                                downloadStage == 'exporting'
                                                    ? 'Exporting to TFLite on server…'
                                                    : 'Downloading TFLite model…',
                                                style: Theme.of(context)
                                                    .textTheme
                                                    .bodySmall,
                                              ),
                                              const SizedBox(height: 4),
                                              LinearProgressIndicator(
                                                value: progress > 0
                                                    ? progress
                                                    : null,
                                              ),
                                            ],
                                          ),
                                        ),
                                    ],
                                  ),
                                );
                              },
                            ),
                          ),
          ),
        ],
      ),
    );
  }

  Widget _statusBadge(
    BuildContext context,
    String text,
    Color bg,
    Color fg,
  ) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Text(
        text,
        style: TextStyle(
          color: fg,
          fontSize: 10,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }
}
