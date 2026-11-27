import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../models/project.dart';
import '../providers/auth_provider.dart';
import '../services/api_service.dart';
import '../services/job_stream_service.dart';
import '../theme/app_theme.dart';
import 'training_results_screen.dart';

/// Project detail: live SSE pipeline (with polling fallback), class-map editor,
/// STEP manufacturing features summary, tappable full-screen previews, and
/// render/train launchers.
class ProjectDetailScreen extends StatefulWidget {
  final Project project;
  const ProjectDetailScreen({super.key, required this.project});

  @override
  State<ProjectDetailScreen> createState() => _ProjectDetailScreenState();
}

class _ProjectDetailScreenState extends State<ProjectDetailScreen> {
  final _api = ApiService();
  final _streamService = JobStreamService();

  late Project _project;
  List<Map<String, dynamic>> _jobs = [];
  List<String> _classNames = [];
  Map<String, int> _objectToClass = {};
  List<Map<String, dynamic>> _features = [];
  List<String> _previews = [];
  bool _previewsUseDatasetFallback = false;
  String? _previewJobId;
  bool _loading = true;
  String? _error;

  Timer? _fallbackPoll;
  final Map<String, StreamSubscription<JobProgressEvent>> _sseSubs = {};
  final Map<String, Timer> _sseRetryTimers = {};
  final Set<String> _sseFailed = {};

  // Adjustable job settings (defaults tuned for real runs).
  int _numRenders = 150;
  int _resolution = 640;
  int _samples = 32;
  int _epochs = 50;
  int _imgsz = 320;
  String _modelSize = 'yolo11n-seg.pt';

  @override
  void initState() {
    super.initState();
    _project = widget.project;
    _refresh();
  }

  @override
  void dispose() {
    _fallbackPoll?.cancel();
    for (final timer in _sseRetryTimers.values) {
      timer.cancel();
    }
    _sseRetryTimers.clear();
    for (final sub in _sseSubs.values) {
      sub.cancel();
    }
    _sseSubs.clear();
    _streamService.dispose();
    super.dispose();
  }

  String? get _currentToken =>
      mounted ? Provider.of<AuthProvider>(context, listen: false).accessToken : null;

  bool _isActive(dynamic status) =>
      JobProgressEvent.isActiveStatus(status?.toString() ?? '');

