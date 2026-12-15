// filepath: /Users/hrishikeshprateek/AndroidStudioProjects/reckon_seller_2_0/lib/main.dart
import 'login_screen.dart';
import 'home_screen.dart';
import 'app_navigator.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:provider/provider.dart';
import 'package:flutter/services.dart';
import 'dart:io';
import 'auth_service.dart';
import 'dashboard_service.dart';
import 'services/account_selection_service.dart';
import 'services/salesman_flags_service.dart';
import 'constants/api_constants.dart';
import 'constants/branding.dart';
import 'package:package_info_plus/package_info_plus.dart';

// Platform channel for screenshot prevention (mobile only).
// NOTE: this channel name is the native namespace and is shared across all
// flavors — it must stay 'com.reckon.reckonbiz' to match MainActivity.
const platform = MethodChannel('com.reckon.reckonbiz/screenshot');

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // Resolve the real running package name (per flavor) and use it for all API
  // calls, instead of a hardcoded one.
  try {
    final info = await PackageInfo.fromPlatform();
    // On web there is no bundle identifier, so package_info_plus reports the
    // Dart package name ('reckon_seller_2_0'), which the backend rejects as an
    // unknown tenant. Only accept a value that actually looks like a bundle id;
    // otherwise keep the compiled-in default, overridable per web deployment
    // with --dart-define=APP_PACKAGE_NAME=com.reckon.<flavor>.
    const webOverride = String.fromEnvironment('APP_PACKAGE_NAME');
    final resolved = kIsWeb
        ? (webOverride.isNotEmpty ? webOverride : ApiConstants.packageName)
        : info.packageName;
    if (resolved.isNotEmpty && resolved.contains('.')) {
      ApiConstants.packageName = resolved;
      ApiConstants.tenantId = resolved;
      debugPrint('[main] API package_name set to $resolved');
    } else {
      debugPrint('[main] Ignoring package name "$resolved"; '
          'using default ${ApiConstants.packageName}');
    }
  } catch (e) {
    debugPrint('[main] Could not resolve package name, using default: $e');
  }
  runApp(const MyApp());
}

class MyApp extends StatefulWidget {
  const MyApp({super.key});

  @override
  State<MyApp> createState() => _MyAppState();
}

