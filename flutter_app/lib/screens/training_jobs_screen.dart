import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../providers/auth_provider.dart';
import '../services/api_service.dart';
import '../services/job_stream_service.dart';
import 'training_results_screen.dart';

class TrainingJobsScreen extends StatefulWidget {
  const TrainingJobsScreen({super.key});

  @override
  State<TrainingJobsScreen> createState() => _TrainingJobsScreenState();
}

class _TrainingJobsScreenState extends State<TrainingJobsScreen> {
  final ApiService _apiService = ApiService();
  final JobStreamService _jobStreamService = JobStreamService();

  List<Map<String, dynamic>> _jobs = [];
  bool _isLoading = true;
  String? _error;
  Timer? _fallbackPollTimer;
  final Map<String, StreamSubscription<JobProgressEvent>> _sseSubscriptions =
      {};
  final Map<String, Timer> _sseRetryTimers = {};
  final Set<String> _sseFailedJobs = {};

  @override
  void initState() {
    super.initState();
    _loadJobs();
  }

  @override
  void dispose() {
    _fallbackPollTimer?.cancel();
    for (final timer in _sseRetryTimers.values) {
      timer.cancel();
    }
    _sseRetryTimers.clear();
    _cancelAllSseStreams();
    _jobStreamService.dispose();
    super.dispose();
  }

  void _cancelAllSseStreams() {
    for (final subscription in _sseSubscriptions.values) {
      subscription.cancel();
    }
    _sseSubscriptions.clear();
  }

