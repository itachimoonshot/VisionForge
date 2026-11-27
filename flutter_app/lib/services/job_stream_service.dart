import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../utils/api_config.dart';
import 'api_service.dart';

/// SSE progress payload from `GET /api/v1/jobs/{id}/stream`.
class JobProgressEvent {
  final String id;
  final String status;
  final int progress;
  final String? stage;
  final Map<String, dynamic>? metrics;
  final String? errorMessage;
  final String eventType;

  const JobProgressEvent({
    required this.id,
    required this.status,
    required this.progress,
    this.stage,
    this.metrics,
    this.errorMessage,
    this.eventType = 'progress',
  });

  factory JobProgressEvent.fromJson(
    Map<String, dynamic> json, {
    String eventType = 'progress',
  }) {
    final metrics = json['metrics'] is Map
        ? Map<String, dynamic>.from(json['metrics'] as Map)
        : (json['metrics_json'] is Map
            ? Map<String, dynamic>.from(json['metrics_json'] as Map)
            : null);

    final errorMessage = json['error_message']?.toString() ??
        (metrics?['error']?.toString());

    return JobProgressEvent(
      id: json['id']?.toString() ?? '',
      status: json['status']?.toString() ?? 'UNKNOWN',
      progress: (json['progress'] as num?)?.toInt() ?? 0,
      stage: json['stage']?.toString(),
      metrics: metrics,
      errorMessage: errorMessage,
      eventType: eventType,
    );
  }

  factory JobProgressEvent.error(String message) {
    return JobProgressEvent(
      id: '',
      status: 'FAILED',
      progress: 0,
      errorMessage: message,
      eventType: 'error',
    );
  }

  static bool isTerminalStatus(String status) {
    switch (status.toUpperCase()) {
      case 'SUCCESS':
      case 'COMPLETED':
      case 'FAILED':
      case 'CANCELLED':
        return true;
      default:
        return false;
    }
  }

  static bool isActiveStatus(String status) {
    switch (status.toUpperCase()) {
      case 'PENDING':
      case 'RUNNING':
      case 'QUEUED':
      case 'STARTED':
        return true;
      default:
        return false;
    }
  }
}

/// SSE client for job progress streaming.
class JobStreamService {
  /// Optional factory used in widget/integration tests to inject a mock
  /// streaming [http.Client] into screens that construct [JobStreamService].
  static http.Client Function()? clientFactoryForTesting;

  final http.Client _client;
  final bool _ownsClient;

  JobStreamService({http.Client? client})
      : _client = client ??
            (clientFactoryForTesting != null
                ? clientFactoryForTesting!()
                : http.Client()),
        _ownsClient = client == null && clientFactoryForTesting == null;

  String jobStreamUrl(String jobId) =>
      '${ApiConfig.baseUrl}${ApiConfig.jobs}/$jobId/stream';

  Stream<JobProgressEvent> streamJobProgress(
    String jobId,
    String token,
  ) async* {
    final request = http.Request('GET', Uri.parse(jobStreamUrl(jobId)));
    request.headers['Accept'] = 'text/event-stream';
    request.headers['Authorization'] = 'Bearer $token';
    request.headers['Cache-Control'] = 'no-cache';

    final response = await _client.send(request);

    if (response.statusCode != 200) {
      throw ApiException(
        'SSE connect failed (${response.statusCode})',
        statusCode: response.statusCode,
      );
    }

    var pending = '';
    await for (final chunk in response.stream.transform(utf8.decoder)) {
      pending += chunk.replaceAll('\r\n', '\n');

      while (pending.contains('\n\n')) {
        final splitIndex = pending.indexOf('\n\n');
        final block = pending.substring(0, splitIndex);
        pending = pending.substring(splitIndex + 2);

        final parsed = parseSseBlock(block);
        if (parsed == null) continue;

        yield parsed;

        if (parsed.eventType == 'error' ||
            JobProgressEvent.isTerminalStatus(parsed.status)) {
          return;
        }
      }
    }
  }

  /// Parse a single SSE event block. Returns `null` for comments / keepalives
  /// or malformed JSON lines.
  JobProgressEvent? parseSseBlock(String block) {
    String? eventType;
    final dataLines = <String>[];

    for (final rawLine in block.split('\n')) {
      final line = rawLine.trimRight();
      if (line.isEmpty || line.startsWith(':')) continue;
      if (line.startsWith('event:')) {
        eventType = line.substring(6).trim();
      } else if (line.startsWith('data:')) {
        dataLines.add(line.substring(5).trim());
      }
    }

    if (dataLines.isEmpty) return null;
    final dataLine = dataLines.join('\n');
    if (dataLine.isEmpty) return null;

    try {
      final data = jsonDecode(dataLine);
      if (data is! Map<String, dynamic>) return null;

      if (eventType == 'error') {
        return JobProgressEvent.error(
          data['message']?.toString() ?? 'Stream error',
        );
      }

      return JobProgressEvent.fromJson(data, eventType: eventType ?? 'progress');
    } catch (_) {
      return null;
    }
  }

  void dispose() {
    if (_ownsClient) {
      _client.close();
    }
  }
}
