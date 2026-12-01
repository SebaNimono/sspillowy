import 'dart:async';
import 'dart:convert';
import 'package:app_links/app_links.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';

import 'services/notification_service.dart';
import 'services/on_call_background_service.dart';
import 'services/biometric_guard.dart';
import 'services/bypass_service.dart';
import 'screens/bypass_detail_screen.dart';
import 'features/security_gate/presentation/screens/security_gate_bypasses_screen.dart';
import 'repositories/incident_repository.dart';
import 'services/api_client.dart';
import 'services/auth_headers.dart';

typedef StringMap = Map<String, String>;

final GlobalKey<NavigatorState> rootNavigatorKey = GlobalKey<NavigatorState>();
final StreamController<String> notificationTapStream =
    StreamController<String>.broadcast();

class ScanModel {
  final String id;
  final String? title;
  final String status;
  final String? severity;
  final String? summary;
  final String? repo;
  final String? repositoryId;
  final String? location;
  final String? type;
  final DateTime createdAt;

  ScanModel({
    required this.id,
    this.title,
    required this.status,
    this.severity,
    this.summary,
    this.repo,
    this.repositoryId,
    this.location,
    this.type,
    required this.createdAt,
  });

  factory ScanModel.fromJson(Map<String, dynamic> json) {
    DateTime parsedDate = DateTime.now();
    final rawDate = json['createdAt'] ??
        json['created_at'] ??
        json['date'] ??
        json['timestamp'];

    if (rawDate != null) {
      if (rawDate is num) {
        final int timestamp = rawDate.toInt();
        parsedDate = timestamp > 100000000000
            ? DateTime.fromMillisecondsSinceEpoch(timestamp)
            : DateTime.fromMillisecondsSinceEpoch(timestamp * 1000);
      } else {
        parsedDate = DateTime.tryParse(rawDate.toString()) ?? DateTime.now();
      }
    }

    final rawFile = (json['file_path'] ??
            json['path'] ??
            json['location'] ??
            json['file'] ??
            json['target'])
        ?.toString();
    final rawLine = (json['line'] ?? json['line_number'])?.toString();
    String? resolvedLocation;
    if (rawFile != null && rawFile.trim().isNotEmpty && rawFile != 'null') {
      resolvedLocation =
          (rawLine != null && rawLine.trim().isNotEmpty && rawLine != 'null')
              ? '${rawFile.trim()}:$rawLine'
              : rawFile.trim();
    }

    return ScanModel(
      id: (json['id'] ?? json['_id'] ?? json['cwe_id'] ?? '').toString(),
      title: json['title']?.toString() ??
          json['cwe']?.toString() ??
          json['rule_id']?.toString() ??
          json['repo']?.toString() ??
          json['repository_name']?.toString() ??
          json['name']?.toString() ??
          'Repositorio / CWE sin título',
      status:
          (json['status'] ?? json['state'] ?? 'OPEN').toString().toUpperCase(),
      summary: json['ai_summary']?.toString() ??
          json['pillow_summary']?.toString() ??
          json['summary']?.toString() ??
          json['description']?.toString() ??
          json['message']?.toString() ??
          'Sin resumen de triage disponible.',
      severity: () {
        final rawSev = json['severity'] ??
            json['level'] ??
            json['risk_level'] ??
            json['criticality'] ??
            json['severity_level'] ??
            json['priority'];
        if (rawSev == null) return 'HIGH';
        final str = rawSev.toString().toUpperCase();
        if (str.contains('CRIT') ||
            str == 'CRITICAL' ||
            str == '9' ||
            str == '10') {
          return 'CRITICAL';
        }
        if (str.contains('HIGH') || str.contains('ALT')) {
          return 'HIGH';
        }
        return str;
      }(),
      repo: (json['repo'] ??
              json['repository'] ??
              json['repo_name'] ??
              json['repository_name'])
          ?.toString(),
      repositoryId: (json['repository_id'] ?? json['repo_id'])?.toString(),
      location: resolvedLocation,
      type: (json['type'] ?? json['scan_type'] ?? json['engine'] ?? 'SAST')
          .toString()
          .toUpperCase(),
      createdAt: parsedDate,
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'id': id,
      'title': title,
      'status': status,
      'summary': summary,
      'severity': severity,
      'repo': repo,
      'repository_id': repositoryId,
      'location': location,
      'type': type,
      'created_at': createdAt.toIso8601String(),
    };
  }
}

class AuthRepository {
  final ApiClient apiClient;

  AuthRepository(this.apiClient);

  Future<bool> login(String email, String password) async {
    final prefs = await SharedPreferences.getInstance();

    try {
      final response = await apiClient.post('/auth/login', data: {
        'email': email,
        'password': password,
      });

      if (response.statusCode == 200 && response.data != null) {
        final token = readSessionToken(response.data);
        if (token != null && token.isNotEmpty) {
          await apiClient.persistAuthToken(token);
          await prefs.setString('user_email', email);
          await prefs.setString('primary_user_email', email);
          await prefs.setString('user_name', email.split('@').first);
          await prefs.setBool('is_logged_in', true);
          await prefs.remove('persistent_scans_list_v4');
          await prefs.remove('cached_security_bypasses');
          await prefs.remove('persistent_audit_logs');
          await prefs.remove('persistent_chat_history');
          await prefs.remove('pushed_alert_ids');
          await prefs.remove('persistent_in_app_notifs');
          await prefs.remove('notif_baseline_seeded');
          await prefs.remove('selected_workspace_id');
          await prefs.remove('primary_user_name');
          return true;
        }
      }
    } catch (_) {}

    return false;
  }

  Future<bool> requestPasswordReset(String email) async {
    final response = await apiClient.post('/auth/forgot-password', data: {
      'email': email,
    });
    return response.statusCode == 200 || response.statusCode == 201;
  }
}

void main() async {
  WidgetsFlutterBinding.ensureInitialized();

  await NotificationService.initSystemNotifications((payload) {
    debugPrint("Notificación seleccionada con payload: $payload");
    if (payload != null && payload.isNotEmpty) {
      notificationTapStream.add(payload);
    }
  });

  await OnCallBackgroundService.initialize();

  runApp(const SSPillowyApp());
}

class SSPillowyApp extends StatefulWidget {
  const SSPillowyApp({super.key});

  @override
  State<SSPillowyApp> createState() => _SSPillowyAppState();
}

class _SSPillowyAppState extends State<SSPillowyApp> {
  bool _isLoggedIn = false;
  bool _isLoading = true;
  bool _isOnDuty = true;
  StreamSubscription<Uri>? _deepLinkSub;

  @override
  void initState() {
    super.initState();
    _checkLoginStatus();
    _initDeepLinks();
  }

  @override
  void dispose() {
    _deepLinkSub?.cancel();
    super.dispose();
  }

  Future<void> _initDeepLinks() async {
    final appLinks = AppLinks();
    try {
      final initialUri = await appLinks.getInitialLink();
      if (initialUri != null) {
        await _processAuthCallbackUri(initialUri);
      }
    } catch (_) {}

    _deepLinkSub = appLinks.uriLinkStream.listen((uri) {
      _processAuthCallbackUri(uri);
    });
  }

  Future<void> _processAuthCallbackUri(Uri uri) async {
    if (uri.scheme != 'sspillowy') return;
    final sessionId = uri.queryParameters['sspillowy_session'];
    final oauthError = uri.queryParameters['oauth_error'];

    if (oauthError != null && oauthError.isNotEmpty) {
      final ctx = rootNavigatorKey.currentContext;
      if (ctx != null && ctx.mounted) {
        ScaffoldMessenger.of(ctx).showSnackBar(
          SnackBar(
            content: Text('Error de autenticación OAuth: $oauthError'),
            backgroundColor: Colors.redAccent,
          ),
        );
      }
      return;
    }

    if (sessionId != null && sessionId.isNotEmpty) {
      final api = ApiClient();
      await api.persistAuthToken(sessionId);
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool('is_logged_in', true);

      try {
        final res = await api.get('/auth/session/$sessionId');
        if (res.statusCode == 200 && res.data is Map) {
          final email = (res.data['email'] ?? '').toString();
          final name = (res.data['name'] ?? '').toString();
          if (email.isNotEmpty) {
            await prefs.setString('user_email', email);
            await prefs.setString('primary_user_email', email);
          }
          if (name.isNotEmpty) {
            await prefs.setString('user_name', name);
            await prefs.setString('primary_user_name', name);
          }
        }
      } catch (_) {}

      await _handleLoginSuccess();
    }
  }

  Future<void> _checkLoginStatus() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final token = await ApiClient.readStoredToken();
      final isLoggedInPref = prefs.getBool('is_logged_in') ?? false;
      final savedOnDuty = prefs.getBool('is_on_duty') ?? true;

      if (!mounted) return;
      setState(() {
        _isLoggedIn = (token != null && token.isNotEmpty) && isLoggedInPref;
        _isOnDuty = savedOnDuty;
        _isLoading = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _isLoggedIn = false;
        _isLoading = false;
      });
    }
  }

  Future<void> _handleLoginSuccess() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('is_logged_in', true);
    await prefs.setBool('is_on_duty', _isOnDuty);
    if (!mounted) return;
    setState(() {
      _isLoggedIn = true;
    });
  }

  Future<void> _handleLogout() async {
    try {
      await OnCallBackgroundService.stopIfRunning();
      await ApiClient().clearAuthToken();
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove('user_email');
      await prefs.remove('primary_user_email');
      await prefs.remove('primary_user_name');
      await prefs.remove('user_name');
      await prefs.remove('persistent_scans_list_v4');
      await prefs.remove('cached_security_bypasses');
      await prefs.remove('persistent_audit_logs');
      await prefs.remove('persistent_chat_history');
      await prefs.remove('pushed_alert_ids');
      await prefs.remove('persistent_in_app_notifs');
      await prefs.remove('notif_baseline_seeded');
      await prefs.remove('selected_workspace_id');
      await prefs.setBool('is_logged_in', false);
    } catch (_) {}
    if (!mounted) return;
    setState(() {
      _isLoggedIn = false;
    });
  }

  void _toggleOnDuty(bool? val) async {
    final nextVal = val ?? true;
    setState(() {
      _isOnDuty = nextVal;
    });
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('is_on_duty', nextVal);
    if (nextVal) {
      await OnCallBackgroundService.ensureStarted();
    } else {
      await OnCallBackgroundService.stopIfRunning();
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_isLoading) {
      return const MaterialApp(
        debugShowCheckedModeBanner: false,
        home: Scaffold(
          backgroundColor: Color(0xFF0D1117),
          body: Center(
              child: CircularProgressIndicator(color: Color(0xFF38BDF8))),
        ),
      );
    }

    return MaterialApp(
      navigatorKey: rootNavigatorKey,
      title: 'SSPILLOWY',
      debugShowCheckedModeBanner: false,
      theme: ThemeData.dark(useMaterial3: true).copyWith(
        scaffoldBackgroundColor: const Color(0xFF0D1117),
        colorScheme: const ColorScheme.dark(
          primary: Color(0xFF0284C7),
          secondary: Color(0xFF38BDF8),
          surface: Color(0xFF161B22),
        ),
      ),
      home: !_isLoggedIn
          ? LoginScreenWithTerms(onLoginSuccess: _handleLoginSuccess)
          : MainNavigationWrapper(
              onLogout: _handleLogout,
              isOnDuty: _isOnDuty,
              onToggleOnDuty: (val) => _toggleOnDuty(val),
            ),
    );
  }
}

class LoginScreenWithTerms extends StatefulWidget {
  final VoidCallback onLoginSuccess;

  const LoginScreenWithTerms({
    super.key,
    required this.onLoginSuccess,
  });

  @override
  State<LoginScreenWithTerms> createState() => _LoginScreenWithTermsState();
}

class _LoginScreenWithTermsState extends State<LoginScreenWithTerms> {
  bool _obscurePassword = true;
  bool _isLoading = false;
  String? _inlineLoginError;
  final _emailController = TextEditingController();
  final _passwordController = TextEditingController();

  late final AuthRepository _authRepository;

  @override
  void initState() {
    super.initState();
    _authRepository = AuthRepository(ApiClient());
    _loadSavedEmail();
  }

  Future<void> _loadSavedEmail() async {
    final prefs = await SharedPreferences.getInstance();
    final savedEmail = prefs.getString('user_email');
    if (savedEmail != null && savedEmail.isNotEmpty) {
      setState(() {
        _emailController.text = savedEmail;
      });
    }
  }

  @override
  void dispose() {
    _emailController.dispose();
    _passwordController.dispose();
    super.dispose();
  }

  Future<void> _openWebUrl(String url) async {
    FocusScope.of(context).unfocus();
    final uri = Uri.parse(url);
    try {
      bool launched = await launchUrl(
        uri,
        mode: LaunchMode.externalApplication,
      );
      if (!launched) {
        await launchUrl(uri, mode: LaunchMode.platformDefault);
      }
    } catch (_) {
      try {
        await launchUrl(uri, mode: LaunchMode.inAppWebView);
      } catch (_) {}
    }
  }

  Future<void> _handleOAuthLogin(String provider) async {
    setState(() => _inlineLoginError = null);
    final url = 'https://api.sspillowy.com/api/v1/auth/$provider?mobile=true';
    await _openWebUrl(url);
  }

  Widget _buildOAuthButton({
    required String label,
    required String provider,
    required CustomPainter logoPainter,
  }) {
    return Expanded(
      child: OutlinedButton(
        style: OutlinedButton.styleFrom(
          backgroundColor: const Color(0xFF161B22),
          foregroundColor: Colors.white,
          padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 10),
          side: const BorderSide(color: Color(0xFF30363D), width: 1),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(6),
          ),
        ),
        onPressed: _isLoading ? null : () => _handleOAuthLogin(provider),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            SizedBox(
              width: 18,
              height: 18,
              child: CustomPaint(painter: logoPainter),
            ),
            const SizedBox(width: 8),
            Text(
              label,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 13.5,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
    );
  }

  bool _isValidEmail(String email) {
    return RegExp(r'^[\w-\.]+@([\w-]+\.)+[\w-]{2,4}$').hasMatch(email);
  }

