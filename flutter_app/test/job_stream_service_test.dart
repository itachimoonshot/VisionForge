import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:yolo_vision_app/services/api_service.dart';
import 'package:yolo_vision_app/services/job_stream_service.dart';

void main() {
  group('JobProgressEvent', () {
    test('parses top-level error_message and metrics error fallback', () {
      final ev1 = JobProgressEvent.fromJson({
        'id': 'j1',
        'status': 'FAILED',
        'progress': 42,
        'stage': 'render',
        'error_message': 'Blender crashed',
      });
      expect(ev1.errorMessage, 'Blender crashed');
      expect(JobProgressEvent.isTerminalStatus(ev1.status), isTrue);

      final ev2 = JobProgressEvent.fromJson({
        'id': 'j2',
        'status': 'FAILED',
        'progress': 10,
        'metrics': {'error': 'OOM during training'},
      });
      expect(ev2.errorMessage, 'OOM during training');
    });

    test('recognizes all active and terminal statuses', () {
      for (final s in ['PENDING', 'QUEUED', 'RUNNING', 'STARTED']) {
        expect(JobProgressEvent.isActiveStatus(s), isTrue, reason: s);
        expect(JobProgressEvent.isTerminalStatus(s), isFalse, reason: s);
      }
      for (final s in ['SUCCESS', 'COMPLETED', 'FAILED', 'CANCELLED']) {
        expect(JobProgressEvent.isTerminalStatus(s), isTrue, reason: s);
        expect(JobProgressEvent.isActiveStatus(s), isFalse, reason: s);
      }
    });
  });

  group('JobStreamService SSE parsing', () {
    test('ignores keepalive comments and malformed JSON blocks', () {
      final service = JobStreamService();
      expect(service.parseSseBlock(': keepalive'), isNull);
      expect(service.parseSseBlock('data: {not-valid-json'), isNull);

      final errEv = service.parseSseBlock(
        'event: error\ndata: {"message": "job not found"}',
      );
      expect(errEv, isNotNull);
      expect(errEv!.eventType, 'error');
      expect(errEv.errorMessage, 'job not found');
      service.dispose();
    });

    test('streams chunked SSE blocks and closes on terminal event', () async {
      final mockClient = MockClient.streaming((request, _) async {
        expect(request.headers['Authorization'], 'Bearer tok-1');
        expect(request.headers['Accept'], 'text/event-stream');

        final stream = Stream<List<int>>.fromIterable([
          utf8.encode(': keepalive\n\n'),
          utf8.encode(
            'event: progress\ndata: {"id":"job-1","status":"RUNNING","progress":50,"stage":"train"}\n\n',
          ),
          utf8.encode(
            'event: progress\ndata: {"id":"job-1","status":"SUCCESS","progress":100,"stage":"train"}\n\n',
          ),
        ]);
        return http.StreamedResponse(stream, 200);
      });

      final service = JobStreamService(client: mockClient);
      final events = await service.streamJobProgress('job-1', 'tok-1').toList();

      expect(events.length, 2);
      expect(events[0].progress, 50);
      expect(events[0].status, 'RUNNING');
      expect(events[1].progress, 100);
      expect(events[1].status, 'SUCCESS');
      service.dispose();
    });

    test('throws ApiException with 401 when SSE returns unauthorized', () async {
      final mockClient = MockClient.streaming((request, _) async {
        return http.StreamedResponse(const Stream.empty(), 401);
      });

      final service = JobStreamService(client: mockClient);
      await expectLater(
        service.streamJobProgress('job-1', 'expired').toList(),
        throwsA(
          isA<ApiException>().having((e) => e.statusCode, 'statusCode', 401),
        ),
      );
      service.dispose();
    });
  });
}
