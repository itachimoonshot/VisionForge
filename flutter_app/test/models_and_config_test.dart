import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:yolo_vision_app/models/auth_token.dart';
import 'package:yolo_vision_app/models/project.dart';
import 'package:yolo_vision_app/models/user.dart';
import 'package:yolo_vision_app/utils/api_config.dart';

void main() {
  group('ApiConfig', () {
    setUp(() {
      SharedPreferences.setMockInitialValues({});
      ApiConfig.resetInMemory();
    });

    test('uses localhost default when no override set', () async {
      await ApiConfig.load();
      expect(ApiConfig.baseUrl, ApiConfig.defaultBaseUrl);
      expect(ApiConfig.overrideBaseUrl, isNull);
    });

    test('normalizes trailing slashes and persists override', () async {
      await ApiConfig.setBaseUrlOverride('  https://api.visionforge.dev///  ');
      expect(ApiConfig.baseUrl, 'https://api.visionforge.dev');

      ApiConfig.resetInMemory();
      await ApiConfig.load();
      expect(ApiConfig.baseUrl, 'https://api.visionforge.dev');
    });

    test('clears override when blank string passed', () async {
      await ApiConfig.setBaseUrlOverride('http://192.168.1.10:8002');
      expect(ApiConfig.overrideBaseUrl, 'http://192.168.1.10:8002');

      await ApiConfig.setBaseUrlOverride('   ');
      expect(ApiConfig.overrideBaseUrl, isNull);
      expect(ApiConfig.baseUrl, ApiConfig.defaultBaseUrl);
    });

    test('auto-prepends http scheme and validates URLs', () {
      expect(
        ApiConfig.normalizeBaseUrl('192.168.0.187:8002/'),
        'http://192.168.0.187:8002',
      );
      expect(ApiConfig.isValidBaseUrl('192.168.0.187:8002'), isTrue);
      expect(ApiConfig.isValidBaseUrl('https://api.visionforge.dev'), isTrue);
      expect(ApiConfig.isValidBaseUrl('ftp://invalid.host'), isFalse);
      expect(ApiConfig.isValidBaseUrl('   '), isFalse);
    });
  });

  group('Models serialization', () {
    test('AuthToken always formats Bearer authorizationHeader', () {
      final token = AuthToken.fromJson({
        'access_token': 'abc123',
        'refresh_token': 'ref456',
        'token_type': 'bearer',
      });
      expect(token.authorizationHeader, 'Bearer abc123');
      expect(token.toJson()['refresh_token'], 'ref456');
    });

    test('User parses full JSON and handles null full_name', () {
      final user = User.fromJson({
        'id': 'u-1',
        'email': 'eng@visionforge.app',
        'full_name': null,
        'is_active': true,
        'storage_quota_mb': 1024,
        'created_at': '2026-01-01T00:00:00Z',
      });
      expect(user.id, 'u-1');
      expect(user.email, 'eng@visionforge.app');
      expect(user.fullName, isNull);
      expect(user.storageQuotaMb, 1024);
      expect(user.toJson()['email'], 'eng@visionforge.app');
    });

    test('Project parses full backend fields and supports copyWith', () {
      final project = Project.fromJson({
        'id': 'p-1',
        'user_id': 'u-1',
        'name': 'Gearbox',
        'description': 'STEP assembly',
        'file_path': '/uploads/u-1/p-1/gearbox.step',
        'file_size_mb': 12.5,
        'file_type': 'step',
        'status': 'uploaded',
        'created_at': '2026-01-02T12:00:00Z',
        'updated_at': '2026-01-03T12:00:00Z',
      });

      expect(project.id, 'p-1');
      expect(project.userId, 'u-1');
      expect(project.fileType, 'step');
      expect(project.fileSizeMb, 12.5);
      expect(project.status, 'uploaded');

      final renamed = project.copyWith(name: 'Gearbox v2');
      expect(renamed.name, 'Gearbox v2');
      expect(renamed.id, 'p-1');
      expect(renamed.fileType, 'step');
    });
  });
}
