import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:dio/dio.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:yolo_vision_app/main.dart';
import 'package:yolo_vision_app/models/auth_token.dart';
import 'package:yolo_vision_app/models/project.dart';
import 'package:yolo_vision_app/providers/auth_provider.dart';
import 'package:yolo_vision_app/screens/app_shell.dart';
import 'package:yolo_vision_app/screens/detection_screen.dart';
import 'package:yolo_vision_app/screens/login_screen.dart';
import 'package:yolo_vision_app/screens/model_comparison_screen.dart';
import 'package:yolo_vision_app/screens/models_screen.dart';
import 'package:yolo_vision_app/screens/new_project_screen.dart';
import 'package:yolo_vision_app/screens/project_detail_screen.dart';
import 'package:yolo_vision_app/screens/training_results_screen.dart';
import 'package:yolo_vision_app/services/api_service.dart';
import 'package:yolo_vision_app/services/job_stream_service.dart';
import 'package:yolo_vision_app/services/yolo_service.dart';
import 'package:yolo_vision_app/utils/api_config.dart';
import 'package:yolo_vision_app/widgets/detection_overlay.dart';

/// Valid 1x1 transparent PNG bytes returned for preview images.
final Uint8List _kPng1x1 = Uint8List.fromList(const <int>[
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
  0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
  0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
  0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
  0x89, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41,
  0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
  0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00,
  0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE,
  0x42, 0x60, 0x82,
]);

/// Realistic TFLite flatbuffer header + dummy payload bytes.
final Uint8List _kFakeTfliteBytes = Uint8List.fromList(<int>[
  0x1C, 0x00, 0x00, 0x00, // root table offset
  0x54, 0x46, 0x4C, 0x33, // "TFL3" file identifier
  ...List<int>.filled(256, 0x42),
]);

/// Fake [FilePicker] returning a pre-configured file path on disk.
class _FakeFilePicker extends FilePicker {
  final File fileToReturn;

  _FakeFilePicker(this.fileToReturn);

  @override
  Future<FilePickerResult?> pickFiles({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    @Deprecated(
      'allowCompression is deprecated and has no effect. Use compressionQuality instead.',
    )
    bool allowCompression = false,
    int compressionQuality = 0,
    bool allowMultiple = false,
    bool withData = false,
    bool withReadStream = false,
    bool lockParentWindow = false,
    bool readSequential = false,
  }) async {
    final name = fileToReturn.path.split(Platform.pathSeparator).last;
    final size = fileToReturn.lengthSync();
    return FilePickerResult([
      PlatformFile(
        name: name,
        path: fileToReturn.path,
        size: size,
      ),
    ]);
  }
}

/// Stateful mock mirroring the finalized FastAPI backend contract across
/// REST (`http.Client`), SSE (`GET /jobs/{id}/stream`), Dio multipart/download,
/// and `Image.network` preview requests.
class _StatefulMockBackend {
  static const String userId = '11111111-1111-1111-1111-111111111111';
  static const String userEmail = 'ada@visionforge.app';
  static const String userFullName = 'Ada Lovelace';
  static const String seedProjectId = '22222222-2222-2222-2222-222222222222';

  String currentPassword = 'InitialPassword123!';
  int _tokenGen = 0;
  String? currentAccessToken;
  String? currentRefreshToken;
  final Set<String> _expiredAccessTokens = {};

  final List<Map<String, dynamic>> projects = [];
  final Map<String, Map<String, dynamic>> classMaps = {};
  final Map<String, Map<String, dynamic>> featuresByProject = {};
  final List<Map<String, dynamic>> jobs = [];
  final Map<String, Map<String, dynamic>> models = {};
  final Map<String, List<String>> previewsByJob = {};
  final Map<String, int> datasetImageCountByJob = {};
  final Map<String, StreamController<List<int>>> _sseControllers = {};
  final Set<String> _jobsUsingDatasetFallback = {};

  // Telemetry for assertions
  final List<String> requestLog = [];
  final List<Uri> projectsListUris = [];
  final List<Uri> jobsListUris = [];
  final List<Map<String, dynamic>> createdJobs = [];
  final List<String> cancelledJobIds = [];
  final List<String> exportedModelIds = [];
  final List<String> downloadedTfliteIds = [];
  final List<String> downloadedLabelIds = [];
  final List<Uri> imageNetworkUris = [];
  final List<String> imageNetworkAuthHeaders = [];
  final List<Map<String, dynamic>> uploadedProjects = [];
  int refreshCalls = 0;
  int passwordChangeCalls = 0;
  int healthChecks = 0;
  int _nextProjectSeq = 1;
  int _nextJobSeq = 1;

  _StatefulMockBackend() {
    projects.add({
      'id': seedProjectId,
      'user_id': userId,
      'name': 'Seed Gearbox Assembly',
      'description': 'Existing STEP assembly in user workspace',
      'file_path': '/storage/$userId/$seedProjectId/gearbox.step',
      'file_size_mb': 14.2,
      'file_type': 'step',
      'status': 'uploaded',
      'created_at': '2026-01-10T10:00:00Z',
      'updated_at': '2026-01-10T10:00:00Z',
    });
    featuresByProject[seedProjectId] = {
      'project_id': seedProjectId,
      'features': [
        {
          'id': 'f-seed-1',
          'feature_type': 'hole',
          'class_index': 0,
          'center': [0.0, 0.0, 0.0],
          'normal': [0.0, 0.0, 1.0],
        },
      ],
      'total': 1,
      'class_names': ['hole'],
    };
  }

  /// Force the currently issued access token to be rejected with HTTP 401 so
  /// the client must call `POST /api/v1/auth/refresh` and retry transparently.
  void expireCurrentAccessToken() {
    if (currentAccessToken != null) {
      _expiredAccessTokens.add(currentAccessToken!);
    }
  }

  bool _isAuthorized(String? authHeader) {
    if (authHeader == null || !authHeader.startsWith('Bearer ')) return false;
    final token = authHeader.substring(7).trim();
    if (token.isEmpty || _expiredAccessTokens.contains(token)) return false;
    return token == currentAccessToken;
  }

  Map<String, dynamic> _issueTokens() {
    _tokenGen++;
    currentAccessToken = 'vf-access-gen-$_tokenGen';
    currentRefreshToken = 'vf-refresh-gen-$_tokenGen';
    return {
      'access_token': currentAccessToken,
      'refresh_token': currentRefreshToken,
      'token_type': 'bearer',
    };
  }