  Future<void> _handleLogin() async {
    final email = _emailController.text.trim();
    final password = _passwordController.text;

    setState(() => _inlineLoginError = null);

    if (email.isEmpty || password.isEmpty || !_isValidEmail(email)) {
      setState(() {
        _inlineLoginError = 'Ingresa tu correo y/o contraseña';
      });
      return;
    }

    setState(() => _isLoading = true);

    try {
      final success = await _authRepository.login(email, password);
      if (success && mounted) {
        ScaffoldMessenger.of(context).clearSnackBars();
        widget.onLoginSuccess();
      } else {
        if (mounted) {
          setState(() {
            _inlineLoginError = 'Usuario no registrado o contraseña incorrecta';
          });
        }
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _inlineLoginError = 'Usuario no registrado o contraseña incorrecta';
        });
      }
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFF0D1117),
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding:
                const EdgeInsets.symmetric(horizontal: 24.0, vertical: 16.0),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 420),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Center(
                    child: Image.asset(
                      'assets/logo/logo_2.png',
                      height: 100,
                      errorBuilder: (_, __, ___) => const Icon(
                        Icons.shield_outlined,
                        size: 80,
                        color: Color(0xFF38BDF8),
                      ),
                    ),
                  ),
                  const SizedBox(height: 16),
                  const Text(
                    'SSPILLOWY',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 30,
                      fontWeight: FontWeight.bold,
                      color: Colors.white,
                      letterSpacing: 1.2,
                    ),
                  ),
                  const SizedBox(height: 4),
                  const Text(
                    'Inicia sesión en tu cuenta',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: Color(0xFF94A3B8), fontSize: 14),
                  ),
                  const SizedBox(height: 32),
                  TextField(
                    controller: _emailController,
                    keyboardType: TextInputType.emailAddress,
                    style: const TextStyle(color: Colors.white, fontSize: 15),
                    decoration: InputDecoration(
                      labelText: 'Correo Electrónico',
                      labelStyle:
                          const TextStyle(color: Colors.white, fontSize: 14),
                      prefixIcon:
                          const Icon(Icons.email_outlined, color: Colors.grey),
                      contentPadding: const EdgeInsets.symmetric(
                          horizontal: 16, vertical: 16),
                      enabledBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(6),
                        borderSide:
                            const BorderSide(color: Colors.white, width: 1),
                      ),
                      focusedBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(6),
                        borderSide: const BorderSide(
                            color: Color(0xFF38BDF8), width: 1.5),
                      ),
                    ),
                  ),
                  const SizedBox(height: 16),
                  TextField(
                    controller: _passwordController,
                    obscureText: _obscurePassword,
                    style: const TextStyle(color: Colors.white, fontSize: 15),
                    decoration: InputDecoration(
                      labelText: 'Contraseña',
                      labelStyle:
                          const TextStyle(color: Colors.white, fontSize: 14),
                      prefixIcon:
                          const Icon(Icons.lock_outline, color: Colors.grey),
                      suffixIcon: IconButton(
                        icon: Icon(
                          _obscurePassword
                              ? Icons.visibility_off_outlined
                              : Icons.visibility_outlined,
                          color: Colors.grey,
                        ),
                        onPressed: () => setState(
                            () => _obscurePassword = !_obscurePassword),
                      ),
                      contentPadding: const EdgeInsets.symmetric(
                          horizontal: 16, vertical: 16),
                      enabledBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(6),
                        borderSide:
                            const BorderSide(color: Colors.white, width: 1),
                      ),
                      focusedBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(6),
                        borderSide: const BorderSide(
                            color: Color(0xFF38BDF8), width: 1.5),
                      ),
                    ),
                  ),
                  if (_inlineLoginError != null) ...[
                    const SizedBox(height: 12),
                    Container(
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: Colors.red.shade900.withValues(alpha: 0.4),
                        borderRadius: BorderRadius.circular(6),
                        border: Border.all(color: Colors.red.shade700),
                      ),
                      child: Text(
                        _inlineLoginError!,
                        style: const TextStyle(
                            color: Colors.redAccent, fontSize: 13),
                        textAlign: TextAlign.center,
                      ),
                    ),
                  ],
                  const SizedBox(height: 14),
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      InkWell(
                        onTap: () {
                          Navigator.push(
                            context,
                            MaterialPageRoute(
                              builder: (_) => const ForgotPasswordScreen(),
                            ),
                          );
                        },
                        child: const Padding(
                          padding: EdgeInsets.symmetric(vertical: 4.0),
                          child: Text(
                            '¿Olvidaste tu contraseña?',
                            style: TextStyle(
                              fontSize: 12.5,
                              color: Color(0xFF38BDF8),
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(height: 4),
                      Wrap(
                        alignment: WrapAlignment.center,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          const Text(
                            '¿No tienes cuenta? ',
                            style: TextStyle(
                                fontSize: 12.5, color: Color(0xFF94A3B8)),
                          ),
                          InkWell(
                            onTap: () =>
                                _openWebUrl('https://sspillowy.com/register'),
                            child: const Padding(
                              padding: EdgeInsets.symmetric(vertical: 4.0),
                              child: Text(
                                'Regístrate en web',
                                style: TextStyle(
                                  fontSize: 12.5,
                                  color: Color(0xFF38BDF8),
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                  const SizedBox(height: 20),
                  ElevatedButton(
                    style: ElevatedButton.styleFrom(
                      backgroundColor: const Color(0xFF21262D),
                      padding: const EdgeInsets.symmetric(vertical: 16),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(6),
                        side: const BorderSide(color: Color(0xFF30363D)),
                      ),
                    ),
                    onPressed: _isLoading ? null : _handleLogin,
                    child: _isLoading
                        ? const SizedBox(
                            height: 20,
                            width: 20,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: Colors.white,
                            ),
                          )
                        : const Text(
                            'Iniciar Sesión',
                            style: TextStyle(
                              fontSize: 16,
                              color: Colors.white,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                  ),
                  const SizedBox(height: 20),
                  const Row(
                    children: [
                      Expanded(child: Divider(color: Color(0xFF30363D))),
                      Padding(
                        padding: EdgeInsets.symmetric(horizontal: 10),
                        child: Text(
                          'O inicia sesión con tu cuenta vinculada',
                          style:
                              TextStyle(color: Color(0xFF94A3B8), fontSize: 12),
                        ),
                      ),
                      Expanded(child: Divider(color: Color(0xFF30363D))),
                    ],
                  ),
                  const SizedBox(height: 14),
                  Row(
                    children: [
                      _buildOAuthButton(
                        label: 'GitHub',
                        provider: 'github',
                        logoPainter: _GitHubLogoPainter(),
                      ),
                      const SizedBox(width: 10),
                      _buildOAuthButton(
                        label: 'GitLab',
                        provider: 'gitlab',
                        logoPainter: _GitLabLogoPainter(),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      _buildOAuthButton(
                        label: 'Google',
                        provider: 'google',
                        logoPainter: _GoogleLogoPainter(),
                      ),
                      const SizedBox(width: 10),
                      _buildOAuthButton(
                        label: 'Microsoft',
                        provider: 'microsoft',
                        logoPainter: _MicrosoftLogoPainter(),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  const Text(
                    'Solo para cuentas ya registradas. La creación de cuentas se realiza en la web.',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: Color(0xFF64748B), fontSize: 11),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class ForgotPasswordScreen extends StatefulWidget {
  const ForgotPasswordScreen({super.key});

  @override
  State<ForgotPasswordScreen> createState() => _ForgotPasswordScreenState();
}

class _ForgotPasswordScreenState extends State<ForgotPasswordScreen> {
  final TextEditingController _emailController = TextEditingController();
  bool _isLoading = false;
  String? _message;
  bool _isSuccess = false;
  late final AuthRepository _authRepository;

  @override
  void initState() {
    super.initState();
    _authRepository = AuthRepository(ApiClient());
  }

  @override
  void dispose() {
    _emailController.dispose();
    super.dispose();
  }

  Future<void> _handleSendResetLink() async {
    final email = _emailController.text.trim();
    if (email.isEmpty ||
        !RegExp(r'^[\w-\.]+@([\w-]+\.)+[\w-]{2,4}$').hasMatch(email)) {
      setState(() {
        _message = 'Ingresa un correo electrónico válido';
        _isSuccess = false;
      });
      return;
    }

    setState(() {
      _isLoading = true;
      _message = null;
    });

    try {
      final success = await _authRepository.requestPasswordReset(email);
      if (mounted) {
        setState(() {
          _isSuccess = success;
          _message = success
              ? 'Te hemos enviado un enlace para definir tu contraseña nueva.'
              : 'No se pudo procesar la solicitud.';
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _isSuccess = false;
          _message =
              'Ocurrió un problema al enviar el enlace. Inténtalo nuevamente.';
        });
      }
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFF0D1117),
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding:
                const EdgeInsets.symmetric(horizontal: 24.0, vertical: 16.0),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 420),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Center(
                    child: Image.asset(
                      'assets/logo/logo_2.png',
                      height: 80,
                      errorBuilder: (_, __, ___) => const Icon(
                        Icons.shield_outlined,
                        size: 70,
                        color: Color(0xFF38BDF8),
                      ),
                    ),
                  ),
                  const SizedBox(height: 16),
                  const Text(
                    'Recuperar contraseña',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 26,
                      fontWeight: FontWeight.bold,
                      color: Colors.white,
                    ),
                  ),
                  const SizedBox(height: 8),
                  const Text(
                    'Te enviaremos un enlace para definir una contraseña nueva.',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: Color(0xFF94A3B8), fontSize: 13),
                  ),
                  const SizedBox(height: 28),
                  TextField(
                    controller: _emailController,
                    keyboardType: TextInputType.emailAddress,
                    style: const TextStyle(color: Colors.white, fontSize: 15),
                    decoration: InputDecoration(
                      labelText: 'Correo electrónico',
                      labelStyle:
                          const TextStyle(color: Colors.white, fontSize: 14),
                      prefixIcon:
                          const Icon(Icons.email_outlined, color: Colors.grey),
                      contentPadding: const EdgeInsets.symmetric(
                          horizontal: 16, vertical: 16),
                      enabledBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(6),
                        borderSide:
                            const BorderSide(color: Colors.white, width: 1),
                      ),
                      focusedBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(6),
                        borderSide: const BorderSide(
                            color: Color(0xFF38BDF8), width: 1.5),
                      ),
                    ),
                  ),
                  const SizedBox(height: 12),
                  const Text(
                    'Si entraste solo con Google o GitHub, usa «Crear cuenta» con el mismo correo para definir una contraseña.',
                    style: TextStyle(color: Color(0xFF64748B), fontSize: 11.5),
                  ),
                  if (_message != null) ...[
                    const SizedBox(height: 16),
                    Container(
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: _isSuccess
                            ? Colors.green.shade900.withValues(alpha: 0.4)
                            : Colors.red.shade900.withValues(alpha: 0.4),
                        borderRadius: BorderRadius.circular(6),
                        border: Border.all(
                          color: _isSuccess
                              ? Colors.green.shade700
                              : Colors.red.shade700,
                        ),
                      ),
                      child: Text(
                        _message!,
                        style: TextStyle(
                          color: _isSuccess
                              ? Colors.greenAccent
                              : Colors.redAccent,
                          fontSize: 13,
                        ),
                        textAlign: TextAlign.center,
                      ),
                    ),
                  ],
                  const SizedBox(height: 24),
                  ElevatedButton(
                    style: ElevatedButton.styleFrom(
                      backgroundColor: const Color(0xFF16A34A),
                      padding: const EdgeInsets.symmetric(vertical: 16),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(6),
                      ),
                    ),
                    onPressed: _isLoading ? null : _handleSendResetLink,
                    child: _isLoading
                        ? const SizedBox(
                            height: 20,
                            width: 20,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: Colors.white,
                            ),
                          )
                        : const Row(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              Text(
                                'Enviar enlace de recuperación',
                                style: TextStyle(
                                  fontSize: 15,
                                  color: Colors.white,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                              SizedBox(width: 8),
                              Icon(Icons.arrow_forward,
                                  size: 18, color: Colors.white),
                            ],
                          ),
                  ),
                  const SizedBox(height: 16),
                  TextButton(
                    onPressed: () => Navigator.pop(context),
                    child: const Text(
                      'Volver al inicio de sesión',
                      style: TextStyle(
                        color: Color(0xFF38BDF8),
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class MainNavigationWrapper extends StatefulWidget {
  final VoidCallback onLogout;
  final bool isOnDuty;
  final ValueChanged<bool> onToggleOnDuty;

  const MainNavigationWrapper({
    super.key,
    required this.onLogout,
    required this.isOnDuty,
    required this.onToggleOnDuty,
  });

  @override
  State<MainNavigationWrapper> createState() => _MainNavigationWrapperState();
}

class _MainNavigationWrapperState extends State<MainNavigationWrapper> {
  int _currentIndex = 0;
  List<ScanModel> _currentActiveScans = [];
  List<StringMap> _globalAuditLogs = [];
  List _inAppNotifications = [];
  final ApiClient _apiClient = ApiClient();
  Timer? _onCallPollingTimer;
  StreamSubscription<String>? _notifTapSub;
  final Set<String> _pushedAlertIds = {};

  late final IncidentRepository _incidentRepository;
  late final BypassService _bypassService;

  @override
  void initState() {
    super.initState();
    _incidentRepository = IncidentRepository(_apiClient);
    _bypassService = BypassService(_apiClient.dio);
    _loadPersistentAuditLogs();
    _syncAuditLogsFromBackend();
    OnCallBackgroundService.ensureStarted();
    _loadNotificationsFromApiAndPrefs(triggerSystemPush: false);

    // Polling automático cada 15s cuando el usuario está En Guardia (On-Call)
    _onCallPollingTimer = Timer.periodic(const Duration(seconds: 15), (_) {
      if (widget.isOnDuty) {
        _loadNotificationsFromApiAndPrefs(triggerSystemPush: true);
      }
    });

    // Deep linking al tocar una notificación nativa del celular
    _notifTapSub = notificationTapStream.stream.listen((payload) {
      _handleNotificationPayload(payload);
    });
  }

  @override
  void dispose() {
    _onCallPollingTimer?.cancel();
    _notifTapSub?.cancel();
    super.dispose();
  }

  Future<void> _handleNotificationPayload(String payload) async {
    if (!mounted) return;
    final idMatch = RegExp(r'id=([^&]+)').firstMatch(payload);
    final resourceId = idMatch?.group(1);

    if (payload.contains('bypass')) {
      setState(() => _currentIndex = 2);
      if (resourceId != null && resourceId.isNotEmpty) {
        rootNavigatorKey.currentState?.push(
          MaterialPageRoute(
            builder: (_) => BypassDetailScreen(
              isOnDuty: widget.isOnDuty,
              bypassId: resourceId,
              bypassService: _bypassService,
            ),
          ),
        );
      }
    } else if (payload.contains('finding') ||
        (resourceId != null && resourceId.isNotEmpty)) {
      setState(() => _currentIndex = 0);
      if (resourceId != null && resourceId.isNotEmpty) {
        await _openFindingDetailFromServer(resourceId);
      }
    }
  }

  Future<void> _openFindingDetailFromServer(String findingId) async {
    Map<String, dynamic>? findingData;
    try {
      final listRes = await _apiClient.get('/findings');
      if (listRes.statusCode == 200 && listRes.data != null) {
        final rawList = listRes.data is List
            ? listRes.data as List
            : (listRes.data is Map
                ? ((listRes.data['data'] ?? listRes.data['findings'] ?? [])
                    as List)
                : []);
        for (final item in rawList) {
          if (item is Map && (item['id'] ?? '').toString() == findingId) {
            findingData = Map<String, dynamic>.from(item);
            break;
          }
        }
      }
    } catch (_) {}

    if (!mounted) return;
    showDialog(
      context: context,
      builder: (dialogCtx) => AlertDialog(
        backgroundColor: const Color(0xFF161B22),
        title: Text(
          findingData != null
              ? (findingData['title'] ?? 'Hallazgo #$findingId').toString()
              : 'Hallazgo #$findingId',
          style: const TextStyle(color: Colors.white, fontSize: 16),
        ),
        content: findingData == null
            ? const Text(
                'No se pudo recuperar el detalle actualizado del hallazgo desde el servidor.',
                style: TextStyle(color: Colors.white70, fontSize: 13),
              )
            : Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Severidad: ${(findingData['severity'] ?? 'N/A').toString().toUpperCase()}',
                    style: const TextStyle(
                        color: Colors.orangeAccent,
                        fontWeight: FontWeight.bold,
                        fontSize: 13),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    'Estado actual: ${(findingData['status'] ?? 'OPEN').toString().toUpperCase()}',
                    style: const TextStyle(color: Colors.white70, fontSize: 13),
                  ),
                  if ((findingData['repo'] ??
                          findingData['repository'] ??
                          findingData['repository_name']) !=
                      null) ...[
                    const SizedBox(height: 6),
                    Text(
                      'Repositorio: ${findingData['repo'] ?? findingData['repository'] ?? findingData['repository_name']}',
                      style:
                          const TextStyle(color: Colors.white70, fontSize: 13),
                    ),
                  ],
                  const SizedBox(height: 10),
                  Text(
                    (findingData['summary'] ??
                            findingData['description'] ??
                            'Sin descripción adicional.')
                        .toString(),
                    style:
                        const TextStyle(color: Colors.white60, fontSize: 12.5),
                  ),
                ],
              ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogCtx),
            child: const Text('Cerrar'),
          ),
        ],
      ),
    );
  }

  Future<void> _loadPersistentAuditLogs() async {
    final prefs = await SharedPreferences.getInstance();
    final savedLogsJson = prefs.getString('persistent_audit_logs');
    if (savedLogsJson != null) {
      try {
        final List decoded = jsonDecode(savedLogsJson);
        setState(() {
          _globalAuditLogs = decoded.map((e) => StringMap.from(e)).toList();
        });
      } catch (_) {}
    }
  }

  Future<void> _syncAuditLogsFromBackend() async {
    try {
      final token = await ApiClient.readStoredToken();
      if (token != null && token.isNotEmpty) {
        _apiClient.setAuthToken(token);
      }

      final List<StringMap> serverLogs = [];

      // 1. Obtener excepciones/bypasses registrados en el servidor
      final bypasses = await _bypassService.getBypasses();
      for (final b in bypasses) {
        if (b is Map) {
          final id = (b['id'] ?? '').toString();
          if (id.isEmpty) continue;
          final status = (b['status'] ?? 'APPROVED').toString().toUpperCase();
          final title =
              (b['rule'] ?? b['title'] ?? 'Excepción Security Gate').toString();
          final repo = (b['repository_name'] ??
                  b['repository'] ??
                  b['repo'] ??
                  'Repositorio')
              .toString();
          final reason =
              (b['reason'] ?? b['justification'] ?? b['note'] ?? '').toString();
          final createdAt = (b['decided_at'] ??
                  b['updated_at'] ??
                  b['created_at'] ??
                  DateTime.now().toIso8601String())
              .toString();

          serverLogs.add({
            'id': 'bp_$id',
            'type': status == 'REJECTED' ? 'BLOCK' : 'EXEMPTION',
            'title': status == 'REJECTED'
                ? 'Excepción Rechazada'
                : status == 'PENDING'
                    ? 'Solicitud de Excepción'
                    : 'Excepción Aprobada',
            'subtitle':
                '$title ($repo)${reason.isNotEmpty ? ' - "$reason"' : ''}',
            'time': status,
            'duration': 'Security Gate',
            'created_at': createdAt,
          });
        }
      }

      // 2. Obtener hallazgos con resolución (ACCEPTED_RISK, EXEMPTED, BLOCKED, IN_REVIEW)
      try {
        final res = await _apiClient.get('/findings');
        if (res.statusCode == 200 && res.data != null) {
          final rawList = res.data is List
              ? res.data as List
              : (res.data is Map
                  ? ((res.data['findings'] ??
                      res.data['data'] ??
                      res.data['items'] ??
                      []) as List)
                  : []);
          for (final item in rawList) {
            if (item is Map) {
              final fId = (item['id'] ?? '').toString();
              final st = (item['status'] ?? '').toString().toUpperCase();
              if (fId.isEmpty) continue;
              if (st == 'ACCEPTED_RISK' ||
                  st == 'EXEMPTED' ||
                  st == 'BLOCKED' ||
                  st == 'IN_REVIEW') {
                final isBlock = st == 'BLOCKED' || st == 'IN_REVIEW';
                final title = (item['title'] ?? 'Hallazgo #$fId').toString();
                final note = (item['note'] ?? item['summary'] ?? '').toString();
                final createdAt = (item['updated_at'] ??
                        item['created_at'] ??
                        DateTime.now().toIso8601String())
                    .toString();

                serverLogs.add({
                  'id': 'fd_$fId',
                  'type': isBlock ? 'BLOCK' : 'EXEMPTION',
                  'title': isBlock
                      ? 'Bloqueo de Despliegue'
                      : 'Excepción de Hallazgo',
                  'subtitle':
                      '$title${note.isNotEmpty ? ' - "$note"' : ''}',
                  'time': isBlock ? 'Bloqueado' : 'Excepción',
                  'duration': isBlock ? 'Permanente' : 'Temporizada',
                  'created_at': createdAt,
                });
              }
            }
          }
        }
      } catch (_) {}

      if (serverLogs.isNotEmpty && mounted) {
        final existingIds = _globalAuditLogs.map((e) => e['id']).toSet();
        final merged = [..._globalAuditLogs];
        for (final entry in serverLogs) {
          if (!existingIds.contains(entry['id'])) {
            merged.add(entry);
          }
        }
        setState(() {
          _globalAuditLogs = merged;
        });
        await _savePersistentAuditLogs();
      }
    } catch (_) {}
  }

  Future<void> _savePersistentAuditLogs() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
        'persistent_audit_logs', jsonEncode(_globalAuditLogs));
  }

  Future<void> _loadNotificationsFromApiAndPrefs({
    bool triggerSystemPush = false,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    final dismissedIds =
        (prefs.getStringList('dismissed_notif_ids') ?? []).toSet();
    final localReadIds = (prefs.getStringList('read_notif_ids') ?? []).toSet();
    final persistedPushed =
        (prefs.getStringList('pushed_alert_ids') ?? []).toSet();
    _pushedAlertIds.addAll(persistedPushed);
    final savedNotifsJson = prefs.getString('persistent_in_app_notifs');
    List localNotifs = [];

    if (savedNotifsJson != null && savedNotifsJson.isNotEmpty) {
      try {
        final List decoded = jsonDecode(savedNotifsJson);
        localNotifs =
            decoded.map((e) => Map<String, dynamic>.from(e as Map)).toList();
      } catch (_) {}
    }

    try {
      final token = await ApiClient.readStoredToken();
      if (token != null && token.isNotEmpty) {
        _apiClient.setAuthToken(token);
      }

      // 1. Consultar notificaciones generales desde el backend
      dynamic responseData;
      try {
        final res = await _apiClient.get('/notifications');
        if (res.statusCode == 200 && res.data != null) {
          responseData = res.data;
        }
      } catch (_) {}

      if (responseData != null) {
        List rawList = [];
        if (responseData is List) {
          rawList = responseData;
        } else if (responseData is Map) {
          rawList = responseData['notifications'] ??
              responseData['data'] ??
              responseData['items'] ??
              [];
        }

        for (final item in rawList) {
          if (item is Map) {
            final id = (item['id'] ?? item['_id'] ?? '').toString();
            final title =
                (item['title'] ?? item['subject'] ?? 'Alerta de Seguridad')
                    .toString();
            final body =
                (item['body'] ?? item['message'] ?? item['description'] ?? '')
                    .toString();
            final type =
                (item['type'] ?? item['category'] ?? 'INFO').toString();
            final read = item['read'] == true || item['is_read'] == true;
            final dateStr =
                (item['created_at'] ?? item['date'] ?? '').toString();
            final bypassId =
                (item['bypass_id'] ?? item['exception_id'] ?? '').toString();
            final findingId =
                (item['finding_id'] ?? item['resource_id'] ?? '').toString();
            final payload = (type.toUpperCase().contains('BYPASS') ||
                    type.toUpperCase().contains('EXEMPTION') ||
                    bypassId.isNotEmpty)
                ? '/bypass_detail?id=${bypassId.isNotEmpty ? bypassId : findingId}'
                : '/finding_detail?id=$findingId';

            if (id.isNotEmpty && !dismissedIds.contains(id)) {
              final effectiveRead = read || localReadIds.contains(id);
              final existingIdx = localNotifs.indexWhere((n) => n['id'] == id);
              if (existingIdx == -1) {
                localNotifs.insert(0, {
                  'id': id,
                  'title': title,
                  'body': body,
                  'type': type,
                  'payload': payload,
                  'read': effectiveRead,
                  'time': dateStr.isNotEmpty
                      ? dateStr.substring(
                          0, dateStr.length > 16 ? 16 : dateStr.length)
                      : '${DateTime.now().hour.toString().padLeft(2, '0')}:${DateTime.now().minute.toString().padLeft(2, '0')}',
                });
              } else if (effectiveRead) {
                localNotifs[existingIdx]['read'] = true;
              }

              if (triggerSystemPush &&
                  widget.isOnDuty &&
                  !effectiveRead &&
                  !_pushedAlertIds.contains(id)) {
                _pushedAlertIds.add(id);
                await prefs.setStringList(
                    'pushed_alert_ids', _pushedAlertIds.toList());
                await NotificationService.showLocalPush(
                  id: id.hashCode.abs() % 100000,
                  title: title,
                  body: body,
                  payload: payload,
                );
              }
            }
          }
        }
      }

      // 2. Consultar solicitudes de Bypass pendientes creadas desde el pipeline/CI
      try {
        final bypasses = await _bypassService.getBypasses();
        for (final b in bypasses) {
          if (b is Map) {
            final bId = (b['id'] ?? '').toString();
            final bStatus = (b['status'] ?? '').toString().toUpperCase();
            final notifKey = 'bypass_$bId';
            if (bId.isNotEmpty &&
                bStatus == 'PENDING' &&
                !dismissedIds.contains(notifKey)) {
              final bypassRead = localReadIds.contains(notifKey);
              const title = 'Solicitud de Excepción (Bypass)';
              final body =
                  '${b['rule'] ?? b['title'] ?? 'Security Gate'} en ${b['repository_name'] ?? b['repository'] ?? b['repo'] ?? 'repositorio'}';
              final payload = '/bypass_detail?id=$bId';

              if (!localNotifs.any((n) => n['id'] == notifKey)) {
                localNotifs.insert(0, {
                  'id': notifKey,
                  'title': title,
                  'body': body,
                  'type': 'BYPASS',
                  'payload': payload,
                  'read': bypassRead,
                  'time':
                      '${DateTime.now().hour.toString().padLeft(2, '0')}:${DateTime.now().minute.toString().padLeft(2, '0')}',
                });
              }

              if (triggerSystemPush &&
                  widget.isOnDuty &&
                  !bypassRead &&
                  !_pushedAlertIds.contains(notifKey)) {
                _pushedAlertIds.add(notifKey);
                await prefs.setStringList(
                    'pushed_alert_ids', _pushedAlertIds.toList());
                await NotificationService.showLocalPush(
                  id: notifKey.hashCode.abs() % 100000,
                  title: title,
                  body: body,
                  payload: payload,
                );
              }
            }
          }
        }
      } catch (_) {}
    } catch (_) {}

    if (mounted) {
      setState(() {
        _inAppNotifications = localNotifs;
      });
      _savePersistentNotifications();
    }
  }

  Future<void> _savePersistentNotifications() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
        'persistent_in_app_notifs', jsonEncode(_inAppNotifications));
  }

  Future<void> _addInAppNotification(String title, String body, String type,
      {String payload = ''}) async {
    final newId = DateTime.now().millisecondsSinceEpoch.toString();
    final newNotif = {
      'id': newId,
      'title': title,
      'body': body,
      'type': type,
      'payload': payload,
      'read': false,
      'time':
          '${DateTime.now().hour.toString().padLeft(2, '0')}:${DateTime.now().minute.toString().padLeft(2, '0')}',
    };

    setState(() {
      _inAppNotifications.insert(0, newNotif);
    });
    await _savePersistentNotifications();
  }

  Future<void> _markNotificationAsRead(int index) async {
    final notifId = _inAppNotifications[index]['id'].toString();
    final payload = (_inAppNotifications[index]['payload'] ?? '').toString();
    setState(() {
      _inAppNotifications[index]['read'] = true;
    });
    await _savePersistentNotifications();

    final prefs = await SharedPreferences.getInstance();
    final readIds = (prefs.getStringList('read_notif_ids') ?? []).toSet()
      ..add(notifId);
    await prefs.setStringList('read_notif_ids', readIds.toList());

    try {
      final token = await ApiClient.readStoredToken();
      if (token != null && token.isNotEmpty) {
        _apiClient.setAuthToken(token);
      }
      await _apiClient
          .post('/notifications/$notifId/read', data: {'read': true});
    } catch (_) {}

    if (payload.isNotEmpty) {
      _handleNotificationPayload(payload);
    }
  }

  Future<void> _markAllNotificationsAsRead() async {
    final prefs = await SharedPreferences.getInstance();
    final readIds = (prefs.getStringList('read_notif_ids') ?? []).toSet();
    setState(() {
      for (var n in _inAppNotifications) {
        n['read'] = true;
        readIds.add(n['id'].toString());
      }
    });
    await prefs.setStringList('read_notif_ids', readIds.toList());
    await _savePersistentNotifications();

    try {
      final token = await ApiClient.readStoredToken();
      if (token != null && token.isNotEmpty) {
        _apiClient.setAuthToken(token);
      }
      await _apiClient.post('/notifications/read-all', data: {});
    } catch (_) {}
  }

  Future<void> _clearNotifications() async {
    final prefs = await SharedPreferences.getInstance();
    final dismissedIds =
        (prefs.getStringList('dismissed_notif_ids') ?? []).toSet();
    for (var n in _inAppNotifications) {
      dismissedIds.add(n['id'].toString());
    }
    await prefs.setStringList('dismissed_notif_ids', dismissedIds.toList());
    setState(() {
      _inAppNotifications.clear();
    });
    await _savePersistentNotifications();
  }

  void _updateActiveScans(List<ScanModel> scans) {
    setState(() {
      _currentActiveScans = scans;
    });
    _syncAuditLogsFromBackend();
  }

  void _addAuditLog(StringMap log) {
    setState(() {
      _globalAuditLogs.insert(0, log);
    });
    _savePersistentAuditLogs();
  }

  @override
  Widget build(BuildContext context) {
    final List<Widget> pages = [
      ScanListScreen(
        onLogout: widget.onLogout,
        isOnDuty: widget.isOnDuty,
        onScansUpdated: _updateActiveScans,
        onAuditAdded: _addAuditLog,
        onAddNotification: _addInAppNotification,
        notifications: _inAppNotifications,
        onMarkRead: _markNotificationAsRead,
        onMarkAllRead: _markAllNotificationsAsRead,
        onClearNotifs: _clearNotifications,
      ),
      PillowChatScreen(
        currentScans: _currentActiveScans,
        isOnDuty: widget.isOnDuty,
      ),
      SecurityGateBypassesScreen(
        isOnDuty: widget.isOnDuty,
        repository: _incidentRepository,
      ),
      AuditHistoryScreen(
        auditLogs: _globalAuditLogs,
        onRefresh: _syncAuditLogsFromBackend,
      ),
      ProfileScreen(
        onLogout: widget.onLogout,
        isOnDuty: widget.isOnDuty,
        onToggleOnDuty: widget.onToggleOnDuty,
      ),
    ];

    return Scaffold(
      body: pages[_currentIndex],
      bottomNavigationBar: NavigationBarTheme(
        data: NavigationBarThemeData(
          indicatorColor: const Color(0xFF0284C7).withValues(alpha: 0.3),
          labelTextStyle: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.selected)) {
              return const TextStyle(
                  color: Colors.white,
                  fontWeight: FontWeight.bold,
                  fontSize: 12);
            }
            return const TextStyle(color: Colors.grey, fontSize: 12);
          }),
          iconTheme: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.selected)) {
              return const IconThemeData(color: Color(0xFF38BDF8));
            }
            return const IconThemeData(color: Colors.grey);
          }),
        ),
        child: NavigationBar(
          selectedIndex: _currentIndex,
          backgroundColor: const Color(0xFF161B22),
          onDestinationSelected: (index) {
            setState(() => _currentIndex = index);
            if (index == 3) {
              _syncAuditLogsFromBackend();
            }
          },
          destinations: const [
            NavigationDestination(icon: Icon(Icons.security), label: 'Bandeja'),
            NavigationDestination(
                icon: Icon(Icons.smart_toy_outlined), label: 'Pillow IA'),
            NavigationDestination(icon: Icon(Icons.gavel), label: 'Bypasses'),
            NavigationDestination(
                icon: Icon(Icons.history), label: 'Historial'),
            NavigationDestination(icon: Icon(Icons.person), label: 'Perfil'),
          ],
        ),
      ),
    );
  }
}

