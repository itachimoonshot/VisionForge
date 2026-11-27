import 'package:shared_preferences/shared_preferences.dart';

/// API configuration for backend communication.
class ApiConfig {
  /// Default backend URL — override at compile time via
  /// `--dart-define=API_BASE_URL=https://api.example.com`
  /// or per-device via the Login / Settings screen.
  static const String defaultBaseUrl = String.fromEnvironment(
    'API_BASE_URL',
    defaultValue: 'http://localhost:8002',
  );
  static const String backendUrlPrefKey = 'backendUrlOverride';

  static String? _overrideBaseUrl;

  /// Effective base URL: SharedPreferences override, else compile-time default.
  static String get baseUrl => _overrideBaseUrl ?? defaultBaseUrl;

  static String? get overrideBaseUrl => _overrideBaseUrl;

  static Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    final stored = prefs.getString(backendUrlPrefKey);
    _overrideBaseUrl = normalizeBaseUrl(stored);
  }

  static Future<void> setBaseUrlOverride(String? url) async {
    final prefs = await SharedPreferences.getInstance();
    final normalized = normalizeBaseUrl(url);

    if (normalized == null) {
      await prefs.remove(backendUrlPrefKey);
      _overrideBaseUrl = null;
      return;
    }

    await prefs.setString(backendUrlPrefKey, normalized);
    _overrideBaseUrl = normalized;
  }

  /// Reset in-memory override (useful in tests).
  static void resetInMemory() {
    _overrideBaseUrl = null;
  }

  static String? normalizeBaseUrl(String? url) {
    if (url == null) return null;

    var trimmed = url.trim();
    if (trimmed.isEmpty) return null;

    if (!trimmed.contains('://')) {
      trimmed = 'http://$trimmed';
    }

    while (trimmed.endsWith('/')) {
      trimmed = trimmed.substring(0, trimmed.length - 1);
    }
    return trimmed.isEmpty ? null : trimmed;
  }

  /// Returns true if [url] parses as an HTTP(S) URI with a non-empty host.
  static bool isValidBaseUrl(String? url) {
    final normalized = normalizeBaseUrl(url);
    if (normalized == null) return false;
    final uri = Uri.tryParse(normalized);
    if (uri == null) return false;
    return (uri.scheme == 'http' || uri.scheme == 'https') &&
        uri.host.isNotEmpty;
  }

  static const String apiPrefix = '/api/v1';

  // Auth endpoints
  static const String authRegister = '$apiPrefix/auth/register';
  static const String authLogin = '$apiPrefix/auth/login/json';
  static const String authRefresh = '$apiPrefix/auth/refresh';
  static const String authMe = '$apiPrefix/auth/me';
  static const String authChangePassword = '$apiPrefix/auth/change-password';

  // Resource endpoints
  static const String projects = '$apiPrefix/projects';
  static const String projectsUpload = '$apiPrefix/projects/upload';
  static const String jobs = '$apiPrefix/jobs';
  static const String datasets = '$apiPrefix/datasets';
  static const String models = '$apiPrefix/models';
  static const String health = '/health';

  // Timeouts
  static const Duration connectionTimeout = Duration(seconds: 30);
  static const Duration receiveTimeout = Duration(seconds: 30);
}
