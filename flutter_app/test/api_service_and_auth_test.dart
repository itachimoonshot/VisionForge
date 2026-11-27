import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:yolo_vision_app/models/auth_token.dart';
import 'package:yolo_vision_app/providers/auth_provider.dart';
import 'package:yolo_vision_app/services/api_service.dart';
import 'package:yolo_vision_app/utils/api_config.dart';

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    ApiConfig.resetInMemory();
  });

  group('ApiService error parsing & contract alignment', () {
    test('parses 422 FastAPI validation list, 429 Retry-After, and HTML 502', () {
      final e422 = ApiService.parseErrorResponse(
        422,
        jsonEncode({
          'detail': [
            {
              'loc': ['body', 'password'],
              'msg': 'String should have at least 8 characters',
            },
          ],
        }),
      );
      expect(e422.statusCode, 422);
      expect(e422.message, contains('password'));
      expect(e422.message, contains('at least 8 characters'));

      final e429 = ApiService.parseErrorResponse(
        429,
        '{}',
        headers: {'Retry-After': '45'},
      );
      expect(e429.isRateLimited, isTrue);
      expect(e429.retryAfterSeconds, 45);
      expect(e429.message, contains('45s'));

      final e502 = ApiService.parseErrorResponse(
        502,
        '<html><body>Bad Gateway</body></html>',
        fallback: 'Failed to load projects',
      );
      expect(e502.statusCode, 502);
      expect(e502.message, 'Failed to load projects (HTTP 502)');
    });

    test('createTrainingJob sends job_type=train, canonical yolo11 model, imgsz and Bearer', () async {
      late http.Request captured;
      final client = MockClient((req) async {
        captured = req;
        return http.Response(jsonEncode({'id': 'job-99', 'status': 'PENDING'}), 201);
      });

      final api = ApiService.forTesting(client: client);
      final res = await api.createTrainingJob(
        'my-token',
        projectId: 'proj-1',
        epochs: 30,
        batchSize: 8,
        imgsz: 320,
      );

      expect(res['id'], 'job-99');
      expect(captured.headers['Authorization'], 'Bearer my-token');
      final body = jsonDecode(captured.body) as Map<String, dynamic>;
      expect(body['job_type'], 'train');
      expect(body['config']['model'], 'yolo11n-seg.pt');
      expect(body['config']['imgsz'], 320);
      expect(body['config'].containsKey('device'), isFalse);
      api.dispose();
    });

    test('getProjects and getTrainingJobs request page_size=100', () async {
      final urls = <Uri>[];
      final client = MockClient((req) async {
        urls.add(req.url);
        if (req.url.path.contains('/projects')) {
          return http.Response(jsonEncode({'projects': []}), 200);
        }
        return http.Response(jsonEncode({'jobs': []}), 200);
      });

      final api = ApiService.forTesting(client: client);
      await api.getProjects('tok');
      await api.getTrainingJobs('tok', 'proj-1');

      expect(urls[0].queryParameters['page_size'], '100');
      expect(urls[1].queryParameters['page_size'], '100');
      expect(urls[1].queryParameters['project_id'], 'proj-1');
      api.dispose();
    });

    test('retries once on 401 after coalesced token refresh', () async {
      int refreshCalls = 0;
      int projectCalls = 0;

      final client = MockClient((req) async {
        projectCalls++;
        if (req.headers['Authorization'] == 'Bearer expired-token') {
          return http.Response(jsonEncode({'detail': 'Token expired'}), 401);
        }
        expect(req.headers['Authorization'], 'Bearer fresh-token');
        return http.Response(
          jsonEncode({
            'projects': [
              {'id': 'p1', 'name': 'Bracket'},
            ],
          }),
          200,
        );
      });

      final api = ApiService.forTesting(
        client: client,
        onTokenRefresh: () async {
          refreshCalls++;
          return AuthToken(
            accessToken: 'fresh-token',
            refreshToken: 'new-refresh',
          );
        },
      );
      api.setAuthToken(
        AuthToken(accessToken: 'expired-token', refreshToken: 'old-refresh'),
      );

      final projects = await api.getProjects('expired-token');
      expect(refreshCalls, 1);
      expect(projectCalls, 2);
      expect(projects.length, 1);
      expect(projects.first['name'], 'Bracket');
      api.dispose();
    });

    test('downloadModelLabels converts 404 after 401 refresh into false (no raw DioException)', () async {
      int calls = 0;
      final dio = Dio();
      dio.interceptors.add(
        InterceptorsWrapper(
          onRequest: (options, handler) {
            calls++;
            if (calls == 1) {
              handler.reject(
                DioException(
                  requestOptions: options,
                  response: Response(
                    requestOptions: options,
                    statusCode: 401,
                    data: ResponseBody.fromString('{"detail":"Expired"}', 401),
                  ),
                  type: DioExceptionType.badResponse,
                ),
              );
              return;
            }
            handler.reject(
              DioException(
                requestOptions: options,
                response: Response(
                  requestOptions: options,
                  statusCode: 404,
                  data: ResponseBody.fromString('{"detail":"No labels"}', 404),
                ),
                type: DioExceptionType.badResponse,
              ),
            );
          },
        ),
      );

      final api = ApiService.forTesting(
        dio: dio,
        onTokenRefresh: () async => AuthToken(
          accessToken: 'fresh',
          refreshToken: 'ref',
        ),
      );
      final tmp = File('${Directory.systemTemp.path}/vf_labels_test.txt');
      final hasLabels = await api.downloadModelLabels('expired', 'm-1', tmp.path);
      expect(hasLabels, isFalse);
      expect(calls, 2);
      api.dispose();
    });

    test('wraps TimeoutException into user-friendly ApiException', () async {
      final client = MockClient((req) async {
        throw TimeoutException('Timed out');
      });
      final api = ApiService.forTesting(client: client);
      await expectLater(
        api.getProjects('tok'),
        throwsA(
          isA<ApiException>()
              .having((e) => e.message, 'message', contains('timed out')),
        ),
      );
      api.dispose();
    });
  });

  group('AuthProvider lifecycle', () {
    test('login fetches /auth/me, scrubs legacy saved_password, and logout clears', () async {
      SharedPreferences.setMockInitialValues({
        'saved_password': 'leaky-old-password',
      });

      final client = MockClient((req) async {
        if (req.url.path.endsWith('/auth/login/json')) {
          return http.Response(
            jsonEncode({
              'access_token': 'acc-1',
              'refresh_token': 'ref-1',
              'token_type': 'bearer',
            }),
            200,
          );
        }
        if (req.url.path.endsWith('/auth/me')) {
          expect(req.headers['Authorization'], 'Bearer acc-1');
          return http.Response(
            jsonEncode({
              'id': 'u-1',
              'email': 'demo@visionforge.app',
              'full_name': 'Demo Engineer',
              'is_active': true,
              'storage_quota_mb': 2048,
              'created_at': '2026-01-01T00:00:00Z',
            }),
            200,
          );
        }
        return http.Response('{}', 404);
      });

      final api = ApiService.forTesting(client: client);
      final auth = AuthProvider(apiService: api);

      final ok = await auth.login(
        email: 'demo@visionforge.app',
        password: 'password123',
      );
      expect(ok, isTrue);
      expect(auth.isAuthenticated, isTrue);
      expect(auth.userEmail, 'demo@visionforge.app');
      expect(auth.user?.fullName, 'Demo Engineer');

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('saved_password'), isNull);
      expect(prefs.getString('auth_token'), isNotNull);

      await auth.logout();
      expect(auth.isAuthenticated, isFalse);
      expect(auth.userEmail, isNull);
      expect(prefs.getString('auth_token'), isNull);
      api.dispose();
    });

    test('startup preserves session on offline network error (does not logout)', () async {
      SharedPreferences.setMockInitialValues({
        'auth_token': jsonEncode({
          'access_token': 'acc-offline',
          'refresh_token': 'ref-offline',
          'token_type': 'Bearer',
        }),
        'user_profile': jsonEncode({
          'id': 'u-1',
          'email': 'offline@visionforge.app',
          'full_name': 'Offline User',
          'is_active': true,
          'storage_quota_mb': 1024,
          'created_at': '2026-01-01T00:00:00Z',
        }),
      });

      final client = MockClient((req) async {
        throw const SocketException('Network unreachable');
      });

      final api = ApiService.forTesting(client: client);
      final auth = AuthProvider(apiService: api);
      await auth.initialize();

      expect(auth.isAuthenticated, isTrue);
      expect(auth.userEmail, 'offline@visionforge.app');
      api.dispose();
    });

    test('startup logs out when refresh token is rejected with 401', () async {
      SharedPreferences.setMockInitialValues({
        'auth_token': jsonEncode({
          'access_token': 'acc-bad',
          'refresh_token': 'ref-revoked',
          'token_type': 'Bearer',
        }),
      });

      final client = MockClient((req) async {
        return http.Response(jsonEncode({'detail': 'Invalid refresh token'}), 401);
      });

      final api = ApiService.forTesting(client: client);
      final auth = AuthProvider(apiService: api);
      await auth.initialize();

      expect(auth.isAuthenticated, isFalse);
      api.dispose();
    });
  });
}