class _MyAppState extends State<MyApp> {
  @override
  Widget build(BuildContext context) {
    return MultiProvider(
      providers: [
        ChangeNotifierProvider(create: (_) => AuthService()),
        ChangeNotifierProvider(create: (_) => AccountSelectionService()),
        ChangeNotifierProvider(create: (_) => SalesmanFlagsService()),
        ProxyProvider<AuthService, DashboardService>(
          update: (_, authService, __) => DashboardService(authService),
        ),
      ],
      child: Consumer<SalesmanFlagsService>(
        builder: (context, flagsService, _) {
          final enableScreenshot = flagsService.flags?.enableScreenshot ?? true;

          debugPrint('[MyApp] enable_screenshot flag: $enableScreenshot');

          // Apply screenshot protection immediately (skip on web)
          if (!enableScreenshot) {
            debugPrint('[MyApp] Disabling screenshots...');
            _disableScreenshot();
          } else {
            debugPrint('[MyApp] Enabling screenshots...');
            _enableScreenshot();
          }

          return MaterialApp(
            debugShowCheckedModeBanner: false,
            navigatorKey: appNavigatorKey,
            title: Branding.appName,
            // en_IN drives the date pickers' manual-entry format to dd/mm/yyyy
            // (the en_US default is mm/dd/yyyy).
            locale: const Locale('en', 'IN'),
            supportedLocales: const [Locale('en', 'IN')],
            localizationsDelegates: const [
              GlobalMaterialLocalizations.delegate,
              GlobalWidgetsLocalizations.delegate,
              GlobalCupertinoLocalizations.delegate,
            ],
            theme: ThemeData(
              useMaterial3: true,
              // Modern Blue-Orange theme with Material Design 3
              colorScheme: ColorScheme.fromSeed(
                seedColor: Branding.primary, // Modern vibrant blue
                brightness: Brightness.light,
                secondary: Branding.secondary, // Vibrant orange
                surface: const Color(0xFFFAFBFC),
                surfaceContainerHighest: const Color(0xFFF0F2F5),
              ),
              // Enhanced AppBar styling
              appBarTheme: AppBarTheme(
                backgroundColor: Branding.primary,
                foregroundColor: Colors.white,
                elevation: 2,
                scrolledUnderElevation: 4,
                shadowColor: Branding.primary.withValues(alpha: 0.3),
                centerTitle: true,
                titleTextStyle: const TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.w800,
                  color: Colors.white,
                  letterSpacing: 0.5,
                ),
                iconTheme: const IconThemeData(
                  color: Colors.white,
                  size: 24,
                ),
                actionsIconTheme: const IconThemeData(
                  color: Colors.white,
                  size: 24,
                ),
              ),
              // Enhanced input decoration theme globally for consistency
              inputDecorationTheme: InputDecorationTheme(
                filled: true,
                fillColor: Colors.grey.withAlpha(13),
                contentPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 20),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(16),
                  borderSide: BorderSide.none,
                ),
                enabledBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(16),
                  borderSide: const BorderSide(color: Colors.transparent),
                ),
                focusedBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(16),
                  borderSide: BorderSide(color: Branding.primary, width: 2),
                ),
                errorBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(16),
                  borderSide: const BorderSide(color: Colors.redAccent, width: 1.5),
                ),
                focusedErrorBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(16),
                  borderSide: const BorderSide(color: Colors.redAccent, width: 2),
                ),
                labelStyle: const TextStyle(
                  fontWeight: FontWeight.w600,
                  fontSize: 14,
                  color: Color(0xFF666666),
                ),
                hintStyle: TextStyle(
                  fontWeight: FontWeight.w500,
                  fontSize: 14,
                  color: Colors.grey.shade500,
                ),
              ),
              // Enhanced button styling
              elevatedButtonTheme: ElevatedButtonThemeData(
                style: ElevatedButton.styleFrom(
                  backgroundColor: Branding.primary,
                  foregroundColor: Colors.white,
                  elevation: 4,
                  shadowColor: Branding.primary.withValues(alpha: 0.4),
                  padding: const EdgeInsets.symmetric(horizontal: 32, vertical: 14),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                  textStyle: const TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w700,
                    letterSpacing: 0.5,
                  ),
                ),
              ),
              // Enhanced text button styling
              textButtonTheme: TextButtonThemeData(
                style: TextButton.styleFrom(
                  foregroundColor: Branding.primary,
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(8),
                  ),
                  textStyle: const TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w700,
                    letterSpacing: 0.5,
                  ),
                ),
              ),
              // Enhanced outlined button styling
              outlinedButtonTheme: OutlinedButtonThemeData(
                style: OutlinedButton.styleFrom(
                  foregroundColor: Branding.primary,
                  side: BorderSide(color: Branding.primary, width: 1.5),
                  padding: const EdgeInsets.symmetric(horizontal: 32, vertical: 14),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                  textStyle: const TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w700,
                    letterSpacing: 0.5,
                  ),
                ),
              ),
              // Enhanced typography
              textTheme: TextTheme(
                displayLarge: TextStyle(
                  fontSize: 32,
                  fontWeight: FontWeight.w800,
                  color: Color(0xFF212121),
                  letterSpacing: -0.5,
                ),
                displayMedium: TextStyle(
                  fontSize: 28,
                  fontWeight: FontWeight.w800,
                  color: Color(0xFF212121),
                  letterSpacing: -0.25,
                ),
                displaySmall: TextStyle(
                  fontSize: 24,
                  fontWeight: FontWeight.w700,
                  color: Color(0xFF212121),
                ),
                headlineLarge: TextStyle(
                  fontSize: 22,
                  fontWeight: FontWeight.w800,
                  color: Color(0xFF212121),
                  letterSpacing: 0.25,
                ),
                headlineMedium: TextStyle(
                  fontSize: 20,
                  fontWeight: FontWeight.w700,
                  color: Color(0xFF212121),
                ),
                headlineSmall: TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.w700,
                  color: Color(0xFF212121),
                ),
                titleLarge: TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w700,
                  color: Color(0xFF212121),
                  letterSpacing: 0.15,
                ),
                titleMedium: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w700,
                  color: Color(0xFF212121),
                  letterSpacing: 0.1,
                ),
                titleSmall: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                  color: Color(0xFF212121),
                  letterSpacing: 0.1,
                ),
                bodyLarge: TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w500,
                  color: Color(0xFF424242),
                  height: 1.5,
                  letterSpacing: 0.15,
                ),
                bodyMedium: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w500,
                  color: Color(0xFF616161),
                  height: 1.43,
                  letterSpacing: 0.25,
                ),
                bodySmall: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w500,
                  color: Color(0xFF757575),
                  height: 1.33,
                  letterSpacing: 0.4,
                ),
                labelLarge: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w700,
                  color: Branding.primary,
                  letterSpacing: 0.1,
                ),
                labelMedium: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                  color: Branding.primary,
                  letterSpacing: 0.5,
                ),
                labelSmall: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w700,
                  color: Branding.primary,
                  letterSpacing: 0.5,
                ),
              ),
              // Enhanced card styling
              cardTheme: CardThemeData(
                color: Colors.white,
                elevation: 2,
                shadowColor: const Color(0xFF000000).withValues(alpha: 0.08),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(16),
                ),
                margin: EdgeInsets.zero,
              ),
              // Enhanced dialog styling
              dialogTheme: DialogThemeData(
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(20),
                ),
                elevation: 8,
                shadowColor: const Color(0xFF000000).withValues(alpha: 0.15),
                backgroundColor: Colors.white,
              ),
              // Enhanced floating action button styling
              floatingActionButtonTheme: FloatingActionButtonThemeData(
                backgroundColor: Branding.primary,
                foregroundColor: Colors.white,
                elevation: 6,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(16),
                ),
              ),
              // Enhanced snackbar styling
              snackBarTheme: SnackBarThemeData(
                backgroundColor: const Color(0xFF212121),
                contentTextStyle: const TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w500,
                  color: Colors.white,
                ),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12),
                ),
                elevation: 4,
              ),
              // Enhanced checkbox styling
              checkboxTheme: CheckboxThemeData(
                fillColor: WidgetStateProperty.resolveWith((states) {
                  if (states.contains(WidgetState.selected)) {
                    return Branding.primary;
                  }
                  return Colors.grey.shade300;
                }),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(6),
                ),
                side: BorderSide(color: Colors.grey.shade400, width: 1.5),
              ),
              // Enhanced radio button styling
              radioTheme: RadioThemeData(
                fillColor: WidgetStateProperty.resolveWith((states) {
                  if (states.contains(WidgetState.selected)) {
                    return Branding.primary;
                  }
                  return Colors.grey.shade400;
                }),
              ),
            ),
        home: const AuthWrapper(),
      );
        },
      ),
    );
  }

  Future<void> _disableScreenshot() async {
    // Skip on web platform
    if (!_isNativePlatform()) {
      debugPrint('[MyApp] Skipping screenshot disable on web platform');
      return;
    }

    try {
      debugPrint('[MyApp] Invoking platform method: disableScreenshot');
      await platform.invokeMethod('disableScreenshot');
      debugPrint('[MyApp] ✅ Screenshot disabled successfully');
    } catch (e) {
      debugPrint('[MyApp] ❌ Error disabling screenshot: $e');
    }
  }

  Future<void> _enableScreenshot() async {
    // Skip on web platform
    if (!_isNativePlatform()) {
      debugPrint('[MyApp] Skipping screenshot enable on web platform');
      return;
    }

    try {
      debugPrint('[MyApp] Invoking platform method: enableScreenshot');
      await platform.invokeMethod('enableScreenshot');
      debugPrint('[MyApp] ✅ Screenshot enabled successfully');
    } catch (e) {
      debugPrint('[MyApp] ❌ Error enabling screenshot: $e');
    }
  }

  /// Check if running on native platform (not web)
  bool _isNativePlatform() {
    try {
      return !(identical(0, 0.0)) && (Platform.isAndroid || Platform.isIOS || Platform.isWindows || Platform.isMacOS || Platform.isLinux);
    } catch (e) {
      // If any error, assume web
      return false;
    }
  }
}