class PillowChatScreen extends StatefulWidget {
  final List<ScanModel> currentScans;
  final bool isOnDuty;

  const PillowChatScreen({
    super.key,
    required this.currentScans,
    required this.isOnDuty,
  });

  @override
  State<PillowChatScreen> createState() => _PillowChatScreenState();
}

class _PillowChatScreenState extends State<PillowChatScreen> {
  List<StringMap> _messages = [
    {
      'role': 'assistant',
      'text':
          '¡Hola! Soy tu asistente de seguridad Pillow IA para la aplicación móvil. ¿En qué te puedo ayudar sobre los hallazgos, excepciones o el estado del Security Gate?'
    }
  ];
  final TextEditingController _chatController = TextEditingController();
  final ScrollController _scrollController = ScrollController();
  bool _isThinking = false;
  final ApiClient _apiClient = ApiClient();
  late final BypassService _bypassService;

  @override
  void initState() {
    super.initState();
    _bypassService = BypassService(_apiClient.dio);
    _loadChatHistory();
  }

  @override
  void dispose() {
    _chatController.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  Future<void> _loadChatHistory() async {
    final prefs = await SharedPreferences.getInstance();
    final savedHistoryJson = prefs.getString('persistent_chat_history');
    if (savedHistoryJson != null && savedHistoryJson.isNotEmpty) {
      try {
        final dynamic decoded = jsonDecode(savedHistoryJson);
        if (decoded is List) {
          setState(() {
            _messages =
                decoded.map((e) => Map<String, String>.from(e as Map)).toList();
          });
        }
      } catch (_) {}
    }
  }

  Future<void> _saveChatHistory() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('persistent_chat_history', jsonEncode(_messages));
  }

