import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:yolo_vision_app/main.dart';
import 'package:yolo_vision_app/providers/auth_provider.dart';
import 'package:yolo_vision_app/screens/login_screen.dart';
import 'package:yolo_vision_app/screens/settings_screen.dart';
import 'package:yolo_vision_app/services/api_service.dart';
import 'package:yolo_vision_app/services/yolo_service.dart';
import 'package:yolo_vision_app/utils/api_config.dart';
import 'package:yolo_vision_app/widgets/detection_overlay.dart';

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    ApiConfig.resetInMemory();
  });

  testWidgets('LoginScreen displays VisionForge branding and validates inputs',
      (WidgetTester tester) async {
    final auth = AuthProvider(apiService: ApiService.forTesting());
    await tester.pumpWidget(
      ChangeNotifierProvider<AuthProvider>.value(
        value: auth,
        child: const MaterialApp(home: LoginScreen()),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('VisionForge'), findsOneWidget);
    expect(find.text('Sign In'), findsOneWidget);

    // Submit empty form -> shows validation messages.
    await tester.tap(find.text('Sign In'));
    await tester.pump();
    expect(find.text('Please enter your email'), findsOneWidget);
    expect(find.text('Please enter your password'), findsOneWidget);
  });

  testWidgets('YoloVisionApp reactively transitions Login -> AppShell -> Login on logout',
      (WidgetTester tester) async {
    final mockClient = MockClient((req) async {
      if (req.url.path.endsWith('/auth/login/json')) {
        return http.Response(
          jsonEncode({
            'access_token': 'acc-live',
            'refresh_token': 'ref-live',
            'token_type': 'bearer',
          }),
          200,
        );
      }
      if (req.url.path.endsWith('/auth/me')) {
        return http.Response(
          jsonEncode({
            'id': 'u-1',
            'email': 'tester@visionforge.app',
            'full_name': 'Tester',
            'is_active': true,
            'storage_quota_mb': 1024,
            'created_at': '2026-01-01T00:00:00Z',
          }),
          200,
        );
      }
      if (req.url.path.contains('/projects')) {
        return http.Response(jsonEncode({'projects': []}), 200);
      }
      if (req.url.path.contains('/models')) {
        return http.Response(jsonEncode({'models': []}), 200);
      }
      return http.Response('{}', 200);
    });

    ApiService().configureForTesting(client: mockClient);
    final api = ApiService.forTesting(client: mockClient);
    final auth = AuthProvider(apiService: api);

    await tester.pumpWidget(YoloVisionApp(authProvider: auth));
    await tester.pumpAndSettle();

    // Starts on LoginScreen
    expect(find.byType(LoginScreen), findsOneWidget);

    // Sign in through provider -> AppInitializer switches to AppShell
    await auth.login(email: 'tester@visionforge.app', password: 'password123');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('Projects'), findsOneWidget);
    expect(find.text('Detect'), findsOneWidget);
    expect(find.text('Models'), findsOneWidget);
    expect(find.text('Settings'), findsOneWidget);

    // Logout -> AppInitializer reactively returns to LoginScreen
    await auth.logout();
    await tester.pumpAndSettle();
    expect(find.byType(LoginScreen), findsOneWidget);
    api.dispose();
  });

  testWidgets('SettingsScreen opens Change Password dialog and validates fields',
      (WidgetTester tester) async {
    final auth = AuthProvider(apiService: ApiService.forTesting());
    await tester.pumpWidget(
      ChangeNotifierProvider<AuthProvider>.value(
        value: auth,
        child: const MaterialApp(home: SettingsScreen()),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Change Password'), findsOneWidget);
    await tester.tap(find.text('Change Password'));
    await tester.pumpAndSettle();

    expect(find.text('Current Password'), findsOneWidget);
    expect(find.text('New Password'), findsOneWidget);
    expect(find.text('Confirm New Password'), findsOneWidget);
  });

  testWidgets('DetectionOverlay paints detections without errors',
      (WidgetTester tester) async {
    const detections = [
      DetectionResult(
        x: 0.5,
        y: 0.5,
        width: 0.3,
        height: 0.3,
        confidence: 0.91,
        classId: 0,
        className: 'flange',
      ),
    ];

    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 320,
            height: 240,
            child: DetectionOverlay(
              detections: detections,
              previewSize: Size(320, 240),
            ),
          ),
        ),
      ),
    );

    expect(find.byType(DetectionOverlay), findsOneWidget);
  });
}
