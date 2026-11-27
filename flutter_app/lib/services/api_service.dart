import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:http/http.dart' as http;

import '../models/auth_token.dart';
import '../models/user.dart';
import '../utils/api_config.dart';

/// Structured exception for backend API failures.
class ApiException implements Exception {
  final String message;
  final int? statusCode;
  final int? retryAfterSeconds;

  const ApiException(
    this.message, {
    this.statusCode,
    this.retryAfterSeconds,
  });

  bool get isAuthError => statusCode == 401 || statusCode == 403;
  bool get isRateLimited => statusCode == 429;

  @override
  String toString() => message;
}

/// API service for backend communication with unified Bearer auth,
/// safe error parsing, and automatic 401 token refresh + retry.
class ApiService {
  http.Client _client;
  Dio _dio;
  AuthToken? _authToken;

  /// Optional callback registered by [AuthProvider] to refresh expired access
  /// tokens when an authenticated request returns HTTP 401.
  Future<AuthToken?> Function()? onTokenRefresh;
  Future<AuthToken?>? _inflightRefresh;

  // Singleton pattern for production app code
  static final ApiService _instance = ApiService._internal();
  factory ApiService() => _instance;

  ApiService._internal()
      : _client = http.Client(),
        _dio = _buildDefaultDio();

  /// Dedicated instance for unit tests with injected clients.
  ApiService.forTesting({
    http.Client? client,
    Dio? dio,
    this.onTokenRefresh,
  })  : _client = client ?? http.Client(),
        _dio = dio ?? _buildDefaultDio();

  static Dio _buildDefaultDio() {
    return Dio(
      BaseOptions(
        connectTimeout: const Duration(minutes: 5),
        receiveTimeout: const Duration(minutes: 10),
        sendTimeout: const Duration(minutes: 10),
      ),
    );
  }

  /// Swap HTTP client on singleton if needed for testing.
  void configureForTesting({http.Client? client, Dio? dio}) {
    if (client != null) _client = client;
    if (dio != null) _dio = dio;
  }

  /// Set authentication token.
  void setAuthToken(AuthToken token) {
    _authToken = token;
  }

  /// Clear authentication token.
  void clearAuthToken() {
    _authToken = null;
  }

  String? get currentAccessToken => _authToken?.accessToken;

  Map<String, String> _authJsonHeaders(String token) => {
        'Content-Type': 'application/json',
        'Accept': 'application/json',
        'Authorization': 'Bearer $token',
      };

  String _resolveToken(String? explicitToken) {
    final token = _authToken?.accessToken ?? explicitToken;
    if (token == null || token.isEmpty) {
      throw const ApiException('Not authenticated', statusCode: 401);
    }
    return token;
  }