  Future<void> _clearChatHistory() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('persistent_chat_history');
    setState(() {
      _messages = [
        {
          'role': 'assistant',
          'text':
              '¡Hola! Soy tu asistente de seguridad Pillow IA para la aplicación móvil. ¿En qué te puedo ayudar sobre los hallazgos, excepciones o el estado del Security Gate?'
        }
      ];
    });
  }

  void _scrollToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scrollController.hasClients) {
        _scrollController.animateTo(
          _scrollController.position.maxScrollExtent,
          duration: const Duration(milliseconds: 300),
          curve: Curves.easeOut,
        );
      }
    });
  }

  String _sanitizeMobileResponse(String text) {
    var cleaned = text;
    cleaned = cleaned.replaceAll(
        RegExp(r'esta vista del Dashboard', caseSensitive: false),
        'la Bandeja de Hallazgos');
    cleaned = cleaned.replaceAll(RegExp(r'Dashboard', caseSensitive: false),
        'Bandeja de Hallazgos Móvil');
    cleaned = cleaned.replaceAll(
        RegExp(r'Web\s*Hub', caseSensitive: false), 'la aplicación móvil');
    cleaned = cleaned.replaceAll(
        RegExp(r'incorporar los siguientes widgets a tu panel',
            caseSensitive: false),
        'revisar el detalle de las alertas desde tu lista');
    cleaned = cleaned.replaceAll(
        RegExp(r'widgets', caseSensitive: false), 'métricas de la app');
    cleaned = cleaned.replaceAll(
        RegExp(r'panel', caseSensitive: false), 'aplicación');
    return cleaned;
  }

  Future<void> _sendMessageToAI(String prompt) async {
    final cleanPrompt = prompt.trim();
    if (cleanPrompt.isEmpty) return;

    setState(() {
      _messages.add({'role': 'user', 'text': cleanPrompt});
      _isThinking = true;
    });
    await _saveChatHistory();
    _chatController.clear();
    _scrollToBottom();

    String? serverReply;
    String? errorDetail;

    try {
      final prefs = await SharedPreferences.getInstance();
      final userEmail = prefs.getString('user_email') ?? '';
      final token = await ApiClient.readStoredToken();

      if (token != null && token.isNotEmpty) {
        _apiClient.setAuthToken(token);
      }

      // Cargar detalle completo de excepciones/bypasses para que Pillow IA conozca cada una
      final List bypassesPayload = [];
      try {
        final rawBp = await _bypassService.getBypasses();
        for (final b in rawBp) {
          if (b is Map) {
            bypassesPayload.add({
              'id': b['id'],
              'rule': b['rule'] ?? b['rule_name'] ?? b['title'],
              'title': b['title'] ?? b['rule'] ?? b['rule_name'],
              'status': b['status'],
              'severity': b['severity'] ?? 'HIGH',
              'repository':
                  b['repository_name'] ?? b['repository'] ?? b['repo'],
              'reason': b['reason'] ?? b['justification'] ?? b['note'],
              'requested_by': b['requested_by'] ?? b['user_email'],
              'expires_at': b['expires_at'] ?? b['pending_expires_at'],
            });
          }
        }
      } catch (_) {}

      final findingsPayload = widget.currentScans
          .map((scan) => {
                'id': scan.id,
                'title': scan.title,
                'status': scan.status,
                'severity': scan.severity,
                'summary': scan.summary,
                'repo': scan.repo,
                'location': scan.location,
                'type': scan.type,
              })
          .toList();

      // Asegurar que cualquier hallazgo con excepción figure explícitamente en el contexto
      for (final scan in widget.currentScans) {
        if ((scan.status == 'ACCEPTED_RISK' || scan.status == 'EXEMPTED') &&
            !bypassesPayload.any((bp) =>
                (bp['id'] ?? '').toString().contains(scan.id) ||
                (bp['title'] ?? '').toString() == scan.title)) {
          bypassesPayload.add({
            'id': scan.id,
            'rule': scan.title,
            'title': scan.title,
            'status': 'ACTIVE_EXEMPTION',
            'severity': scan.severity,
            'repository': scan.repo ?? 'Repositorio vinculado',
            'reason': scan.summary,
          });
        }
      }

      final historyPayload = _messages
          .map((m) => {
                'role': m['role'] == 'assistant' ? 'assistant' : 'user',
                'content': m['text'] ?? '',
                'text': m['text'] ?? '',
              })
          .toList();

      final bodyData = {
        'message': cleanPrompt,
        'prompt': cleanPrompt,
        'user_key': userEmail,
        'page': 'mobile_app',
        'dashboard_context': {
          'app_type': 'mobile',
          'on_duty': widget.isOnDuty,
          'scope': 'mobile_app_only',
          'active_bypasses': bypassesPayload,
        },
        'page_context': {
          'app_type': 'mobile',
          'scope': 'mobile_app_only',
          'total_findings': widget.currentScans.length,
          'total_bypasses': bypassesPayload.length,
          'on_duty': widget.isOnDuty,
          'findings': findingsPayload,
          'security_gate_bypasses': bypassesPayload,
          'active_exceptions': bypassesPayload,
        },
        'history': historyPayload,
      };

      final res = await _apiClient.post(
        '/pillow/chat',
        data: bodyData,
        options: Options(receiveTimeout: const Duration(seconds: 50)),
      );
      if (res.data != null) {
        final raw = res.data;
        if (raw is Map) {
          final target = (raw['data'] is Map)
              ? raw['data']
              : (raw['result'] is Map)
                  ? raw['result']
                  : raw;

          serverReply = (target['reply'] ??
                  target['content'] ??
                  target['message'] ??
                  target['response'] ??
                  target['answer'] ??
                  target['output'])
              ?.toString();
        } else if (raw is String && raw.trim().isNotEmpty) {
          serverReply = raw;
        }
      }
    } on DioException catch (e) {
      final status = e.response?.statusCode;
      final data = e.response?.data;
      final msg = data is Map
          ? (data['detail'] ?? data['message'] ?? data['error'] ?? '')
              .toString()
          : '';
      errorDetail = status != null
          ? 'Error del servidor Pillow IA ($status)${msg.isNotEmpty ? ": $msg" : ""}.'
          : (e.type == DioExceptionType.receiveTimeout ||
                  e.type == DioExceptionType.connectionTimeout
              ? 'Pillow IA tardó demasiado en responder. Intenta nuevamente.'
              : 'Sin conexión con el servicio de Pillow IA. Verifica tu red.');
    } catch (e) {
      errorDetail = 'No se pudo obtener respuesta de Pillow IA: $e';
    }

    if (serverReply != null && serverReply.trim().isNotEmpty) {
      serverReply = _sanitizeMobileResponse(serverReply);
    } else {
      serverReply = errorDetail ??
          'El servidor de Pillow IA devolvió una respuesta vacía.';
    }

    if (mounted) {
      setState(() {
        _messages.add({'role': 'assistant', 'text': serverReply!});
        _isThinking = false;
      });
      await _saveChatHistory();
      _scrollToBottom();
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Asistente Pillow IA'),
        actions: [
          IconButton(
            icon: const Icon(Icons.add_comment_outlined),
            tooltip: 'Nuevo Chat / Limpiar Historial',
            onPressed: () {
              showDialog(
                context: context,
                builder: (context) => AlertDialog(
                  backgroundColor: const Color(0xFF161B22),
                  title: const Text('Iniciar Nuevo Chat',
                      style: TextStyle(color: Colors.white)),
                  content: const Text(
                      '¿Deseas reiniciar la conversación y limpiar el historial guardado?'),
                  actions: [
                    TextButton(
                      onPressed: () => Navigator.pop(context),
                      child: const Text('Cancelar'),
                    ),
                    ElevatedButton(
                      style: ElevatedButton.styleFrom(
                          backgroundColor: const Color(0xFF0284C7)),
                      onPressed: () {
                        Navigator.pop(context);
                        _clearChatHistory();
                      },
                      child: const Text('Limpiar Historial',
                          style: TextStyle(color: Colors.white)),
                    ),
                  ],
                ),
              );
            },
          )
        ],
      ),
      body: Column(
        children: [
          Expanded(
            child: ListView.builder(
              controller: _scrollController,
              padding: const EdgeInsets.all(16),
              itemCount: _messages.length,
              itemBuilder: (context, i) {
                final msg = _messages[i];
                final isUser = msg['role'] == 'user';
                return Align(
                  alignment:
                      isUser ? Alignment.centerRight : Alignment.centerLeft,
                  child: Container(
                    margin: const EdgeInsets.symmetric(vertical: 6),
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: isUser
                          ? const Color(0xFF0284C7)
                          : const Color(0xFF21262D),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Text(
                      msg['text']!,
                      style: const TextStyle(fontSize: 14, color: Colors.white),
                    ),
                  ),
                );
              },
            ),
          ),
          if (_isThinking)
            const LinearProgressIndicator(color: Color(0xFF38BDF8)),
          if (_messages.length <= 1 && !_isThinking)
            Container(
              width: double.infinity,
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 6),
              color: const Color(0xFF0D1117),
              child: Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  '¿Cuáles son los 3 hallazgos más urgentes?',
                  '¿Qué excepciones de seguridad están activas?',
                  '¿Hay secretos o credenciales expuestas?',
                ].map((question) {
                  return ActionChip(
                    backgroundColor: const Color(0xFF161B22),
                    side: const BorderSide(color: Color(0xFF30363D)),
                    avatar: const Icon(Icons.bolt,
                        size: 15, color: Color(0xFF38BDF8)),
                    label: Text(
                      question,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 12,
                      ),
                    ),
                    onPressed: () => _sendMessageToAI(question),
                  );
                }).toList(),
              ),
            ),
          Container(
            padding: const EdgeInsets.all(12),
            color: const Color(0xFF161B22),
            child: Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _chatController,
                    style: const TextStyle(fontSize: 14, color: Colors.white),
                    decoration: const InputDecoration(
                      hintText: 'Escribe tu consulta a Pillow...',
                      border: OutlineInputBorder(),
                      contentPadding:
                          EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                    ),
                    onSubmitted: _sendMessageToAI,
                  ),
                ),
                const SizedBox(width: 8),
                IconButton(
                  icon: const Icon(Icons.send, color: Color(0xFF38BDF8)),
                  onPressed: () => _sendMessageToAI(_chatController.text),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class ScanListScreen extends StatefulWidget {
  final VoidCallback onLogout;
  final bool isOnDuty;
  final ValueChanged<List<ScanModel>> onScansUpdated;
  final ValueChanged<StringMap> onAuditAdded;
  final Function(String title, String body, String type, {String payload})
      onAddNotification;
  final List notifications;
  final Function(int index) onMarkRead;
  final VoidCallback onMarkAllRead;
  final VoidCallback onClearNotifs;

  const ScanListScreen({
    super.key,
    required this.onLogout,
    required this.isOnDuty,
    required this.onScansUpdated,
    required this.onAuditAdded,
    required this.onAddNotification,
    required this.notifications,
    required this.onMarkRead,
    required this.onMarkAllRead,
    required this.onClearNotifs,
  });

  @override
  State<ScanListScreen> createState() => _ScanListScreenState();
}

class _ScanListScreenState extends State<ScanListScreen> {
  List<ScanModel> _localScans = [];
  bool _sortAscending = true;
  bool _isLoading = false;

  String _selectedFilter = 'Todos';
  String _searchQuery = '';
  final TextEditingController _searchController = TextEditingController();
  final ApiClient _apiClient = ApiClient();

  @override
  void initState() {
    super.initState();
    _initScans();
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _saveScansToPrefs() async {
    final prefs = await SharedPreferences.getInstance();
    final jsonList = _localScans.map((s) => s.toJson()).toList();
    await prefs.setString('persistent_scans_list_v4', jsonEncode(jsonList));
  }

  Future<void> _initScans() async {
    setState(() => _isLoading = true);

    final prefs = await SharedPreferences.getInstance();
    final jsonStr = prefs.getString('persistent_scans_list_v4');

    try {
      final prefs = await SharedPreferences.getInstance();
      final token = await ApiClient.readStoredToken();

      if (token != null && token.isNotEmpty) {
        _apiClient.setAuthToken(token);
      }

      dynamic responseData;
      int statusCode = 0;

      try {
        var res = await _apiClient.get('/findings');
        statusCode = res.statusCode ?? 0;
        responseData = res.data;
      } on DioException catch (e) {
        if (e.response?.statusCode == 401 || e.response?.statusCode == 403) {
          await _apiClient.clearAuthToken();
          await prefs.setBool('is_logged_in', false);
          if (mounted) {
            setState(() => _isLoading = false);
            widget.onLogout();
          }
          return;
        }
        try {
          var res = await _apiClient.get('/scans');
          statusCode = res.statusCode ?? 0;
          responseData = res.data;
        } catch (_) {}
      }

      if (statusCode == 200 && responseData != null) {
        List rawData = [];

        if (responseData is List) {
          rawData = responseData;
        } else if (responseData is Map) {
          rawData = responseData['findings'] ??
              responseData['incidents'] ??
              responseData['scans'] ??
              responseData['repositories'] ??
              responseData['data'] ??
              responseData['repos'] ??
              [];
        }

        if (rawData.isEmpty) {
          try {
            var repoRes = await _apiClient.get('/repositories');
            if (repoRes.statusCode == 200 && repoRes.data is List) {
              rawData = repoRes.data as List;
            }
          } catch (_) {}
        }

        if (rawData.isNotEmpty) {
          _localScans = rawData
              .map(
                  (item) => ScanModel.fromJson(Map<String, dynamic>.from(item)))
              .toList();

          await _saveScansToPrefs();
          _applySorting();
          widget.onScansUpdated(_localScans);
          if (mounted) setState(() => _isLoading = false);
          return;
        }
      }
    } catch (e) {
      if (kDebugMode) {
        debugPrint('--- ERROR AL CONSULTAR BACKEND FINDINGS ---');
        debugPrint(e.toString());
        debugPrint('-------------------------------------------');
      }
    }

    if (jsonStr != null) {
      try {
        final List decoded = jsonDecode(jsonStr);
        _localScans = decoded
            .map((item) => ScanModel.fromJson(Map<String, dynamic>.from(item)))
            .toList();
      } catch (_) {
        _localScans = [];
      }
    } else {
      _localScans = [];
    }

    _applySorting();
    widget.onScansUpdated(_localScans);
    if (mounted) setState(() => _isLoading = false);
  }

  void _applySorting() {
    _localScans.sort((a, b) {
      final nameA = (a.title ?? '').toLowerCase();
      final nameB = (b.title ?? '').toLowerCase();
      return _sortAscending ? nameA.compareTo(nameB) : nameB.compareTo(nameA);
    });
  }

  void _showNotificationCenter(BuildContext context) {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xFF161B22),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (modalContext) {
        return StatefulBuilder(
          builder: (context, setModalState) {
            final unreadCount =
                widget.notifications.where((n) => n['read'] == false).length;

            return Container(
              height: MediaQuery.of(context).size.height * 0.65,
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Row(
                        children: [
                          const Icon(Icons.notifications_active,
                              color: Color(0xFF38BDF8)),
                          const SizedBox(width: 8),
                          const Text(
                            'Centro de Notificaciones',
                            style: TextStyle(
                              fontSize: 18,
                              fontWeight: FontWeight.bold,
                              color: Colors.white,
                            ),
                          ),
                          if (unreadCount > 0) ...[
                            const SizedBox(width: 8),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 8, vertical: 2),
                              decoration: BoxDecoration(
                                color: Colors.redAccent,
                                borderRadius: BorderRadius.circular(10),
                              ),
                              child: Text(
                                '$unreadCount',
                                style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 11,
                                    fontWeight: FontWeight.bold),
                              ),
                            ),
                          ]
                        ],
                      ),
                      IconButton(
                        icon: const Icon(Icons.close, color: Colors.grey),
                        onPressed: () => Navigator.pop(modalContext),
                      ),
                    ],
                  ),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      TextButton.icon(
                        icon: const Icon(Icons.done_all,
                            size: 16, color: Color(0xFF38BDF8)),
                        label: const Text('Marcar todas leídas',
                            style: TextStyle(
                                color: Color(0xFF38BDF8), fontSize: 12)),
                        onPressed: () {
                          widget.onMarkAllRead();
                          setModalState(() {});
                          setState(() {});
                        },
                      ),
                      TextButton.icon(
                        icon: const Icon(Icons.delete_sweep,
                            size: 16, color: Colors.grey),
                        label: const Text('Limpiar',
                            style: TextStyle(color: Colors.grey, fontSize: 12)),
                        onPressed: () {
                          widget.onClearNotifs();
                          setModalState(() {});
                          setState(() {});
                        },
                      ),
                    ],
                  ),
                  const Divider(color: Color(0xFF30363D)),
                  Expanded(
                    child: widget.notifications.isEmpty
                        ? const Center(
                            child: Column(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                Icon(Icons.notifications_off_outlined,
                                    size: 50, color: Colors.grey),
                                SizedBox(height: 8),
                                Text('Sin notificaciones recientes',
                                    style: TextStyle(color: Colors.grey)),
                              ],
                            ),
                          )
                        : ListView.builder(
                            itemCount: widget.notifications.length,
                            itemBuilder: (context, index) {
                              final notif = widget.notifications[index];
                              final isRead = notif['read'] == true;

                              return Card(
                                color: isRead
                                    ? const Color(0xFF0D1117)
                                    : const Color(0xFF21262D),
                                margin: const EdgeInsets.only(bottom: 8),
                                child: ListTile(
                                  onTap: () {
                                    Navigator.pop(modalContext);
                                    widget.onMarkRead(index);
                                  },
                                  leading: CircleAvatar(
                                    radius: 16,
                                    backgroundColor: notif['type'] == 'BLOCK'
                                        ? Colors.red.shade900
                                        : Colors.amber.shade900,
                                    child: Icon(
                                      notif['type'] == 'BLOCK'
                                          ? Icons.block
                                          : Icons.shield,
                                      size: 16,
                                      color: Colors.white,
                                    ),
                                  ),
                                  title: Text(
                                    notif['title'] ?? 'Alerta',
                                    style: TextStyle(
                                      color: Colors.white,
                                      fontSize: 14,
                                      fontWeight: isRead
                                          ? FontWeight.normal
                                          : FontWeight.bold,
                                    ),
                                  ),
                                  subtitle: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        notif['body'] ?? '',
                                        style: const TextStyle(
                                            color: Colors.grey, fontSize: 12),
                                      ),
                                      const SizedBox(height: 2),
                                      Text(
                                        notif['time'] ?? '',
                                        style: const TextStyle(
                                            color: Color(0xFF38BDF8),
                                            fontSize: 10),
                                      ),
                                    ],
                                  ),
                                  trailing: isRead
                                      ? null
                                      : IconButton(
                                          icon: const Icon(Icons.check_circle,
                                              color: Color(0xFF38BDF8),
                                              size: 20),
                                          tooltip: 'Marcar como leída',
                                          onPressed: () {
                                            widget.onMarkRead(index);
                                            setModalState(() {});
                                            setState(() {});
                                          },
                                        ),
                                ),
                              );
                            },
                          ),
                  ),
                ],
              ),
            );
          },
        );
      },
    );
  }

  void _showDetailModal(BuildContext context, ScanModel scan) {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xFF161B22),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (bottomSheetContext) {
        final justificationController = TextEditingController();
        final reasonController = TextEditingController();
        int selectedHours = 24;

        final bool isAlreadyProcessed = scan.status == 'EXEMPTED' ||
            scan.status == 'ACCEPTED_RISK' ||
            scan.status == 'BLOCKED';
        final severityLabel = (scan.severity ?? 'HIGH').toUpperCase();
        final Color sevColor = severityLabel == 'CRITICAL'
            ? Colors.redAccent
            : severityLabel == 'HIGH'
                ? Colors.deepOrangeAccent
                : Colors.amber;
        final String exactLocation = scan.location ??
            (scan.repo != null && scan.repo!.isNotEmpty
                ? '${scan.repo} (${scan.type ?? "SAST"})'
                : 'Repositorio vinculado (${scan.type ?? "SAST"})');

        return StatefulBuilder(
          builder: (context, setModalState) {
            return Padding(
              padding: EdgeInsets.only(
                bottom: MediaQuery.of(context).viewInsets.bottom + 16,
                top: 20,
                left: 20,
                right: 20,
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Expanded(
                        child: Text(scan.title ?? 'Sintetización del Hallazgo',
                            style: const TextStyle(
                                fontSize: 17,
                                fontWeight: FontWeight.bold,
                                color: Colors.white)),
                      ),
                      IconButton(
                        icon: const Icon(Icons.close, color: Colors.grey),
                        onPressed: () => Navigator.pop(bottomSheetContext),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Row(
                    children: [
                      Expanded(
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 10, vertical: 6),
                          decoration: BoxDecoration(
                            color: const Color(0xFF0D1117),
                            borderRadius: BorderRadius.circular(6),
                            border: Border.all(color: const Color(0xFF30363D)),
                          ),
                          child: Row(
                            children: [
                              const Icon(Icons.folder_open,
                                  size: 14, color: Color(0xFF38BDF8)),
                              const SizedBox(width: 6),
                              Expanded(
                                child: Text(
                                  exactLocation,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 12,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 10, vertical: 6),
                        decoration: BoxDecoration(
                          color: sevColor.withValues(alpha: 0.18),
                          borderRadius: BorderRadius.circular(6),
                          border: Border.all(color: sevColor),
                        ),
                        child: Text(
                          severityLabel,
                          style: TextStyle(
                            color: sevColor,
                            fontSize: 11,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const Divider(height: 20, color: Color(0xFF30363D)),
                  const Text('Resumen y Remediación Pillow:',
                      style: TextStyle(
                          fontWeight: FontWeight.bold,
                          color: Color(0xFF38BDF8))),
                  const SizedBox(height: 6),
                  ConstrainedBox(
                    constraints: BoxConstraints(
                      maxHeight: MediaQuery.of(context).size.height * 0.26,
                    ),
                    child: SingleChildScrollView(
                      child: Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: const Color(0xFF0D1117),
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(color: const Color(0xFF30363D)),
                        ),
                        child: Text(
                          scan.summary ??
                              'Análisis detectó vulnerabilidades que requieren revisión HITL.',
                          style: const TextStyle(
                              fontSize: 13, color: Colors.white70),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 16),
                  if (!widget.isOnDuty)
                    Container(
                      width: double.infinity,
                      margin: const EdgeInsets.only(bottom: 12),
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: Colors.amber.shade900.withValues(alpha: 0.3),
                        borderRadius: BorderRadius.circular(6),
                        border: Border.all(color: Colors.amber.shade700),
                      ),
                      child: const Text(
                        'Modo Lectura (Fuera de Guardia): No tienes permiso para aprobar ni bloquear excepciones.',
                        textAlign: TextAlign.center,
                        style: TextStyle(color: Colors.amber, fontSize: 12),
                      ),
                    ),
                  if (isAlreadyProcessed)
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: const Color(0xFF21262D),
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Text(
                        'Estado actual: ${(scan.status == "EXEMPTED" || scan.status == "ACCEPTED_RISK") ? "Excepción Lanzada" : "Despliegue Bloqueado"}',
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                            color: Colors.amber, fontWeight: FontWeight.bold),
                      ),
                    )
                  else
                    Row(
                      children: [
                        Expanded(
                          child: ElevatedButton.icon(
                            style: ElevatedButton.styleFrom(
                              backgroundColor: widget.isOnDuty
                                  ? Colors.amber.shade800
                                  : Colors.grey.shade800,
                              padding: const EdgeInsets.symmetric(vertical: 12),
                            ),
                            icon: const Icon(Icons.fingerprint,
                                color: Colors.white),
                            label: const Text('Excepción',
                                style: TextStyle(color: Colors.white)),
                            onPressed: !widget.isOnDuty
                                ? null
                                : () {
                                    String? inlineError;
                                    showDialog(
                                      context: context,
                                      builder: (dialogContext) =>
                                          StatefulBuilder(
                                        builder: (context, setDialogState) {
                                          return AlertDialog(
                                            backgroundColor:
                                                const Color(0xFF161B22),
                                            title: const Text(
                                                'Aprobar Excepción Temporizada',
                                                style: TextStyle(
                                                    color: Colors.white)),
                                            content: Column(
                                              mainAxisSize: MainAxisSize.min,
                                              crossAxisAlignment:
                                                  CrossAxisAlignment.start,
                                              children: [
                                                const Text(
                                                  '¿Autorizar el pase a producción con esta vulnerabilidad activa? Se solicitará huella o rostro.',
                                                  style: TextStyle(
                                                      fontSize: 13,
                                                      color: Colors.grey),
                                                ),
                                                const SizedBox(height: 12),
                                                DropdownButtonFormField<int>(
                                                  initialValue: selectedHours,
                                                  dropdownColor:
                                                      const Color(0xFF161B22),
                                                  decoration:
                                                      const InputDecoration(
                                                    labelText:
                                                        'Duración de la excepción',
                                                    border:
                                                        OutlineInputBorder(),
                                                  ),
                                                  items: const [
                                                    DropdownMenuItem(
                                                        value: 24,
                                                        child:
                                                            Text('24 Horas')),
                                                    DropdownMenuItem(
                                                        value: 72,
                                                        child:
                                                            Text('72 Horas')),
                                                    DropdownMenuItem(
                                                        value: 168,
                                                        child: Text(
                                                            '168 Horas (1 Semana)')),
                                                  ],
                                                  onChanged: (val) =>
                                                      selectedHours = val ?? 24,
                                                ),
                                                const SizedBox(height: 12),
                                                TextField(
                                                  controller:
                                                      justificationController,
                                                  maxLines: 2,
                                                  decoration: InputDecoration(
                                                    border:
                                                        const OutlineInputBorder(),
                                                    hintText:
                                                        'Justificación (mínimo 12 caracteres)',
                                                    errorText: inlineError,
                                                  ),
                                                ),
                                              ],
                                            ),
                                            actions: [
                                              TextButton(
                                                  onPressed: () =>
                                                      Navigator.pop(
                                                          dialogContext),
                                                  child:
                                                      const Text('Cancelar')),
                                              ElevatedButton(
                                                onPressed: () async {
                                                  final justificationText =
                                                      justificationController
                                                          .text
                                                          .trim();
                                                  if (justificationText
                                                          .length >=
                                                      12) {
                                                    final verified =
                                                        await BiometricGuard
                                                            .verifyIdentity(
                                                      reason:
                                                          'Confirma con huella o rostro para lanzar la excepción',
                                                    );
                                                    if (!verified) {
                                                      setDialogState(() {
                                                        inlineError =
                                                            'Firma biométrica requerida para autorizar.';
                                                      });
                                                      return;
                                                    }

                                                    if (!dialogContext
                                                            .mounted ||
                                                        !bottomSheetContext
                                                            .mounted) {
                                                      return;
                                                    }
                                                    Navigator.pop(
                                                        dialogContext);
                                                    Navigator.pop(
                                                        bottomSheetContext);

                                                    try {
                                                      final token =
                                                          await ApiClient
                                                              .readStoredToken();

                                                      if (token != null &&
                                                          token.isNotEmpty) {
                                                        _apiClient.setAuthToken(
                                                            token);
                                                      }

                                                      await _apiClient.patch(
                                                          '/findings/${scan.id}',
                                                          data: {
                                                            'status':
                                                                'ACCEPTED_RISK',
                                                            'note':
                                                                '[$selectedHours h] $justificationText',
                                                          });

                                                      try {
                                                        final bypassPayload =
                                                            <String, dynamic>{
                                                          'rule': scan.title ??
                                                              'Excepción móvil',
                                                          'finding_id': scan.id,
                                                          'reason':
                                                              justificationText,
                                                          'expires_hours':
                                                              selectedHours,
                                                        };
                                                        if (scan.repositoryId !=
                                                                null &&
                                                            scan.repositoryId!
                                                                .isNotEmpty) {
                                                          bypassPayload[
                                                                  'repository_id'] =
                                                              scan.repositoryId;
                                                        }
                                                        await _apiClient.post(
                                                            '/security-gates/bypasses',
                                                            data:
                                                                bypassPayload);
                                                      } catch (_) {}
                                                    } catch (_) {}

                                                    await NotificationService
                                                        .showLocalPush(
                                                      id: DateTime.now()
                                                              .millisecondsSinceEpoch ~/
                                                          1000,
                                                      title:
                                                          'Excepción Lanzada',
                                                      body:
                                                          'Se aprobó la excepción para "${scan.title}" por $selectedHours Horas.',
                                                      payload:
                                                          '/finding_detail?id=${scan.id}',
                                                    );

                                                    widget.onAddNotification(
                                                      'Excepción Lanzada',
                                                      'Se aprobó la excepción para "${scan.title}" por $selectedHours Horas.',
                                                      'EXEMPTION',
                                                      payload:
                                                          '/finding_detail?id=${scan.id}',
                                                    );

                                                    setState(() {
                                                      final idx = _localScans
                                                          .indexWhere((s) =>
                                                              s.id == scan.id);
                                                      if (idx != -1) {
                                                        _localScans[idx] =
                                                            ScanModel(
                                                          id: scan.id,
                                                          title: scan.title,
                                                          status:
                                                              'ACCEPTED_RISK',
                                                          severity:
                                                              scan.severity,
                                                          summary: scan.summary,
                                                          repo: scan.repo,
                                                          repositoryId:
                                                              scan.repositoryId,
                                                          location:
                                                              scan.location,
                                                          type: scan.type,
                                                          createdAt:
                                                              scan.createdAt,
                                                        );
                                                      }
                                                    });
                                                    await _saveScansToPrefs();
                                                    widget.onScansUpdated(
                                                        _localScans);

                                                    widget.onAuditAdded({
                                                      'id': scan.id,
                                                      'type': 'EXEMPTION',
                                                      'title':
                                                          'Excepción Lanzada',
                                                      'subtitle':
                                                          '${scan.title ?? 'Repo'} - "$justificationText"',
                                                      'time':
                                                          'Quedan $selectedHours h',
                                                      'duration':
                                                          '$selectedHours Horas',
                                                      'created_at': DateTime
                                                              .now()
                                                          .toIso8601String(),
                                                    });
                                                  } else {
                                                    setDialogState(() {
                                                      inlineError =
                                                          'La justificación debe tener al menos 12 caracteres.';
                                                    });
                                                  }
                                                },
                                                child: const Text('Confirmar'),
                                              ),
                                            ],
                                          );
                                        },
                                      ),
                                    );
                                  },
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: ElevatedButton.icon(
                            style: ElevatedButton.styleFrom(
                              backgroundColor: widget.isOnDuty
                                  ? Colors.red.shade700
                                  : Colors.grey.shade800,
                              padding: const EdgeInsets.symmetric(vertical: 12),
                            ),
                            icon: const Icon(Icons.fingerprint,
                                color: Colors.white),
                            label: const Text('Bloquear',
                                style: TextStyle(color: Colors.white)),
                            onPressed: !widget.isOnDuty
                                ? null
                                : () {
                                    String? inlineError;
                                    showDialog(
                                      context: context,
                                      builder: (dialogContext) =>
                                          StatefulBuilder(
                                        builder: (context, setDialogState) {
                                          return AlertDialog(
                                            backgroundColor:
                                                const Color(0xFF161B22),
                                            title: const Text(
                                                'Confirmar Bloqueo de Despliegue',
                                                style: TextStyle(
                                                    color: Colors.white)),
                                            content: TextField(
                                              controller: reasonController,
                                              decoration: InputDecoration(
                                                border:
                                                    const OutlineInputBorder(),
                                                hintText:
                                                    'Motivo del bloqueo (mínimo 3 caracteres)',
                                                errorText: inlineError,
                                              ),
                                            ),
                                            actions: [
                                              TextButton(
                                                  onPressed: () =>
                                                      Navigator.pop(
                                                          dialogContext),
                                                  child:
                                                      const Text('Cancelar')),
                                              ElevatedButton(
                                                style: ElevatedButton.styleFrom(
                                                    backgroundColor:
                                                        Colors.red),
                                                onPressed: () async {
                                                  final reasonText =
                                                      reasonController.text
                                                          .trim();
                                                  if (reasonText.length >= 3) {
                                                    final verified =
                                                        await BiometricGuard
                                                            .verifyIdentity(
                                                      reason:
                                                          'Confirma con huella o rostro para BLOQUEAR este despliegue',
                                                    );
                                                    if (!verified) {
                                                      setDialogState(() {
                                                        inlineError =
                                                            'Firma biométrica requerida para bloquear.';
                                                      });
                                                      return;
                                                    }

                                                    if (!dialogContext
                                                            .mounted ||
                                                        !bottomSheetContext
                                                            .mounted) {
                                                      return;
                                                    }
                                                    Navigator.pop(
                                                        dialogContext);
                                                    Navigator.pop(
                                                        bottomSheetContext);

                                                    try {
                                                      final token =
                                                          await ApiClient
                                                              .readStoredToken();

                                                      if (token != null &&
                                                          token.isNotEmpty) {
                                                        _apiClient.setAuthToken(
                                                            token);
                                                      }

                                                      await _apiClient.patch(
                                                          '/findings/${scan.id}',
                                                          data: {
                                                            'status':
                                                                'IN_REVIEW',
                                                            'note':
                                                                'BLOQUEADO: $reasonText',
                                                          });
                                                    } catch (_) {}

                                                    await NotificationService
                                                        .showLocalPush(
                                                      id: DateTime.now()
                                                              .millisecondsSinceEpoch ~/
                                                          1000,
                                                      title: 'Bloqueo Aplicado',
                                                      body:
                                                          'Se bloqueó el despliegue para "${scan.title}". Motivo: $reasonText',
                                                      payload:
                                                          '/finding_detail?id=${scan.id}',
                                                    );

                                                    widget.onAddNotification(
                                                      'Bloqueo Aplicado',
                                                      'Se bloqueó el despliegue para "${scan.title}". Motivo: $reasonText',
                                                      'BLOCK',
                                                      payload:
                                                          '/finding_detail?id=${scan.id}',
                                                    );

                                                    setState(() {
                                                      final idx = _localScans
                                                          .indexWhere((s) =>
                                                              s.id == scan.id);
                                                      if (idx != -1) {
                                                        _localScans[idx] =
                                                            ScanModel(
                                                          id: scan.id,
                                                          title: scan.title,
                                                          status: 'BLOCKED',
                                                          severity:
                                                              scan.severity,
                                                          summary: scan.summary,
                                                          repo: scan.repo,
                                                          repositoryId:
                                                              scan.repositoryId,
                                                          location:
                                                              scan.location,
                                                          type: scan.type,
                                                          createdAt:
                                                              scan.createdAt,
                                                        );
                                                      }
                                                    });
                                                    await _saveScansToPrefs();
                                                    widget.onScansUpdated(
                                                        _localScans);

                                                    widget.onAuditAdded({
                                                      'id': scan.id,
                                                      'type': 'BLOCK',
                                                      'title':
                                                          'Bloqueo de Despliegue',
                                                      'subtitle':
                                                          '${scan.title ?? 'Repo'} - "$reasonText"',
                                                      'time': 'Bloqueado',
                                                      'duration': 'Permanente',
                                                      'created_at': DateTime
                                                              .now()
                                                          .toIso8601String(),
                                                    });
                                                  } else {
                                                    setDialogState(() {
                                                      inlineError =
                                                          'El motivo debe tener al menos 3 caracteres.';
                                                    });
                                                  }
                                                },
                                                child: const Text('Bloquear',
                                                    style: TextStyle(
                                                        color: Colors.white)),
                                              ),
                                            ],
                                          );
                                        },
                                      ),
                                    );
                                  },
                          ),
                        ),
                      ],
                    ),
                  const SizedBox(height: 12),
                ],
              ),
            );
          },
        );
      },
    );
  }

  String _formatDate(DateTime dt) {
    final day = dt.day.toString().padLeft(2, '0');
    final month = dt.month.toString().padLeft(2, '0');
    final year = dt.year;
    return '$day/$month/$year';
  }

  @override
  Widget build(BuildContext context) {
    var scans = List<ScanModel>.from(_localScans);

    if (_searchQuery.isNotEmpty) {
      scans = scans
          .where((s) =>
              (s.title ?? '').toLowerCase().contains(_searchQuery) ||
              (s.summary ?? '').toLowerCase().contains(_searchQuery) ||
              s.id.contains(_searchQuery))
          .toList();
    }

    if (_selectedFilter != 'Todos') {
      scans = scans.where((s) {
        final status = s.status.toUpperCase();
        final severity = (s.severity ?? '').toUpperCase();

        if (_selectedFilter == 'Crítico') {
          return severity == 'CRITICAL';
        }
        if (_selectedFilter == 'Alto') {
          return severity == 'HIGH';
        }
        if (_selectedFilter == 'Bloqueado') {
          return status == 'BLOCKED' || status == 'BLOQUEADO';
        }
        if (_selectedFilter == 'Abierto') {
          return status == 'OPEN' || status == 'ABIERTO';
        }

        return true;
      }).toList();
    }

    final unreadCount =
        widget.notifications.where((n) => n['read'] == false).length;

    return Scaffold(
      appBar: AppBar(
        title: const Text('Bandeja de Hallazgos'),
        actions: [
          Stack(
            alignment: Alignment.center,
            children: [
              IconButton(
                icon: const Icon(Icons.notifications_outlined),
                tooltip: 'Centro de Notificaciones',
                onPressed: () => _showNotificationCenter(context),
              ),
              if (unreadCount > 0)
                Positioned(
                  right: 8,
                  top: 8,
                  child: Container(
                    padding: const EdgeInsets.all(4),
                    decoration: const BoxDecoration(
                      color: Colors.redAccent,
                      shape: BoxShape.circle,
                    ),
                    constraints: const BoxConstraints(
                      minWidth: 16,
                      minHeight: 16,
                    ),
                    child: Text(
                      '$unreadCount',
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 9,
                        fontWeight: FontWeight.bold,
                      ),
                      textAlign: TextAlign.center,
                    ),
                  ),
                ),
            ],
          ),
          IconButton(
            icon: const Icon(Icons.refresh),
            tooltip: 'Recargar Bandeja',
            onPressed: () => _initScans(),
          ),
          IconButton(
            icon: Icon(_sortAscending ? Icons.sort_by_alpha : Icons.sort),
            tooltip: 'Ordenar A-Z / Z-A',
            onPressed: () {
              setState(() {
                _sortAscending = !_sortAscending;
                _applySorting();
              });
            },
          ),
        ],
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.all(12.0),
            child: TextField(
              controller: _searchController,
              decoration: InputDecoration(
                hintText: 'Buscar por repo, CWE, id...',
                prefixIcon: const Icon(Icons.search, size: 20),
                contentPadding:
                    const EdgeInsets.symmetric(vertical: 0, horizontal: 12),
                border:
                    OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
                filled: true,
                fillColor: const Color(0xFF161B22),
              ),
              onChanged: (val) =>
                  setState(() => _searchQuery = val.toLowerCase()),
            ),
          ),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Row(
              children: ['Todos', 'Crítico', 'Alto', 'Abierto', 'Bloqueado']
                  .map((filter) {
                final isSelected = _selectedFilter == filter;
                return Padding(
                  padding: const EdgeInsets.only(right: 8.0),
                  child: FilterChip(
                    label: Text(filter,
                        style: TextStyle(
                            color: isSelected ? Colors.white : Colors.grey)),
                    selected: isSelected,
                    selectedColor: const Color(0xFF0284C7),
                    backgroundColor: const Color(0xFF161B22),
                    onSelected: (selected) =>
                        setState(() => _selectedFilter = filter),
                  ),
                );
              }).toList(),
            ),
          ),
          const SizedBox(height: 8),
          Expanded(
            child: _isLoading
                ? const Center(
                    child: CircularProgressIndicator(color: Color(0xFF38BDF8)))
                : scans.isEmpty
                    ? const Center(
                        child: Padding(
                          padding: EdgeInsets.all(24.0),
                          child: Column(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              Icon(Icons.inbox_outlined,
                                  size: 80, color: Colors.grey),
                              SizedBox(height: 16),
                              Text(
                                'Sin hallazgos pendientes',
                                style: TextStyle(
                                    fontSize: 18,
                                    fontWeight: FontWeight.bold,
                                    color: Colors.white),
                              ),
                              SizedBox(height: 8),
                              Text(
                                'Tus repositorios vinculados se sincronizarán aquí automáticamente.',
                                textAlign: TextAlign.center,
                                style:
                                    TextStyle(color: Colors.grey, fontSize: 13),
                              ),
                            ],
                          ),
                        ),
                      )
                    : ListView.builder(
                        itemCount: scans.length,
                        padding: const EdgeInsets.all(12),
                        itemBuilder: (context, index) {
                          final scan = scans[index];
                          return Card(
                            elevation: 2,
                            color: const Color(0xFF161B22),
                            margin: const EdgeInsets.only(bottom: 12),
                            child: ListTile(
                              leading: Builder(
                                builder: (_) {
                                  final st = scan.status.toUpperCase();
                                  final sev =
                                      (scan.severity ?? '').toUpperCase();
                                  Color bgColor;
                                  IconData iconData;
                                  if (st == 'BLOCKED' || st == 'BLOQUEADO') {
                                    bgColor = Colors.blueGrey.shade700;
                                    iconData = Icons.block;
                                  } else if (st == 'EXEMPTED' ||
                                      st == 'ACCEPTED_RISK') {
                                    bgColor = Colors.amber.shade800;
                                    iconData = Icons.shield_outlined;
                                  } else if (sev == 'CRITICAL') {
                                    bgColor = Colors.red.shade700;
                                    iconData = Icons.gpp_bad;
                                  } else if (sev == 'HIGH') {
                                    bgColor = Colors.deepOrange.shade600;
                                    iconData = Icons.warning_amber_rounded;
                                  } else if (sev == 'MEDIUM') {
                                    bgColor = Colors.amber.shade700;
                                    iconData = Icons.security;
                                  } else {
                                    bgColor = Colors.green.shade700;
                                    iconData = Icons.verified_user_outlined;
                                  }
                                  return CircleAvatar(
                                    backgroundColor: bgColor,
                                    child: Icon(iconData, color: Colors.white),
                                  );
                                },
                              ),
                              title: Text(
                                  scan.title ?? 'Repositorio #${scan.id}',
                                  style: const TextStyle(
                                      fontWeight: FontWeight.bold,
                                      color: Colors.white)),
                              subtitle: Text(
                                'Estado: ${scan.status} - Fecha: ${_formatDate(scan.createdAt)}',
                                style: const TextStyle(
                                    color: Colors.grey, fontSize: 12),
                              ),
                              trailing: const Icon(Icons.chevron_right,
                                  color: Colors.grey),
                              onTap: () => _showDetailModal(context, scan),
                            ),
                          );
                        },
                      ),
          ),
        ],
      ),
    );
  }
}

