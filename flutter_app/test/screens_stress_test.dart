import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:yolo_vision_app/models/auth_token.dart';
import 'package:yolo_vision_app/models/project.dart';
import 'package:yolo_vision_app/providers/auth_provider.dart';
import 'package:yolo_vision_app/screens/detection_screen.dart';
import 'package:yolo_vision_app/screens/login_screen.dart';
import 'package:yolo_vision_app/screens/model_comparison_screen.dart';
import 'package:yolo_vision_app/screens/models_screen.dart';
import 'package:yolo_vision_app/screens/new_project_screen.dart';
import 'package:yolo_vision_app/screens/project_detail_screen.dart';
import 'package:yolo_vision_app/screens/projects_screen.dart';
import 'package:yolo_vision_app/screens/settings_screen.dart';
import 'package:yolo_vision_app/screens/training_jobs_screen.dart';
import 'package:yolo_vision_app/screens/training_results_screen.dart';
import 'package:yolo_vision_app/services/api_service.dart';
import 'package:yolo_vision_app/theme/app_theme.dart';
import 'package:yolo_vision_app/utils/api_config.dart';

const _phoneSizes = <String, Size>{
  'iPhone_SE_375x667': Size(375, 667),
  'iPhone_14_390x844': Size(390, 844),
};

final _sampleProject = Project(
  id: '11111111-1111-1111-1111-111111111111',
  userId: 'u-1',
  name: 'Precision Hydraulic Valve Block Assembly',
  description: 'Multi-component STEP assembly with mounting holes and bosses',
  filePath: '/uploads/u-1/p-1/valve_block.step',
  fileSizeMb: 18.4,
  fileType: 'step',
  status: 'uploaded',
);

Future<AuthProvider> _authenticatedProvider(MockClient client) async {
  ApiService().configureForTesting(client: client);
  final auth = AuthProvider(apiService: ApiService());
  ApiService().setAuthToken(
    AuthToken(accessToken: 'tok-stress', refreshToken: 'ref-stress'),
  );
  SharedPreferences.setMockInitialValues({
    'auth_token': jsonEncode({
      'access_token': 'tok-stress',
      'refresh_token': 'ref-stress',
      'token_type': 'Bearer',
    }),
    'user_profile': jsonEncode({
      'id': 'u-1',
      'email': 'qa@visionforge.app',
      'full_name': 'QA Engineer',
      'is_active': true,
      'storage_quota_mb': 2048,
      'created_at': '2026-01-01T00:00:00Z',
    }),
    'active_model_id': '22222222-2222-2222-2222-222222222222',
    'active_model_name': 'YOLO yolo11n-seg.pt · 3 classes · 22222222',
  });
  await auth.initialize();
  return auth;
}