  /// Emit an SSE event block on an active job's stream and keep server state
  /// synchronized with the emitted status/progress.
  void pushSseEvent(
    String jobId, {
    required String status,
    required int progress,
    String? stage,
    Map<String, dynamic>? metrics,
  }) {
    final idx = jobs.indexWhere((j) => j['id'] == jobId);
    if (idx != -1) {
      final job = Map<String, dynamic>.from(jobs[idx]);
      job['status'] = status;
      job['progress'] = progress;
      if (stage != null) job['stage'] = stage;
      if (status == 'SUCCESS') {
        if (job['stage'] == 'render') {
          if (_jobsUsingDatasetFallback.contains(jobId)) {
            datasetImageCountByJob[jobId] = 3;
          } else {
            previewsByJob[jobId] = ['preview_001.png', 'preview_002.png'];
          }
          job['metrics_json'] = {
            'output_dir': '/storage/datasets/$jobId',
            'images_generated': 40,
            'class_names': classMaps[job['project_id']]?['class_names'] ??
                ['housing', 'shaft', 'bolt_m6'],
          };
        } else if (job['stage'] == 'train') {
          final classNames =
              (classMaps[job['project_id']]?['class_names'] as List?)
                      ?.map((e) => e.toString())
                      .toList() ??
                  ['housing', 'shaft', 'bolt_m6'];
          final modelSize =
              (job['config_json'] as Map?)?['model']?.toString() ??
                  'yolo11n-seg.pt';
          final epochs =
              ((job['config_json'] as Map?)?['epochs'] as num?)?.toInt() ?? 50;
          final trainMetrics = <String, dynamic>{
            'model_size': modelSize,
            'epochs_completed': epochs,
            'best_epoch': 44,
            'training_time_seconds': 284.0,
            'num_classes': classNames.length,
            'class_names': classNames,
            'metrics': {
              'mAP50': 0.924,
              'mAP50-95': 0.768,
              'precision': 0.908,
              'recall': 0.893,
            },
          };
          job['metrics_json'] = trainMetrics;
          models[jobId] = {
            'id': jobId,
            'project_id': job['project_id'],
            'model_path': '/storage/models/$jobId/last.pt',
            'best_model_path': '/storage/models/$jobId/best.pt',
            'model_size': modelSize,
            'num_classes': classNames.length,
            'class_names': classNames,
            'metrics': trainMetrics['metrics'],
            'epochs_completed': epochs,
            'best_epoch': 44,
            'training_time_seconds': 284.0,
            'created_at': job['created_at'],
            'status': 'SUCCESS',
          };
        }
      }
      if (metrics != null) {
        job['metrics_json'] = metrics;
      }
      jobs[idx] = job;
    }

    final controller = _sseControllers[jobId];
    if (controller != null && !controller.isClosed) {
      final job = idx != -1 ? jobs[idx] : null;
      final payload = {
        'id': jobId,
        'status': status,
        'progress': progress,
        'stage': stage ?? job?['stage'] ?? 'render',
        'metrics': metrics ?? job?['metrics_json'],
        'error_message': null,
      };
      controller.add(
        utf8.encode('event: progress\ndata: ${jsonEncode(payload)}\n\n'),
      );
      if (JobProgressEvent.isTerminalStatus(status)) {
        controller.close();
      }
    }
  }

  void markJobForDatasetPreviewFallback(String jobId) {
    _jobsUsingDatasetFallback.add(jobId);
  }

  String createProjectFromUpload({
    required String name,
    String? description,
    required String filename,
    required int sizeBytes,
  }) {
    final seq = _nextProjectSeq++;
    final id = '33333333-3333-3333-3333-${seq.toString().padLeft(12, '0')}';
    final ext = filename.contains('.') ? filename.split('.').last : 'step';
    final project = {
      'id': id,
      'user_id': userId,
      'name': name,
      'description': description,
      'file_path': '/storage/$userId/$id/$filename',
      'file_size_mb': double.parse((sizeBytes / (1024 * 1024)).toStringAsFixed(3)),
      'file_type': ext,
      'status': 'uploaded',
      'created_at': '2026-01-12T12:00:00Z',
      'updated_at': '2026-01-12T12:00:00Z',
    };
    projects.insert(0, project);
    featuresByProject[id] = {
      'project_id': id,
      'features': [
        {
          'id': 'feat-$seq-1',
          'feature_type': 'hole',
          'class_index': 0,
          'center': [0.0, 0.0, 0.0],
          'normal': [0.0, 0.0, 1.0],
        },
        {
          'id': 'feat-$seq-2',
          'feature_type': 'boss',
          'class_index': 1,
          'center': [2.5, 0.0, 0.0],
          'normal': [0.0, 0.0, 1.0],
        },
      ],
      'total': 2,
      'class_names': ['hole', 'boss'],
    };
    uploadedProjects.add(project);
    return id;
  }

  http.Client createHttpClient() => _StatefulMockHttpClient(this);

  Dio createDio() {
    final dio = Dio();
    dio.transformer = SyncTransformer();
    dio.httpClientAdapter = _StatefulMockDioAdapter(this);
    return dio;
  }

  Future<void> dispose() async {
    for (final c in _sseControllers.values) {
      if (!c.isClosed) {
        await c.close();
      }
    }
    _sseControllers.clear();
  }
}

class _StatefulMockHttpClient extends http.BaseClient {
  final _StatefulMockBackend backend;

  _StatefulMockHttpClient(this.backend);

  http.StreamedResponse _json(Object body, int status) {
    final bytes = utf8.encode(jsonEncode(body));
    return http.StreamedResponse(
      Stream<List<int>>.value(bytes),
      status,
      headers: const {'content-type': 'application/json'},
    );
  }

  http.StreamedResponse _unauthorized() =>
      _json({'detail': 'Could not validate credentials'}, 401);

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final uri = request.url;
    final path = uri.path;
    final method = request.method;
    backend.requestLog.add('$method $uri');

    final bodyBytes = await request.finalize().toBytes();
    final bodyText = bodyBytes.isEmpty ? '' : utf8.decode(bodyBytes);

    // Health check
    if (method == 'GET' && path == '/health') {
      backend.healthChecks++;
      return _json({'status': 'healthy', 'version': '1.0.0'}, 200);
    }

    // Auth: login
    if (method == 'POST' && path == '/api/v1/auth/login/json') {
      final body = jsonDecode(bodyText) as Map<String, dynamic>;
      if (body['email'] == _StatefulMockBackend.userEmail &&
          body['password'] == backend.currentPassword) {
        return _json(backend._issueTokens(), 200);
      }
      return _json({'detail': 'Incorrect email or password'}, 401);
    }

    // Auth: refresh
    if (method == 'POST' && path == '/api/v1/auth/refresh') {
      backend.refreshCalls++;
      final body = jsonDecode(bodyText) as Map<String, dynamic>;
      if (body['refresh_token'] == backend.currentRefreshToken) {
        return _json(backend._issueTokens(), 200);
      }
      return _json({'detail': 'Invalid refresh token'}, 401);
    }

    // Everything below requires valid Bearer access token
    if (!backend._isAuthorized(request.headers['Authorization'])) {
      return _unauthorized();
    }

    // Auth: /me
    if (method == 'GET' && path == '/api/v1/auth/me') {
      return _json({
        'id': _StatefulMockBackend.userId,
        'email': _StatefulMockBackend.userEmail,
        'full_name': _StatefulMockBackend.userFullName,
        'is_active': true,
        'storage_quota_mb': 2048,
        'created_at': '2026-01-01T00:00:00Z',
      }, 200);
    }

    // Auth: /change-password
    if (method == 'POST' && path == '/api/v1/auth/change-password') {
      final body = jsonDecode(bodyText) as Map<String, dynamic>;
      if (body['current_password'] != backend.currentPassword) {
        return _json({'detail': 'Current password is incorrect'}, 400);
      }
      backend.currentPassword = body['new_password'].toString();
      backend.passwordChangeCalls++;
      return _json({'message': 'Password updated successfully'}, 200);
    }

    // Projects: list
    if (method == 'GET' &&
        (path == '/api/v1/projects/' || path == '/api/v1/projects')) {
      backend.projectsListUris.add(uri);
      final page = int.tryParse(uri.queryParameters['page'] ?? '1') ?? 1;
      final pageSize =
          int.tryParse(uri.queryParameters['page_size'] ?? '10') ?? 10;
      return _json({
        'projects': backend.projects,
        'total': backend.projects.length,
        'page': page,
        'page_size': pageSize,
        'total_pages': 1,
      }, 200);
    }