class AuditHistoryScreen extends StatefulWidget {
  final List<StringMap> auditLogs;
  final Future<void> Function()? onRefresh;

  const AuditHistoryScreen({
    super.key,
    required this.auditLogs,
    this.onRefresh,
  });

  @override
  State<AuditHistoryScreen> createState() => _AuditHistoryScreenState();
}

class _AuditHistoryScreenState extends State<AuditHistoryScreen> {
  void _showLogDetail(BuildContext context, StringMap log) {
    showModalBottomSheet(
      context: context,
      backgroundColor: const Color(0xFF161B22),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (context) => Padding(
        padding: const EdgeInsets.all(20.0),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              log['title'] ?? 'Detalle de Auditoría',
              style: const TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.bold,
                  color: Colors.white),
            ),
            const Divider(color: Color(0xFF303030)),
            const SizedBox(height: 8),
            Text('Detalle: ${log['subtitle']}',
                style: const TextStyle(color: Colors.white70)),
            const SizedBox(height: 8),
            Text('Estado: ${log['time']}',
                style: const TextStyle(color: Colors.amber)),
            const SizedBox(height: 16),
            SizedBox(
              width: double.infinity,
              child: ElevatedButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('Cerrar'),
              ),
            ),
          ],
        ),
      ),
    );
  }

  String _resolveSectionLabel(StringMap log) {
    final raw = log['created_at'] ?? log['date'] ?? '';
    final dt = DateTime.tryParse(raw);
    if (dt == null) return 'Hoy';
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final logDay = DateTime(dt.year, dt.month, dt.day);
    final diffDays = today.difference(logDay).inDays;
    if (diffDays <= 0) return 'Hoy';
    if (diffDays == 1) return 'Ayer';
    if (diffDays <= 7) return 'Esta semana';
    return 'Anteriores';
  }

  @override
  Widget build(BuildContext context) {
    final sectionsOrder = ['Hoy', 'Ayer', 'Esta semana', 'Anteriores'];
    final Map<String, List<StringMap>> grouped = {
      for (final s in sectionsOrder) s: [],
    };
    for (final log in widget.auditLogs) {
      grouped[_resolveSectionLabel(log)]!.add(log);
    }

    return Scaffold(
      appBar: AppBar(
        title: const Text('Historial de Auditoría'),
        actions: [
          if (widget.onRefresh != null)
            IconButton(
              icon: const Icon(Icons.refresh),
              tooltip: 'Sincronizar historial',
              onPressed: () => widget.onRefresh!(),
            ),
        ],
      ),
      body: widget.auditLogs.isEmpty
          ? const Center(
              child: Text(
                'Historial de auditoría vacío',
                style: TextStyle(color: Colors.grey),
              ),
            )
          : ListView(
              padding: const EdgeInsets.all(12),
              children: [
                for (final section in sectionsOrder)
                  if (grouped[section]!.isNotEmpty) ...[
                    Padding(
                      padding: const EdgeInsets.fromLTRB(4, 10, 4, 8),
                      child: Text(
                        section,
                        style: const TextStyle(
                          color: Color(0xFF38BDF8),
                          fontSize: 13,
                          fontWeight: FontWeight.bold,
                          letterSpacing: 0.4,
                        ),
                      ),
                    ),
                    ...grouped[section]!.map(
                      (log) => Card(
                        color: const Color(0xFF161B22),
                        margin: const EdgeInsets.only(bottom: 8),
                        child: ListTile(
                          leading: Icon(
                            log['type'] == 'EXEMPTION'
                                ? Icons.shield
                                : log['type'] == 'BLOCK'
                                    ? Icons.block
                                    : Icons.history_edu,
                            color: log['type'] == 'EXEMPTION'
                                ? Colors.amber
                                : log['type'] == 'BLOCK'
                                    ? Colors.red
                                    : Colors.grey,
                          ),
                          title: Text(log['title']!,
                              style: const TextStyle(color: Colors.white)),
                          subtitle: Text(log['subtitle']!,
                              style: const TextStyle(
                                  color: Colors.grey, fontSize: 12)),
                          trailing: Text(log['time']!,
                              style: const TextStyle(
                                  fontSize: 11, color: Colors.amber)),
                          onTap: () => _showLogDetail(context, log),
                        ),
                      ),
                    ),
                  ],
              ],
            ),
    );
  }
}