MockClient _buildMockApiClient({List<Map<String, dynamic>>? capturedJobs}) {
  return MockClient((req) async {
    final path = req.url.path;
    if (path.endsWith('/auth/refresh')) {
      return http.Response(
        jsonEncode({
          'access_token': 'tok-stress',
          'refresh_token': 'ref-stress',
          'token_type': 'bearer',
        }),
        200,
      );
    }
    if (path.endsWith('/auth/me')) {
      return http.Response(
        jsonEncode({
          'id': 'u-1',
          'email': 'qa@visionforge.app',
          'full_name': 'QA Engineer',
          'is_active': true,
          'storage_quota_mb': 2048,
          'created_at': '2026-01-01T00:00:00Z',
        }),
        200,
      );
    }
    if (path.endsWith('/projects/') || path.endsWith('/projects')) {
      return http.Response(
        jsonEncode({
          'projects': [_sampleProject.toJson()],
          'total': 1,
          'page': 1,
          'page_size': 100,
          'total_pages': 1,
        }),
        200,
      );
    }
    if (path.endsWith('/class-map')) {
      return http.Response(
        jsonEncode({
          'project_id': _sampleProject.id,
          'object_to_class': {'housing': 0, 'shaft': 1, 'bolt_m6': 2},
          'class_names': ['housing', 'shaft', 'bolt_m6'],
          'source': 'metadata',
        }),
        200,
      );
    }
    if (path.endsWith('/features')) {
      return http.Response(
        jsonEncode({
          'project_id': _sampleProject.id,
          'features': [
            {
              'id': 'f-1',
              'feature_type': 'hole',
              'class_index': 0,
              'center': [0.0, 0.0, 0.0],
              'normal': [0.0, 0.0, 1.0],
            },
            {
              'id': 'f-2',
              'feature_type': 'boss',
              'class_index': 1,
              'center': [1.0, 0.0, 0.0],
              'normal': [0.0, 0.0, 1.0],
            },
          ],
          'total': 2,
          'class_names': ['hole', 'boss'],
        }),
        200,
      );
    }
    if (path.endsWith('/previews')) {
      return http.Response(
        jsonEncode({'job_id': 'job-render-1', 'count': 0, 'previews': []}),
        200,
      );
    }
    if (req.method == 'POST' && (path.endsWith('/jobs/') || path.endsWith('/jobs'))) {
      final decoded = jsonDecode(req.body) as Map<String, dynamic>;
      capturedJobs?.add(decoded);
      return http.Response(
        jsonEncode({
          'id': 'job-new-1',
          'project_id': _sampleProject.id,
          'stage': decoded['job_type'],
          'status': 'SUCCESS',
          'progress': 100,
          'created_at': '2026-01-03T10:00:00Z',
        }),
        201,
      );
    }
    if (path.endsWith('/jobs/') || path.endsWith('/jobs')) {
      return http.Response(
        jsonEncode({
          'jobs': [
            {
              'id': 'job-render-1',
              'project_id': _sampleProject.id,
              'stage': 'render',
              'status': 'SUCCESS',
              'progress': 100,
              'created_at': '2026-01-01T10:00:00Z',
              'metrics_json': {
                'class_names': ['housing', 'shaft', 'bolt_m6'],
              },
            },
            {
              'id': '22222222-2222-2222-2222-222222222222',
              'project_id': _sampleProject.id,
              'stage': 'train',
              'status': 'SUCCESS',
              'progress': 100,
              'created_at': '2026-01-02T10:00:00Z',
              'config_json': {'model': 'yolo11n-seg.pt', 'epochs': 50, 'imgsz': 320},
              'metrics_json': {
                'model_size': 'yolo11n-seg.pt',
                'epochs_completed': 50,
                'best_epoch': 42,
                'training_time_seconds': 312,
                'class_names': ['housing', 'shaft', 'bolt_m6'],
                'metrics': {
                  'mAP50': 0.912,
                  'mAP50-95': 0.745,
                  'precision': 0.895,
                  'recall': 0.881,
                },
              },
            },
            {
              'id': 'job-failed-1',
              'project_id': _sampleProject.id,
              'stage': 'train',
              'status': 'FAILED',
              'progress': 0,
              'error_message': 'Out of memory while training batch_size=64',
              'created_at': '2026-01-01T08:00:00Z',
            },
          ],
          'total': 3,
          'page': 1,
          'page_size': 100,
          'total_pages': 1,
        }),
        200,
      );
    }
    if (path.contains('/jobs/22222222')) {
      return http.Response(
        jsonEncode({
          'id': '22222222-2222-2222-2222-222222222222',
          'project_id': _sampleProject.id,
          'stage': 'train',
          'status': 'SUCCESS',
          'progress': 100,
          'config_json': {'model': 'yolo11n-seg.pt', 'epochs': 50, 'imgsz': 320},
          'metrics_json': {
            'model_size': 'yolo11n-seg.pt',
            'epochs_completed': 50,
            'best_epoch': 42,
            'training_time_seconds': 312,
            'class_names': ['housing', 'shaft', 'bolt_m6'],
            'metrics': {
              'mAP50': 0.912,
              'mAP50-95': 0.745,
              'precision': 0.895,
              'recall': 0.881,
            },
          },
        }),
        200,
      );
    }
    if (path.endsWith('/models/') || path.endsWith('/models')) {
      return http.Response(
        jsonEncode({
          'models': [
            {
              'id': '22222222-2222-2222-2222-222222222222',
              'project_id': _sampleProject.id,
              'model_size': 'yolo11n-seg.pt',
              'num_classes': 3,
              'class_names': ['housing', 'shaft', 'bolt_m6'],
              'metrics': {'mAP50': 0.912, 'mAP50-95': 0.745},
              'epochs_completed': 50,
              'best_epoch': 42,
              'training_time_seconds': 312.0,
              'created_at': '2026-01-02T10:00:00Z',
              'status': 'SUCCESS',
            },
          ],
          'total': 1,
          'page': 1,
          'page_size': 50,
          'total_pages': 1,
        }),
        200,
      );
    }
    if (path.contains('/models/22222222')) {
      return http.Response(
        jsonEncode({
          'id': '22222222-2222-2222-2222-222222222222',
          'project_id': _sampleProject.id,
          'model_size': 'yolo11n-seg.pt',
          'num_classes': 3,
          'class_names': ['housing', 'shaft', 'bolt_m6'],
          'metrics': {
            'mAP50': 0.912,
            'mAP50-95': 0.745,
            'precision': 0.895,
            'recall': 0.881,
          },
          'epochs_completed': 50,
          'best_epoch': 42,
          'training_time_seconds': 312.0,
          'created_at': '2026-01-02T10:00:00Z',
          'status': 'SUCCESS',
        }),
        200,
      );
    }
    return http.Response('{}', 200);
  });
}