  Future<void> _loadJobs({bool silent = false}) async {
    if (!silent && mounted) {
      setState(() {
        _isLoading = _jobs.isEmpty;
        _error = null;
      });
    }

    try {
      final authProvider = Provider.of<AuthProvider>(context, listen: false);
      final token = authProvider.accessToken;

      if (token == null) {
        throw const ApiException('Not authenticated', statusCode: 401);
      }

      final jobs = await _apiService.getTrainingJobs(token);
      final normalized = jobs
          .map((j) => Map<String, dynamic>.from(j as Map))
          .toList();

      if (mounted) {
        setState(() {
          _jobs = normalized;
          _isLoading = false;
          _error = null;
        });
        _syncSseStreams(token);
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = e.toString();
          _isLoading = false;
        });
      }
    }
  }

  void _syncSseStreams(String token) {
    final activeJobIds = _jobs
        .where((job) => JobProgressEvent.isActiveStatus(_jobStatus(job)))
        .map((job) => job['id'].toString())
        .toSet();

    final staleIds = _sseSubscriptions.keys
        .where((id) => !activeJobIds.contains(id))
        .toList();
    for (final id in staleIds) {
      _sseSubscriptions.remove(id)?.cancel();
      _sseRetryTimers.remove(id)?.cancel();
      _sseFailedJobs.remove(id);
    }

    final staleTimers = _sseRetryTimers.keys
        .where((id) => !activeJobIds.contains(id))
        .toList();
    for (final id in staleTimers) {
      _sseRetryTimers.remove(id)?.cancel();
      _sseFailedJobs.remove(id);
    }

    for (final jobId in activeJobIds) {
      if (_sseSubscriptions.containsKey(jobId) ||
          _sseFailedJobs.contains(jobId)) {
        continue;
      }
      _startSseStream(jobId, token);
    }

    _updateFallbackPolling();
  }

  void _startSseStream(String jobId, String token) {
    final subscription =
        _jobStreamService.streamJobProgress(jobId, token).listen(
              _handleProgressEvent,
              onError: (err) => _handleSseDisconnect(jobId, err),
              onDone: () {
                _sseSubscriptions.remove(jobId);
                if (_sseFailedJobs.contains(jobId)) return;
                _loadJobs(silent: true);
              },
              cancelOnError: true,
            );

    _sseSubscriptions[jobId] = subscription;
  }

  void _handleProgressEvent(JobProgressEvent event) {
    if (!mounted || event.id.isEmpty) return;

    setState(() {
      final index = _jobs.indexWhere((job) => job['id'].toString() == event.id);
      if (index == -1) return;

      final current = Map<String, dynamic>.from(_jobs[index]);
      current['status'] = event.status;
      current['progress'] = event.progress;
      if (event.stage != null) {
        current['stage'] = event.stage;
      }
      if (event.metrics != null) {
        current['metrics_json'] = event.metrics;
      }
      if (event.errorMessage != null) {
        current['error_message'] = event.errorMessage;
      }
      _jobs[index] = current;
    });

    if (JobProgressEvent.isTerminalStatus(event.status)) {
      _sseSubscriptions.remove(event.id)?.cancel();
      _sseFailedJobs.remove(event.id);
      _updateFallbackPolling();
    }
  }

  Future<void> _handleSseDisconnect(String jobId, Object? err) async {
    _sseSubscriptions.remove(jobId)?.cancel();
    if (err is ApiException && err.statusCode == 401 && mounted) {
      await Provider.of<AuthProvider>(context, listen: false)
          .refreshAccessToken();
    }
    if (!mounted) return;
    _sseFailedJobs.add(jobId);
    _updateFallbackPolling();

    _sseRetryTimers.remove(jobId)?.cancel();
    _sseRetryTimers[jobId] = Timer(const Duration(seconds: 2), () {
      _sseRetryTimers.remove(jobId);
      if (!mounted || !_sseFailedJobs.contains(jobId)) return;
      final authProvider = Provider.of<AuthProvider>(context, listen: false);
      final retryToken = authProvider.accessToken;
      if (retryToken == null) return;

      Map<String, dynamic>? job;
      for (final item in _jobs) {
        if (item['id'].toString() == jobId) {
          job = item;
          break;
        }
      }
      if (job != null && JobProgressEvent.isActiveStatus(_jobStatus(job))) {
        _sseFailedJobs.remove(jobId);
        _startSseStream(jobId, retryToken);
        _updateFallbackPolling();
      }
    });
  }

  void _updateFallbackPolling() {
    final needsFallback = _sseFailedJobs.isNotEmpty ||
        _jobs.any((job) {
          final id = job['id'].toString();
          return JobProgressEvent.isActiveStatus(_jobStatus(job)) &&
              !_sseSubscriptions.containsKey(id);
        });

    if (needsFallback) {
      _fallbackPollTimer ??= Timer.periodic(
        const Duration(seconds: 10),
        (_) => _loadJobs(silent: true),
      );
      return;
    }

    _fallbackPollTimer?.cancel();
    _fallbackPollTimer = null;
  }

  Future<void> _cancelJob(String jobId) async {
    final token = Provider.of<AuthProvider>(context, listen: false).accessToken;
    try {
      await _apiService.cancelJob(token, jobId);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Job cancelled')),
      );
      await _loadJobs(silent: true);
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Failed to cancel job: $e')),
      );
    }
  }

  String _jobStatus(Map<String, dynamic> job) =>
      job['status']?.toString() ?? 'UNKNOWN';

  String _jobStage(Map<String, dynamic> job) =>
      job['stage']?.toString() ?? job['job_type']?.toString() ?? 'unknown';

  String _jobModelType(Map<String, dynamic> job) {
    final config = job['config_json'];
    if (config is Map) {
      final model = config['model'] ?? config['model_type'];
      if (model != null) return model.toString();
    }
    return _jobStage(job);
  }

  double _jobProgressValue(Map<String, dynamic> job) {
    final progress = job['progress'];
    if (progress is num) {
      return (progress / 100).clamp(0.0, 1.0);
    }
    return 0.0;
  }

  String? _jobProgressLabel(Map<String, dynamic> job) {
    final progress = job['progress'];
    if (progress is num) {
      return '${progress.toInt()}%';
    }
    return null;
  }

  double? _jobAccuracy(Map<String, dynamic> job) {
    final metricsJson = job['metrics_json'];
    if (metricsJson is Map) {
      final nested = metricsJson['metrics'];
      if (nested is Map) {
        final m = nested['mAP50'] ?? nested['map50'];
        if (m is num) return m.toDouble();
      }
      final top =
          metricsJson['mAP50'] ?? metricsJson['map50'] ?? metricsJson['accuracy'];
      if (top is num) return top.toDouble();
    }
    return null;
  }

  String? _jobError(Map<String, dynamic> job) {
    final err = job['error_message']?.toString();
    if (err != null && err.isNotEmpty) return err;
    final metricsJson = job['metrics_json'];
    if (metricsJson is Map && metricsJson['error'] != null) {
      return metricsJson['error'].toString();
    }
    return null;
  }

  bool _isActiveJob(Map<String, dynamic> job) =>
      JobProgressEvent.isActiveStatus(_jobStatus(job));

  bool _isCompletedTrainJob(Map<String, dynamic> job) {
    final status = _jobStatus(job).toUpperCase();
    return (status == 'SUCCESS' || status == 'COMPLETED') &&
        _jobStage(job).toLowerCase() == 'train';
  }

  Color _getStatusColor(String status) {
    switch (status.toUpperCase()) {
      case 'SUCCESS':
      case 'COMPLETED':
        return Colors.green;
      case 'RUNNING':
      case 'STARTED':
      case 'TRAINING':
        return Colors.blue;
      case 'FAILED':
      case 'ERROR':
        return Colors.red;
      case 'PENDING':
      case 'QUEUED':
        return Colors.orange;
      case 'CANCELLED':
        return Colors.grey;
      default:
        return Colors.grey;
    }
  }

  IconData _getStatusIcon(String status) {
    switch (status.toUpperCase()) {
      case 'SUCCESS':
      case 'COMPLETED':
        return Icons.check_circle;
      case 'RUNNING':
      case 'STARTED':
      case 'TRAINING':
        return Icons.play_circle;
      case 'FAILED':
      case 'ERROR':
        return Icons.error;
      case 'PENDING':
      case 'QUEUED':
        return Icons.schedule;
      case 'CANCELLED':
        return Icons.cancel;
      default:
        return Icons.help;
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(
        title: const Text('All Jobs'),
        actions: [
          IconButton(
            icon: const Icon(Icons.refresh),
            onPressed: _loadJobs,
            tooltip: 'Refresh',
          ),
        ],
      ),
      body: _isLoading && _jobs.isEmpty
          ? const Center(child: CircularProgressIndicator())
          : _error != null && _jobs.isEmpty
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
                          onPressed: _loadJobs,
                          child: const Text('Retry'),
                        ),
                      ],
                    ),
                  ),
                )
              : _jobs.isEmpty
                  ? Center(
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Icon(
                            Icons.cloud_queue,
                            size: 64,
                            color: scheme.outline,
                          ),
                          const SizedBox(height: 16),
                          const Text('No jobs yet'),
                          const SizedBox(height: 8),
                          Text(
                            'Create a project and start a render or training job.',
                            style: Theme.of(context).textTheme.bodySmall,
                          ),
                        ],
                      ),
                    )
                  : RefreshIndicator(
                      onRefresh: _loadJobs,
                      child: ListView.builder(
                        padding: const EdgeInsets.all(16),
                        itemCount: _jobs.length,
                        itemBuilder: (context, index) {
                          final job = _jobs[index];
                          final jobId = job['id']?.toString() ?? '';
                          final shortId =
                              jobId.length > 8 ? jobId.substring(0, 8) : jobId;
                          final status = _jobStatus(job);
                          final modelType = _jobModelType(job);
                          final stage = _jobStage(job);
                          final accuracy = _jobAccuracy(job);
                          final errorMsg = _jobError(job);
                          final createdAt = job['created_at']?.toString() ?? '';
                          final progress = _jobProgressValue(job);
                          final progressLabel = _jobProgressLabel(job);
                          final isActive = _isActiveJob(job);
                          final isLive = _sseSubscriptions.containsKey(jobId);

                          return Card(
                            margin: const EdgeInsets.only(bottom: 12),
                            child: Column(
                              children: [
                                ListTile(
                                  leading: CircleAvatar(
                                    backgroundColor: _getStatusColor(status),
                                    child: Icon(
                                      _getStatusIcon(status),
                                      color: Colors.white,
                                    ),
                                  ),
                                  title: Text(
                                    '${stage.toUpperCase()} · $shortId',
                                  ),
                                  subtitle: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text('Status: ${status.toUpperCase()}'),
                                      if (modelType != stage)
                                        Text('Model: $modelType'),
                                      if (isLive)
                                        Text(
                                          'Live SSE updates',
                                          style: TextStyle(
                                            fontSize: 12,
                                            color: scheme.primary,
                                          ),
                                        ),
                                      if (accuracy != null)
                                        Text(
                                          'mAP@50: ${(accuracy * 100).toStringAsFixed(1)}%',
                                        ),
                                      if (errorMsg != null)
                                        Text(
                                          errorMsg,
                                          maxLines: 2,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: 12,
                                            color: scheme.error,
                                          ),
                                        ),
                                      if (createdAt.length >= 10)
                                        Text(
                                          'Created: ${createdAt.substring(0, 10)}',
                                          style: const TextStyle(fontSize: 12),
                                        ),
                                    ],
                                  ),
                                  trailing: isActive
                                      ? IconButton(
                                          icon: const Icon(Icons.cancel_outlined),
                                          tooltip: 'Cancel Job',
                                          onPressed: () => _cancelJob(jobId),
                                        )
                                      : null,
                                ),
                                if (isActive)
                                  Padding(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 16,
                                      vertical: 8,
                                    ),
                                    child: Column(
                                      children: [
                                        LinearProgressIndicator(
                                          value: progress > 0 ? progress : null,
                                        ),
                                        if (progressLabel != null) ...[
                                          const SizedBox(height: 4),
                                          Text(
                                            progressLabel,
                                            style: Theme.of(context)
                                                .textTheme
                                                .bodySmall,
                                          ),
                                        ],
                                      ],
                                    ),
                                  ),
                                if (_isCompletedTrainJob(job))
                                  Padding(
                                    padding: const EdgeInsets.fromLTRB(
                                      16,
                                      0,
                                      16,
                                      12,
                                    ),
                                    child: Row(
                                      mainAxisAlignment: MainAxisAlignment.end,
                                      children: [
                                        FilledButton.tonalIcon(
                                          onPressed: () {
                                            Navigator.of(context).push(
                                              MaterialPageRoute(
                                                builder: (_) =>
                                                    TrainingResultsScreen(
                                                  jobId: jobId,
                                                  jobName:
                                                      '$modelType · $shortId',
                                                ),
                                              ),
                                            );
                                          },
                                          icon: const Icon(Icons.analytics),
                                          label: const Text('View Results'),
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
    );
  }
}