class ProfileScreen extends StatefulWidget {
  final VoidCallback onLogout;
  final bool isOnDuty;
  final ValueChanged<bool> onToggleOnDuty;

  const ProfileScreen({
    super.key,
    required this.onLogout,
    required this.isOnDuty,
    required this.onToggleOnDuty,
  });

  @override
  State<ProfileScreen> createState() => _ProfileScreenState();
}

class _ProfileScreenState extends State<ProfileScreen> {
  final ApiClient _apiClient = ApiClient();
  bool _isLoadingProfiles = true;
  String _activeUserEmail = '';
  String _activeUserName = '';
  List _availableProfiles = [];

  @override
  void initState() {
    super.initState();
    _fetchUsersAndProfiles();
  }

  Future<void> _fetchUsersAndProfiles() async {
    final prefs = await SharedPreferences.getInstance();
    final token = await ApiClient.readStoredToken();

    String activeEmail = prefs.getString('user_email') ?? '';
    String primaryEmail = prefs.getString('primary_user_email') ?? activeEmail;
    String primaryName = prefs.getString('primary_user_name') ??
        (primaryEmail.isNotEmpty && primaryEmail.contains('@')
            ? primaryEmail.split('@').first
            : 'Usuario');

    if (prefs.getString('primary_user_email') == null &&
        activeEmail.isNotEmpty) {
      await prefs.setString('primary_user_email', activeEmail);
      await prefs.setString('primary_user_name', primaryName);
    }

    if (token != null && token.isNotEmpty) {
      _apiClient.setAuthToken(token);
    }

    final List fetchedList = [];

    if (primaryEmail.isNotEmpty) {
      fetchedList.add({
        'name': primaryName,
        'email': primaryEmail,
        'role': 'Propietario',
      });
    }

    try {
      dynamic resData;
      try {
        var res = await _apiClient.get('/workspaces');
        if (res.statusCode == 200 && res.data != null) {
          resData = res.data;
        }
      } catch (_) {}

      if (resData is Map) {
        final members = resData['members'];
        if (members is List) {
          for (var item in members) {
            if (item is Map) {
              final email =
                  (item['email'] ?? item['user_email'] ?? '').toString().trim();
              final rawName = (item['name'] ?? '').toString().trim();
              final name = rawName.isNotEmpty
                  ? rawName
                  : (email.isNotEmpty ? email.split('@').first : 'Miembro');
              final role =
                  (item['role_label'] ?? item['role'] ?? 'Miembro').toString();

              if (email.isNotEmpty) {
                final existingIdx = fetchedList.indexWhere((p) =>
                    p['email'].toString().toLowerCase() == email.toLowerCase());
                if (existingIdx != -1) {
                  fetchedList[existingIdx] = {
                    'name': name,
                    'email': email,
                    'role': role,
                  };
                } else {
                  fetchedList.add({
                    'name': name,
                    'email': email,
                    'role': role,
                  });
                }
              }
            }
          }
        }

        final invitations = resData['invitations'];
        if (invitations is List) {
          for (var inv in invitations) {
            if (inv is Map) {
              final email = (inv['email'] ?? '').toString().trim();
              final role =
                  (inv['role_label'] ?? inv['role'] ?? 'Miembro').toString();
              if (email.isNotEmpty &&
                  !fetchedList.any((p) =>
                      p['email'].toString().toLowerCase() ==
                      email.toLowerCase())) {
                fetchedList.add({
                  'name': email.split('@').first,
                  'email': email,
                  'role': '$role (Pendiente)',
                });
              }
            }
          }
        }
      }
    } catch (_) {}

    if (mounted) {
      setState(() {
        _availableProfiles = fetchedList;
        _activeUserEmail = activeEmail.isNotEmpty ? activeEmail : primaryEmail;
        _activeUserName = prefs.getString('user_name') ??
            (activeEmail.isNotEmpty
                ? activeEmail.split('@').first
                : primaryName);
        _isLoadingProfiles = false;
      });
    }
  }