Future<void> _pumpWithViewport(
  WidgetTester tester, {
  required Size size,
  required ThemeData theme,
  required Widget child,
  required AuthProvider auth,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });

  await tester.pumpWidget(
    ChangeNotifierProvider<AuthProvider>.value(
      value: auth,
      child: MaterialApp(theme: theme, home: child),
    ),
  );
  await tester.pumpAndSettle();

  expect(tester.takeException(), isNull);
}

void main() {
  late Directory tempDocsDir;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    ApiConfig.resetInMemory();
    tempDocsDir = await Directory.systemTemp.createTemp('visionforge_test_');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (call) async => tempDocsDir.path,
    );
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      null,
    );
    if (await tempDocsDir.exists()) {
      await tempDocsDir.delete(recursive: true);
    }
  });

  for (final sizeEntry in _phoneSizes.entries) {
    for (final isDark in [false, true]) {
      final modeName = isDark ? 'dark' : 'light';
      final theme = isDark ? AppTheme.dark() : AppTheme.light();

      group('${sizeEntry.key} ($modeName)', () {
        testWidgets('LoginScreen renders login, signup, and server URL without overflow',
            (tester) async {
          final auth = AuthProvider(apiService: ApiService.forTesting());
          await _pumpWithViewport(
            tester,
            size: sizeEntry.value,
            theme: theme,
            auth: auth,
            child: const LoginScreen(),
          );
          await tester.tap(find.text('Server URL'));
          await tester.pumpAndSettle();
          expect(find.text('Backend URL'), findsOneWidget);

          await tester.tap(find.text("Don't have an account? Sign Up"));
          await tester.pumpAndSettle();
          expect(find.text('Full Name (Optional)'), findsOneWidget);
          expect(tester.takeException(), isNull);
        });

        testWidgets('ProjectsScreen renders populated list without overflow',
            (tester) async {
          final client = _buildMockApiClient();
          final auth = await _authenticatedProvider(client);
          await _pumpWithViewport(
            tester,
            size: sizeEntry.value,
            theme: theme,
            auth: auth,
            child: const ProjectsScreen(),
          );
          expect(find.text(_sampleProject.name), findsOneWidget);
          expect(tester.takeException(), isNull);
        });

        testWidgets('NewProjectScreen renders without overflow', (tester) async {
          final client = _buildMockApiClient();
          final auth = await _authenticatedProvider(client);
          await _pumpWithViewport(
            tester,
            size: sizeEntry.value,
            theme: theme,
            auth: auth,
            child: const NewProjectScreen(),
          );
          expect(find.text('Create & Start Render'), findsOneWidget);
          expect(tester.takeException(), isNull);
        });

        testWidgets('ProjectDetailScreen + Render/Train sheets render & send canonical yolo11 model',
            (tester) async {
          final capturedJobs = <Map<String, dynamic>>[];
          final client = _buildMockApiClient(capturedJobs: capturedJobs);
          final auth = await _authenticatedProvider(client);
          await _pumpWithViewport(
            tester,
            size: sizeEntry.value,
            theme: theme,
            auth: auth,
            child: ProjectDetailScreen(project: _sampleProject),
          );

          expect(find.text('housing'), findsOneWidget);
          expect(find.text('hole: 1'), findsOneWidget);

          // Open Render settings bottom sheet
          await tester.tap(find.text('Render').first);
          await tester.pumpAndSettle();
          expect(find.text('Render settings'), findsOneWidget);
          expect(tester.takeException(), isNull);
          Navigator.of(tester.element(find.text('Render settings'))).pop();
          await tester.pumpAndSettle();

          // Open Train settings bottom sheet and submit
          await tester.tap(find.text('Train').first);
          await tester.pumpAndSettle();
          expect(find.text('Training settings'), findsOneWidget);
          expect(tester.takeException(), isNull);

          await tester.tap(find.textContaining('Start training'));
          await tester.pumpAndSettle();
          expect(capturedJobs.length, 1);
          expect(capturedJobs.first['job_type'], 'train');
          expect(capturedJobs.first['config']['model'], 'yolo11n-seg.pt');
          expect(tester.takeException(), isNull);
        });

        testWidgets('TrainingJobsScreen renders without overflow', (tester) async {
          final client = _buildMockApiClient();
          final auth = await _authenticatedProvider(client);
          await _pumpWithViewport(
            tester,
            size: sizeEntry.value,
            theme: theme,
            auth: auth,
            child: const TrainingJobsScreen(),
          );
          expect(find.text('All Jobs'), findsOneWidget);
          expect(find.text('View Results'), findsOneWidget);
          expect(tester.takeException(), isNull);
        });

        testWidgets('TrainingResultsScreen renders metrics & actions without overflow',
            (tester) async {
          final client = _buildMockApiClient();
          final auth = await _authenticatedProvider(client);
          await _pumpWithViewport(
            tester,
            size: sizeEntry.value,
            theme: theme,
            auth: auth,
            child: const TrainingResultsScreen(
              jobId: '22222222-2222-2222-2222-222222222222',
              jobName: 'Valve Block · Train',
            ),
          );
          expect(find.text('Training Completed'), findsOneWidget);
          expect(find.text('Download TFLite'), findsOneWidget);
          expect(find.text('Copy Summary'), findsOneWidget);
          expect(tester.takeException(), isNull);
        });

        testWidgets('ModelsScreen renders active banner & model card without overflow',
            (tester) async {
          final client = _buildMockApiClient();
          final auth = await _authenticatedProvider(client);
          await _pumpWithViewport(
            tester,
            size: sizeEntry.value,
            theme: theme,
            auth: auth,
            child: const ModelsScreen(),
          );
          expect(find.text('Active Detection Model'), findsOneWidget);
          expect(find.text('ACTIVE'), findsOneWidget);
          expect(tester.takeException(), isNull);
        });

        testWidgets('ModelComparisonScreen renders without overflow', (tester) async {
          final client = _buildMockApiClient();
          final auth = await _authenticatedProvider(client);
          await _pumpWithViewport(
            tester,
            size: sizeEntry.value,
            theme: theme,
            auth: auth,
            child: const ModelComparisonScreen(),
          );
          expect(find.text('Run Comparison'), findsOneWidget);
          expect(tester.takeException(), isNull);
        });

        testWidgets('SettingsScreen & Change Password dialog render without overflow',
            (tester) async {
          final client = _buildMockApiClient();
          final auth = await _authenticatedProvider(client);
          await _pumpWithViewport(
            tester,
            size: sizeEntry.value,
            theme: theme,
            auth: auth,
            child: const SettingsScreen(),
          );
          expect(find.text('QA Engineer'), findsOneWidget);

          await tester.tap(find.text('Change Password'));
          await tester.pumpAndSettle();
          expect(find.text('Current Password'), findsOneWidget);
          expect(tester.takeException(), isNull);
          Navigator.of(tester.element(find.text('Current Password'))).pop();
          await tester.pumpAndSettle();

          // Scroll down to verify Backend Server & App Info cards render cleanly.
          await tester.scrollUntilVisible(
            find.text('Save URL'),
            200,
            scrollable: find.byType(Scrollable).first,
          );
          await tester.pumpAndSettle();
          expect(find.text('Save URL'), findsOneWidget);
          expect(find.text('Test'), findsOneWidget);
          expect(tester.takeException(), isNull);
        });

        testWidgets('DetectionScreen builds cleanly without overflow', (tester) async {
          final client = _buildMockApiClient();
          final auth = await _authenticatedProvider(client);
          await _pumpWithViewport(
            tester,
            size: sizeEntry.value,
            theme: theme,
            auth: auth,
            child: DetectionScreen(onOpenModelsTab: () {}),
          );
          expect(find.text('Live Detection'), findsOneWidget);
          expect(tester.takeException(), isNull);
        });
      });
    }
  }
}