  Future<void> _refresh({bool silent = false}) async {
    final token = _currentToken;
    if (token == null) return;

    if (!silent && mounted) {
      setState(() {
        _loading = _jobs.isEmpty;
        _error = null;
      });
    }

    try {
      final jobsFuture = _api.getTrainingJobs(token, _project.id);
      final classMapFuture = _api.getProjectClassMap(token, _project.id);
      final featuresFuture = _api.getProjectFeatures(token, _project.id);

      final jobs = await jobsFuture;
      Map<String, dynamic>? classMap;
      try {
        classMap = await classMapFuture;
      } catch (_) {}
      Map<String, dynamic>? featuresResp;
      try {
        featuresResp = await featuresFuture;
      } catch (_) {}

      final jobList = jobs
          .map((j) => Map<String, dynamic>.from(j as Map))
          .toList()
        ..sort(
          (a, b) => (b['created_at'] ?? '')
              .toString()
              .compareTo((a['created_at'] ?? '').toString()),
        );

      Map<String, dynamic>? latestRender;
      for (final j in jobList) {
        if (j['stage'] == 'render' && j['status'] == 'SUCCESS') {
          latestRender = j;
          break;
        }
      }

      var previews = _previews;
      var previewsUseDatasetFallback = _previewsUseDatasetFallback;
      var previewJob = _previewJobId;
      var classes = _classNames;
      var objToClass = _objectToClass;

      if (classMap != null) {
        if (classMap['class_names'] is List) {
          classes = (classMap['class_names'] as List).map((e) => '$e').toList();
        }
        if (classMap['object_to_class'] is Map) {
          objToClass = (classMap['object_to_class'] as Map).map(
            (k, v) => MapEntry(
              k.toString(),
              v is num ? v.toInt() : (int.tryParse(v.toString()) ?? 0),
            ),
          );
        }
      }

      if (latestRender != null &&
          (latestRender['id'] != _previewJobId || _previews.isEmpty)) {
        previewJob = latestRender['id'].toString();
        previewsUseDatasetFallback = false;
        try {
          previews = await _api.getJobPreviews(token, previewJob);
        } catch (_) {
          previews = [];
        }
        if (previews.isEmpty) {
          try {
            final info = await _api.getDatasetInfo(token, previewJob);
            final count = (info?['images_generated'] as num?)?.toInt() ?? 0;
            if (count > 0) {
              final capped = count > 8 ? 8 : count;
              previews = List.generate(capped, (i) => 'frame_${i + 1}.png');
              previewsUseDatasetFallback = true;
            }
          } catch (_) {}
        }
        if (classes.isEmpty) {
          final m = latestRender['metrics_json'];
          if (m is Map && m['class_names'] is List) {
            classes = (m['class_names'] as List).map((e) => '$e').toList();
          }
        }
      }

      var features = _features;
      if (featuresResp != null && featuresResp['features'] is List) {
        features = (featuresResp['features'] as List)
            .map((e) => Map<String, dynamic>.from(e as Map))
            .toList();
        if (classes.isEmpty && featuresResp['class_names'] is List) {
          classes =
              (featuresResp['class_names'] as List).map((e) => '$e').toList();
        }
      }

      if (!mounted) return;
      setState(() {
        _jobs = jobList;
        _previews = previews;
        _previewsUseDatasetFallback = previewsUseDatasetFallback;
        _previewJobId = previewJob;
        _classNames = classes;
        _objectToClass = objToClass;
        _features = features;
        _loading = false;
        _error = null;
      });
      _syncSseStreams();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = e.toString();
      });
    }
  }

  void _syncSseStreams() {
    final token = _currentToken;
    if (token == null) return;

    final activeIds = _jobs
        .where((j) => _isActive(j['status']))
        .map((j) => j['id'].toString())
        .toSet();

    final staleIds =
        _sseSubs.keys.where((id) => !activeIds.contains(id)).toList();
    for (final id in staleIds) {
      _sseSubs.remove(id)?.cancel();
      _sseRetryTimers.remove(id)?.cancel();
      _sseFailed.remove(id);
    }

    final staleTimers =
        _sseRetryTimers.keys.where((id) => !activeIds.contains(id)).toList();
    for (final id in staleTimers) {
      _sseRetryTimers.remove(id)?.cancel();
      _sseFailed.remove(id);
    }

    for (final jobId in activeIds) {
      if (_sseSubs.containsKey(jobId) || _sseFailed.contains(jobId)) continue;
      _startSseStream(jobId, token);
    }

    _updateFallbackPolling();
  }

  void _startSseStream(String jobId, String token) {
    final sub = _streamService.streamJobProgress(jobId, token).listen(
      _handleProgressEvent,
      onError: (err) async {
        _sseSubs.remove(jobId)?.cancel();
        if (err is ApiException && err.statusCode == 401 && mounted) {
          await Provider.of<AuthProvider>(context, listen: false)
              .refreshAccessToken();
        }
        if (!mounted) return;
        _sseFailed.add(jobId);
        _updateFallbackPolling();
        _sseRetryTimers.remove(jobId)?.cancel();
        _sseRetryTimers[jobId] = Timer(const Duration(seconds: 3), () {
          _sseRetryTimers.remove(jobId);
          if (!mounted || !_sseFailed.contains(jobId)) return;
          final freshToken = _currentToken;
          if (freshToken == null) return;
          final stillActive = _jobs.any(
            (j) => j['id'].toString() == jobId && _isActive(j['status']),
          );
          if (stillActive) {
            _sseFailed.remove(jobId);
            _startSseStream(jobId, freshToken);
            _updateFallbackPolling();
          }
        });
      },
      onDone: () {
        _sseSubs.remove(jobId);
        if (!_sseFailed.contains(jobId) && mounted) {
          _refresh(silent: true);
        }
      },
      cancelOnError: true,
    );
    _sseSubs[jobId] = sub;
  }

  void _handleProgressEvent(JobProgressEvent event) {
    if (!mounted || event.id.isEmpty) return;

    setState(() {
      final idx = _jobs.indexWhere((j) => j['id'].toString() == event.id);
      if (idx == -1) return;
      final updated = Map<String, dynamic>.from(_jobs[idx]);
      updated['status'] = event.status;
      updated['progress'] = event.progress;
      if (event.stage != null) updated['stage'] = event.stage;
      if (event.metrics != null) updated['metrics_json'] = event.metrics;
      if (event.errorMessage != null) {
        updated['error_message'] = event.errorMessage;
      }
      _jobs[idx] = updated;
    });

    if (JobProgressEvent.isTerminalStatus(event.status)) {
      _sseSubs.remove(event.id)?.cancel();
      _sseRetryTimers.remove(event.id)?.cancel();
      _sseFailed.remove(event.id);
      _updateFallbackPolling();
      _refresh(silent: true);
    }
  }

  void _updateFallbackPolling() {
    final needsPoll = _sseFailed.isNotEmpty ||
        _jobs.any(
          (j) =>
              _isActive(j['status']) && !_sseSubs.containsKey(j['id'].toString()),
        );

    if (needsPoll) {
      _fallbackPoll ??= Timer.periodic(
        const Duration(seconds: 6),
        (_) => _refresh(silent: true),
      );
    } else {
      _fallbackPoll?.cancel();
      _fallbackPoll = null;
    }
  }

  Future<void> _startJob(String type, Map<String, dynamic> config) async {
    final token = _currentToken;
    if (token == null) return;
    try {
      await _api.createJob(
        token: token,
        projectId: _project.id,
        jobType: type,
        config: config,
      );
      await _refresh(silent: true);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              '${type == 'render' ? 'Render' : 'Training'} started',
            ),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Failed: $e')),
        );
      }
    }
  }

  Future<void> _cancelJob(String jobId) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Cancel Job'),
        content: const Text('Stop this running job?'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Keep Running'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(ctx).colorScheme.error,
              foregroundColor: Theme.of(ctx).colorScheme.onError,
            ),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Cancel Job'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    final token = _currentToken;
    if (token == null) return;
    try {
      await _api.cancelJob(token, jobId);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Job cancelled')),
      );
      await _refresh(silent: true);
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Failed to cancel job: $e')),
      );
    }
  }

  Future<void> _editClassMap() async {
    final entries = <MapEntry<String, int>>[];
    if (_objectToClass.isNotEmpty) {
      entries.addAll(_objectToClass.entries);
    } else {
      for (var i = 0; i < _classNames.length; i++) {
        entries.add(MapEntry(_classNames[i], i));
      }
    }

    final mappingLines = entries
        .map((e) => '${e.key}: ${e.value}')
        .join('\n');

    final result = await showDialog<(String, String)>(
      context: context,
      builder: (_) => _EditClassMapDialog(
        initialNames: _classNames.join(', '),
        initialMapping: mappingLines,
      ),
    );

    if (result == null || !mounted) return;
    final (rawNames, rawMap) = result;

    final parsedNames = rawNames
        .split(',')
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList();

    final parsedObjMap = <String, int>{};
    for (final line in rawMap.split('\n')) {
      final trimmed = line.trim();
      if (trimmed.isEmpty || !trimmed.contains(':')) continue;
      final parts = trimmed.split(':');
      final obj = parts.first.trim();
      final idx = int.tryParse(parts.sublist(1).join(':').trim());
      if (obj.isNotEmpty && idx != null && idx >= 0) {
        parsedObjMap[obj] = idx;
      }
    }

    if (parsedObjMap.isEmpty && parsedNames.isNotEmpty) {
      for (var i = 0; i < parsedNames.length; i++) {
        parsedObjMap[parsedNames[i]] = i;
      }
    }

    if (parsedObjMap.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Provide at least one object mapping.')),
      );
      return;
    }

    final payload = <String, dynamic>{
      'object_to_class': parsedObjMap,
      if (parsedNames.isNotEmpty) 'class_names': parsedNames,
    };

    try {
      await _api.setProjectClassMap(_currentToken, _project.id, payload);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Class map updated')),
      );
      await _refresh(silent: true);
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Failed to save class map: $e')),
      );
    }
  }

  Future<void> _editProjectMetadata() async {
    final result = await showDialog<(String, String)>(
      context: context,
      builder: (_) => _EditProjectMetadataDialog(
        initialName: _project.name,
        initialDescription: _project.description ?? '',
      ),
    );

    if (result == null || !mounted) return;
    final (newName, newDesc) = result;
    if (newName.isEmpty) return;

    try {
      final updated = await _api.updateProject(
        _currentToken,
        _project.id,
        name: newName,
        description: newDesc,
      );
      if (!mounted) return;
      setState(() => _project = Project.fromJson(updated));
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Project updated')),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Failed to update project: $e')),
      );
    }
  }

  Future<void> _deleteProject() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Delete Project'),
        content: Text('Delete "${_project.name}" permanently?'),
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
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    try {
      await _api.deleteProject(_currentToken, _project.id);
      if (!mounted) return;
      Navigator.of(context).pop(true);
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Failed to delete project: $e')),
      );
    }
  }

  String _previewUrlFor(int index) {
    if (_previewsUseDatasetFallback) {
      return _api.datasetPreviewUrl(_previewJobId!, imageIndex: index);
    }
    return _api.jobPreviewUrl(_previewJobId!, _previews[index]);
  }

  void _openPreviewViewer(int initialIndex) {
    final token = _currentToken;
    if (token == null || _previewJobId == null) return;

    showDialog(
      context: context,
      builder: (ctx) => _PreviewGalleryDialog(
        urls: List.generate(_previews.length, _previewUrlFor),
        titles: _previews,
        initialIndex: initialIndex,
        headers: {'Authorization': 'Bearer $token'},
      ),
    );
  }

  void _showRenderSheet() {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => StatefulBuilder(
        builder: (ctx, setSheet) => SingleChildScrollView(
          padding: EdgeInsets.fromLTRB(
            AppTheme.s4,
            0,
            AppTheme.s4,
            MediaQuery.of(ctx).viewInsets.bottom + AppTheme.s5,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Render settings',
                style: Theme.of(ctx).textTheme.titleLarge,
              ),
              const SizedBox(height: AppTheme.s4),
              _sliderTile(
                ctx,
                'Training images',
                _numRenders,
                20,
                500,
                20,
                (v) => setSheet(() => _numRenders = v),
              ),
              _segTile(
                ctx,
                'Resolution',
                _resolution,
                const [320, 640, 960],
                (v) => setSheet(() => _resolution = v),
              ),
              _sliderTile(
                ctx,
                'EEVEE samples',
                _samples,
                8,
                96,
                8,
                (v) => setSheet(() => _samples = v),
              ),
              const SizedBox(height: AppTheme.s2),
              Text(
                'More images and samples produce stronger models with longer render time.',
                style: Theme.of(ctx).textTheme.bodySmall,
              ),
              const SizedBox(height: AppTheme.s4),
              SizedBox(
                width: double.infinity,
                child: FilledButton.icon(
                  icon: const Icon(Icons.movie_filter),
                  label: Text('Start render · $_numRenders images'),
                  onPressed: () {
                    Navigator.pop(ctx);
                    _startJob('render', {
                      'num_renders': _numRenders,
                      'resolution_x': _resolution,
                      'resolution_y': _resolution,
                      'eevee_samples': _samples,
                    });
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _showTrainSheet() {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => StatefulBuilder(
        builder: (ctx, setSheet) => SingleChildScrollView(
          padding: EdgeInsets.fromLTRB(
            AppTheme.s4,
            0,
            AppTheme.s4,
            MediaQuery.of(ctx).viewInsets.bottom + AppTheme.s5,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Training settings',
                style: Theme.of(ctx).textTheme.titleLarge,
              ),
              const SizedBox(height: AppTheme.s4),
              Padding(
                padding: const EdgeInsets.only(bottom: AppTheme.s3),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text('Model'),
                    const SizedBox(height: AppTheme.s2),
                    SizedBox(
                      width: double.infinity,
                      child: SegmentedButton<String>(
                        segments: const [
                          ButtonSegment(
                            value: 'yolo11n-seg.pt',
                            label: Text('Nano'),
                          ),
                          ButtonSegment(
                            value: 'yolo11s-seg.pt',
                            label: Text('Small'),
                          ),
                          ButtonSegment(
                            value: 'yolo11m-seg.pt',
                            label: Text('Med'),
                          ),
                        ],
                        selected: {_modelSize},
                        onSelectionChanged: (s) =>
                            setSheet(() => _modelSize = s.first),
                      ),
                    ),
                  ],
                ),
              ),
              _sliderTile(
                ctx,
                'Epochs',
                _epochs,
                10,
                200,
                10,
                (v) => setSheet(() => _epochs = v),
              ),
              _segTile(
                ctx,
                'Image size',
                _imgsz,
                const [320, 640],
                (v) => setSheet(() => _imgsz = v),
              ),
              const SizedBox(height: AppTheme.s2),
              Text(
                'Device is auto-selected by the server (CUDA / MPS / CPU). '
                'Larger image sizes are more accurate but slower on-device.',
                style: Theme.of(ctx).textTheme.bodySmall,
              ),
              const SizedBox(height: AppTheme.s4),
              SizedBox(
                width: double.infinity,
                child: FilledButton.icon(
                  icon: const Icon(Icons.model_training),
                  label: Text('Start training · $_epochs epochs'),
                  onPressed: () {
                    Navigator.pop(ctx);
                    // Do not hardcode device='cpu'; allow backend auto-detection.
                    _startJob('train', {
                      'model': _modelSize,
                      'epochs': _epochs,
                      'imgsz': _imgsz,
                    });
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _sliderTile(
    BuildContext ctx,
    String label,
    int value,
    int min,
    int max,
    int step,
    ValueChanged<int> onChanged,
  ) {
    final divisions = ((max - min) / step).round();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(child: Text(label)),
            Text(
              '$value',
              style: Theme.of(ctx)
                  .textTheme
                  .titleMedium
                  ?.copyWith(fontWeight: FontWeight.w600),
            ),
          ],
        ),
        Slider(
          value: value.toDouble(),
          min: min.toDouble(),
          max: max.toDouble(),
          divisions: divisions,
          label: '$value',
          onChanged: (v) => onChanged((v / step).round() * step),
        ),
      ],
    );
  }

  Widget _segTile(
    BuildContext ctx,
    String label,
    int value,
    List<int> options,
    ValueChanged<int> onChanged,
  ) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: AppTheme.s2),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label),
          const SizedBox(height: AppTheme.s2),
          SizedBox(
            width: double.infinity,
            child: SegmentedButton<int>(
              segments: options
                  .map((o) => ButtonSegment(value: o, label: Text('$o')))
                  .toList(),
              selected: {value},
              onSelectionChanged: (s) => onChanged(s.first),
            ),
          ),
        ],
      ),
    );
  }

  bool get _hasSuccessfulRender =>
      _jobs.any((j) => j['stage'] == 'render' && j['status'] == 'SUCCESS');

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(
        title: Text(_project.name),
        actions: [
          IconButton(
            icon: const Icon(Icons.refresh),
            tooltip: 'Refresh',
            onPressed: _refresh,
          ),
          PopupMenuButton<String>(
            onSelected: (v) {
              if (v == 'edit') _editProjectMetadata();
              if (v == 'classes') _editClassMap();
              if (v == 'delete') _deleteProject();
            },
            itemBuilder: (_) => const [
              PopupMenuItem(value: 'edit', child: Text('Edit project')),
              PopupMenuItem(value: 'classes', child: Text('Edit class map')),
              PopupMenuItem(value: 'delete', child: Text('Delete project')),
            ],
          ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : RefreshIndicator(
              onRefresh: _refresh,
              child: ListView(
                padding: const EdgeInsets.all(AppTheme.s4),
                children: [
                  if (_error != null) ...[
                    Card(
                      color: scheme.errorContainer,
                      child: ListTile(
                        leading: Icon(
                          Icons.error_outline,
                          color: scheme.onErrorContainer,
                        ),
                        title: Text(
                          _error!,
                          style: TextStyle(color: scheme.onErrorContainer),
                        ),
                        trailing: TextButton(
                          onPressed: _refresh,
                          child: const Text('Retry'),
                        ),
                      ),
                    ),
                    const SizedBox(height: AppTheme.s4),
                  ],
                  _actions(),
                  const SizedBox(height: AppTheme.s5),
                  Row(
                    children: [
                      Expanded(child: _sectionTitle('Classes')),
                      TextButton.icon(
                        onPressed: _editClassMap,
                        icon: const Icon(Icons.edit_outlined, size: 18),
                        label: const Text('Edit'),
                      ),
                    ],
                  ),
                  if (_classNames.isNotEmpty)
                    _classChips()
                  else
                    Text(
                      'Auto-detected from CAD/3D objects during render (or tap Edit to customize).',
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  const SizedBox(height: AppTheme.s5),
                  if (_features.isNotEmpty) ...[
                    _sectionTitle(
                      'Recognized STEP features (${_features.length})',
                    ),
                    _featuresSummary(),
                    const SizedBox(height: AppTheme.s5),
                  ],
                  if (_previews.isNotEmpty) ...[
                    _sectionTitle('Dataset preview (tap to zoom)'),
                    _previewGrid(),
                    const SizedBox(height: AppTheme.s5),
                  ],
                  _sectionTitle('Pipeline'),
                  if (_jobs.isEmpty)
                    const Padding(
                      padding: EdgeInsets.symmetric(vertical: AppTheme.s4),
                      child: Text(
                        'No jobs yet. Start a render to generate synthetic training data.',
                      ),
                    )
                  else
                    ..._jobs.map(_jobCard),
                ],
              ),
            ),
    );
  }

  Widget _actions() {
    return Row(
      children: [
        Expanded(
          child: FilledButton.icon(
            onPressed: _showRenderSheet,
            icon: const Icon(Icons.movie_filter),
            label: const Text('Render'),
          ),
        ),
        const SizedBox(width: AppTheme.s3),
        Expanded(
          child: FilledButton.tonalIcon(
            onPressed: _hasSuccessfulRender ? _showTrainSheet : null,
            icon: const Icon(Icons.model_training),
            label: const Text('Train'),
          ),
        ),
      ],
    );
  }

  Widget _sectionTitle(String t) => Padding(
        padding: const EdgeInsets.only(bottom: AppTheme.s2),
        child: Text(t, style: Theme.of(context).textTheme.titleMedium),
      );

  Widget _classChips() => Wrap(
        spacing: AppTheme.s2,
        runSpacing: AppTheme.s2,
        children: _classNames
            .map(
              (c) => Chip(
                label: Text(c),
                visualDensity: VisualDensity.compact,
              ),
            )
            .toList(),
      );

  Widget _featuresSummary() {
    final counts = <String, int>{};
    for (final f in _features) {
      final type = (f['feature_type'] ?? 'feature').toString();
      counts[type] = (counts[type] ?? 0) + 1;
    }
    return Wrap(
      spacing: AppTheme.s2,
      runSpacing: AppTheme.s2,
      children: counts.entries
          .map(
            (e) => Chip(
              avatar: const Icon(Icons.precision_manufacturing, size: 16),
              label: Text('${e.key}: ${e.value}'),
              visualDensity: VisualDensity.compact,
            ),
          )
          .toList(),
    );
  }

  Widget _previewGrid() {
    final token = _currentToken;
    final headers =
        token != null ? {'Authorization': 'Bearer $token'} : <String, String>{};
    return SizedBox(
      height: 110,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        itemCount: _previews.length,
        separatorBuilder: (_, _) => const SizedBox(width: AppTheme.s2),
        itemBuilder: (_, i) {
          final url = _previewUrlFor(i);
          return InkWell(
            onTap: () => _openPreviewViewer(i),
            borderRadius: BorderRadius.circular(AppTheme.s2),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(AppTheme.s2),
              child: Image.network(
                url,
                headers: headers,
                width: 150,
                fit: BoxFit.cover,
                errorBuilder: (_, _, _) => Container(
                  width: 150,
                  color: Theme.of(context).colorScheme.surfaceContainerHighest,
                  child: const Icon(Icons.broken_image),
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _jobCard(Map<String, dynamic> j) {
    final jobId = (j['id'] ?? '').toString();
    final stage = (j['stage'] ?? 'job').toString();
    final status = (j['status'] ?? '').toString();
    final progress =
        (j['progress'] is num) ? (j['progress'] as num).toInt() : 0;
    final active = _isActive(status);
    final isLive = _sseSubs.containsKey(jobId);

    Color statusColor;
    switch (status.toUpperCase()) {
      case 'SUCCESS':
        statusColor = Colors.green;
      case 'FAILED':
        statusColor = Theme.of(context).colorScheme.error;
      case 'CANCELLED':
        statusColor = Theme.of(context).colorScheme.outline;
      default:
        statusColor = Theme.of(context).colorScheme.primary;
    }

    final metrics = j['metrics_json'];
    final errorMsg = j['error_message']?.toString() ??
        (metrics is Map ? metrics['error']?.toString() : null);
    final isCompletedTrain =
        stage == 'train' && status.toUpperCase() == 'SUCCESS';

    return Card(
      margin: const EdgeInsets.only(bottom: AppTheme.s3),
      child: Padding(
        padding: const EdgeInsets.all(AppTheme.s4),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(
                  stage == 'render'
                      ? Icons.movie_filter
                      : Icons.model_training,
                  size: 20,
                ),
                const SizedBox(width: AppTheme.s2),
                Text(
                  stage.isEmpty
                      ? 'Job'
                      : stage[0].toUpperCase() + stage.substring(1),
                  style: Theme.of(context).textTheme.titleSmall,
                ),
                if (isLive) ...[
                  const SizedBox(width: AppTheme.s2),
                  Icon(
                    Icons.circle,
                    size: 8,
                    color: Theme.of(context).colorScheme.primary,
                  ),
                ],
                const Spacer(),
                Text(
                  status,
                  style: TextStyle(
                    color: statusColor,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ),
            if (active) ...[
              const SizedBox(height: AppTheme.s3),
              LinearProgressIndicator(
                value: progress > 0 ? progress / 100 : null,
              ),
              const SizedBox(height: AppTheme.s1),
              Row(
                children: [
                  Text(
                    '$progress%${isLive ? " · Live" : ""}',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                  const Spacer(),
                  TextButton.icon(
                    onPressed: () => _cancelJob(jobId),
                    icon: const Icon(Icons.cancel_outlined, size: 16),
                    label: const Text('Cancel'),
                  ),
                ],
              ),
            ],
            if (status.toUpperCase() == 'FAILED' &&
                errorMsg != null &&
                errorMsg.isNotEmpty) ...[
              const SizedBox(height: AppTheme.s2),
              Text(
                errorMsg,
                style: TextStyle(
                  color: Theme.of(context).colorScheme.error,
                  fontSize: 12,
                ),
                maxLines: 4,
                overflow: TextOverflow.ellipsis,
              ),
            ],
            if (isCompletedTrain) ...[
              const SizedBox(height: AppTheme.s3),
              Align(
                alignment: Alignment.centerRight,
                child: FilledButton.tonalIcon(
                  onPressed: () {
                    Navigator.of(context).push(
                      MaterialPageRoute(
                        builder: (_) => TrainingResultsScreen(
                          jobId: jobId,
                          jobName: '${_project.name} · Train',
                        ),
                      ),
                    );
                  },
                  icon: const Icon(Icons.analytics_outlined, size: 18),
                  label: const Text('View Metrics & Export'),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _PreviewGalleryDialog extends StatefulWidget {
  final List<String> urls;
  final List<String> titles;
  final int initialIndex;
  final Map<String, String> headers;

  const _PreviewGalleryDialog({
    required this.urls,
    required this.titles,
    required this.initialIndex,
    required this.headers,
  });

  @override
  State<_PreviewGalleryDialog> createState() => _PreviewGalleryDialogState();
}

class _PreviewGalleryDialogState extends State<_PreviewGalleryDialog> {
  late int _index;

  @override
  void initState() {
    super.initState();
    _index = widget.initialIndex;
  }

  @override
  Widget build(BuildContext context) {
    return Dialog.fullscreen(
      child: Scaffold(
        appBar: AppBar(
          title: Text(
            '${widget.titles[_index]} (${_index + 1}/${widget.urls.length})',
          ),
          leading: IconButton(
            icon: const Icon(Icons.close),
            onPressed: () => Navigator.of(context).pop(),
          ),
        ),
        body: Stack(
          children: [
            Center(
              child: InteractiveViewer(
                minScale: 0.8,
                maxScale: 5.0,
                child: Image.network(
                  widget.urls[_index],
                  headers: widget.headers,
                  fit: BoxFit.contain,
                  errorBuilder: (_, _, _) =>
                      const Icon(Icons.broken_image, size: 64),
                ),
              ),
            ),
            if (_index > 0)
              Positioned(
                left: 12,
                top: 0,
                bottom: 0,
                child: Center(
                  child: IconButton.filledTonal(
                    icon: const Icon(Icons.chevron_left),
                    onPressed: () => setState(() => _index--),
                  ),
                ),
              ),
            if (_index < widget.urls.length - 1)
              Positioned(
                right: 12,
                top: 0,
                bottom: 0,
                child: Center(
                  child: IconButton.filledTonal(
                    icon: const Icon(Icons.chevron_right),
                    onPressed: () => setState(() => _index++),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _EditClassMapDialog extends StatefulWidget {
  final String initialNames;
  final String initialMapping;

  const _EditClassMapDialog({
    required this.initialNames,
    required this.initialMapping,
  });

  @override
  State<_EditClassMapDialog> createState() => _EditClassMapDialogState();
}

class _EditClassMapDialogState extends State<_EditClassMapDialog> {
  late final TextEditingController _namesController;
  late final TextEditingController _mapController;

  @override
  void initState() {
    super.initState();
    _namesController = TextEditingController(text: widget.initialNames);
    _mapController = TextEditingController(text: widget.initialMapping);
  }

  @override
  void dispose() {
    _namesController.dispose();
    _mapController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Edit Class Map'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Comma-separated class names (index 0, 1, 2…):',
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(height: 6),
            TextField(
              controller: _namesController,
              decoration: const InputDecoration(
                labelText: 'Class Names',
                hintText: 'housing, shaft, bolt',
              ),
            ),
            const SizedBox(height: 16),
            Text(
              'Object-to-class index mapping (one per line: object_name: index):',
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(height: 6),
            TextField(
              controller: _mapController,
              maxLines: 6,
              decoration: const InputDecoration(
                labelText: 'Object Mapping',
                hintText: 'gear_housing: 0\nshaft: 1',
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () =>
              Navigator.pop(context, (_namesController.text, _mapController.text)),
          child: const Text('Save'),
        ),
      ],
    );
  }
}

class _EditProjectMetadataDialog extends StatefulWidget {
  final String initialName;
  final String initialDescription;

  const _EditProjectMetadataDialog({
    required this.initialName,
    required this.initialDescription,
  });

  @override
  State<_EditProjectMetadataDialog> createState() =>
      _EditProjectMetadataDialogState();
}

class _EditProjectMetadataDialogState
    extends State<_EditProjectMetadataDialog> {
  final _formKey = GlobalKey<FormState>();
  late final TextEditingController _nameCtrl;
  late final TextEditingController _descCtrl;

  @override
  void initState() {
    super.initState();
    _nameCtrl = TextEditingController(text: widget.initialName);
    _descCtrl = TextEditingController(text: widget.initialDescription);
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    _descCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Edit Project'),
      content: SingleChildScrollView(
        child: Form(
          key: _formKey,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextFormField(
                controller: _nameCtrl,
                decoration: const InputDecoration(labelText: 'Project Name'),
                validator: (v) =>
                    (v == null || v.trim().isEmpty) ? 'Enter a project name' : null,
              ),
              const SizedBox(height: 12),
              TextFormField(
                controller: _descCtrl,
                decoration: const InputDecoration(labelText: 'Description'),
                maxLines: 3,
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () {
            if (_formKey.currentState!.validate()) {
              Navigator.pop(context, (
                _nameCtrl.text.trim(),
                _descCtrl.text.trim(),
              ));
            }
          },
          child: const Text('Save'),
        ),
      ],
    );
  }
}