  Future<void> _switchProfile(Map<String, dynamic> profile) async {
    final targetEmail = (profile['email'] ?? '').toString().trim();
    if (targetEmail.toLowerCase() == _activeUserEmail.toLowerCase()) return;
    if (!mounted) return;
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF161B22),
        title: const Text('Cambiar de cuenta',
            style: TextStyle(color: Colors.white)),
        content: Text(
          'Por seguridad, para operar como $targetEmail debes cerrar la sesión actual e iniciar sesión con sus credenciales.',
          style: const TextStyle(color: Colors.white70),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Cancelar')),
          ElevatedButton(
            onPressed: () {
              Navigator.pop(ctx);
              widget.onLogout();
            },
            child: const Text('Cerrar sesión y cambiar'),
          ),
        ],
      ),
    );
  }

  Future<void> _handleDeleteAccountRequest() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF161B22),
        title: const Text('Eliminar cuenta permanentemente',
            style: TextStyle(color: Colors.redAccent)),
        content: const Text(
          'Esta acción eliminará tu cuenta y revocará tus sesiones activas en el servidor. No se puede deshacer.',
          style: TextStyle(color: Colors.white70),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Cancelar')),
          ElevatedButton(
            style:
                ElevatedButton.styleFrom(backgroundColor: Colors.red.shade700),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Eliminar cuenta',
                style: TextStyle(color: Colors.white)),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    try {
      final token = await ApiClient.readStoredToken();
      if (token != null && token.isNotEmpty) {
        _apiClient.setAuthToken(token);
      }
      final res = await _apiClient.delete('/auth/me');
      if (res.statusCode == 200 || res.statusCode == 204) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
              content: Text('Cuenta eliminada correctamente.'),
              backgroundColor: Colors.green),
        );
        widget.onLogout();
      } else {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
              content: Text(
                  'El servidor rechazó la eliminación (${res.statusCode}).'),
              backgroundColor: Colors.redAccent),
        );
      }
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
            content: Text('No se pudo eliminar la cuenta en el servidor: $e'),
            backgroundColor: Colors.redAccent),
      );
    }
  }

  Future<void> _openWebUrl(String url) async {
    final uri = Uri.parse(url);
    try {
      bool launched = await launchUrl(
        uri,
        mode: LaunchMode.externalApplication,
      );
      if (!launched) {
        await launchUrl(uri, mode: LaunchMode.platformDefault);
      }
    } catch (_) {
      try {
        await launchUrl(uri, mode: LaunchMode.inAppWebView);
      } catch (_) {}
    }
  }

  @override
  Widget build(BuildContext context) {
    final currentProfileObj = _availableProfiles.firstWhere(
      (p) =>
          p['email'].toString().toLowerCase() == _activeUserEmail.toLowerCase(),
      orElse: () => {'role': 'Propietario'},
    );
    final bool isReadOnly = (currentProfileObj['role'] ?? '')
        .toString()
        .toLowerCase()
        .contains('lectura');

    return Scaffold(
      appBar: AppBar(
        title: const Text('Perfil & Configuración'),
        actions: [
          IconButton(
            icon: const Icon(Icons.refresh),
            tooltip: 'Sincronizar cuentas vinculadas',
            onPressed: () {
              setState(() => _isLoadingProfiles = true);
              _fetchUsersAndProfiles();
            },
          ),
        ],
      ),
      body: SafeArea(
        child: SingleChildScrollView(
          physics: const ClampingScrollPhysics(),
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Center(
                child: Column(
                  children: [
                    const CircleAvatar(
                      radius: 36,
                      backgroundColor: Color(0xFF0284C7),
                      child: Icon(Icons.person, size: 40, color: Colors.white),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      _activeUserName.isNotEmpty
                          ? _activeUserName
                          : 'Cargando...',
                      style: const TextStyle(
                          fontSize: 20,
                          fontWeight: FontWeight.bold,
                          color: Colors.white),
                    ),
                    Text(
                      _activeUserEmail,
                      style: const TextStyle(fontSize: 13, color: Colors.grey),
                    ),
                    if (isReadOnly)
                      Container(
                        margin: const EdgeInsets.only(top: 8),
                        padding: const EdgeInsets.symmetric(
                            horizontal: 10, vertical: 4),
                        decoration: BoxDecoration(
                          color: Colors.amber.shade900.withValues(alpha: 0.3),
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(color: Colors.amber.shade700),
                        ),
                        child: const Text(
                          'Modo Solo Lectura',
                          style: TextStyle(
                              color: Colors.amber,
                              fontSize: 11,
                              fontWeight: FontWeight.bold),
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 20),
              const Text(
                'Perfiles / Cuentas Vinculadas',
                style: TextStyle(
                  color: Color(0xFF38BDF8),
                  fontSize: 14,
                  fontWeight: FontWeight.bold,
                ),
              ),
              const SizedBox(height: 8),
              _isLoadingProfiles
                  ? const Center(
                      child: Padding(
                        padding: EdgeInsets.all(16.0),
                        child:
                            CircularProgressIndicator(color: Color(0xFF38BDF8)),
                      ),
                    )
                  : Card(
                      color: const Color(0xFF161B22),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 4.0),
                        child: Column(
                          children: _availableProfiles.map((profile) {
                            final isCurrent =
                                profile['email'].toString().toLowerCase() ==
                                    _activeUserEmail.toLowerCase();
                            return ListTile(
                              leading: CircleAvatar(
                                radius: 16,
                                backgroundColor: isCurrent
                                    ? const Color(0xFF0284C7)
                                    : const Color(0xFF21262D),
                                child: Icon(
                                  isCurrent
                                      ? Icons.check
                                      : Icons.person_outline,
                                  size: 16,
                                  color: Colors.white,
                                ),
                              ),
                              title: Text(
                                profile['name'].toString(),
                                style: TextStyle(
                                  color: isCurrent
                                      ? Colors.white
                                      : Colors.grey.shade300,
                                  fontWeight: isCurrent
                                      ? FontWeight.bold
                                      : FontWeight.normal,
                                ),
                              ),
                              subtitle: Text(
                                '${profile['email']} • ${profile['role']}',
                                style: const TextStyle(
                                    fontSize: 11, color: Colors.grey),
                              ),
                              trailing: isCurrent
                                  ? const Chip(
                                      label: Text('Activo',
                                          style: TextStyle(
                                              fontSize: 10,
                                              color: Colors.white)),
                                      backgroundColor: Color(0xFF0284C7),
                                      padding: EdgeInsets.zero,
                                    )
                                  : OutlinedButton(
                                      style: OutlinedButton.styleFrom(
                                        padding: const EdgeInsets.symmetric(
                                            horizontal: 8),
                                        side: const BorderSide(
                                            color: Color(0xFF38BDF8)),
                                      ),
                                      onPressed: () => _switchProfile(profile),
                                      child: const Text(
                                        'Cambiar',
                                        style: TextStyle(
                                            fontSize: 11,
                                            color: Color(0xFF38BDF8)),
                                      ),
                                    ),
                            );
                          }).toList(),
                        ),
                      ),
                    ),
              const SizedBox(height: 16),
              Card(
                color: const Color(0xFF161B22),
                child: SwitchListTile(
                  title: const Text('Estado de Guardia (On-Call)',
                      style: TextStyle(color: Colors.white)),
                  subtitle: Text(isReadOnly
                      ? 'Deshabilitado (Cuenta en solo lectura)'
                      : (widget.isOnDuty
                          ? 'Activo (Aprobaciones permitidas)'
                          : 'Inactivo')),
                  value: isReadOnly ? false : widget.isOnDuty,
                  onChanged: isReadOnly ? null : widget.onToggleOnDuty,
                ),
              ),
              const SizedBox(height: 8),
              const BiometricSecuritySettingsCard(),
              const SizedBox(height: 8),
              Card(
                color: const Color(0xFF161B22),
                child: ListTile(
                  leading: const Icon(Icons.description_outlined,
                      color: Color(0xFF38BDF8)),
                  title: const Text('Términos y Condiciones',
                      style: TextStyle(color: Colors.white)),
                  onTap: () => _openWebUrl('https://sspillowy.com/terminos'),
                ),
              ),
              if (!isReadOnly) ...[
                const SizedBox(height: 8),
                Card(
                  color: const Color(0xFF161B22),
                  child: ListTile(
                    leading:
                        const Icon(Icons.delete_forever, color: Colors.red),
                    title: const Text('Solicitud de eliminación de cuenta',
                        style: TextStyle(color: Colors.red)),
                    onTap: _handleDeleteAccountRequest,
                  ),
                ),
              ],
              const SizedBox(height: 16),
              SizedBox(
                width: double.infinity,
                child: ElevatedButton.icon(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: Colors.red.shade800,
                    padding: const EdgeInsets.symmetric(vertical: 12),
                  ),
                  icon: const Icon(Icons.logout, color: Colors.white),
                  label: const Text('Cerrar Sesión',
                      style: TextStyle(
                          color: Colors.white, fontWeight: FontWeight.bold)),
                  onPressed: widget.onLogout,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _GitHubLogoPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()..color = Colors.white;
    final path = Path()
      ..moveTo(size.width * 0.5, size.height * 0.04)
      ..cubicTo(size.width * 0.22, size.height * 0.04, 0, size.height * 0.26, 0,
          size.height * 0.54)
      ..cubicTo(0, size.height * 0.76, size.width * 0.14, size.height * 0.95,
          size.width * 0.34, size.height * 1.01)
      ..cubicTo(size.width * 0.37, size.height * 1.02, size.width * 0.38,
          size.height * 1.0, size.width * 0.38, size.height * 0.98)
      ..lineTo(size.width * 0.38, size.height * 0.87)
      ..cubicTo(size.width * 0.24, size.height * 0.90, size.width * 0.21,
          size.height * 0.81, size.width * 0.21, size.height * 0.81)
      ..cubicTo(size.width * 0.19, size.height * 0.75, size.width * 0.15,
          size.height * 0.73, size.width * 0.15, size.height * 0.73)
      ..cubicTo(size.width * 0.11, size.height * 0.70, size.width * 0.16,
          size.height * 0.70, size.width * 0.16, size.height * 0.70)
      ..cubicTo(size.width * 0.21, size.height * 0.71, size.width * 0.24,
          size.height * 0.76, size.width * 0.24, size.height * 0.76)
      ..cubicTo(size.width * 0.28, size.height * 0.83, size.width * 0.35,
          size.height * 0.81, size.width * 0.38, size.height * 0.80)
      ..cubicTo(size.width * 0.39, size.height * 0.77, size.width * 0.40,
          size.height * 0.74, size.width * 0.41, size.height * 0.73)
      ..cubicTo(size.width * 0.30, size.height * 0.72, size.width * 0.18,
          size.height * 0.67, size.width * 0.18, size.height * 0.48)
      ..cubicTo(size.width * 0.18, size.height * 0.43, size.width * 0.20,
          size.height * 0.38, size.width * 0.24, size.height * 0.35)
      ..cubicTo(size.width * 0.23, size.height * 0.33, size.width * 0.21,
          size.height * 0.28, size.width * 0.24, size.height * 0.21)
      ..cubicTo(size.width * 0.24, size.height * 0.21, size.width * 0.29,
          size.height * 0.20, size.width * 0.38, size.height * 0.26)
      ..cubicTo(size.width * 0.42, size.height * 0.25, size.width * 0.46,
          size.height * 0.24, size.width * 0.50, size.height * 0.24)
      ..cubicTo(size.width * 0.54, size.height * 0.24, size.width * 0.58,
          size.height * 0.25, size.width * 0.62, size.height * 0.26)
      ..cubicTo(size.width * 0.71, size.height * 0.20, size.width * 0.76,
          size.height * 0.21, size.width * 0.76, size.height * 0.21)
      ..cubicTo(size.width * 0.79, size.height * 0.28, size.width * 0.77,
          size.height * 0.33, size.width * 0.76, size.height * 0.35)
      ..cubicTo(size.width * 0.80, size.height * 0.38, size.width * 0.82,
          size.height * 0.43, size.width * 0.82, size.height * 0.48)
      ..cubicTo(size.width * 0.82, size.height * 0.67, size.width * 0.70,
          size.height * 0.72, size.width * 0.59, size.height * 0.73)
      ..cubicTo(size.width * 0.61, size.height * 0.75, size.width * 0.62,
          size.height * 0.78, size.width * 0.62, size.height * 0.83)
      ..lineTo(size.width * 0.62, size.height * 0.98)
      ..cubicTo(size.width * 0.62, size.height * 1.0, size.width * 0.63,
          size.height * 1.02, size.width * 0.66, size.height * 1.01)
      ..cubicTo(size.width * 0.86, size.height * 0.95, size.width,
          size.height * 0.76, size.width, size.height * 0.54)
      ..cubicTo(size.width, size.height * 0.26, size.width * 0.78,
          size.height * 0.04, size.width * 0.5, size.height * 0.04)
      ..close();
    canvas.drawPath(path, paint);
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

class _GitLabLogoPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    final darkOrange = Paint()..color = const Color(0xFFE24329);
    final midOrange = Paint()..color = const Color(0xFFFC6D26);
    final lightOrange = Paint()..color = const Color(0xFFFCA326);

    final center = Path()
      ..moveTo(w * 0.5, h * 0.95)
      ..lineTo(w * 0.68, h * 0.40)
      ..lineTo(w * 0.32, h * 0.40)
      ..close();
    canvas.drawPath(center, darkOrange);

    final leftWing = Path()
      ..moveTo(w * 0.5, h * 0.95)
      ..lineTo(w * 0.32, h * 0.40)
      ..lineTo(w * 0.06, h * 0.40)
      ..close();
    canvas.drawPath(leftWing, midOrange);

    final rightWing = Path()
      ..moveTo(w * 0.5, h * 0.95)
      ..lineTo(w * 0.68, h * 0.40)
      ..lineTo(w * 0.94, h * 0.40)
      ..close();
    canvas.drawPath(rightWing, midOrange);

    final leftEar = Path()
      ..moveTo(w * 0.06, h * 0.40)
      ..lineTo(w * 0.19, h * 0.05)
      ..lineTo(w * 0.32, h * 0.40)
      ..close();
    canvas.drawPath(leftEar, darkOrange);

    final rightEar = Path()
      ..moveTo(w * 0.94, h * 0.40)
      ..lineTo(w * 0.81, h * 0.05)
      ..lineTo(w * 0.68, h * 0.40)
      ..close();
    canvas.drawPath(rightEar, darkOrange);

    final leftCheek = Path()
      ..moveTo(w * 0.5, h * 0.95)
      ..lineTo(w * 0.06, h * 0.40)
      ..lineTo(w * 0.02, h * 0.58)
      ..close();
    canvas.drawPath(leftCheek, lightOrange);

    final rightCheek = Path()
      ..moveTo(w * 0.5, h * 0.95)
      ..lineTo(w * 0.94, h * 0.40)
      ..lineTo(w * 0.98, h * 0.58)
      ..close();
    canvas.drawPath(rightCheek, lightOrange);
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

class _GoogleLogoPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final rect = Rect.fromLTWH(size.width * 0.08, size.height * 0.08,
        size.width * 0.84, size.height * 0.84);
    final strokeWidth = size.width * 0.19;

    final red = Paint()
      ..color = const Color(0xFFEA4335)
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth;
    final yellow = Paint()
      ..color = const Color(0xFFFBBC05)
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth;
    final green = Paint()
      ..color = const Color(0xFF34A853)
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth;
    final blue = Paint()
      ..color = const Color(0xFF4285F4)
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth;

    canvas.drawArc(rect, -2.5, 1.8, false, red);
    canvas.drawArc(rect, 2.5, 1.28, false, yellow);
    canvas.drawArc(rect, 0.75, 1.75, false, green);
    canvas.drawArc(rect, -0.05, 0.85, false, blue);

    final barPaint = Paint()..color = const Color(0xFF4285F4);
    canvas.drawRect(
      Rect.fromLTWH(size.width * 0.50, size.height * 0.41, size.width * 0.42,
          strokeWidth * 0.95),
      barPaint,
    );
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

class _MicrosoftLogoPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final gap = size.width * 0.08;
    final cell = (size.width - gap) / 2;

    canvas.drawRect(Rect.fromLTWH(0, 0, cell, cell),
        Paint()..color = const Color(0xFFF25022));
    canvas.drawRect(Rect.fromLTWH(cell + gap, 0, cell, cell),
        Paint()..color = const Color(0xFF7FBA00));
    canvas.drawRect(Rect.fromLTWH(0, cell + gap, cell, cell),
        Paint()..color = const Color(0xFF00A4EF));
    canvas.drawRect(Rect.fromLTWH(cell + gap, cell + gap, cell, cell),
        Paint()..color = const Color(0xFFFFB900));
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}