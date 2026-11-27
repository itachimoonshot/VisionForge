import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/auth_token.dart';
import '../models/user.dart';
import '../services/api_service.dart';

/// Authentication state provider with automatic token refresh & `/auth/me` sync.
class AuthProvider with ChangeNotifier {
  static const String _kAuthToken = 'auth_token';
  static const String _kUserProfile = 'user_profile';
  static const String _kLegacySavedPassword = 'saved_password';

  final ApiService _apiService;

  AuthToken? _authToken;
  User? _user;
  String? _fallbackEmail;
  bool _isLoading = false;
  String? _error;

  AuthProvider({ApiService? apiService})
      : _apiService = apiService ?? ApiService() {
    _apiService.onTokenRefresh = _refreshForInterceptor;
  }

  AuthToken? get authToken => _authToken;
  User? get user => _user;
  bool get isLoading => _isLoading;
  String? get error => _error;
  bool get isAuthenticated => _authToken != null;
  String? get accessToken => _authToken?.accessToken;
  String? get userEmail => _user?.email ?? _fallbackEmail;

  /// Initialize auth state from storage.
  ///
  /// Proactively refreshes the access token and fetches `/auth/me`.
  /// Only clears the stored session if the backend explicitly rejects the
  /// refresh token (401/403); transient offline/network errors preserve the
  /// stored session so users aren't logged out without connectivity.
  Future<void> initialize() async {
    _isLoading = true;

    try {
      final prefs = await SharedPreferences.getInstance();
      // Scrub any plaintext password stored by earlier builds.
      if (prefs.containsKey(_kLegacySavedPassword)) {
        await prefs.remove(_kLegacySavedPassword);
      }

      final tokenJson = prefs.getString(_kAuthToken);
      final userJson = prefs.getString(_kUserProfile);
      if (userJson != null) {
        try {
          _user = User.fromJson(jsonDecode(userJson) as Map<String, dynamic>);
        } catch (_) {}
      }

      if (tokenJson != null) {
        _authToken =
            AuthToken.fromJson(jsonDecode(tokenJson) as Map<String, dynamic>);
        _apiService.setAuthToken(_authToken!);

        final refreshed = await refreshAccessToken(logoutOnNetworkError: false);
        if (refreshed || _authToken != null) {
          await fetchCurrentUser();
        }
      }
    } catch (e) {
      debugPrint('AuthProvider initialization error: $e');
      _error = 'Failed to load auth state';
    } finally {
      _isLoading = false;
      notifyListeners();
    }
  }

  /// Fetch `/api/v1/auth/me` and persist cached profile.
  Future<void> fetchCurrentUser() async {
    if (_authToken == null) return;
    try {
      final profile = await _apiService.getCurrentUser(_authToken!.accessToken);
      _user = profile;
      _fallbackEmail = profile.email;
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_kUserProfile, jsonEncode(profile.toJson()));
      notifyListeners();
    } on ApiException catch (e) {
      if (e.isAuthError) {
        await logout();
      }
    } catch (_) {
      // Offline or transient network error — keep cached profile.
    }
  }

  /// Register new user and auto-login.
  Future<bool> register({
    required String email,
    required String password,
    String? fullName,
  }) async {
    _isLoading = true;
    _error = null;
    notifyListeners();

    try {
      _user = await _apiService.register(
        email: email,
        password: password,
        fullName: fullName,
      );
      _fallbackEmail = email;
      return await login(email: email, password: password);
    } catch (e) {
      _error = e.toString().replaceFirst('Exception: ', '');
      _isLoading = false;
      notifyListeners();
      return false;
    }
  }

  /// Login user, store tokens, and load user profile.
  Future<bool> login({
    required String email,
    required String password,
  }) async {
    _isLoading = true;
    _error = null;
    notifyListeners();

    try {
      _authToken = await _apiService.login(
        email: email,
        password: password,
      );
      _fallbackEmail = email;

      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_kAuthToken, jsonEncode(_authToken!.toJson()));
      // Ensure legacy plaintext password is removed.
      await prefs.remove(_kLegacySavedPassword);

      // Populate full profile from /auth/me (non-fatal if offline right after).
      try {
        final profile =
            await _apiService.getCurrentUser(_authToken!.accessToken);
        _user = profile;
        await prefs.setString(_kUserProfile, jsonEncode(profile.toJson()));
      } catch (_) {}

      _isLoading = false;
      notifyListeners();
      return true;
    } catch (e) {
      _error = e.toString().replaceFirst('Exception: ', '');
      _isLoading = false;
      notifyListeners();
      return false;
    }
  }

  /// Change current user's password via backend endpoint.
  Future<void> changePassword({
    required String currentPassword,
    required String newPassword,
  }) async {
    await _apiService.changePassword(
      token: _authToken?.accessToken,
      currentPassword: currentPassword,
      newPassword: newPassword,
    );
  }

  /// Logout user and clear stored auth state.
  Future<void> logout() async {
    _authToken = null;
    _user = null;
    _fallbackEmail = null;
    _apiService.clearAuthToken();

    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_kAuthToken);
    await prefs.remove(_kUserProfile);
    await prefs.remove(_kLegacySavedPassword);

    notifyListeners();
  }

  /// Refresh access token.
  ///
  /// When [logoutOnNetworkError] is `false` (default on startup), only explicit
  /// auth rejections (401/403) trigger logout; network/timeout errors leave the
  /// stored session intact.
  Future<bool> refreshAccessToken({bool logoutOnNetworkError = false}) async {
    if (_authToken == null) return false;

    try {
      _authToken = await _apiService.refreshToken(_authToken!.refreshToken);
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_kAuthToken, jsonEncode(_authToken!.toJson()));
      notifyListeners();
      return true;
    } on ApiException catch (e) {
      if (e.isAuthError) {
        _error = 'Session expired. Please sign in again.';
        await logout();
      }
      return false;
    } catch (_) {
      if (logoutOnNetworkError) {
        _error = 'Token refresh failed';
        await logout();
      }
      return false;
    }
  }

  Future<AuthToken?> _refreshForInterceptor() async {
    final ok = await refreshAccessToken(logoutOnNetworkError: false);
    return ok ? _authToken : null;
  }

  /// Clear error message.
  void clearError() {
    _error = null;
    notifyListeners();
  }
}