    // Projects: class-map
    final classMapMatch =
        RegExp(r'^/api/v1/projects/([^/]+)/class-map$').firstMatch(path);
    if (method == 'GET' && classMapMatch != null) {
      final projectId = classMapMatch.group(1)!;
      final cm = backend.classMaps[projectId];
      if (cm == null) {
        return _json({'detail': 'No class map set for this project'}, 404);
      }
      return _json(cm, 200);
    }

    // Projects: features
    final featuresMatch =
        RegExp(r'^/api/v1/projects/([^/]+)/features$').firstMatch(path);
    if (method == 'GET' && featuresMatch != null) {
      final projectId = featuresMatch.group(1)!;
      final feat = backend.featuresByProject[projectId] ??
          {
            'project_id': projectId,
            'features': <dynamic>[],
            'total': 0,
            'class_names': <String>[],
          };
      return _json(feat, 200);
    }

    // Projects: PATCH update (name/description/class_map)
    final projectPatchMatch =
        RegExp(r'^/api/v1/projects/([^/]+)$').firstMatch(path);
    if (method == 'PATCH' && projectPatchMatch != null) {
      final projectId = projectPatchMatch.group(1)!;
      final idx = backend.projects.indexWhere((p) => p['id'] == projectId);
      if (idx == -1) return _json({'detail': 'Project not found'}, 404);

      final body = jsonDecode(bodyText) as Map<String, dynamic>;
      final updated = Map<String, dynamic>.from(backend.projects[idx]);
      if (body['name'] != null) updated['name'] = body['name'];
      if (body['description'] != null) {
        updated['description'] = body['description'];
      }
      if (body['class_map'] is Map) {
        final rawMap = Map<String, dynamic>.from(body['class_map'] as Map);
        final objToClass = rawMap['object_to_class'] is Map
            ? Map<String, int>.from(
                (rawMap['object_to_class'] as Map).map(
                  (k, v) => MapEntry(k.toString(), (v as num).toInt()),
                ),
              )
            : <String, int>{};
        final classNames = rawMap['class_names'] is List
            ? (rawMap['class_names'] as List).map((e) => e.toString()).toList()
            : objToClass.keys.toList();
        backend.classMaps[projectId] = {
          'project_id': projectId,
          'object_to_class': objToClass,
          'class_names': classNames,
          'source': 'metadata',
        };
      }
      updated['updated_at'] = '2026-01-12T12:05:00Z';
      backend.projects[idx] = updated;
      return _json(updated, 200);
    }

    // Jobs: create
    if (method == 'POST' &&
        (path == '/api/v1/jobs/' || path == '/api/v1/jobs')) {
      final body = jsonDecode(bodyText) as Map<String, dynamic>;
      backend.createdJobs.add(body);
      final seq = backend._nextJobSeq++;
      final id = '44444444-4444-4444-4444-${seq.toString().padLeft(12, '0')}';
      final job = <String, dynamic>{
        'id': id,
        'project_id': body['project_id'],
        'status': 'QUEUED',
        'progress': 0,
        'stage': body['job_type'],
        'config_json': body['config'] ?? <String, dynamic>{},
        'dataset_path': null,
        'metrics_json': {'celery_task_id': 'celery-task-$seq'},
        'error_message': null,
        'created_at': '2026-01-12T12:${seq.toString().padLeft(2, '0')}:00Z',
        'started_at': null,
        'completed_at': null,
      };
      backend.jobs.insert(0, job);
      return _json(job, 201);
    }

    // Jobs: list
    if (method == 'GET' &&
        (path == '/api/v1/jobs/' || path == '/api/v1/jobs')) {
      backend.jobsListUris.add(uri);
      final projectId = uri.queryParameters['project_id'];
      final page = int.tryParse(uri.queryParameters['page'] ?? '1') ?? 1;
      final pageSize =
          int.tryParse(uri.queryParameters['page_size'] ?? '10') ?? 10;
      final filtered = projectId == null
          ? backend.jobs
          : backend.jobs.where((j) => j['project_id'] == projectId).toList();
      return _json({
        'jobs': filtered,
        'total': filtered.length,
        'page': page,
        'page_size': pageSize,
        'total_pages': 1,
      }, 200);
    }

    // Jobs: SSE stream
    final streamMatch =
        RegExp(r'^/api/v1/jobs/([^/]+)/stream$').firstMatch(path);
    if (method == 'GET' && streamMatch != null) {
      final jobId = streamMatch.group(1)!;
      final existing = backend._sseControllers[jobId];
      if (existing != null && !existing.isClosed) {
        unawaited(existing.close());
      }
      final controller = StreamController<List<int>>();
      backend._sseControllers[jobId] = controller;
      return http.StreamedResponse(
        controller.stream,
        200,
        headers: const {'content-type': 'text/event-stream'},
      );
    }

    // Jobs: previews list
    final previewsMatch =
        RegExp(r'^/api/v1/jobs/([^/]+)/previews$').firstMatch(path);
    if (method == 'GET' && previewsMatch != null) {
      final jobId = previewsMatch.group(1)!;
      final list = backend.previewsByJob[jobId];
      if (list == null) {
        return _json({'detail': 'No previews available for this job'}, 404);
      }
      return _json({'job_id': jobId, 'count': list.length, 'previews': list}, 200);
    }

    // Jobs: cancel
    final jobIdMatch = RegExp(r'^/api/v1/jobs/([^/]+)$').firstMatch(path);
    if (method == 'DELETE' && jobIdMatch != null) {
      final jobId = jobIdMatch.group(1)!;
      final idx = backend.jobs.indexWhere((j) => j['id'] == jobId);
      if (idx == -1) return _json({'detail': 'Job not found'}, 404);
      backend.cancelledJobIds.add(jobId);
      final updated = Map<String, dynamic>.from(backend.jobs[idx]);
      updated['status'] = 'CANCELLED';
      backend.jobs[idx] = updated;
      final ctrl = backend._sseControllers[jobId];
      if (ctrl != null && !ctrl.isClosed) {
        ctrl.add(
          utf8.encode(
            'event: progress\ndata: ${jsonEncode({'id': jobId, 'status': 'CANCELLED', 'progress': updated['progress'], 'stage': updated['stage']})}\n\n',
          ),
        );
        unawaited(ctrl.close());
      }
      return http.StreamedResponse(const Stream.empty(), 204);
    }

    // Jobs: single get
    if (method == 'GET' && jobIdMatch != null) {
      final jobId = jobIdMatch.group(1)!;
      final job = backend.jobs.where((j) => j['id'] == jobId).firstOrNull;
      if (job == null) return _json({'detail': 'Job not found'}, 404);
      return _json(job, 200);
    }

    // Datasets: info
    final dsInfoMatch =
        RegExp(r'^/api/v1/datasets/([^/]+)/info$').firstMatch(path);
    if (method == 'GET' && dsInfoMatch != null) {
      final jobId = dsInfoMatch.group(1)!;
      final count = backend.datasetImageCountByJob[jobId] ?? 0;
      return _json({
        'job_id': jobId,
        'status': 'SUCCESS',
        'images_generated': count,
        'labels_generated': count,
        'dataset_ready': count > 0,
      }, 200);
    }

