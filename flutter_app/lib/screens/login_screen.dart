import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../providers/auth_provider.dart';
import '../utils/api_config.dart';

class LoginScreen extends StatefulWidget {
  const LoginScreen({super.key});

  @override
  State<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends State<LoginScreen> {
  final _formKey = GlobalKey<FormState>();
  final _emailController = TextEditingController();
  final _passwordController = TextEditingController();
  final _fullNameController = TextEditingController();
  final _backendUrlController = TextEditingController();

  bool _isLoginMode = true;
  bool _showBackendField = false;
  bool _obscurePassword = true;

  static const _kEmail = 'saved_email';
  static const _kLegacyPassword = 'saved_password';

  @override
  void initState() {
    super.initState();
    _backendUrlController.text = ApiConfig.baseUrl;
    _loadSavedEmail();
  }

  Future<void> _loadSavedEmail() async {
    final prefs = await SharedPreferences.getInstance();
    // Scrub any legacy plaintext password saved by older builds.
    if (prefs.containsKey(_kLegacyPassword)) {
      await prefs.remove(_kLegacyPassword);
    }
    final email = prefs.getString(_kEmail);
    if (mounted && email != null && email.isNotEmpty) {
      setState(() {
        _emailController.text = email;
      });
    }
  }

  Future<void> _saveEmail() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kEmail, _emailController.text.trim());
    await prefs.remove(_kLegacyPassword);
  }

  @override
  void dispose() {
    _emailController.dispose();
    _passwordController.dispose();
    _fullNameController.dispose();
    _backendUrlController.dispose();
    super.dispose();
  }

  Future<void> _saveBackendUrl({bool showFeedback = true}) async {
    final raw = _backendUrlController.text.trim();
    if (raw.isNotEmpty && !ApiConfig.isValidBaseUrl(raw)) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: const Text(
              'Enter a valid server URL (e.g. http://192.168.0.10:8002)',
            ),
            backgroundColor: Theme.of(context).colorScheme.error,
          ),
        );
      }
      return;
    }

    await ApiConfig.setBaseUrlOverride(raw);
    if (mounted) {
      _backendUrlController.text = ApiConfig.baseUrl;
      if (showFeedback) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Backend set to ${ApiConfig.baseUrl}')),
        );
        setState(() => _showBackendField = false);
      }
    }
  }

  Future<void> _submit() async {
    if (!_formKey.currentState!.validate()) return;

    // Auto-apply any typed Backend URL even if the user didn't tap the checkmark.
    final typedUrl = _backendUrlController.text.trim();
    if (typedUrl.isNotEmpty && typedUrl != ApiConfig.baseUrl) {
      await ApiConfig.setBaseUrlOverride(typedUrl);
    }

    if (!mounted) return;
    final authProvider = Provider.of<AuthProvider>(context, listen: false);

    final bool success;
    if (_isLoginMode) {
      success = await authProvider.login(
        email: _emailController.text.trim(),
        password: _passwordController.text,
      );
    } else {
      success = await authProvider.register(
        email: _emailController.text.trim(),
        password: _passwordController.text,
        fullName: _fullNameController.text.trim().isEmpty
            ? null
            : _fullNameController.text.trim(),
      );
    }

    if (success) {
      await _saveEmail();
      if (mounted) {
        ScaffoldMessenger.of(context).clearSnackBars();
      }
      // Do NOT Navigator.pushReplacement here: AppInitializer's
      // Consumer<AuthProvider> reactively switches to AppShell on login
      // and back to LoginScreen on logout.
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24.0),
            child: Consumer<AuthProvider>(
              builder: (context, authProvider, _) {
                return Form(
                  key: _formKey,
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Icon(
                        Icons.visibility,
                        size: 80,
                        color: scheme.primary,
                      ),
                      const SizedBox(height: 16),
                      Text(
                        'VisionForge',
                        style: Theme.of(context).textTheme.headlineMedium?.copyWith(
                              fontWeight: FontWeight.bold,
                            ),
                        textAlign: TextAlign.center,
                      ),
                      const SizedBox(height: 8),
                      Text(
                        _isLoginMode ? 'Sign in to continue' : 'Create an account',
                        style: Theme.of(context).textTheme.bodyMedium,
                        textAlign: TextAlign.center,
                      ),
                      const SizedBox(height: 24),

                      // Backend URL (collapsible)
                      Align(
                        alignment: Alignment.centerRight,
                        child: TextButton.icon(
                          icon: Icon(
                            _showBackendField
                                ? Icons.expand_less
                                : Icons.settings_ethernet,
                            size: 18,
                          ),
                          label: Text(
                            _showBackendField ? 'Hide server' : 'Server URL',
                            style: const TextStyle(fontSize: 13),
                          ),
                          onPressed: () => setState(
                            () => _showBackendField = !_showBackendField,
                          ),
                        ),
                      ),
                      if (_showBackendField) ...[
                        TextFormField(
                          controller: _backendUrlController,
                          keyboardType: TextInputType.url,
                          autocorrect: false,
                          decoration: InputDecoration(
                            labelText: 'Backend URL',
                            hintText: ApiConfig.defaultBaseUrl,
                            prefixIcon: const Icon(Icons.dns),
                            suffixIcon: IconButton(
                              icon: const Icon(Icons.check),
                              onPressed: _saveBackendUrl,
                            ),
                          ),
                          onFieldSubmitted: (_) => _saveBackendUrl(),
                        ),
                        const SizedBox(height: 8),
                      ],
                      const SizedBox(height: 16),

                      // Email field
                      TextFormField(
                        controller: _emailController,
                        keyboardType: TextInputType.emailAddress,
                        autofillHints: const [AutofillHints.email],
                        decoration: const InputDecoration(
                          labelText: 'Email',
                          prefixIcon: Icon(Icons.email),
                        ),
                        validator: (value) {
                          if (value == null || value.trim().isEmpty) {
                            return 'Please enter your email';
                          }
                          if (!value.contains('@')) {
                            return 'Please enter a valid email';
                          }
                          return null;
                        },
                      ),
                      const SizedBox(height: 16),

                      // Full name field (only for registration)
                      if (!_isLoginMode) ...[
                        TextFormField(
                          controller: _fullNameController,
                          autofillHints: const [AutofillHints.name],
                          decoration: const InputDecoration(
                            labelText: 'Full Name (Optional)',
                            prefixIcon: Icon(Icons.person),
                          ),
                        ),
                        const SizedBox(height: 16),
                      ],

                      // Password field
                      TextFormField(
                        controller: _passwordController,
                        obscureText: _obscurePassword,
                        textInputAction: TextInputAction.done,
                        onFieldSubmitted: (_) {
                          if (!authProvider.isLoading) _submit();
                        },
                        autofillHints: const [AutofillHints.password],
                        decoration: InputDecoration(
                          labelText: 'Password',
                          prefixIcon: const Icon(Icons.lock),
                          suffixIcon: IconButton(
                            icon: Icon(
                              _obscurePassword
                                  ? Icons.visibility_outlined
                                  : Icons.visibility_off_outlined,
                            ),
                            tooltip: _obscurePassword
                                ? 'Show password'
                                : 'Hide password',
                            onPressed: () => setState(
                              () => _obscurePassword = !_obscurePassword,
                            ),
                          ),
                        ),
                        validator: (value) {
                          if (value == null || value.isEmpty) {
                            return 'Please enter your password';
                          }
                          if (!_isLoginMode && value.length < 8) {
                            return 'Password must be at least 8 characters';
                          }
                          return null;
                        },
                      ),
                      const SizedBox(height: 24),

                      // Error message
                      if (authProvider.error != null) ...[
                        Container(
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: scheme.errorContainer,
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: Row(
                            children: [
                              Icon(Icons.error, color: scheme.onErrorContainer),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  authProvider.error!,
                                  style: TextStyle(color: scheme.onErrorContainer),
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 16),
                      ],

                      // Submit button
                      FilledButton(
                        onPressed: authProvider.isLoading ? null : _submit,
                        child: authProvider.isLoading
                            ? const SizedBox(
                                height: 20,
                                width: 20,
                                child: CircularProgressIndicator(strokeWidth: 2),
                              )
                            : Text(_isLoginMode ? 'Sign In' : 'Sign Up'),
                      ),
                      const SizedBox(height: 16),

                      // Toggle login/register
                      TextButton(
                        onPressed: () {
                          setState(() {
                            _isLoginMode = !_isLoginMode;
                            authProvider.clearError();
                          });
                        },
                        child: Text(
                          _isLoginMode
                              ? "Don't have an account? Sign Up"
                              : 'Already have an account? Sign In',
                        ),
                      ),
                    ],
                  ),
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}