  Future<String?> _refreshTokenCoalesced() async {
    final refresher = onTokenRefresh;
    if (refresher == null) return null;

    _inflightRefresh ??= refresher().whenComplete(() {
      _inflightRefresh = null;
    });

    try {
      final refreshed = await _inflightRefresh;
      if (refreshed != null) {
        _authToken = refreshed;
        return refreshed.accessToken;
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  /// Execute an `http` call with a timeout and clean [ApiException] wrapping.
  Future<http.Response> _runHttp(
    Future<http.Response> Function() call, {
    Duration timeout = ApiConfig.connectionTimeout,
  }) async {
    try {
      return await call().timeout(timeout);
    } on TimeoutException {
      throw const ApiException(
        'Connection timed out. Check that the backend server is reachable.',
      );
    }
  }

  /// Execute an authenticated `http` request, refreshing once on 401.
  Future<http.Response> _sendAuthorized(
    String? explicitToken,
    Future<http.Response> Function(String token) request, {
    Duration timeout = ApiConfig.connectionTimeout,
  }) async {
    final initialToken = _resolveToken(explicitToken);
    var response = await _runHttp(() => request(initialToken), timeout: timeout);

    if (response.statusCode == 401) {
      final newToken = await _refreshTokenCoalesced();
      if (newToken != null && newToken.isNotEmpty) {
        response = await _runHttp(() => request(newToken), timeout: timeout);
      }
    }
    return response;
  }

  /// Execute an authenticated `Dio` request, refreshing once on 401.
  Future<Response<T>> _sendAuthorizedDio<T>(
    String? explicitToken,
    Future<Response<T>> Function(String token) request,
  ) async {
    final initialToken = _resolveToken(explicitToken);
    try {
      return await request(initialToken);
    } on DioException catch (e) {
      if (e.response?.statusCode == 401) {
        final newToken = await _refreshTokenCoalesced();
        if (newToken != null && newToken.isNotEmpty) {
          try {
            return await request(newToken);
          } on DioException catch (retryErr) {
            throw _dioExceptionToApiException(retryErr);
          }
        }
      }
      throw _dioExceptionToApiException(e);
    }
  }

  /// Parse backend error bodies safely (handles JSON string details, FastAPI
  /// 422 validation error lists, 429 Retry-After, and non-JSON HTML responses).
  static ApiException parseErrorResponse(
    int statusCode,
    String body, {
    Map<String, String>? headers,
    String fallback = 'Request failed',
  }) {
    final retryAfter = _parseRetryAfter(headers);

    if (statusCode == 429) {
      final waitMsg = retryAfter != null
          ? 'Too many requests. Please wait ${retryAfter}s and try again.'
          : 'Too many requests. Please try again shortly.';
      return ApiException(
        waitMsg,
        statusCode: statusCode,
        retryAfterSeconds: retryAfter,
      );
    }

    String message = fallback;
    final trimmed = body.trim();
    if (trimmed.isNotEmpty) {
      try {
        final decoded = jsonDecode(trimmed);
        final extracted = _extractDetail(decoded);
        if (extracted != null && extracted.isNotEmpty) {
          message = extracted;
        }
      } catch (_) {
        // Non-JSON response (e.g. nginx 502/503 HTML page)
        if (!trimmed.startsWith('<')) {
          message = trimmed.length > 200
              ? '${trimmed.substring(0, 200)}…'
              : trimmed;
        } else {
          message = '$fallback (HTTP $statusCode)';
        }
      }
    } else {
      message = '$fallback (HTTP $statusCode)';
    }

    return ApiException(
      message,
      statusCode: statusCode,
      retryAfterSeconds: retryAfter,
    );
  }

  static String? _extractDetail(dynamic decoded) {
    if (decoded is Map) {
      final detail = decoded['detail'] ?? decoded['message'] ?? decoded['error'];
      if (detail is String) return detail;
      if (detail is List) {
        final parts = detail
            .map((item) {
              if (item is Map && item['msg'] != null) {
                final loc = item['loc'];
                final field = loc is List && loc.isNotEmpty ? '${loc.last}: ' : '';
                return '$field${item['msg']}';
              }
              return item.toString();
            })
            .where((s) => s.isNotEmpty)
            .toList();
        if (parts.isNotEmpty) return parts.join('; ');
      }
    }
    return null;
  }

  static int? _parseRetryAfter(Map<String, String>? headers) {
    if (headers == null) return null;
    for (final entry in headers.entries) {
      if (entry.key.toLowerCase() == 'retry-after') {
        return int.tryParse(entry.value.trim());
      }
    }
    return null;
  }

  static ApiException _dioExceptionToApiException(DioException e) {
    if (e.type == DioExceptionType.connectionTimeout) {
      return const ApiException(
        'Connection timeout. Please check your network connection.',
      );
    } else if (e.type == DioExceptionType.sendTimeout) {
      return const ApiException(
        'Upload timeout. The file is too large or the connection is too slow.',
      );
    } else if (e.type == DioExceptionType.receiveTimeout) {
      return const ApiException('Server response timeout. Please try again.');
    } else if (e.response != null) {
      final status = e.response!.statusCode ?? 500;
      final data = e.response!.data;
      String rawBody = '';
      if (data is String) {
        rawBody = data;
      } else if (data is Map || data is List) {
        rawBody = jsonEncode(data);
      }
      final headerMap = <String, String>{};
      e.response!.headers.forEach((k, v) {
        if (v.isNotEmpty) headerMap[k] = v.first;
      });
      return parseErrorResponse(
        status,
        rawBody,
        headers: headerMap,
        fallback: 'Request failed',
      );
    }
    return ApiException('Network error: ${e.message ?? 'Connection failed'}');
  }

  // ---------------------------------------------------------------------------
  // Authentication
  // ---------------------------------------------------------------------------

  /// Register a new user.
  Future<User> register({
    required String email,
    required String password,
    String? fullName,
  }) async {
    final response = await _runHttp(
      () => _client.post(
        Uri.parse('${ApiConfig.baseUrl}${ApiConfig.authRegister}'),
        headers: const {'Content-Type': 'application/json'},
        body: jsonEncode({
          'email': email,
          'password': password,
          if (fullName != null && fullName.isNotEmpty) 'full_name': fullName,
        }),
      ),
    );

    if (response.statusCode == 201) {
      return User.fromJson(jsonDecode(response.body) as Map<String, dynamic>);
    }
    throw parseErrorResponse(
      response.statusCode,
      response.body,
      headers: response.headers,
      fallback: 'Registration failed',
    );
  }

  /// Login with email and password.
  Future<AuthToken> login({
    required String email,
    required String password,
  }) async {
    final response = await _runHttp(
      () => _client.post(
        Uri.parse('${ApiConfig.baseUrl}${ApiConfig.authLogin}'),
        headers: const {'Content-Type': 'application/json'},
        body: jsonEncode({
          'email': email,
          'password': password,
        }),
      ),
    );

    if (response.statusCode == 200) {
      final token =
          AuthToken.fromJson(jsonDecode(response.body) as Map<String, dynamic>);
      setAuthToken(token);
      return token;
    }
    throw parseErrorResponse(
      response.statusCode,
      response.body,
      headers: response.headers,
      fallback: 'Login failed',
    );
  }

  /// Refresh access token using refresh token.
  Future<AuthToken> refreshToken(String refreshToken) async {
    final response = await _runHttp(
      () => _client.post(
        Uri.parse('${ApiConfig.baseUrl}${ApiConfig.authRefresh}'),
        headers: const {'Content-Type': 'application/json'},
        body: jsonEncode({'refresh_token': refreshToken}),
      ),
    );

    if (response.statusCode == 200) {
      final token =
          AuthToken.fromJson(jsonDecode(response.body) as Map<String, dynamic>);
      setAuthToken(token);
      return token;
    }
    throw parseErrorResponse(
      response.statusCode,
      response.body,
      headers: response.headers,
      fallback: 'Token refresh failed',
    );
  }

  /// Get current authenticated user profile (`GET /api/v1/auth/me`).
  Future<User> getCurrentUser([String? token]) async {
    final response = await _sendAuthorized(
      token,
      (t) => _client.get(
        Uri.parse('${ApiConfig.baseUrl}${ApiConfig.authMe}'),
        headers: _authJsonHeaders(t),
      ),
    );

    if (response.statusCode == 200) {
      return User.fromJson(jsonDecode(response.body) as Map<String, dynamic>);
    }
    throw parseErrorResponse(
      response.statusCode,
      response.body,
      headers: response.headers,
      fallback: 'Failed to load user profile',
    );
  }

  /// Change password (`POST /api/v1/auth/change-password`).
  Future<void> changePassword({
    String? token,
    required String currentPassword,
    required String newPassword,
  }) async {
    final response = await _sendAuthorized(
      token,
      (t) => _client.post(
        Uri.parse('${ApiConfig.baseUrl}${ApiConfig.authChangePassword}'),
        headers: _authJsonHeaders(t),
        body: jsonEncode({
          'current_password': currentPassword,
          'new_password': newPassword,
        }),
      ),
    );

    if (response.statusCode != 200 && response.statusCode != 204) {
      throw parseErrorResponse(
        response.statusCode,
        response.body,
        headers: response.headers,
        fallback: 'Failed to change password',
      );
    }
  }

  // ---------------------------------------------------------------------------
  // Projects
  // ---------------------------------------------------------------------------

  /// Get user projects (requests up to [pageSize] items, default 100).
  Future<List<dynamic>> getProjects(
    String? token, {
    int page = 1,
    int pageSize = 100,
  }) async {
    final uri = Uri.parse('${ApiConfig.baseUrl}${ApiConfig.projects}/').replace(
      queryParameters: {
        'page': page.toString(),
        'page_size': pageSize.toString(),
      },
    );

    final response = await _sendAuthorized(
      token,
      (t) => _client.get(uri, headers: _authJsonHeaders(t)),
    );

    if (response.statusCode == 200) {
      final data = jsonDecode(response.body);
      if (data is List) return data;
      if (data is Map && data['projects'] is List) {
        return data['projects'] as List<dynamic>;
      }
      return [];
    }
    throw parseErrorResponse(
      response.statusCode,
      response.body,
      headers: response.headers,
      fallback: 'Failed to load projects',
    );
  }

  /// Update project metadata (`PATCH /api/v1/projects/{id}`).
  Future<Map<String, dynamic>> updateProject(
    String? token,
    String projectId, {
    String? name,
    String? description,
    Map<String, dynamic>? classMap,
  }) async {
    final payload = <String, dynamic>{
      if (name != null) 'name': name,
      if (description != null) 'description': description,
      if (classMap != null) 'class_map': classMap,
    };

    final response = await _sendAuthorized(
      token,
      (t) => _client.patch(
        Uri.parse('${ApiConfig.baseUrl}${ApiConfig.projects}/$projectId'),
        headers: _authJsonHeaders(t),
        body: jsonEncode(payload),
      ),
    );

    if (response.statusCode == 200) {
      return Map<String, dynamic>.from(jsonDecode(response.body) as Map);
    }
    throw parseErrorResponse(
      response.statusCode,
      response.body,
      headers: response.headers,
      fallback: 'Failed to update project',
    );
  }

  /// Delete a project (`DELETE /api/v1/projects/{id}`).
  Future<void> deleteProject(String? token, String projectId) async {
    final response = await _sendAuthorized(
      token,
      (t) => _client.delete(
        Uri.parse('${ApiConfig.baseUrl}${ApiConfig.projects}/$projectId'),
        headers: _authJsonHeaders(t),
      ),
    );

    if (response.statusCode != 204 && response.statusCode != 200) {
      throw parseErrorResponse(
        response.statusCode,
        response.body,
        headers: response.headers,
        fallback: 'Failed to delete project',
      );
    }
  }

  /// Full class map for a project: `{object_to_class, class_names, source}`.
  /// Returns `null` when no explicit class map is set (404).
  Future<Map<String, dynamic>?> getProjectClassMap(
    String? token,
    String projectId,
  ) async {
    final response = await _sendAuthorized(
      token,
      (t) => _client.get(
        Uri.parse(
          '${ApiConfig.baseUrl}${ApiConfig.projects}/$projectId/class-map',
        ),
        headers: _authJsonHeaders(t),
      ),
    );
    if (response.statusCode == 200) {
      return Map<String, dynamic>.from(jsonDecode(response.body) as Map);
    } else if (response.statusCode == 404) {
      return null;
    }
    throw parseErrorResponse(
      response.statusCode,
      response.body,
      headers: response.headers,
      fallback: 'Failed to load class map',
    );
  }

  /// Set/override a project's class map via `PATCH /projects/{id}`.
  Future<void> setProjectClassMap(
    String? token,
    String projectId,
    Map<String, dynamic> classMap,
  ) async {
    await updateProject(token, projectId, classMap: classMap);
  }

  /// Recognized manufacturing features for a STEP project.
  /// Returns `{project_id, features:[...], total, class_names:[...]}` or `null`.
  Future<Map<String, dynamic>?> getProjectFeatures(
    String? token,
    String projectId,
  ) async {
    final response = await _sendAuthorized(
      token,
      (t) => _client.get(
        Uri.parse(
          '${ApiConfig.baseUrl}${ApiConfig.projects}/$projectId/features',
        ),
        headers: _authJsonHeaders(t),
      ),
    );
    if (response.statusCode == 200) {
      return Map<String, dynamic>.from(jsonDecode(response.body) as Map);
    } else if (response.statusCode == 404) {
      return null;
    }
    throw parseErrorResponse(
      response.statusCode,
      response.body,
      headers: response.headers,
      fallback: 'Failed to load project features',
    );
  }

  /// Upload any supported design file (`.step/.stp/.blend/.obj/.stl/.fbx`).
  /// Creates a project from `(name, file)` and returns the project map.
  Future<Map<String, dynamic>> uploadProjectFile({
    String? token,
    required String name,
    String? description,
    required String filePath,
    Function(int sent, int total)? onProgress,
  }) async {
    final fileName = filePath.split(Platform.pathSeparator).last;
    final resp = await _sendAuthorizedDio<dynamic>(token, (t) async {
      final formData = FormData.fromMap({
        'name': name,
        if (description != null && description.isNotEmpty)
          'description': description,
        'file': await MultipartFile.fromFile(filePath, filename: fileName),
      });
      return _dio.post<dynamic>(
        '${ApiConfig.baseUrl}${ApiConfig.projectsUpload}',
        data: formData,
        options: Options(headers: {'Authorization': 'Bearer $t'}),
        onSendProgress: (s, total) => onProgress?.call(s, total),
      );
    });

    if (resp.statusCode != 201 && resp.statusCode != 200) {
      throw parseErrorResponse(
        resp.statusCode ?? 500,
        resp.data?.toString() ?? '',
        fallback: 'Upload failed',
      );
    }
    return Map<String, dynamic>.from(resp.data as Map);
  }

  // ---------------------------------------------------------------------------
  // Jobs
  // ---------------------------------------------------------------------------

  /// Create a render or train job (`POST /api/v1/jobs/`).
  Future<Map<String, dynamic>> createJob({
    String? token,
    required String projectId,
    required String jobType,
    required Map<String, dynamic> config,
  }) async {
    final response = await _sendAuthorized(
      token,
      (t) => _client.post(
        Uri.parse('${ApiConfig.baseUrl}${ApiConfig.jobs}/'),
        headers: _authJsonHeaders(t),
        body: jsonEncode({
          'project_id': projectId,
          'job_type': jobType,
          'config': config,
        }),
      ),
    );

    if (response.statusCode == 201 || response.statusCode == 200) {
      return Map<String, dynamic>.from(jsonDecode(response.body) as Map);
    }
    throw parseErrorResponse(
      response.statusCode,
      response.body,
      headers: response.headers,
      fallback: 'Failed to create job',
    );
  }

  /// Create a YOLO training job with validated backend keys (`job_type: 'train'`).
  Future<Map<String, dynamic>> createTrainingJob(
    String? token, {
    required String projectId,
    String model = 'yolo11n-seg.pt',
    int epochs = 50,
    int batchSize = 16,
    int imgsz = 320,
  }) {
    return createJob(
      token: token,
      projectId: projectId,
      jobType: 'train',
      config: {
        'model': model,
        'epochs': epochs,
        'batch_size': batchSize,
        'imgsz': imgsz,
      },
    );
  }

  /// Get single job details (`GET /api/v1/jobs/{id}`).
  Future<Map<String, dynamic>> getJob(String? token, String jobId) async {
    final response = await _sendAuthorized(
      token,
      (t) => _client.get(
        Uri.parse('${ApiConfig.baseUrl}${ApiConfig.jobs}/$jobId'),
        headers: _authJsonHeaders(t),
      ),
    );

    if (response.statusCode == 200) {
      return Map<String, dynamic>.from(jsonDecode(response.body) as Map);
    }
    throw parseErrorResponse(
      response.statusCode,
      response.body,
      headers: response.headers,
      fallback: 'Failed to load job status',
    );
  }

  /// List jobs, optionally filtered by project (requests up to [pageSize], default 100).
  Future<List<dynamic>> getTrainingJobs(
    String? token, [
    String? projectId,
    int page = 1,
    int pageSize = 100,
  ]) async {
    final queryParams = <String, String>{
      'page': page.toString(),
      'page_size': pageSize.toString(),
      if (projectId != null) 'project_id': projectId,
    };
    final uri = Uri.parse('${ApiConfig.baseUrl}${ApiConfig.jobs}/')
        .replace(queryParameters: queryParams);

    final response = await _sendAuthorized(
      token,
      (t) => _client.get(uri, headers: _authJsonHeaders(t)),
    );

    if (response.statusCode == 200) {
      final data = jsonDecode(response.body);
      if (data is List) return data;
      if (data is Map && data['jobs'] is List) {
        return data['jobs'] as List<dynamic>;
      }
      return [];
    }
    throw parseErrorResponse(
      response.statusCode,
      response.body,
      headers: response.headers,
      fallback: 'Failed to load jobs',
    );
  }

  /// List annotated preview filenames for a render job.
  Future<List<String>> getJobPreviews(String? token, String jobId) async {
    final response = await _sendAuthorized(
      token,
      (t) => _client.get(
        Uri.parse('${ApiConfig.baseUrl}${ApiConfig.jobs}/$jobId/previews'),
        headers: _authJsonHeaders(t),
      ),
    );
    if (response.statusCode == 200) {
      final data = jsonDecode(response.body);
      final list = data is Map ? data['previews'] : null;
      return list is List ? list.map((e) => e.toString()).toList() : [];
    } else if (response.statusCode == 404) {
      return [];
    }
    throw parseErrorResponse(
      response.statusCode,
      response.body,
      headers: response.headers,
      fallback: 'Failed to list previews',
    );
  }

  /// Full URL for a single annotated preview image (needs auth header).
  String jobPreviewUrl(String jobId, String filename) =>
      '${ApiConfig.baseUrl}${ApiConfig.jobs}/$jobId/previews/$filename';

  /// Check backend health endpoint (`GET /health`).
  Future<http.Response> checkHealth([String? baseUrl]) {
    final target = baseUrl ?? ApiConfig.baseUrl;
    final uri = Uri.parse('$target${ApiConfig.health}');
    return _runHttp(() => _client.get(uri));
  }

  /// Get dataset metadata & image count (`GET /api/v1/datasets/{job_id}/info`).
  /// Returns `null` on 404.
  Future<Map<String, dynamic>?> getDatasetInfo(
    String? token,
    String jobId,
  ) async {
    final response = await _sendAuthorized(
      token,
      (t) => _client.get(
        Uri.parse('${ApiConfig.baseUrl}${ApiConfig.datasets}/$jobId/info'),
        headers: _authJsonHeaders(t),
      ),
    );
    if (response.statusCode == 200) {
      return Map<String, dynamic>.from(jsonDecode(response.body) as Map);
    } else if (response.statusCode == 404) {
      return null;
    }
    throw parseErrorResponse(
      response.statusCode,
      response.body,
      headers: response.headers,
      fallback: 'Failed to load dataset info',
    );
  }

  /// Full URL for a rendered dataset preview image (`GET /api/v1/datasets/{job_id}/preview`).
  String datasetPreviewUrl(String jobId, {int imageIndex = 0}) =>
      '${ApiConfig.baseUrl}${ApiConfig.datasets}/$jobId/preview?image_index=$imageIndex';

  /// Cancel an active job (`DELETE /api/v1/jobs/{id}`).
  Future<void> cancelJob(String? token, String jobId) async {
    final response = await _sendAuthorized(
      token,
      (t) => _client.delete(
        Uri.parse('${ApiConfig.baseUrl}${ApiConfig.jobs}/$jobId'),
        headers: _authJsonHeaders(t),
      ),
    );
    if (response.statusCode != 204 && response.statusCode != 200) {
      throw parseErrorResponse(
        response.statusCode,
        response.body,
        headers: response.headers,
        fallback: 'Failed to cancel job',
      );
    }
  }

  // ---------------------------------------------------------------------------
  // Models
  // ---------------------------------------------------------------------------

  /// List trained models for the current user.
  Future<List<Map<String, dynamic>>> getModels(
    String? token, {
    String? projectId,
    int page = 1,
    int pageSize = 50,
  }) async {
    final uri = Uri.parse('${ApiConfig.baseUrl}${ApiConfig.models}/').replace(
      queryParameters: {
        'page': page.toString(),
        'page_size': pageSize.toString(),
        if (projectId != null) 'project_id': projectId,
      },
    );

    final response = await _sendAuthorized(
      token,
      (t) => _client.get(uri, headers: _authJsonHeaders(t)),
    );

    if (response.statusCode == 200) {
      final data = jsonDecode(response.body);
      if (data is Map && data['models'] is List) {
        return (data['models'] as List)
            .map((m) => Map<String, dynamic>.from(m as Map))
            .toList();
      }
      return [];
    }
    throw parseErrorResponse(
      response.statusCode,
      response.body,
      headers: response.headers,
      fallback: 'Failed to load models',
    );
  }

  /// Get details for a single trained model (`GET /api/v1/models/{id}`).
  Future<Map<String, dynamic>?> getModel(String? token, String modelId) async {
    final response = await _sendAuthorized(
      token,
      (t) => _client.get(
        Uri.parse('${ApiConfig.baseUrl}${ApiConfig.models}/$modelId'),
        headers: _authJsonHeaders(t),
      ),
    );
    if (response.statusCode == 200) {
      return Map<String, dynamic>.from(jsonDecode(response.body) as Map);
    } else if (response.statusCode == 404) {
      return null;
    }
    throw parseErrorResponse(
      response.statusCode,
      response.body,
      headers: response.headers,
      fallback: 'Failed to load model',
    );
  }

  /// Stream-download PyTorch model weights directly to disk.
  Future<void> downloadModel(
    String? token,
    String modelId,
    String savePath, {
    Function(int received, int total)? onProgress,
  }) async {
    await _sendAuthorizedDio<dynamic>(token, (t) {
      return _dio.download(
        '${ApiConfig.baseUrl}${ApiConfig.models}/$modelId/download',
        savePath,
        options: Options(headers: {'Authorization': 'Bearer $t'}),
        onReceiveProgress: onProgress,
      );
    });
  }

  /// Trigger server-side export of a trained model to the given format.
  Future<Map<String, dynamic>> exportModel(
    String? token,
    String modelId, {
    String format = 'tflite',
    int imgsz = 640,
    bool optimize = false,
    bool half = false,
    bool int8 = false,
  }) async {
    final response = await _sendAuthorized(
      token,
      (t) => _client.post(
        Uri.parse('${ApiConfig.baseUrl}${ApiConfig.models}/$modelId/export'),
        headers: _authJsonHeaders(t),
        body: jsonEncode({
          'format': format,
          'imgsz': imgsz,
          'optimize': optimize,
          'half': half,
          'int8': int8,
          'simplify': true,
          'batch': 1,
        }),
      ),
      timeout: const Duration(minutes: 5),
    );

    if (response.statusCode == 200) {
      return Map<String, dynamic>.from(jsonDecode(response.body) as Map);
    }
    throw parseErrorResponse(
      response.statusCode,
      response.body,
      headers: response.headers,
      fallback: 'Model export failed',
    );
  }

  /// Stream-download an already-exported model file directly to [savePath].
  Future<void> downloadExportedModel(
    String? token,
    String modelId,
    String format,
    String savePath, {
    Function(int received, int total)? onProgress,
  }) async {
    await _sendAuthorizedDio<dynamic>(token, (t) {
      return _dio.download(
        '${ApiConfig.baseUrl}${ApiConfig.models}/$modelId/export/$format/download',
        savePath,
        options: Options(headers: {'Authorization': 'Bearer $t'}),
        onReceiveProgress: onProgress,
      );
    });
  }

  /// Download the labels `.txt` file for a trained model.
  /// Returns `false` if the server responds 404 (no class names recorded).
  Future<bool> downloadModelLabels(
    String? token,
    String modelId,
    String savePath,
  ) async {
    try {
      await _sendAuthorizedDio<dynamic>(token, (t) {
        return _dio.download(
          '${ApiConfig.baseUrl}${ApiConfig.models}/$modelId/labels',
          savePath,
          options: Options(headers: {'Authorization': 'Bearer $t'}),
        );
      });
      return true;
    } on ApiException catch (e) {
      if (e.statusCode == 404) {
        final f = File(savePath);
        if (await f.exists()) {
          await f.delete();
        }
        return false;
      }
      rethrow;
    }
  }

  /// Full TFLite package download: export -> download `.tflite` -> download `labels.txt`.
  ///
  /// Uses [imgsz] matching the model's training image size (defaults to 640).
  /// Missing labels (404) are handled gracefully without failing the download.
  Future<String> downloadTFLitePackage(
    String? token,
    String modelId,
    String modelDir, {
    int imgsz = 640,
    Function(String stage, int received, int total)? onProgress,
  }) async {
    final dir = Directory(modelDir);
    await dir.create(recursive: true);

    // 1 — trigger export
    onProgress?.call('exporting', 0, 1);
    final exportResult = await exportModel(
      token,
      modelId,
      format: 'tflite',
      imgsz: imgsz,
    );
    if (exportResult['success'] != true) {
      throw ApiException(
        'Export failed: ${exportResult['error_message'] ?? 'Unknown error'}',
      );
    }

    // 2 — download TFLite file
    final tflitePath = '$modelDir/model.tflite';
    await downloadExportedModel(
      token,
      modelId,
      'tflite',
      tflitePath,
      onProgress: (r, t) => onProgress?.call('downloading_model', r, t),
    );

    // 3 — download labels (gracefully skip if server has no class_names -> 404)
    final labelsPath = '$modelDir/labels.txt';
    await downloadModelLabels(token, modelId, labelsPath);

    return tflitePath;
  }

  /// Dispose client.
  void dispose() {
    _client.close();
  }
}