    // Datasets: preview PNG
    final dsPreviewMatch =
        RegExp(r'^/api/v1/datasets/([^/]+)/preview$').firstMatch(path);
    if (method == 'GET' && dsPreviewMatch != null) {
      return http.StreamedResponse(
        Stream<List<int>>.value(_kPng1x1),
        200,
        headers: const {'content-type': 'image/png'},
      );
    }

    // Models: list
    if (method == 'GET' &&
        (path == '/api/v1/models/' || path == '/api/v1/models')) {
      final list = backend.models.values.toList();
      final page = int.tryParse(uri.queryParameters['page'] ?? '1') ?? 1;
      final pageSize =
          int.tryParse(uri.queryParameters['page_size'] ?? '50') ?? 50;
      return _json({
        'models': list,
        'total': list.length,
        'page': page,
        'page_size': pageSize,
        'total_pages': 1,
      }, 200);
    }

    // Models: export
    final exportMatch =
        RegExp(r'^/api/v1/models/([^/]+)/export$').firstMatch(path);
    if (method == 'POST' && exportMatch != null) {
      final modelId = exportMatch.group(1)!;
      final body = jsonDecode(bodyText) as Map<String, dynamic>;
      backend.exportedModelIds.add(modelId);
      return _json({
        'success': true,
        'export_path': '/storage/models/$modelId/best.tflite',
        'format': body['format'] ?? 'tflite',
        'file_size_mb': 4.82,
        'error_message': null,
      }, 200);
    }

    // Models: single get
    final modelMatch = RegExp(r'^/api/v1/models/([^/]+)$').firstMatch(path);
    if (method == 'GET' && modelMatch != null) {
      final modelId = modelMatch.group(1)!;
      final m = backend.models[modelId];
      if (m == null) return _json({'detail': 'Model not found'}, 404);
      return _json(m, 200);
    }

    return _json({'detail': 'Not found: $method $path'}, 404);
  }
}

class _StatefulMockDioAdapter implements HttpClientAdapter {
  final _StatefulMockBackend backend;

  _StatefulMockDioAdapter(this.backend);

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final uri = options.uri;
    final path = uri.path;
    final method = options.method;
    backend.requestLog.add('DIO $method $uri');

    final authHeader = options.headers['Authorization']?.toString();
    if (!backend._isAuthorized(authHeader)) {
      return ResponseBody.fromString(
        jsonEncode({'detail': 'Token expired'}),
        401,
        headers: {
          Headers.contentTypeHeader: ['application/json'],
        },
      );
    }

    // Multipart upload: POST /api/v1/projects/upload
    if (method == 'POST' && path == '/api/v1/projects/upload') {
      var totalBytes = 4096;
      String name = 'Uploaded Assembly';
      String? description;
      String filename = 'valve_block.step';
      final data = options.data;
      if (data is FormData) {
        for (final field in data.fields) {
          if (field.key == 'name') name = field.value;
          if (field.key == 'description') description = field.value;
        }
        for (final fileEntry in data.files) {
          if (fileEntry.key == 'file') {
            if (fileEntry.value.filename != null) {
              filename = fileEntry.value.filename!;
            }
            if (fileEntry.value.length > 0) {
              totalBytes = fileEntry.value.length;
            }
          }
        }
      }
      final id = backend.createProjectFromUpload(
        name: name,
        description: description,
        filename: filename,
        sizeBytes: totalBytes,
      );
      final created = backend.projects.firstWhere((p) => p['id'] == id);
      return ResponseBody.fromString(
        jsonEncode(created),
        201,
        headers: {
          Headers.contentTypeHeader: ['application/json'],
        },
      );
    }

    // Export download: GET /api/v1/models/{id}/export/tflite/download
    final exportDlMatch = RegExp(
      r'^/api/v1/models/([^/]+)/export/tflite/download$',
    ).firstMatch(path);
    if (method == 'GET' && exportDlMatch != null) {
      final modelId = exportDlMatch.group(1)!;
      backend.downloadedTfliteIds.add(modelId);
      return ResponseBody.fromBytes(
        _kFakeTfliteBytes,
        200,
        headers: {
          Headers.contentTypeHeader: ['application/octet-stream'],
          Headers.contentLengthHeader: ['${_kFakeTfliteBytes.length}'],
        },
      );
    }

    // Labels download: GET /api/v1/models/{id}/labels
    final labelsMatch =
        RegExp(r'^/api/v1/models/([^/]+)/labels$').firstMatch(path);
    if (method == 'GET' && labelsMatch != null) {
      final modelId = labelsMatch.group(1)!;
      backend.downloadedLabelIds.add(modelId);
      final model = backend.models[modelId];
      final names = (model?['class_names'] as List?)
              ?.map((e) => e.toString())
              .toList() ??
          const <String>[];
      if (names.isEmpty) {
        return ResponseBody.fromString(
          jsonEncode({'detail': 'No class names recorded for this model'}),
          404,
          headers: {
            Headers.contentTypeHeader: ['application/json'],
          },
        );
      }
      final content = '${names.join('\n')}\n';
      final bytes = Uint8List.fromList(utf8.encode(content));
      return ResponseBody.fromBytes(
        bytes,
        200,
        headers: {
          Headers.contentTypeHeader: ['text/plain; charset=utf-8'],
          Headers.contentLengthHeader: ['${bytes.length}'],
        },
      );
    }