// AuthWrapper to handle auto-login
class AuthWrapper extends StatefulWidget {
  const AuthWrapper({super.key});

  @override
  State<AuthWrapper> createState() => _AuthWrapperState();
}

class _AuthWrapperState extends State<AuthWrapper> with WidgetsBindingObserver {
  bool _isChecking = true;
  bool _isPromptingMpin = false; // debounce to avoid multiple prompts
  DateTime? _appPausedAt; // Track when app was paused
  static const int _mpinPromptDelaySeconds = 30; // Minimum 30 seconds before showing MPIN

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _checkAuth();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    super.didChangeAppLifecycleState(state);

    if (state == AppLifecycleState.paused) {
      // App is being minimized/paused
      _appPausedAt = DateTime.now();
      debugPrint('[AppLifecycle] App paused at: $_appPausedAt');
    } else if (state == AppLifecycleState.resumed) {
      // App is being resumed
      debugPrint('[AppLifecycle] App resumed at: ${DateTime.now()}');
      _handleAppResume();
    }
  }

  Future<void> _handleAppResume() async {
    try {
      if (!mounted) return;
      if (_isChecking) return;
      if (_isPromptingMpin) return;

      final authService = Provider.of<AuthService>(context, listen: false);
      if (!authService.isAuthenticated) return;

      // MPIN lock switched off in Settings → never prompt.
      if (!await authService.isMpinEnabled()) {
        debugPrint('[AppLifecycle] MPIN disabled in settings, skipping MPIN prompt');
        _appPausedAt = null;
        return;
      }

      // Check if app was paused for at least 30 seconds
      if (_appPausedAt != null) {
        final pausedDuration = DateTime.now().difference(_appPausedAt!);
        debugPrint('[AppLifecycle] App was paused for: ${pausedDuration.inSeconds} seconds');

        if (pausedDuration.inSeconds < _mpinPromptDelaySeconds) {
          debugPrint('[AppLifecycle] App paused for less than $_mpinPromptDelaySeconds seconds, skipping MPIN prompt');
          _appPausedAt = null; // Reset the pause time
          return;
        }
      } else {
        debugPrint('[AppLifecycle] No pause timestamp recorded, skipping MPIN prompt');
        return;
      }

      _isPromptingMpin = true;
      // Try to get mobile from currentUser or stored token payload
      String mobile = authService.currentUser?.mobileNumber ?? '';
      mobile = mobile.replaceAll(RegExp(r'[^0-9]'), '');
      if (mobile.length > 10) mobile = mobile.substring(mobile.length - 10);

      debugPrint('[AppLifecycle] Prompting MPIN after ${ _mpinPromptDelaySeconds}s+ pause');
      // Only validate MPIN on resume/start. Refresh should happen only when token is actually expired (handled by interceptors).
      final ok = await authService.promptForMpinAndRefresh(mobile: mobile, refreshOnSuccess: false);
      if (!ok) {
        // Logout and show login screen
        await authService.logout();
        if (!mounted) return;
        Navigator.of(context).pushAndRemoveUntil(MaterialPageRoute(builder: (_) => const LoginScreen()), (route) => false);
      }
    } catch (e) {
      debugPrint('Error during resume MPIN check: $e');
    } finally {
      _appPausedAt = null; // Reset the pause time
      _isPromptingMpin = false;
    }
  }

  Future<void> _checkAuth() async {
    // Keep the splash visible for at least this long even if auth resolves faster.
    final minSplash = Future<void>.delayed(const Duration(milliseconds: 2500));
    try {
      final authService = Provider.of<AuthService>(context, listen: false);
      await authService.tryAutoLogin();

      // If we have stored credentials, require MPIN validation on app start.
      if (authService.isAuthenticated) {
        // Try to get mobile from currentUser or stored token payload
        String mobile = authService.currentUser?.mobileNumber ?? '';
        // Normalize mobile: keep digits only and last 10
        mobile = mobile.replaceAll(RegExp(r'[^0-9]'), '');
        if (mobile.length > 10) mobile = mobile.substring(mobile.length - 10);

        // On app start, only validate MPIN; do not attempt refresh here.
        // Skipped when the MPIN lock is switched off in Settings.
        final mpinEnabled = await authService.isMpinEnabled();
        final ok = !mpinEnabled || await authService.promptForMpinAndRefresh(mobile: mobile, refreshOnSuccess: false);
        if (!ok) {
          await authService.logout();
        } else {
          // MPIN validated successfully, load cached salesman flags
          final flagsService = Provider.of<SalesmanFlagsService>(context, listen: false);
          await flagsService.loadCachedFlags();
          debugPrint('[AuthWrapper] Cached salesman flags loaded');
        }
      }
    } catch (e) {
      debugPrint('Auto-login error: $e');
    } finally {
      await minSplash;
      if (mounted) {
        setState(() => _isChecking = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_isChecking) {
      final colorScheme = Theme.of(context).colorScheme;
      final textTheme = Theme.of(context).textTheme;
      return Scaffold(
        backgroundColor: colorScheme.surface,
        body: Stack(
          children: [
            Center(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Image.asset(
                    Branding.logo,
                    width: 128,
                    height: 128,
                    fit: BoxFit.contain,
                  ),
                  const SizedBox(height: 24),
                  Text(
                    Branding.appName,
                    style: textTheme.headlineMedium?.copyWith(
                      fontWeight: FontWeight.bold,
                      color: colorScheme.onSurface,
                    ),
                  ),
                  const SizedBox(height: 32),
                  CircularProgressIndicator(
                    color: colorScheme.primary,
                  ),
                ],
              ),
            ),
            Positioned(
              left: 0,
              right: 0,
              bottom: 16,
              child: Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      'Powered by',
                      style: textTheme.labelSmall?.copyWith(
                        fontSize: 10,
                        color: colorScheme.onSurfaceVariant.withValues(alpha: 0.7),
                      ),
                    ),
                    const SizedBox(height: 2),
                    Image.asset(
                      'assets/images/reckon_powered.jpg',
                      height: 56,
                      fit: BoxFit.contain,
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      );
    }

    return Consumer<AuthService>(
      builder: (context, authService, child) {
        if (authService.isAuthenticated) {
          return const HomeScreen();
        } else {
          return const LoginScreen();
        }
      },
    );
  }
}

// Add a route for OrderBookPage (if using named routes, otherwise just use Navigator.push)
// Example usage: Navigator.push(context, MaterialPageRoute(builder: (_) => const OrderBookPage()));