    return ResponseBody.fromString(
      jsonEncode({'detail': 'Not found'}),
      404,
      headers: {
        Headers.contentTypeHeader: ['application/json'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

/// Global pointer to the active test's backend so Flutter's cached static
/// `NetworkImage._sharedHttpClient` always routes to the current test instance.
_StatefulMockBackend? _activeImageBackend;

/// Intercepts `Image.network` HTTP calls in tests and serves a valid 1x1 PNG
/// while recording requested preview URIs & Bearer auth headers.
class _MockPreviewHttpOverrides extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      _FakeImageHttpClient();
}

class _FakeImageHttpClient implements HttpClient {
  @override
  bool autoUncompress = true;

  @override
  Future<HttpClientRequest> getUrl(Uri url) async =>
      _FakeImageHttpRequest(url);

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async =>
      _FakeImageHttpRequest(url);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeImageHttpRequest implements HttpClientRequest {
  final Uri _uri;
  final _FakeHttpHeaders _headers = _FakeHttpHeaders();

  _FakeImageHttpRequest(this._uri);

  @override
  HttpHeaders get headers => _headers;

  @override
  Future<HttpClientResponse> close() async {
    final backend = _activeImageBackend;
    if (backend != null) {
      backend.imageNetworkUris.add(_uri);
      final auth = _headers.value('authorization') ?? '';
      backend.imageNetworkAuthHeaders.add(auth);
    }
    return _FakeImageHttpResponse(_kPng1x1);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeHttpHeaders implements HttpHeaders {
  final Map<String, List<String>> _map = {};

  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {
    _map[name.toLowerCase()] = [value.toString()];
  }

  @override
  void add(String name, Object value, {bool preserveHeaderCase = false}) {
    _map.putIfAbsent(name.toLowerCase(), () => []).add(value.toString());
  }

  @override
  String? value(String name) => _map[name.toLowerCase()]?.firstOrNull;

  @override
  void forEach(void Function(String name, List<String> values) action) {
    _map.forEach(action);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeImageHttpResponse extends Stream<List<int>>
    implements HttpClientResponse {
  final Uint8List _bytes;

  _FakeImageHttpResponse(this._bytes);

  @override
  int get statusCode => 200;

  @override
  int get contentLength => _bytes.length;

  @override
  HttpClientResponseCompressionState get compressionState =>
      HttpClientResponseCompressionState.notCompressed;

  @override
  HttpHeaders get headers => _FakeHttpHeaders();

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    return Stream<List<int>>.value(_bytes).listen(
      onData,
      onError: onError,
      onDone: onDone,
      cancelOnError: cancelOnError,
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Future<void> _settleIo(
  WidgetTester tester, {
  bool settle = true,
  bool Function()? until,
}) async {
  final maxSteps = until != null ? 40 : 6;
  for (var i = 0; i < maxSteps; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 25)),
    );
    await tester.pump(const Duration(milliseconds: 50));
    if (until != null && until()) {
      break;
    }
  }
  if (settle) {
    await tester.pumpAndSettle();
  } else {
    await tester.pump(const Duration(milliseconds: 400));
  }
}

void main() {
  late Directory tempDocsDir;
  late Directory tempCacheDir;
  late Directory tempFixtureDir;
  late File sampleStepFile;
  late _StatefulMockBackend backend;
  HttpOverrides? previousOverrides;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    ApiConfig.resetInMemory();

    tempDocsDir = await Directory.systemTemp.createTemp('vf_e2e_docs_');
    tempCacheDir = await Directory.systemTemp.createTemp('vf_e2e_cache_');
    tempFixtureDir = await Directory.systemTemp.createTemp('vf_e2e_fixtures_');
    sampleStepFile = File('${tempFixtureDir.path}/valve_block.step');
    await sampleStepFile.writeAsString(
      'ISO-10303-21;\nHEADER;\nENDSEC;\nDATA;\nENDSEC;\nEND-ISO-10303-21;\n',
    );

    backend = _StatefulMockBackend();
    _activeImageBackend = backend;
    previousOverrides = HttpOverrides.current;
    HttpOverrides.global = _MockPreviewHttpOverrides();

    ApiService().clearAuthToken();
    ApiService().onTokenRefresh = null;
    ApiService().configureForTesting(
      client: backend.createHttpClient(),
      dio: backend.createDio(),
    );
    JobStreamService.clientFactoryForTesting = backend.createHttpClient;

    FilePicker.platform = _FakeFilePicker(sampleStepFile);

    // Mock path_provider (distinct documents and temp directories)
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (call) async {
        if (call.method == 'getTemporaryDirectory') {
          return tempCacheDir.path;
        }
        return tempDocsDir.path;
      },
    );

    // Mock permission_handler -> camera permission granted (status 1)
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('flutter.baseflow.com/permissions/methods'),
      (call) async {
        if (call.method == 'requestPermissions') {
          final perms = call.arguments as List<dynamic>;
          return {for (final p in perms) p as int: 1};
        }
        return 1;
      },
    );

    // Mock camera plugin -> no hardware cameras in headless test VM
    for (final channelName in const [
      'plugins.flutter.io/camera',
      'plugins.flutter.io/camera_avfoundation',
      'plugins.flutter.io/camera_android',
    ]) {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
        MethodChannel(channelName),
        (call) async {
          if (call.method == 'availableCameras') {
            return <Map<String, dynamic>>[];
          }
          return null;
        },
      );
    }
  });

  tearDown(() async {
    JobStreamService.clientFactoryForTesting = null;
    _activeImageBackend = null;
    HttpOverrides.global = previousOverrides;
    ApiService().clearAuthToken();
    ApiService().onTokenRefresh = null;
    await backend.dispose();

    for (final channelName in const [
      'plugins.flutter.io/path_provider',
      'flutter.baseflow.com/permissions/methods',
      'plugins.flutter.io/camera',
      'plugins.flutter.io/camera_avfoundation',
      'plugins.flutter.io/camera_android',
    ]) {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(MethodChannel(channelName), null);
    }

    for (final dir in [tempDocsDir, tempCacheDir, tempFixtureDir]) {
      if (await dir.exists()) {
        await dir.delete(recursive: true);
      }
    }
  });

  testWidgets(
    'Complete end-to-end VisionForge user journey across all tabs, SSE, 401 refresh, export, detect & logout',
    (WidgetTester tester) async {
      await HttpOverrides.runZoned(
        () async {
          // Use a realistic iPhone 17 portrait viewport.
          tester.view.physicalSize = const Size(402, 874);
          tester.view.devicePixelRatio = 1.0;
          addTearDown(() {
            tester.view.resetPhysicalSize();
            tester.view.resetDevicePixelRatio();
          });

          final auth = AuthProvider();
          await tester.pumpWidget(YoloVisionApp(authProvider: auth));
          await tester.pumpAndSettle();

      // =======================================================================
      // 1. Cold-start -> Configure Server URL -> Login -> AppShell + /auth/me
      // =======================================================================
      expect(find.byType(LoginScreen), findsOneWidget);
      expect(find.byType(AppShell), findsNothing);

      // Expand & configure Server URL
      await tester.tap(find.text('Server URL'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.widgetWithText(TextFormField, 'Backend URL'),
        'http://192.168.1.42:8002/',
      );
      await tester.tap(find.byIcon(Icons.check));
      await tester.pumpAndSettle();
      expect(ApiConfig.baseUrl, 'http://192.168.1.42:8002');

      // Login with credentials
      await tester.enterText(
        find.widgetWithText(TextFormField, 'Email'),
        _StatefulMockBackend.userEmail,
      );
      await tester.enterText(
        find.widgetWithText(TextFormField, 'Password'),
        backend.currentPassword,
      );
      await tester.tap(find.text('Sign In'));
      await tester.pumpAndSettle();

      // Verify reactive switch to AppShell and /auth/me profile hydration
      expect(find.byType(AppShell), findsOneWidget);
      expect(find.byType(LoginScreen), findsNothing);
      expect(auth.isAuthenticated, isTrue);
      expect(auth.user?.email, _StatefulMockBackend.userEmail);
      expect(auth.user?.fullName, _StatefulMockBackend.userFullName);
      expect(
        backend.requestLog.any(
          (r) => r.contains('http://192.168.1.42:8002/api/v1/auth/me'),
        ),
        isTrue,
      );

      // =======================================================================
      // 2. Projects tab -> pull-to-refresh -> New Project upload ->
      //    ProjectDetailScreen -> Class Map -> Render SSE -> Preview Zoom ->
      //    Cancel Running Job -> Train (yolo11n-seg.pt) -> TrainingResultsScreen
      // =======================================================================
      expect(find.text('Seed Gearbox Assembly'), findsOneWidget);
      expect(backend.projectsListUris.last.queryParameters['page_size'], '100');

      // Pull-to-refresh Projects list
      final listCountBefore = backend.projectsListUris.length;
      await tester.fling(
        find.text('Seed Gearbox Assembly'),
        const Offset(0, 320),
        1000,
      );
      await tester.pumpAndSettle();
      expect(backend.projectsListUris.length, greaterThan(listCountBefore));

      // Open New Project upload wizard
      await tester.tap(find.text('New Project'));
      await tester.pumpAndSettle();
      expect(find.byType(NewProjectScreen), findsOneWidget);

      // Pick the .step file via mocked FilePicker
      await tester.tap(find.text('Select a design file'));
      await tester.pumpAndSettle();
      expect(find.text('valve_block.step'), findsOneWidget);
      expect(find.textContaining('STEP — classes come from CAD'), findsOneWidget);

      // Submit upload + initial render job
      await tester.tap(find.text('Create & Start Render'));
      await _settleIo(tester, settle: false);

      // Lands directly on ProjectDetailScreen for the uploaded project
      expect(
        find.byType(ProjectDetailScreen),
        findsOneWidget,
        reason:
            'requestLog=${backend.requestLog}, texts=${tester.widgetList<Text>(find.byType(Text)).map((t) => t.data).toList()}',
      );
      expect(backend.uploadedProjects.length, 1);
      expect(backend.uploadedProjects.first['name'], 'valve_block');
      expect(backend.createdJobs.length, 1);
      expect(backend.createdJobs.first['job_type'], 'render');
      expect(backend.jobsListUris.last.queryParameters['page_size'], '100');

      final firstRenderJobId = backend.jobs.first['id'].toString();

      // Verify recognized STEP features rendered
      expect(find.text('Recognized STEP features (2)'), findsOneWidget);

      // Inspect & edit Class Map -> PATCH /projects/{id}
      // (Job is currently QUEUED with indeterminate progress bar, so pump frames.)
      await tester.tap(find.text('Edit'));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('Edit Class Map'), findsOneWidget);

      await tester.enterText(
        find.widgetWithText(TextField, 'Class Names'),
        'housing, shaft, bolt_m6',
      );
      await tester.enterText(
        find.widgetWithText(TextField, 'Object Mapping'),
        'gear_housing: 0\nshaft_main: 1\nbolt_m6: 2',
      );
      await tester.tap(find.text('Save'));
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump(const Duration(milliseconds: 300));

      expect(find.text('Class map updated'), findsOneWidget);
      expect(find.text('housing'), findsOneWidget);
      expect(find.text('shaft'), findsOneWidget);
      expect(find.text('bolt_m6'), findsOneWidget);

      // Stream SSE progress for render job: QUEUED -> RUNNING -> SUCCESS
      backend.pushSseEvent(
        firstRenderJobId,
        status: 'QUEUED',
        progress: 0,
        stage: 'render',
      );
      await tester.pump();
      expect(find.text('QUEUED'), findsOneWidget);
      expect(find.text('0% · Live'), findsOneWidget);

      backend.pushSseEvent(
        firstRenderJobId,
        status: 'RUNNING',
        progress: 55,
        stage: 'render',
      );
      await tester.pump();
      expect(find.text('RUNNING'), findsOneWidget);
      expect(find.text('55% · Live'), findsOneWidget);

      backend.pushSseEvent(
        firstRenderJobId,
        status: 'SUCCESS',
        progress: 100,
        stage: 'render',
      );
      await tester.pumpAndSettle();

      expect(find.text('SUCCESS'), findsOneWidget);
      expect(find.text('Dataset preview (tap to zoom)'), findsOneWidget);
      expect(
        backend.imageNetworkUris.any(
          (u) => u.path.endsWith('/jobs/$firstRenderJobId/previews/preview_001.png'),
        ),
        isTrue,
      );
      expect(
        backend.imageNetworkAuthHeaders.any((h) => h.startsWith('Bearer ')),
        isTrue,
      );

      // Open full-screen preview zoom gallery and navigate to 2nd preview
      await tester.tap(find.byType(Image).first);
      await tester.pumpAndSettle();
      expect(find.byType(InteractiveViewer), findsOneWidget);
      expect(find.text('preview_001.png (1/2)'), findsOneWidget);
      await tester.tap(find.byIcon(Icons.chevron_right));
      await tester.pumpAndSettle();
      expect(find.text('preview_002.png (2/2)'), findsOneWidget);
      await tester.tap(find.byIcon(Icons.close));
      await tester.pumpAndSettle();

      // Trigger a second Render job and cancel it while RUNNING (DELETE /jobs/{id})
      await tester.tap(find.text('Render').first);
      await tester.pumpAndSettle();
      await tester.tap(find.textContaining('Start render'));
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump(const Duration(milliseconds: 300));
      final cancelTargetJobId = backend.jobs.first['id'].toString();
      backend.pushSseEvent(
        cancelTargetJobId,
        status: 'RUNNING',
        progress: 30,
        stage: 'render',
      );
      await tester.pump();
      expect(find.text('30% · Live'), findsOneWidget);

      await tester.scrollUntilVisible(
        find.text('Cancel'),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(find.text('Stop this running job?'), findsOneWidget);
      await tester.tap(find.widgetWithText(FilledButton, 'Cancel Job'));
      await tester.pumpAndSettle();

      expect(backend.cancelledJobIds, contains(cancelTargetJobId));
      expect(find.text('CANCELLED'), findsOneWidget);

      // Scroll back to top and trigger Train with canonical yolo11n-seg.pt
      await tester.drag(find.byType(ListView).first, const Offset(0, 600));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Train').first);
      await tester.pumpAndSettle();
      expect(find.text('Training settings'), findsOneWidget);
      await tester.tap(find.textContaining('Start training'));
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump(const Duration(milliseconds: 300));

      final trainCreatePayload = backend.createdJobs.last;
      expect(trainCreatePayload['job_type'], 'train');
      expect(trainCreatePayload['config']['model'], 'yolo11n-seg.pt');
      expect(
        (trainCreatePayload['config'] as Map).containsKey('device'),
        isFalse,
      );

      final trainJobId = backend.jobs.first['id'].toString();
      backend.pushSseEvent(
        trainJobId,
        status: 'QUEUED',
        progress: 0,
        stage: 'train',
      );
      await tester.pump();
      backend.pushSseEvent(
        trainJobId,
        status: 'RUNNING',
        progress: 65,
        stage: 'train',
      );
      await tester.pump();
      backend.pushSseEvent(
        trainJobId,
        status: 'SUCCESS',
        progress: 100,
        stage: 'train',
      );
      await tester.pumpAndSettle();

      // Open TrainingResultsScreen and verify real metrics + class names
      await tester.scrollUntilVisible(
        find.text('View Metrics & Export'),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.tap(find.text('View Metrics & Export'));
      await tester.pumpAndSettle();

      expect(find.byType(TrainingResultsScreen), findsOneWidget);
      expect(find.text('Training Completed'), findsOneWidget);
      expect(find.text('92.4%'), findsWidgets); // mAP50
      expect(find.text('76.8%'), findsWidgets); // mAP50-95
      expect(find.text('90.8%'), findsWidgets); // precision
      expect(find.text('89.3%'), findsWidgets); // recall
      expect(find.text('44'), findsOneWidget); // best_epoch
      expect(find.text('Trained Classes (3)'), findsOneWidget);
      expect(find.text('housing'), findsOneWidget);
      expect(find.text('shaft'), findsOneWidget);
      expect(find.text('bolt_m6'), findsOneWidget);

      // Navigate back to AppShell (pop TrainingResultsScreen -> ProjectDetailScreen)
      await tester.pageBack();
      await tester.pumpAndSettle();
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.byType(AppShell), findsOneWidget);

      // =======================================================================
      // 3. Simulated 401 expiry mid-flow -> automatic /auth/refresh + retry
      // =======================================================================
      final tokenBefore401 = auth.accessToken;
      final refreshBefore = backend.refreshCalls;
      backend.expireCurrentAccessToken();

      // Trigger Refresh on Projects tab -> hits 401 -> refreshes -> retries 200
      await tester.tap(find.byTooltip('Refresh'));
      await tester.pumpAndSettle();

      expect(backend.refreshCalls, refreshBefore + 1);
      expect(auth.isAuthenticated, isTrue);
      expect(auth.accessToken, isNot(equals(tokenBefore401)));
      expect(find.byType(AppShell), findsOneWidget);
      expect(find.text('valve_block'), findsOneWidget);

      // =======================================================================
      // 4. Models tab -> Download TFLite + labels.txt (with mid-download 401!) ->
      //    Downloaded badge & Active banner -> ModelComparisonScreen -> Delete
      // =======================================================================
      await tester.tap(find.text('Models'));
      await tester.pumpAndSettle();
      expect(find.byType(ModelsScreen), findsOneWidget);
      expect(find.text('Cloud only'), findsOneWidget);
      expect(find.textContaining('mAP@50: 92.4%'), findsOneWidget);

      // Also verify Dio 401 automatic refresh + retry during TFLite download!
      final refreshBeforeDownload = backend.refreshCalls;
      backend.expireCurrentAccessToken();

      final modelFile = File('${tempDocsDir.path}/models/$trainJobId/model.tflite');
      final labelsFile = File('${tempDocsDir.path}/models/$trainJobId/labels.txt');

      await tester.tap(find.byTooltip('Download TFLite Model'));
      await _settleIo(
        tester,
        until: () =>
            modelFile.existsSync() &&
            labelsFile.existsSync() &&
            find.text('Downloaded').evaluate().isNotEmpty,
      );

      expect(backend.refreshCalls, greaterThan(refreshBeforeDownload));
      expect(backend.exportedModelIds, contains(trainJobId));
      expect(backend.downloadedTfliteIds, contains(trainJobId));
      expect(backend.downloadedLabelIds, contains(trainJobId));

      expect(modelFile.existsSync(), isTrue);
      expect(labelsFile.existsSync(), isTrue);
      expect(modelFile.readAsBytesSync(), equals(_kFakeTfliteBytes));
      expect(labelsFile.readAsStringSync(), 'housing\nshaft\nbolt_m6\n');

      // Verify Downloaded badge and Set Active -> Active banner
      expect(find.text('Downloaded'), findsOneWidget);
      await tester.tap(find.byTooltip('Set as Active'));
      await tester.pumpAndSettle();

      expect(find.text('Active Detection Model'), findsOneWidget);
      expect(find.text('ACTIVE'), findsOneWidget);

      // Open ModelComparisonScreen and verify downloaded model auto-selected
      await tester.tap(find.byTooltip('Compare Models'));
      await _settleIo(
        tester,
        until: () => find.text('Model 44444444').evaluate().isNotEmpty,
      );
      expect(find.byType(ModelComparisonScreen), findsOneWidget);
      expect(find.text('Model 44444444'), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();

      // Delete local model -> verify files removed and active banner cleared
      await tester.tap(find.byTooltip('Remove Local Download'));
      await tester.pumpAndSettle();
      expect(find.text('Remove Local Download'), findsOneWidget);
      await tester.tap(find.widgetWithText(FilledButton, 'Delete Local'));
      await _settleIo(
        tester,
        until: () =>
            !modelFile.existsSync() &&
            find.text('Active Detection Model').evaluate().isEmpty,
      );

      expect(modelFile.existsSync(), isFalse);
      expect(find.text('Active Detection Model'), findsNothing);
      expect(find.text('Cloud only'), findsOneWidget);

      // Re-download & activate model so Detect tab + Clear Cache have a real model
      await tester.tap(find.byTooltip('Download TFLite Model'));
      await _settleIo(
        tester,
        until: () =>
            modelFile.existsSync() &&
            find.text('Downloaded').evaluate().isNotEmpty,
      );
      await tester.tap(find.byTooltip('Set as Active'));
      await tester.pumpAndSettle();
      expect(modelFile.existsSync(), isTrue);

      // =======================================================================
      // 5. Settings -> update Detection settings -> Detect tab applies settings
      //    and reloads model on tab switch
      // =======================================================================
      await tester.tap(find.text('Settings'));
      await tester.pumpAndSettle();

      // Toggle High Quality Camera off and persist confidenceThreshold=0.75
      await tester.scrollUntilVisible(
        find.text('High Quality Camera'),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.tap(find.text('High Quality Camera'));
      await tester.pumpAndSettle();
      final prefs = await SharedPreferences.getInstance();
      await prefs.setDouble('confidenceThreshold', 0.75);
      expect(prefs.getBool('highQualityCamera'), isFalse);

      // Switch to Detect tab -> AppShell triggers resumeDetection -> reloadActiveModel
      await tester.tap(find.text('Detect'));
      await tester.pumpAndSettle();

      final detectState =
          tester.state<DetectionScreenState>(find.byType(DetectionScreen));
      expect(detectState.confidenceThreshold, closeTo(0.75, 1e-6));
      expect(detectState.highQualityCamera, isFalse);

      // Open Detection Info dialog to verify UI reflects Medium camera + active model
      await tester.tap(find.byTooltip('Detection Info'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Medium camera'), findsOneWidget);
      expect(find.textContaining('yolo11n-seg.pt'), findsOneWidget);
      await tester.tap(find.text('Close'));
      await tester.pumpAndSettle();

      // Verify tab switch model reload: switch to Models, change active_model_id,
      // then switch back to Detect and verify DetectionScreen reloads new settings.
      await tester.tap(find.text('Models'));
      await tester.pumpAndSettle();
      await prefs.setDouble('confidenceThreshold', 0.65);
      await prefs.setBool('highQualityCamera', true);
      await prefs.setString('active_model_name', 'Reloaded Model V2');

      await tester.tap(find.text('Detect'));
      await tester.pumpAndSettle();
      expect(detectState.confidenceThreshold, closeTo(0.65, 1e-6));
      expect(detectState.highQualityCamera, isTrue);
      expect(detectState.activeModelName, 'Reloaded Model V2');

      // =======================================================================
      // 6. Settings tab -> Test connection -> Clear Cache -> Change Password ->
      //    Logout -> cleanly returns to LoginScreen
      // =======================================================================
      await tester.tap(find.text('Settings'));
      await tester.pumpAndSettle();

      // Plant a temp cache file to verify Clear Cache cleans both models + temp
      final tempFile = File('${tempCacheDir.path}/cached_preview.tmp');
      tempFile.writeAsBytesSync(List<int>.filled(2048, 7));
      expect(tempFile.existsSync(), isTrue);

      // Test Backend Connection -> GET /health
      await tester.scrollUntilVisible(
        find.text('Clear Cache & Downloaded Models'),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Test'));
      await tester.pumpAndSettle();
      expect(backend.healthChecks, greaterThanOrEqualTo(1));
      expect(find.text('Connected to http://192.168.1.42:8002'), findsOneWidget);

      // Clear SnackBar so Clear Cache row at the bottom is unobstructed
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();

      // Clear Cache & Downloaded Models
      await tester.tap(find.text('Clear Cache & Downloaded Models'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Clear'));
      await _settleIo(
        tester,
        until: () =>
            !modelFile.existsSync() &&
            !tempFile.existsSync() &&
            find.textContaining('Cleared').evaluate().isNotEmpty,
      );

      expect(modelFile.existsSync(), isFalse);
      expect(tempFile.existsSync(), isFalse);
      expect(prefs.getString('active_model_id'), isNull);

      // Let the Clear Cache snackbar dismiss so the next snackbar shows immediately
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();

      // Scroll back to top of Settings for Change Password & Log Out
      await tester.drag(find.byType(ListView).first, const Offset(0, 800));
      await tester.pumpAndSettle();

      // Change Password -> POST /auth/change-password
      await tester.tap(find.text('Change Password'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.widgetWithText(TextFormField, 'Current Password'),
        'InitialPassword123!',
      );
      await tester.enterText(
        find.widgetWithText(TextFormField, 'New Password'),
        'UpdatedPassword456!',
      );
      await tester.enterText(
        find.widgetWithText(TextFormField, 'Confirm New Password'),
        'UpdatedPassword456!',
      );
      await tester.tap(find.widgetWithText(FilledButton, 'Update'));
      await tester.pumpAndSettle();

      expect(backend.passwordChangeCalls, 1);
      expect(backend.currentPassword, 'UpdatedPassword456!');
      expect(find.text('Password updated successfully'), findsOneWidget);

      // Logout -> confirm -> cleanly transitions back to LoginScreen (not stuck!)
      await tester.tap(find.text('Log Out'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Log Out'));
      await tester.pumpAndSettle();

      expect(auth.isAuthenticated, isFalse);
      expect(find.byType(LoginScreen), findsOneWidget);
      expect(find.byType(AppShell), findsNothing);
      expect(tester.takeException(), isNull);
        },
        createHttpClient: (_) => _FakeImageHttpClient(),
      );
    },
  );

  testWidgets(
    'ProjectDetailScreen falls back to GET /datasets/{job_id}/preview when /jobs/{id}/previews returns 404',
    (WidgetTester tester) async {
      await HttpOverrides.runZoned(
        () async {
          final auth = AuthProvider();
      ApiService().setAuthToken(
        AuthToken(
          accessToken: backend._issueTokens()['access_token'].toString(),
          refreshToken: backend.currentRefreshToken!,
        ),
      );
      SharedPreferences.setMockInitialValues({
        'auth_token': jsonEncode({
          'access_token': backend.currentAccessToken,
          'refresh_token': backend.currentRefreshToken,
          'token_type': 'bearer',
        }),
      });
      await auth.initialize();

      const fallbackJobId = '55555555-5555-5555-5555-555555555555';
      backend.markJobForDatasetPreviewFallback(fallbackJobId);
      backend.jobs.add({
        'id': fallbackJobId,
        'project_id': _StatefulMockBackend.seedProjectId,
        'status': 'SUCCESS',
        'progress': 100,
        'stage': 'render',
        'created_at': '2026-01-12T10:00:00Z',
        'metrics_json': {'output_dir': '/storage/datasets/$fallbackJobId'},
      });
      backend.datasetImageCountByJob[fallbackJobId] = 3;

      final project = Project.fromJson(backend.projects.first);
      await tester.pumpWidget(
        ChangeNotifierProvider<AuthProvider>.value(
          value: auth,
          child: MaterialApp(home: ProjectDetailScreen(project: project)),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Dataset preview (tap to zoom)'), findsOneWidget);
      expect(
        backend.imageNetworkUris.any(
          (u) =>
              u.path == '/api/v1/datasets/$fallbackJobId/preview' &&
              u.queryParameters['image_index'] == '0',
        ),
        isTrue,
      );

      // Tap thumbnail -> full-screen zoom opens using dataset preview URL
      await tester.tap(find.byType(Image).first);
      await tester.pumpAndSettle();
      expect(find.byType(InteractiveViewer), findsOneWidget);
      expect(find.text('frame_1.png (1/3)'), findsOneWidget);
      await tester.tap(find.byIcon(Icons.close));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
        },
        createHttpClient: (_) => _FakeImageHttpClient(),
      );
    },
  );

  testWidgets(
    'DetectionOverlay projects normalized boxes accurately across portrait, landscape, square, and edge cases',
    (WidgetTester tester) async {
      const detections = [
        DetectionResult(
          x: 0.5,
          y: 0.5,
          width: 0.4,
          height: 0.2,
          confidence: 0.94,
          classId: 0,
          className: 'housing',
        ),
        // Box near top-left edge to exercise label clamping & bounds clamping
        DetectionResult(
          x: 0.05,
          y: 0.03,
          width: 0.2,
          height: 0.1,
          confidence: 0.81,
          classId: 1,
          className: 'bolt_m6',
        ),
        // Box near bottom-right edge
        DetectionResult(
          x: 0.96,
          y: 0.95,
          width: 0.18,
          height: 0.2,
          confidence: 0.77,
          classId: 2,
          className: 'shaft',
        ),
      ];

      final viewports = <String, Size>{
        'portrait_9_16': const Size(360, 640),
        'landscape_16_9': const Size(640, 360),
        'square_1_1': const Size(400, 400),
        'ultrawide': const Size(800, 320),
      };

      for (final entry in viewports.entries) {
        final size = entry.value;

        // Verify exact mathematical projection & clamping for every detection
        final centerBox = detections[0].toAbsolute(
          size.width.round(),
          size.height.round(),
        );
        expect(centerBox['left'], closeTo(0.3 * size.width, 0.5), reason: entry.key);
        expect(centerBox['right'], closeTo(0.7 * size.width, 0.5), reason: entry.key);
        expect(centerBox['top'], closeTo(0.4 * size.height, 0.5), reason: entry.key);
        expect(centerBox['bottom'], closeTo(0.6 * size.height, 0.5), reason: entry.key);

        final topLeftBox = detections[1].toAbsolute(
          size.width.round(),
          size.height.round(),
        );
        expect(topLeftBox['left'], 0.0, reason: '${entry.key} left clamped to 0');
        expect(topLeftBox['top'], 0.0, reason: '${entry.key} top clamped to 0');

        final bottomRightBox = detections[2].toAbsolute(
          size.width.round(),
          size.height.round(),
        );
        expect(bottomRightBox['right'], size.width, reason: '${entry.key} right clamped');
        expect(bottomRightBox['bottom'], size.height, reason: '${entry.key} bottom clamped');

        // Exercise DetectionPainter directly on a Canvas
        final recorder = ui.PictureRecorder();
        final canvas = Canvas(recorder);
        final painter = DetectionPainter(
          detections: detections,
          previewSize: size,
          showLabels: true,
          showConfidence: true,
        );
        painter.paint(canvas, size);
        // Zero-size guard must not throw
        painter.paint(canvas, Size.zero);
        final picture = recorder.endRecording();
        picture.dispose();

        // Mount DetectionOverlay inside widget tree at this aspect ratio
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Center(
                child: SizedBox(
                  width: size.width,
                  height: size.height,
                  child: DetectionOverlay(
                    detections: detections,
                    previewSize: size,
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        expect(find.byType(DetectionOverlay), findsOneWidget);
        expect(tester.takeException(), isNull);
      }

      // Verify shouldRepaint reacts to detections/previewSize/flag changes
      final p1 = DetectionPainter(
        detections: detections,
        previewSize: const Size(360, 640),
        showLabels: true,
        showConfidence: true,
      );
      final pSame = DetectionPainter(
        detections: detections,
        previewSize: const Size(360, 640),
        showLabels: true,
        showConfidence: true,
      );
      final pDifferentSize = DetectionPainter(
        detections: detections,
        previewSize: const Size(640, 360),
        showLabels: true,
        showConfidence: true,
      );
      expect(p1.shouldRepaint(pSame), isFalse);
      expect(p1.shouldRepaint(pDifferentSize), isTrue);
    },
  );
}
