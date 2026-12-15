// filepath: /Users/hrishikeshprateek/AndroidStudioProjects/reckon_seller_2_0/lib/auth_service.dart
import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:dio/dio.dart';
import 'package:device_info_plus/device_info_plus.dart';
import 'package:android_id/android_id.dart';
import 'models/user_model.dart';
import 'app_navigator.dart';
import 'pages/mpin_entry_page.dart';
import 'constants/api_constants.dart';

class AuthService with ChangeNotifier {
  // API configuration is now centralized in ApiConstants
  static String get baseUrl => ApiConstants.baseUrl;
  static String get tenantId => ApiConstants.tenantId;
  // Real running package name (set at startup from package_info_plus), so each
  // flavor reports its own applicationId to the API.
  static String get packageName => ApiConstants.packageName;

  final FlutterSecureStorage _storage = const FlutterSecureStorage();
  final Dio _dio = Dio();

  /// Get the appropriate API base URL based on platform
  /// On web: Uses direct backend URL (HTTPS recommended for production)
  /// On mobile: Uses direct backend URL
  String get apiBaseUrl {
    debugPrint('[AuthService] Using DIRECT backend URL: $baseUrl');
    return baseUrl;
  }


  // package name used in API header
  String get packageNameHeader => packageName;


  Completer<void>? _autoLoginCompleter;
  bool _isMpinDialogShowing = false; // Guard to prevent multiple MPIN dialogs
  DateTime? _lastMpinDialogTime; // Prevent rapid re-showing of MPIN dialog

  String? _accessToken;
  String? _jwtToken;
  String? _refreshToken;
  UserModel? _currentUser;

  String? get accessToken => _accessToken;
  String? get jwtToken => _jwtToken;
  // Expose refresh token safely for diagnostic use
  String? get refreshToken => _refreshToken;

  // Public getter to expose the current logged-in user (used across UI pages)
  // Added to fix references like `auth.currentUser` from UI code.
  UserModel? get currentUser => _currentUser;

  // Whether user is considered authenticated (used by UI to decide home/login)
  bool get isAuthenticated {
    if (_accessToken != null && _accessToken!.isNotEmpty) return true;
    if (_jwtToken != null && _jwtToken!.isNotEmpty) return true;
    if (_currentUser != null) return true;
    return false;
  }

  AuthService() {
    _dio.options.baseUrl = apiBaseUrl; // Uses direct HTTP for both web and mobile
    _dio.options.connectTimeout = const Duration(seconds: 30);
    _dio.options.receiveTimeout = const Duration(seconds: 30);

    // Warm the device-id cache early so it's ready by the time login fires.
    ensureDeviceInfo();

    // Add interceptor to handle 401 errors globally
    _dio.interceptors.add(
      InterceptorsWrapper(
        onError: (DioException error, ErrorInterceptorHandler handler) async {
          // Skip interceptor if this is a MPIN validation or refresh token request to avoid infinite loops
          final path = error.requestOptions.path;
          final skipInterceptor = path.contains('validateMpin') ||
                                  path.contains('refresh') ||
                                  error.requestOptions.extra['skipAuth'] == true;

          // If this request was already retried, do not prompt again
          if (error.requestOptions.extra['retry'] == true) {
            return handler.next(error);
          }

          debugPrint('[Interceptor] Error detected: status=${error.response?.statusCode}, path=$path, skipInterceptor=$skipInterceptor');

          if (error.response?.statusCode == 401 && !skipInterceptor) {
            debugPrint('[Interceptor] 🔴 401 UNAUTHORIZED detected for: $path');

            // Guard: Don't show MPIN dialog if one is already showing
            if (_isMpinDialogShowing) {
              debugPrint('[Interceptor] ⏸️ MPIN dialog already showing, skipping this 401');
              return handler.next(error);
            }

            // Guard: Don't show MPIN dialog if it was shown very recently (within 2 seconds)
            if (_lastMpinDialogTime != null && DateTime.now().difference(_lastMpinDialogTime!).inSeconds < 2) {
              debugPrint('[Interceptor] ⏸️ MPIN dialog shown recently (${DateTime.now().difference(_lastMpinDialogTime!).inSeconds}s ago), skipping this 401');
              return handler.next(error);
            }

            // Try to refresh token via MPIN
            debugPrint('[Interceptor] Calling _handleUnauthorized...');
            final success = await _handleUnauthorized();
            debugPrint('[Interceptor] _handleUnauthorized returned: $success');

            if (success && error.requestOptions.extra['retry'] != true) {
              // Mark this request as retried to avoid infinite loops
              error.requestOptions.extra['retry'] = true;

              // Update the authorization header with new token
              if (getAuthHeader() != null) {
                error.requestOptions.headers['Authorization'] = getAuthHeader();
              }

              try {
                debugPrint('[AuthService] ✅ Interceptor: Refreshed successfully! Retrying original request');
                debugPrint('[AuthService] Retry request path: ${error.requestOptions.path}');
                debugPrint('[AuthService] Retry request method: ${error.requestOptions.method}');

                // Use a new Dio instance WITHOUT interceptors for the retry to avoid re-triggering 401 handling
                final retryDio = Dio(BaseOptions(
                  baseUrl: baseUrl,
                  connectTimeout: const Duration(seconds: 30),
                  receiveTimeout: const Duration(seconds: 30),
                  responseType: ResponseType.plain,
                ));

                final response = await retryDio.fetch(error.requestOptions);
                debugPrint('[AuthService] ✅ Retry succeeded! Response status: ${response.statusCode}');
                return handler.resolve(response);
              } catch (e) {
                debugPrint('[AuthService] ❌ Retry failed: $e');
                return handler.next(error);
              }
            } else {
              debugPrint('[AuthService] ❌ Token refresh unsuccessful or already retried, not retrying again');
            }
          }
          return handler.next(error);
        },
      ),
    );
  }

  /// Handle 401 unauthorized by showing MPIN entry and refreshing token
  Future<bool> _handleUnauthorized() async {
    // MPIN lock switched off in Settings → renew silently, never show MPIN.
    if (_currentUser != null && !await isMpinEnabled()) return _refreshWithoutMpin();

    final navigator = appNavigatorKey.currentState;
    if (navigator == null || _currentUser == null) {
      debugPrint('[AuthService] Cannot handle 401: navigator or currentUser is null');
      return false;
    }

    // Prevent showing MPIN dialog multiple times in quick succession (within 1 second)
    final now = DateTime.now();
    if (_lastMpinDialogTime != null && now.difference(_lastMpinDialogTime!).inSeconds < 1) {
      debugPrint('[AuthService] MPIN dialog shown too recently, skipping to prevent spam');
      return false;
    }

    // Guard: Don't show MPIN dialog if one is already showing
    if (_isMpinDialogShowing) {
      debugPrint('[AuthService] MPIN dialog already showing, skipping');
      return false;
    }

    try {
      debugPrint('[AuthService] ====== STARTING UNAUTHORIZED HANDLER ======');
      debugPrint('[AuthService] Showing MPIN entry dialog for 401 unauthorized');
      debugPrint('[AuthService] Current tokens before MPIN:');
      debugPrint('[AuthService]   _accessToken: ${_accessToken?.substring(0, 20)}...');
      debugPrint('[AuthService]   _refreshToken: $_refreshToken');

      // Set guard flags
      _isMpinDialogShowing = true;
      _lastMpinDialogTime = DateTime.now();

      // Show MPIN entry page
      final result = await navigator.push<dynamic>(
        MaterialPageRoute(
          builder: (_) => MpinEntryPage(
            mobile: _currentUser!.mobileNumber,
            allowCancel: false,
          ),
        ),
      );

      // Clear dialog showing flag FIRST
      _isMpinDialogShowing = false;

      debugPrint('[AuthService] MPIN dialog closed, result: $result');

      // Check if MPIN was validated
      if (result is Map && result['success'] == true) {
        debugPrint('[AuthService] ✅ MPIN validated successfully, now refreshing access token');

        final validatedMpin = result['mpin']?.toString();
        final licNo = _currentUser?.licenseNumber;
        debugPrint('[AuthService] MPIN provided: ${validatedMpin != null && validatedMpin.isNotEmpty}');
        debugPrint('[AuthService] License available: ${licNo != null && licNo.isNotEmpty}');

        if (validatedMpin != null && validatedMpin.isNotEmpty && licNo != null) {
          debugPrint('[AuthService] Attempting loginWithMpinOnly to refresh tokens');
          debugPrint('[AuthService] loginWithMpinOnly payload: {mobileNo: ${_currentUser!.mobileNumber}, licNo: $licNo, mpin: ***}');
          // Prefer MPIN login to get a fresh access/refresh token pair
          final loginResult = await loginWithMpinOnly(
            mobile: _currentUser!.mobileNumber,
            licenseNumber: licNo,
            mpin: validatedMpin,
          );

          debugPrint('[AuthService] loginWithMpinOnly result: ${loginResult['success']}');
          if (loginResult['success'] == true) {
            debugPrint('[AuthService] ✅✅ MPIN login refreshed tokens successfully');
            debugPrint('[AuthService] ====== UNAUTHORIZED HANDLER COMPLETE ======');
            return true;
          }
          debugPrint('[AuthService] ⚠️ MPIN login failed, falling back to refresh token');
        }

        // Fallback to refresh token
        debugPrint('[AuthService] Calling refreshAccessToken fallback');
        final refreshResult = await refreshAccessToken();
        debugPrint('[AuthService] refreshAccessToken completed');
        debugPrint('[AuthService] refreshAccessToken success: ${refreshResult['success']}');
        debugPrint('[AuthService] refreshAccessToken message: ${refreshResult['message']}');
        debugPrint('[AuthService] refreshAccessToken data keys: ${(refreshResult['data'] is Map) ? (refreshResult['data'] as Map).keys.toList() : refreshResult['data']?.runtimeType}');

        debugPrint('[AuthService] Refresh result: ${refreshResult['success']}');
        debugPrint('[AuthService] Refresh message: ${refreshResult['message']}');

        if (refreshResult['success'] == true) {
          debugPrint('[AuthService] ✅✅ Token refreshed successfully! Returning true to retry request');
          debugPrint('[AuthService] New tokens after refresh:');
          debugPrint('[AuthService]   _accessToken: ${_accessToken?.substring(0, 20)}...');
          debugPrint('[AuthService]   _refreshToken: $_refreshToken');
          debugPrint('[AuthService] ====== UNAUTHORIZED HANDLER COMPLETE ======');
          return true;
        } else {
          debugPrint('[AuthService] ❌ Token refresh failed: ${refreshResult['message']}');
          debugPrint('[AuthService] ====== UNAUTHORIZED HANDLER FAILED (REFRESH) ======');
          return false;
        }
      } else {
        debugPrint('[AuthService] ❌ MPIN validation failed or cancelled');
        debugPrint('[AuthService] ====== UNAUTHORIZED HANDLER FAILED (MPIN) ======');
        return false;
      }
    } catch (e) {
      debugPrint('[AuthService] ❌ Error handling 401: $e');
      debugPrint('[AuthService] ====== UNAUTHORIZED HANDLER EXCEPTION ======');
      _isMpinDialogShowing = false; // Ensure flag is cleared on error
      return false;
    }
  }

  // Helper to ensure response data is a Map<String, dynamic>
  Map<String, dynamic> _normalizeResponse(dynamic raw) {
    if (raw is Map<String, dynamic>) return raw;
    if (raw is String) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map<String, dynamic>) return decoded;
        return {'Message': raw};
      } catch (_) {
        return {'Message': raw};
      }
    }
    if (raw == null) return {'Message': 'Empty response'};
    try {
      final decoded = jsonDecode(jsonEncode(raw));
      if (decoded is Map<String, dynamic>) return decoded;
      return {'Message': decoded.toString()};
    } catch (_) {
      return {'Message': 'Unknown response format'};
    }
  }

  // Real per-device identity, resolved once and cached. The fallbacks are
  // only used if the platform lookup fails (e.g. unsupported platform) so a
  // login attempt never sends an empty device id.
  String? _cachedDeviceId;
  String? _cachedDeviceName;
  Future<void>? _deviceInfoFuture;

  String get deviceId => (_cachedDeviceId?.isNotEmpty ?? false) ? _cachedDeviceId! : 'unknown-device';
  String get deviceName => (_cachedDeviceName?.isNotEmpty ?? false) ? _cachedDeviceName! : 'Unknown Device';

  /// Resolve the real device id/name once. Idempotent — repeated calls await
  /// the same in-flight future. Call (and await) before any auth request so
  /// the payload carries this device's actual id instead of a shared constant.
  Future<void> ensureDeviceInfo() => _deviceInfoFuture ??= _loadDeviceInfo();

  Future<void> _loadDeviceInfo() async {
    try {
      final plugin = DeviceInfoPlugin();
      if (Platform.isAndroid) {
        final a = await plugin.androidInfo;
        _cachedDeviceName = '${a.manufacturer} ${a.model}'.trim();
        // Settings.Secure.ANDROID_ID — stable, unique per device+app-signing
        // key, and matches the 15-hex format the backend already stores.
        _cachedDeviceId = await const AndroidId().getId();
      } else if (Platform.isIOS) {
        final i = await plugin.iosInfo;
        _cachedDeviceName = '${i.name} (${i.model})';
        _cachedDeviceId = i.identifierForVendor;
      }
      debugPrint('[AuthService] device resolved: id=$_cachedDeviceId name=$_cachedDeviceName');
    } catch (e) {
      debugPrint('[AuthService] device info load failed (using fallback): $e');
    }
  }

  /// Validate license / login using the new ValidateLicense API
  Future<Map<String, dynamic>> validateLicense({
    required String licenseNumber,
    required String mobile,
    required String password,
    String countryCode = '91',
    String? apkName,
    String appRole = 'SalesMan',
    int vCode = 31,
    String versionName = '1.7.23',
    String lRole = 'SalesMan',
    bool changeDevice = false,
  }) async {
    try {
      // Make sure the real device id is resolved before we build the payload.
      await ensureDeviceInfo();
      final payload = {
        'lApkName': apkName ?? ApiConstants.packageName,
        'LicNo': licenseNumber,
        'MobileNo': mobile,
        'Password': password,
        'CountryCode': countryCode,
        'app_role': appRole,
        'LoginDeviceId': deviceId,
        'device_name': deviceName,
        'v_code': vCode,
        'version_name': versionName,
        'lRole': lRole,
        // When the account is bound to another device the backend returns
        // AllReadyLogin:true. Re-sending with ChangeDevice:true tells it to
        // unbind the old device and register this one.
        if (changeDevice) 'ChangeDevice': true,
      };

      debugPrint('[AuthService] ValidateLicense REQUEST body: ${jsonEncode(payload)}');

      final response = await _dio.post(
        '/ValidateLicense',
        data: payload,
        options: Options(
          headers: {
            'Content-Type': 'application/json',
            'package_name': packageNameHeader,
          },
        ),
      );

      // Robust parsing: response.data may be Map, String, or other.
      dynamic raw = response.data;
      debugPrint('[AuthService] Raw response from API: $raw');
      debugPrint('[AuthService] Raw response type: ${raw.runtimeType}');

      Map<String, dynamic> data;
      if (raw is Map<String, dynamic>) {
        data = raw;
        debugPrint('[AuthService] Response is already a Map');
      } else if (raw is String) {
        try {
          final decoded = jsonDecode(raw);
          if (decoded is Map<String, dynamic>) {
            data = decoded;
            debugPrint('[AuthService] Response was String, decoded to Map');
          } else {
            data = {'Message': raw};
            debugPrint('[AuthService] Response was String, but not valid JSON');
          }
        } catch (_) {
          // not JSON, store raw string in Message
          data = {'Message': raw};
          debugPrint('[AuthService] Response was String, but JSON decode failed');
        }
      } else if (raw == null) {
        data = {'Message': 'Empty response'};
        debugPrint('[AuthService] Response was null');
      } else {
        // try to convert to Map via jsonEncode -> decode
        try {
          final decoded = jsonDecode(jsonEncode(raw));
          if (decoded is Map<String, dynamic>) {
            data = decoded;
            debugPrint('[AuthService] Response was other type, converted to Map');
          } else {
            data = {'Message': decoded.toString()};
            debugPrint('[AuthService] Response was other type, converted but not Map');
          }
        } catch (_) {
          data = {'Message': 'Unknown response format'};
          debugPrint('[AuthService] Response was other type, conversion failed');
        }
      }

      debugPrint('[AuthService] Final parsed data: $data');

      // Check if user needs to create password or MPIN FIRST - before checking Status
      debugPrint('[AuthService] ===== FLAG DETECTION START =====');
      debugPrint('[AuthService] Raw data: $data');
      debugPrint('[AuthService] data["CreatePasswd"] = ${data['CreatePasswd']}');
      debugPrint('[AuthService] data["CreatePasswd"] type = ${data['CreatePasswd']?.runtimeType}');
      debugPrint('[AuthService] data["CreateMPin"] = ${data['CreateMPin']}');
      debugPrint('[AuthService] data["CreateMPin"] type = ${data['CreateMPin']?.runtimeType}');
      debugPrint('[AuthService] data["Status"] = ${data['Status']}');
      debugPrint('[AuthService] data["Status"] type = ${data['Status']?.runtimeType}');

      // BULLETPROOF flag detection - handle all possible cases
      bool needsCreatePass = false;
      bool needsCreateMPin = false;

      // Check CreatePasswd
      final cpValue = data['CreatePasswd'];
      if (cpValue == true) {
        needsCreatePass = true;
        debugPrint('[AuthService] CreatePasswd detected: == true');
      } else if (cpValue is bool && cpValue) {
        needsCreatePass = true;
        debugPrint('[AuthService] CreatePasswd detected: bool && cpValue');
      } else if (cpValue?.toString().toLowerCase() == 'true') {
        needsCreatePass = true;
        debugPrint('[AuthService] CreatePasswd detected: string "true"');
      } else if (cpValue?.toString() == '1') {
        needsCreatePass = true;
        debugPrint('[AuthService] CreatePasswd detected: string "1"');
      }

      // Check CreateMPin
      final cmValue = data['CreateMPin'];
      if (cmValue == true) {
        needsCreateMPin = true;
        debugPrint('[AuthService] CreateMPin detected: == true');
      } else if (cmValue is bool && cmValue) {
        needsCreateMPin = true;
        debugPrint('[AuthService] CreateMPin detected: bool && cmValue');
      } else if (cmValue?.toString().toLowerCase() == 'true') {
        needsCreateMPin = true;
        debugPrint('[AuthService] CreateMPin detected: string "true"');
      } else if (cmValue?.toString() == '1') {
        needsCreateMPin = true;
        debugPrint('[AuthService] CreateMPin detected: string "1"');
      }

      debugPrint('[AuthService] FINAL: needsCreatePass = $needsCreatePass');
      debugPrint('[AuthService] FINAL: needsCreateMPin = $needsCreateMPin');
      debugPrint('[AuthService] ===== FLAG DETECTION END =====');

      // If user needs to create password or MPIN, return success even if Status is false
      // This allows UI to navigate to password/mpin creation screens
      debugPrint('[AuthService] CHECKPOINT 1: About to check if needsCreatePass || needsCreateMPin');
      debugPrint('[AuthService] CHECKPOINT 1: needsCreatePass=$needsCreatePass, needsCreateMPin=$needsCreateMPin');

      if (needsCreatePass || needsCreateMPin) {
        debugPrint('[AuthService] CHECKPOINT 2: ENTERED THE IF BLOCK - Will return success');
        debugPrint('[AuthService] User needs to create password/mpin. CreatePasswd=$needsCreatePass, CreateMPin=$needsCreateMPin');
        final returnValue = {
          'success': true,
          'message': data['Message'] ?? 'Please create password/MPIN',
          'data': data,
          'raw': raw,
        };
        debugPrint('[AuthService] CHECKPOINT 3: RETURNING SUCCESS with data containing CreatePasswd');
        debugPrint('[AuthService] Return value success: ${returnValue['success']}');
        return returnValue;
      }

      debugPrint('[AuthService] CHECKPOINT 4: DID NOT ENTER CreatePasswd block, continuing to Status check');

      // If backend explicitly returned Status: false (and no password/mpin needed), treat as failure
      if (data.containsKey('Status') && (data['Status'] == false || data['Status']?.toString().toLowerCase() == 'false')) {
        return {
          'success': false,
          'message': data['Message'] ?? data['message'] ?? 'Login failed (Status false)',
          'data': data,
          'raw': raw,
        };
      }

      // If API returns AccessToken, consider it successful login
      final accessTokenValue = data['AccessToken'];
      final hasAccessToken = (accessTokenValue != null && accessTokenValue.toString().trim().isNotEmpty);
      final statusValue = data['Status'];
      final statusTrue = (statusValue == true) || (statusValue != null && statusValue.toString().toLowerCase() == 'true');

      if (hasAccessToken || statusTrue) {
        // Only persist tokens if user doesn't need to create password/mpin
        if (!needsCreatePass && !needsCreateMPin) {
          _accessToken = data['AccessToken']?.toString();
          // Some APIs return only AccessToken - use it as jwt token for Authorization header
          _jwtToken = _accessToken;
          _refreshToken = data['RefreshToken']?.toString() ?? data['refresh_token']?.toString();

          // Map profile to our UserModel (Profile may be null)
          final profileRaw = data['Profile'];
          Map<String, dynamic>? profile;
          if (profileRaw is Map<String, dynamic>) {
            profile = profileRaw;
          } else if (profileRaw is String) {
            try {
              final p = jsonDecode(profileRaw);
              if (p is Map<String, dynamic>) profile = p;
            } catch (_) {}
          }
          if (profile != null) {
            // Pass the entire data response which contains Store array at root level
            _currentUser = UserModel.fromProfileJson(profile, licenseNumber: licenseNumber, storesData: data);
          }

          // Persist
          if (_accessToken != null) {
            await _storage.write(key: 'access_token', value: _accessToken);
            debugPrint('[AuthService] Access token saved to secure storage');
          }
          if (_jwtToken != null) {
            await _storage.write(key: 'jwt_token', value: _jwtToken);
            debugPrint('[AuthService] JWT token saved to secure storage');
          }
          if (_refreshToken != null) {
            await _storage.write(key: 'refresh_token', value: _refreshToken);
            debugPrint('[AuthService] Refresh token saved to secure storage: $_refreshToken');
          }
          if (_currentUser != null) {
            try {
              await _storage.write(key: 'user_data', value: jsonEncode(_currentUser!.toJson()));
              debugPrint('[AuthService] User data saved to secure storage');
            } catch (e) {
              debugPrint('[AuthService] Error saving user data: $e');
            }
          } else {
            debugPrint('[AuthService] Warning: _currentUser is null after profile parsing');
          }

          notifyListeners();
        }

        return {
          'success': true,
          'message': data['Message'] ?? 'Login successful',
          'data': data,
        };
      }

      return {
        'success': false,
        'message': data['Message'] ?? 'Login failed',
        'data': data,
      };
    } on DioException catch (e, st) {
      // Dump the raw API failure so we can see what actually came back before
      // the generic "Network error" fallback hides it.
      debugPrint('[AuthService.validateLicense] DioException');
      debugPrint('  type        : ${e.type}');
      debugPrint('  statusCode  : ${e.response?.statusCode}');
      debugPrint('  statusMsg   : ${e.response?.statusMessage}');
      debugPrint('  responseData: ${e.response?.data}');
      debugPrint('  errMessage  : ${e.message}');
      debugPrint('  request URL : ${e.requestOptions.uri}');
      debugPrint('  underlying  : ${e.error} (${e.error?.runtimeType})');
      debugPrint('  stackTrace  :\n${e.stackTrace ?? st}');
      return {
        'success': false,
        // try to get a useful message from error response
        'message': e.response?.data is Map ? (e.response?.data['Message'] ?? e.response?.data['message']) : (e.response?.data?.toString() ?? e.message ?? 'Network error'),
        'data': null,
      };
    } catch (e) {
      return {
        'success': false,
        'message': 'An unexpected error occurred: ${e.toString()}',
        'data': null,
      };
    }
  }

  /// Send OTP to mobile number
  Future<Map<String, dynamic>> sendOTP({
    required String mobile,
    required String licenseNumber,
    String countryCode = '91',
  }) async {
    try {
      await ensureDeviceInfo();
      final response = await _dio.post(
        '/login/otp',
        data: {
          'mobile': mobile,
          'license_number': licenseNumber,
          'country_code': countryCode,
        },
        options: Options(
          headers: {
            'X-Tenant-Id': tenantId,
            'Content-Type': 'application/json',
            'package_name': packageNameHeader,
            'device_id': deviceId,
            'device_name': deviceName,
          },
        ),
      );

      final data = _normalizeResponse(response.data);
      // If backend explicitly returned Status: false, treat as failure
      if (data.containsKey('Status') && (data['Status'] == false || data['Status']?.toString().toLowerCase() == 'false')) {
        return {
          'success': false,
          'message': data['Message'] ?? data['message'] ?? 'Operation failed (Status false)',
          'data': data,
          'raw': response.data,
        };
      }
      return {
        'success': data['success'] == true || data['success']?.toString() == '1',
        'message': data['message'] ?? data['Message'] ?? 'Unknown error',
        'data': data,
        'raw': response.data,
      };
    } on DioException catch (e) {
      return {
        'success': false,
        'message': e.response?.data is Map ? (e.response?.data['message'] ?? e.response?.data['Message']) : (e.response?.data?.toString() ?? e.message ?? 'Network error'),
        'data': null,
      };
    } catch (e) {
      return {
        'success': false,
        'message': 'An unexpected error occurred: ${e.toString()}',
        'data': null,
      };
    }
  }

  /// Verify OTP and login
  Future<Map<String, dynamic>> verifyOTP({
    required String mobile,
    required String licenseNumber,
    required String otp,
    String countryCode = '91',
  }) async {
    try {
      await ensureDeviceInfo();
      final response = await _dio.post(
        '/login/verify',
        data: {
          'mobile': mobile,
          'license_number': licenseNumber,
          'country_code': countryCode,
          'otp': otp,
        },
        options: Options(
          headers: {
            'Content-Type': 'application/json',
            'package_name': packageNameHeader,
            'device_id': deviceId,
            'device_name': deviceName,
          },
        ),
      );

      final data = _normalizeResponse(response.data);
      // If backend explicitly returned Status: false, treat as failure
      if (data.containsKey('Status') && (data['Status'] == false || data['Status']?.toString().toLowerCase() == 'false')) {
        return {
          'success': false,
          'message': data['Message'] ?? data['message'] ?? 'Operation failed (Status false)',
          'data': data,
          'raw': response.data,
        };
      }
      if (data['success'] == true || data['success']?.toString() == '1') {
        // Attempt to read nested 'data' field which may hold tokens
        final nested = data['data'];
        if (nested is Map<String, dynamic>) {
          try {
            final loginResponse = LoginResponse.fromJson({'success': true, 'message': data['message'] ?? '', 'rs': data['rs'] ?? 0, 'data': nested});
            if (loginResponse.data != null) {
              _accessToken = loginResponse.data!.token;
              _jwtToken = loginResponse.data!.jwtToken;
              _refreshToken = loginResponse.data!.refreshToken;
              _currentUser = loginResponse.data!.user;

              await _storage.write(key: 'access_token', value: _accessToken);
              await _storage.write(key: 'jwt_token', value: _jwtToken);
              await _storage.write(key: 'refresh_token', value: _refreshToken);
              await _storage.write(key: 'user_data', value: jsonEncode(_currentUser!.toJson()));

              notifyListeners();
            }
            return {'success': true, 'message': data['message'] ?? 'Login successful', 'data': nested, 'raw': response.data};
          } catch (_) {
            return {'success': true, 'message': data['message'] ?? 'Success', 'data': data, 'raw': response.data};
          }
        }
        return {'success': true, 'message': data['message'] ?? 'Success', 'data': data, 'raw': response.data};
      }

      return {'success': false, 'message': data['message'] ?? data['Message'] ?? 'Verification failed', 'data': data, 'raw': response.data};
    } on DioException catch (e) {
      return {
        'success': false,
        'message': e.response?.data['message'] ?? e.message ?? 'Network error',
        'data': null,
        'raw': e.response?.data,
      };
    } catch (e) {
      return {
        'success': false,
        'message': 'An unexpected error occurred: ${e.toString()}',
        'data': null,
        'raw': null,
      };
    }
  }

  /// Generate / send an OTP to a mobile number (used by forgot-password).
  /// Header-based endpoint, no JWT required — same contract as MarkDelivered.
  Future<Map<String, dynamic>> generateOTPForMobile({
    required String mobile,
    String countryCode = '91',
  }) async {
    try {
      debugPrint('[AuthService.generateOTPForMobile] sending OTP → '
          'MobileNo: $mobile, CountryCode: $countryCode, GenerateOtp: 1');
      final response = await _dio.post(
        '/GenerateOTPForMobile',
        options: Options(
          validateStatus: (status) => true,
          headers: {
            'package_name': packageNameHeader,
            'MobileNo': mobile,
            'CountryCode': countryCode,
            'lApkName': packageNameHeader,
            'GenerateOtp': '1',
          },
        ),
      );
      debugPrint('[AuthService.generateOTPForMobile] status: '
          '${response.statusCode}, raw response: ${response.data}');

      if (response.statusCode != 200) {
        final errorMsg = response.data is String
            ? response.data as String
            : (response.data?.toString() ?? 'Failed to send OTP');
        return {'success': false, 'message': errorMsg, 'data': null, 'raw': response.data};
      }

      final data = _normalizeResponse(response.data);
      // Proceed to the change-password step only when status is explicitly true.
      bool isTruthy(dynamic v) => v == true || v?.toString().toLowerCase() == 'true';
      final success = isTruthy(data['success']) || isTruthy(data['Status']) || isTruthy(data['status']);
      return {
        'success': success,
        'message': data['Message'] ??
            data['message'] ??
            (success ? 'OTP sent successfully' : 'Failed to send OTP'),
        'data': data,
        'raw': response.data,
      };
    } on DioException catch (e) {
      return {'success': false, 'message': e.response?.data?.toString() ?? e.message ?? 'Network error', 'data': null};
    } catch (e) {
      return {'success': false, 'message': 'An unexpected error occurred: ${e.toString()}', 'data': null};
    }
  }

  /// Validate mobile OTP endpoint (new API)
  ///
  /// For the device-change flow (account already logged in on another device),
  /// pass [updateDeviceId] = true along with [cuId] (the CUID from the
  /// AllReadyLogin ValidateLicense response) and [licenseNumber]. This mirrors
  /// the old native app, where verifying the OTP with `updatedevice_id: true`
  /// unbinds the old device, binds this one, and returns the login profile in
  /// the same call — there is no separate ChangeDevice endpoint.
  Future<Map<String, dynamic>> validateMobileOTP({
    required String mobile,
    required String otp,
    String countryCode = '91',
    String? licenseNumber,
    String? cuId,
    bool updateDeviceId = false,
    String? apkName,
    String appRole = 'SalesMan',
    int vCode = 31,
    String versionName = '1.7.23',
  }) async {
    try {
      await ensureDeviceInfo();
      final payload = <String, dynamic>{
        'lApkName': apkName ?? ApiConstants.packageName,
        'MobileNo': mobile,
        'OTP': otp,
        'CountryCode': countryCode,
        'device_id': deviceId,
        'device_name': deviceName,
        'v_code': vCode,
        'app_role': appRole,
        'version_name': versionName,
        // updatedevice_id:true tells the backend to unbind the old device and
        // bind this one (device-change flow).
        'updatedevice_id': updateDeviceId,
        if (cuId != null && cuId.isNotEmpty) 'cu_id': cuId,
        if (licenseNumber != null && licenseNumber.isNotEmpty) 'LicNo': licenseNumber,
      };
      debugPrint('[AuthService.validateMobileOTP] payload: $payload');
      final response = await _dio.post(
        '/ValidateMobileOTP',
        data: payload,
        options: Options(
          headers: {
            'Content-Type': 'application/json',
            'package_name': packageNameHeader,
            if (getAuthHeader() != null) 'Authorization': getAuthHeader(),
          },
        ),
      );

      final data = _normalizeResponse(response.data);
      // If backend explicitly returned Status: false, treat as failure
      if (data.containsKey('Status') && (data['Status'] == false || data['Status']?.toString().toLowerCase() == 'false')) {
        return {
          'success': false,
          'message': data['Message'] ?? data['message'] ?? 'Operation failed (Status false)',
          'data': data,
          'raw': response.data,
        };
      }
      // If API returns AccessToken, treat as successful and persist
      final hasAccessToken = (data['AccessToken'] != null && data['AccessToken'].toString().isNotEmpty);
      final statusTrue = data['Status'] == true || (data['Status']?.toString().toLowerCase() == 'true');
      if (hasAccessToken || statusTrue) {
        _accessToken = data['AccessToken']?.toString();
        _jwtToken = _accessToken;
        final profile = data['Profile'] is Map<String, dynamic> ? data['Profile'] as Map<String, dynamic> : null;
        if (profile != null) _currentUser = UserModel.fromProfileJson(profile, licenseNumber: licenseNumber, storesData: data);
        if (_accessToken != null) await _storage.write(key: 'access_token', value: _accessToken);
        if (_jwtToken != null) await _storage.write(key: 'jwt_token', value: _jwtToken);
        if (_currentUser != null) {
          try {
            await _storage.write(key: 'user_data', value: jsonEncode(_currentUser!.toJson()));
          } catch (e) {
            debugPrint('[AuthService] Error saving user data in loginWithMpinOnly: $e');
          }
        }
        notifyListeners();
        return {'success': true, 'message': data['Message'] ?? 'OTP Verified', 'data': data, 'raw': response.data};
      }

      return {'success': false, 'message': data['Message'] ?? data['message'] ?? 'OTP verification failed', 'data': data, 'raw': response.data};
    } on DioException catch (e) {
      return {'success': false, 'message': e.response?.data?.toString() ?? e.message ?? 'Network error', 'data': null};
    } catch (e) {
      return {'success': false, 'message': 'An unexpected error occurred: ${e.toString()}', 'data': null};
    }
  }

  /// Forgot-password / reset: verifies the OTP and sets a new password.
  /// Uses endpoint POST /forgotpassword with payload: { licNo, countryCode, password, otp }
  /// The OTP is verified server-side in the same call.
  Future<Map<String, dynamic>> resetPassword({
    required String mobile,
    required String password,
    String countryCode = '91',
    String? licenseNumber,
    String? otp,
  }) async {
    try {
      // The backend expects the user's mobile number in licNo (per API examples).
      // licNo carries the user's phone number (digits only, last 10).
      String lic = (mobile.isNotEmpty) ? mobile : (licenseNumber ?? '');
      lic = lic.replaceAll(RegExp(r'[^0-9]'), '');
      if (lic.length > 10) lic = lic.substring(lic.length - 10);

      final payload = {
        'licNo': lic,
        'countryCode': countryCode,
        'password': password,
        if (otp != null && otp.trim().isNotEmpty) 'otp': otp.trim(),
      };

      debugPrint('[AuthService.resetPassword] /forgotpassword payload: $payload');

      final response = await _dio.post(
        '/forgotpassword',
        data: payload,
        options: Options(
          headers: {
            'Content-Type': 'application/json',
            'package_name': packageNameHeader,
            // Note: curl example does not include Authorization; omit it here for parity.
          },
          contentType: Headers.jsonContentType,
        ),
      );

      debugPrint('[AuthService.resetPassword] raw response: ${response.data}');

      final data = _normalizeResponse(response.data);
      // Treat a truthy status/Status/success (bool or "true" string, any case) as success.
      bool isTruthy(dynamic v) => v == true || v?.toString().toLowerCase() == 'true';
      final success = isTruthy(data['success']) || isTruthy(data['Status']) || isTruthy(data['status']);
      return {
        'success': success,
        'message': data['Message'] ?? data['message'] ??
            (success ? 'Password reset successfully' : 'Failed to reset password'),
        'data': data,
        'raw': response.data,
      };
    } on DioException catch (e) {
      return {
        'success': false,
        'message': e.response?.data?.toString() ?? e.message ?? 'Network error',
        'data': null,
      };
    } catch (e) {
      return {
        'success': false,
        'message': 'An unexpected error occurred: ${e.toString()}',
        'data': null,
      };
    }
  }

  /// First-time password creation (login flow: ValidateLicense returned
  /// CreatePasswd:true). Distinct from the forgot-password reset above.
  /// Uses endpoint POST /createPassword with payload: { licNo, countryCode, password }
  /// No OTP and no Authorization header.
  Future<Map<String, dynamic>> createPassword({
    required String mobile,
    required String password,
    String countryCode = '91',
    String? licenseNumber,
  }) async {
    try {
      // licNo carries the user's phone number (digits only, last 10).
      String lic = (mobile.isNotEmpty) ? mobile : (licenseNumber ?? '');
      lic = lic.replaceAll(RegExp(r'[^0-9]'), '');
      if (lic.length > 10) lic = lic.substring(lic.length - 10);

      final payload = {
        'licNo': lic,
        'countryCode': countryCode,
        'password': password,
      };

      debugPrint('[AuthService.createPassword] /createPassword payload: $payload');

      final response = await _dio.post(
        '/createPassword',
        data: payload,
        options: Options(
          headers: {
            'Content-Type': 'application/json',
            'package_name': packageNameHeader,
          },
          contentType: Headers.jsonContentType,
        ),
      );

      debugPrint('[AuthService.createPassword] raw response: ${response.data}');

      final data = _normalizeResponse(response.data);
      bool isTruthy(dynamic v) => v == true || v?.toString().toLowerCase() == 'true';
      final success = isTruthy(data['success']) || isTruthy(data['Status']) || isTruthy(data['status']);
      return {
        'success': success,
        'message': data['Message'] ?? data['message'] ??
            (success ? 'Password created successfully' : 'Failed to create password'),
        'data': data,
        'raw': response.data,
      };
    } on DioException catch (e) {
      return {
        'success': false,
        'message': e.response?.data?.toString() ?? e.message ?? 'Network error',
        'data': null,
      };
    } catch (e) {
      return {
        'success': false,
        'message': 'An unexpected error occurred: ${e.toString()}',
        'data': null,
      };
    }
  }

  /// Create / set MPIN (6-digit) - uses new endpoint '/saveMpin'
  Future<Map<String, dynamic>> createMPin({
    required String mobile,
    required String mpin,
    String countryCode = '91',
    String? licenseNumber,
  }) async {
    try {
      final payload = {
        'mobileNo': mobile,
        'countryCode': countryCode,
        'mPin': mpin,
      };
      // licenseNumber not used by new endpoint but keep for compatibility

      final response = await _dio.post(
        '/saveMpin',
        data: payload,
        options: Options(headers: {
          'Content-Type': 'application/json',
          'package_name': packageNameHeader,
        }),
      );

      final data = _normalizeResponse(response.data);
      final success = data['success'] == true || data['Status'] == true || (data['status']?.toString().toLowerCase() == 'true');
      return {
        'success': success,
        'message': data['message'] ?? data['Message'] ?? (success ? 'MPIN created' : 'Failed to create MPIN'),
        'data': data,
        'raw': response.data,
      };
    } on DioException catch (e) {
      return {'success': false, 'message': e.response?.data?.toString() ?? e.message ?? 'Network error', 'data': null, 'raw': e.response?.data};
    } catch (e) {
      return {'success': false, 'message': 'An unexpected error occurred: ${e.toString()}', 'data': null, 'raw': null};
    }
  }

  /// Verify a mobile OTP WITHOUT mutating the session.
  ///
  /// Unlike [validateMobileOTP], this does NOT touch tokens or the current user
  /// — it only returns whether the OTP is valid. Use it for in-app flows where
  /// the user is already logged in (e.g. OTP-gated MPIN change), so verifying
  /// the OTP can never accidentally clear the active session.
  Future<Map<String, dynamic>> verifyMobileOtp({
    required String mobile,
    required String otp,
    String countryCode = '91',
  }) async {
    try {
      final response = await _dio.post(
        '/ValidateMobileOTP',
        data: {
          'lApkName': packageNameHeader,
          'MobileNo': mobile,
          'OTP': otp,
          'CountryCode': countryCode,
        },
        options: Options(headers: {
          'Content-Type': 'application/json',
          'package_name': packageNameHeader,
          if (getAuthHeader() != null) 'Authorization': getAuthHeader(),
        }),
      );

      final data = _normalizeResponse(response.data);
      final statusFalse = data.containsKey('Status') &&
          (data['Status'] == false || data['Status']?.toString().toLowerCase() == 'false');
      final hasAccessToken = (data['AccessToken'] != null && data['AccessToken'].toString().isNotEmpty);
      final statusTrue = data['Status'] == true || (data['Status']?.toString().toLowerCase() == 'true');
      final success = !statusFalse && (hasAccessToken || statusTrue);
      return {
        'success': success,
        'message': data['Message'] ?? data['message'] ?? (success ? 'OTP verified' : 'Invalid OTP. Please try again.'),
        'data': data,
        'raw': response.data,
      };
    } on DioException catch (e) {
      return {'success': false, 'message': e.response?.data?.toString() ?? e.message ?? 'Network error', 'data': null};
    } catch (e) {
      return {'success': false, 'message': 'An unexpected error occurred: ${e.toString()}', 'data': null};
    }
  }

  /// Change MPIN API wrapper. Uses user's mobile number.
  ///
  /// [oldMpin] is optional: when the change is authorised another way (e.g. an
  /// OTP has already been verified) it can be omitted and is left out of the
  /// payload entirely.
  Future<Map<String, dynamic>> changeMpin({String? mobile, String? oldMpin, required String newMpin, String countryCode = '91'}) async {
    try {
      String mob = mobile ?? _currentUser?.mobileNumber ?? '';
      if (mob.isEmpty) {
        return {'success': false, 'message': 'Mobile number not available', 'data': null};
      }

      // Normalize mobile number: strip non-digit chars and take last 10 digits
      mob = mob.replaceAll(RegExp(r'[^0-9]'), '');
      if (mob.length > 10) mob = mob.substring(mob.length - 10);

      final payload = {
        'mobileNo': mob,
        'countryCode': countryCode,
        'mPin': newMpin,
        if (oldMpin != null && oldMpin.isNotEmpty) 'oldMpin': oldMpin,
      };

      final response = await _dio.post(
        '/forgetMpin',
        data: payload,
        options: Options(headers: {'Content-Type': 'application/json', 'package_name': packageNameHeader}),
      );

      final data = _normalizeResponse(response.data);
      final status = data['Status'];
      final success = (status == true) || (status?.toString().toLowerCase() == 'true');

      return {
        'success': success,
        'message': data['Message'] ?? data['message'] ?? (success ? 'MPIN changed' : 'Failed to change MPIN'),
        'data': data,
        'raw': response.data,
      };
    } on DioException catch (e) {
      return {
        'success': false,
        'message': e.response?.data is Map
            ? (e.response?.data['Message'] ?? e.response?.data['message'])
            : (e.response?.data?.toString() ?? e.message ?? 'Network error'),
        'data': null,
      };
    } catch (e) {
      return {
        'success': false,
        'message': 'An unexpected error occurred: ${e.toString()}',
        'data': null,
      };
    }
  }

  /// Validate MPIN endpoint
  Future<Map<String, dynamic>> validateMpin({
    required String mobile,
    required String mpin,
    String countryCode = '91',
  }) async {
    try {
      // Normalize mobile number: strip non-digits and take last 10 digits
      String normalizedMobile = mobile.replaceAll(RegExp(r'[^0-9]'), '');
      if (normalizedMobile.length > 10) {
        normalizedMobile = normalizedMobile.substring(normalizedMobile.length - 10);
      }

      final payload = {
        'mobileNo': normalizedMobile,
        'countryCode': countryCode,
        'mpin': mpin,
      };

      debugPrint('[AuthService] Validating MPIN for mobile: $mobile (normalized: $normalizedMobile)');
      debugPrint('[AuthService] MPIN validation payload: $payload');

      final response = await _dio.post('/validateMpin',
        data: payload,
        options: Options(
          headers: {
            'Content-Type': 'application/json',
            'package_name': packageNameHeader,
            // Don't include Authorization header - validateMpin doesn't need authentication
            // This prevents 401 errors during MPIN validation
          },
          extra: {'skipAuth': true}, // Skip 401 interceptor to avoid infinite loops
        ),
      );

      final data = _normalizeResponse(response.data);

      debugPrint('[AuthService] MPIN validation raw response: $data');
      debugPrint('[AuthService] Response keys: ${data.keys.toList()}');

      // Check multiple possible success indicators
      final success = data['Status'] == true ||
                     data['status'] == true ||
                     data['success'] == true ||
                     data['Message']?.toString().toLowerCase().contains('success') == true ||
                     data['message']?.toString().toLowerCase().contains('success') == true ||
                     (data['Status']?.toString().toLowerCase() == 'true') ||
                     (data['status']?.toString().toLowerCase() == 'true');

      debugPrint('[AuthService] MPIN validation parsed success: $success');

      return {
        'success': success,
        'message': data['Message'] ?? data['message'] ?? (success ? 'MPIN validated' : 'MPIN validation failed'),
        'data': data,
        'raw': response.data,
      };
    } on DioException catch (e) {
      debugPrint('[AuthService] MPIN validation error: ${e.message}');
      debugPrint('[AuthService] MPIN validation error response: ${e.response?.data}');
      return {
        'success': false,
        'message': e.response?.data?.toString() ?? e.message ?? 'Network error',
        'data': null,
      };
    } catch (e) {
      debugPrint('[AuthService] MPIN validation unexpected error: $e');
      return {
        'success': false,
        'message': 'An unexpected error occurred: ${e.toString()}',
        'data': null,
      };
    }
  }

  /// Refresh Access Token using stored refresh token. Calls the absolute /refresh endpoint.
  Future<Map<String, dynamic>> refreshAccessToken() async {
    debugPrint('[AuthService] Starting refreshAccessToken...');

    // Retrieve refresh token from secure storage if not in memory
    if (_refreshToken == null || _refreshToken!.isEmpty) {
      debugPrint('[AuthService] Refresh token in memory is NULL or empty. Attempting to retrieve from secure storage.');
      _refreshToken = await _storage.read(key: 'refresh_token');
      debugPrint('[AuthService] Retrieved refresh token from secure storage: ${_refreshToken != null ? 'SET' : 'NULL'}');
    }

    if (_refreshToken == null || _refreshToken!.isEmpty) {
      debugPrint('[AuthService] No refresh token available');
      return {'success': false, 'message': 'No refresh token available'};
    }

    try {
      final refreshUrl = '${ApiConstants.apiHost}${ApiConstants.apiBasePath}/refresh';
      final payload = {'refresh_token': _refreshToken};
      debugPrint('[AuthService] Refresh URL: $refreshUrl');
      debugPrint('[AuthService] Refresh payload: {refresh_token: ***}');

      // Use a new Dio instance so baseUrl doesn't interfere
      final d = Dio();
      d.options.connectTimeout = const Duration(seconds: 30);
      d.options.receiveTimeout = const Duration(seconds: 30);

      // Refresh API expects refresh token in Authorization header
      final headers = {
        'Content-Type': 'application/json',
        'package_name': packageNameHeader,
        'Authorization': 'Bearer $_refreshToken',
      };

      final logHeaders = Map<String, dynamic>.from(headers);
      logHeaders.remove('Authorization');
      debugPrint('[AuthService] Refresh request headers: $logHeaders (Authorization hidden)');

      final response = await d.post(refreshUrl, data: payload, options: Options(headers: headers));
      debugPrint('[AuthService] Refresh response status: ${response.statusCode}');
      debugPrint('[AuthService] Refresh response type: ${response.data.runtimeType}');
      debugPrint('[AuthService] Refresh response raw: ${response.data}');

      final raw = response.data;
      final data = _normalizeResponse(raw);
      debugPrint('[AuthService] Refresh response parsed: $data');
      debugPrint('[AuthService] Refresh response parsed keys: ${data.keys.toList()}');

      // API returns access_token and refresh_token keys (snake_case)
      final newAccess = data['access_token'] ?? data['AccessToken'] ?? data['accessToken'];
      final newRefresh = data['refresh_token'] ?? data['RefreshToken'] ?? data['refreshToken'];

      debugPrint('[AuthService] New access token received: ${newAccess != null ? 'YES' : 'NO'}');
      debugPrint('[AuthService] New refresh token received: ${newRefresh != null ? 'YES' : 'NO'}');

      if (newAccess != null && newAccess.toString().isNotEmpty) {
        final oldToken = _accessToken;
        _accessToken = newAccess.toString();
        _jwtToken = _accessToken;
        if (newRefresh != null) _refreshToken = newRefresh.toString();

        debugPrint('[AuthService] Token updated:');
        debugPrint('[AuthService] Old access token: $oldToken');
        debugPrint('[AuthService] New access token: $_accessToken');
        debugPrint('[AuthService] New refresh token: $_refreshToken');

        await _storage.write(key: 'access_token', value: _accessToken!);
        await _storage.write(key: 'jwt_token', value: _jwtToken!);
        if (_refreshToken != null) {
          await _storage.write(key: 'refresh_token', value: _refreshToken!);
        }

        debugPrint('[AuthService] Tokens written to secure storage');

        notifyListeners();
        debugPrint('[AuthService] Listeners notified');

        debugPrint('[AuthService] Token refresh SUCCESSFUL - response data: $data');
        return {'success': true, 'data': data, 'message': data['message'] ?? 'Refreshed'};
      }

      debugPrint('[AuthService] Failed to get new access token from response');
      debugPrint('[AuthService] Response data was: $data');
      return {'success': false, 'message': data['message'] ?? 'Failed to refresh token', 'data': data};
    } on DioException catch (e) {
      debugPrint('[AuthService] DioException during refresh: ${e.message}');
      debugPrint('[AuthService] Response status: ${e.response?.statusCode}');
      debugPrint('[AuthService] Response data: ${e.response?.data}');
      return {'success': false, 'message': e.response?.data?.toString() ?? e.message ?? 'Network error', 'data': null};
    } catch (e) {
      debugPrint('[AuthService] Unexpected error during refresh: $e');
      return {'success': false, 'message': 'Unexpected: ${e.toString()}', 'data': null};
    }
  }

  static const String _mpinEnabledKey = 'mpin_enabled';

  /// Whether the MPIN lock screen is enabled (Settings switch). Defaults to
  /// true so existing installs keep the current behaviour. Survives logout.
  Future<bool> isMpinEnabled() async {
    try {
      return (await _storage.read(key: _mpinEnabledKey)) != 'false';
    } catch (_) {
      return true;
    }
  }

  Future<void> setMpinEnabled(bool enabled) async {
    await _storage.write(key: _mpinEnabledKey, value: enabled ? 'true' : 'false');
  }

  Future<bool>? _silentRefresh;

  /// Used when the MPIN lock is off and a token has expired (401): renew the
  /// session with the refresh token instead of showing the MPIN screen.
  /// Concurrent 401s share one refresh call. If the refresh token is rejected
  /// too, or the account has moved to another device, the session is over,
  /// so go back to the login screen.
  Future<bool> _refreshWithoutMpin() {
    return _silentRefresh ??= () async {
      try {
        final r = await refreshAccessToken();
        if (r['success'] == true) {
          // /refresh issues a token for whichever device the account is
          // registered to. If that isn't this device, the user has logged in
          // on another phone: end this session (as the MPIN check would).
          await ensureDeviceInfo();
          final tokenDevice = _jwtClaim(_accessToken, 'deviceId');
          if (tokenDevice == null || _cachedDeviceId == null || tokenDevice == _cachedDeviceId) return true;
          debugPrint('[AuthService] Account moved to another device ($tokenDevice), logging out');
        } else {
          debugPrint('[AuthService] MPIN disabled and token refresh failed (${r['message']}), logging out');
        }
        await logout();
        appNavigatorKey.currentState?.popUntil((route) => route.isFirst);
        return false;
      } finally {
        _silentRefresh = null;
      }
    }();
  }

  /// Read one claim from a JWT's payload, or null if it can't be decoded.
  static String? _jwtClaim(String? jwt, String key) {
    try {
      final parts = jwt?.split('.');
      if (parts == null || parts.length < 2) return null;
      final payload = jsonDecode(utf8.decode(base64Url.decode(base64Url.normalize(parts[1]))));
      return payload is Map ? payload[key]?.toString() : null;
    } catch (_) {
      return null;
    }
  }

  /// Show MPIN prompt (now pushes a full screen MPIN entry) and attempt to optionally refresh tokens. Returns true if validation (and optional refresh) succeeded.
  Future<bool> promptForMpinAndRefresh({required String mobile, String countryCode = '91', bool refreshOnSuccess = false}) async {
    // Token-expiry path with the MPIN lock switched off → renew silently.
    if (refreshOnSuccess && !await isMpinEnabled()) return _refreshWithoutMpin();

    final navigator = appNavigatorKey.currentState;
    if (navigator == null) return false;

    // Ensure mobile is normalized (digits only, last 10)
    var mob = mobile.replaceAll(RegExp(r'[^0-9]'), '');
    if (mob.length > 10) mob = mob.substring(mob.length - 10);

    final result = await navigator.push<dynamic>(MaterialPageRoute(builder: (_) => MpinEntryPage(mobile: mob, allowCancel: false)));

    // Handle both old boolean return and new map return
    bool mpinValid = false;
    String? validatedMpin;

    if (result is Map && result['success'] == true) {
      mpinValid = true;
      validatedMpin = result['mpin'] as String?;
    } else if (result == true) {
      mpinValid = true;
    }

    if (!mpinValid) return false;

    if (refreshOnSuccess) {
      // When token is expired and we need fresh tokens, use MPIN to login
      if (validatedMpin != null && validatedMpin.isNotEmpty) {
        final licNo = _currentUser?.licenseNumber;
        if (licNo != null) {
          // Do a fresh MPIN login to get new tokens
          final loginResult = await loginWithMpinOnly(
            mobile: mob,
            licenseNumber: licNo,
            mpin: validatedMpin,
            countryCode: countryCode,
          );
          return loginResult['success'] == true;
        }
      }

      // Fallback: try refresh token if available
      if (_refreshToken != null && _refreshToken!.isNotEmpty) {
        final r = await refreshAccessToken();
        return r['success'] == true;
      }

      return false;
    }

    return true;
  }

  /// Login with MPIN only (used when token expires and user validates MPIN)
  Future<Map<String, dynamic>> loginWithMpinOnly({
    required String mobile,
    required String licenseNumber,
    required String mpin,
    String countryCode = '91',
  }) async {
    try {
      final payload = {
        'mobileNo': mobile,
        'countryCode': countryCode,
        'licNo': licenseNumber,
        'mpin': mpin,
      };

      debugPrint('[AuthService] loginWithMpinOnly POST /loginWithMpin');
      debugPrint('[AuthService] loginWithMpinOnly payload: {mobileNo: $mobile, countryCode: $countryCode, licNo: $licenseNumber, mpin: ***}');

      final response = await _dio.post('/loginWithMpin', data: payload, options: Options(headers: {
        'Content-Type': 'application/json',
        'package_name': packageNameHeader,
      }));

      debugPrint('[AuthService] loginWithMpinOnly response status: ${response.statusCode}');
      debugPrint('[AuthService] loginWithMpinOnly response raw: ${response.data}');

      final data = _normalizeResponse(response.data);
      debugPrint('[AuthService] loginWithMpinOnly parsed: $data');

      if (data['Status'] == true || data['status']?.toString() == 'true' || data['success'] == true) {
        // Extract tokens
        _accessToken = data['access_token'] ?? data['accessToken'];
        _jwtToken = data['jwt_token'] ?? data['jwtToken'] ?? data['access_token'];
        _refreshToken = data['refresh_token'] ?? data['refreshToken'];

        debugPrint('[AuthService] loginWithMpinOnly tokens: access=${_accessToken != null}, refresh=${_refreshToken != null}');

        // Save tokens
        if (_accessToken != null) await _storage.write(key: 'access_token', value: _accessToken);
        if (_jwtToken != null) await _storage.write(key: 'jwt_token', value: _jwtToken);
        if (_refreshToken != null) await _storage.write(key: 'refresh_token', value: _refreshToken);

        // Update user data if available
        if (_currentUser != null) {
          await _storage.write(key: 'user_data', value: jsonEncode(_currentUser!.toJson()));
        }

        notifyListeners();
        return {'success': true, 'message': 'Login successful', 'data': data};
      }

      return {
        'success': false,
        'message': data['Message'] ?? data['message'] ?? 'Login failed',
        'data': null,
      };
    } catch (e) {
      debugPrint('loginWithMpinOnly error: $e');
      return {'success': false, 'message': 'Login failed: ${e.toString()}'};
    }
  }

  /// Try auto login from stored tokens
  Future<void> tryAutoLogin() async {
    if (_autoLoginCompleter != null) {
      return _autoLoginCompleter!.future;
    }

    _autoLoginCompleter = Completer();

    try {
      if (await _storage.containsKey(key: 'access_token')) {
        _accessToken = await _storage.read(key: 'access_token');
        _jwtToken = await _storage.read(key: 'jwt_token');
        _refreshToken = await _storage.read(key: 'refresh_token');

        final userDataJson = await _storage.read(key: 'user_data');
        if (userDataJson != null) {
          _currentUser = UserModel.fromJson(jsonDecode(userDataJson));
        }

        notifyListeners();
      }
      _autoLoginCompleter!.complete();
    } catch (e) {
      _autoLoginCompleter!.completeError(e);
    }

    return _autoLoginCompleter!.future;
  }

  /// Logout user
  Future<void> logout() async {
    _accessToken = null;
    _jwtToken = null;
    _refreshToken = null;
    _currentUser = null;
    _isMpinDialogShowing = false; // Reset guard flag
    // ...existing code...
    // Delete only authentication/session related keys, keep saved license/mobile for autofill
    final keysToRemove = ['access_token', 'jwt_token', 'refresh_token', 'user_data'];
    for (final k in keysToRemove) {
      try {
        await _storage.delete(key: k);
      } catch (_) {}
    }
    _autoLoginCompleter = null;
    notifyListeners();
  }

  /// Get JWT token for API calls
  String? getAuthHeader() {
    return _jwtToken != null ? 'Bearer $_jwtToken' : null;
  }

  /// Update password API wrapper. Uses user's mobile number as licNo by default.
  Future<Map<String, dynamic>> updatePassword({String? licNo, required String oldPassword, required String newPassword, String countryCode = '91'}) async {
    try {
      String lic = licNo ?? _currentUser?.mobileNumber ?? '';
      if (lic.isEmpty) {
        return {'success': false, 'message': 'Mobile number not available', 'data': null};
      }

      // Normalize mobile number: strip non-digit chars and take last 10 digits
      lic = lic.replaceAll(RegExp(r'[^0-9]'), '');
      if (lic.length > 10) lic = lic.substring(lic.length - 10);

      final payload = {
        'licNo': lic,
        'countryCode': countryCode,
        'password': newPassword,
        'oldPassword': oldPassword,
      };

      final response = await _dio.post(
        '/updatePassword',
        data: payload,
        options: Options(headers: {'Content-Type': 'application/json', 'package_name': packageNameHeader}),
      );

      final data = _normalizeResponse(response.data);
      final status = data['Status'];
      final success = (status == true) || (status?.toString().toLowerCase() == 'true');

      return {
        'success': success,
        'message': data['Message'] ?? data['message'] ?? (success ? 'Password updated' : 'Failed to update password'),
        'data': data,
        'raw': response.data,
      };
    } on DioException catch (e) {
      return {
        'success': false,
        'message': e.response?.data is Map
            ? (e.response?.data['Message'] ?? e.response?.data['message'])
            : (e.response?.data?.toString() ?? e.message ?? 'Network error'),
        'data': null,
      };
    } catch (e) {
      return {
        'success': false,
        'message': 'An unexpected error occurred: ${e.toString()}',
        'data': null,
      };
    }
  }

  /// Get a Dio client configured with the 401 interceptor
  /// Use this in all API calls to automatically handle token expiration
  Dio getDioClient({String? customBaseUrl}) {
    // Use direct HTTP URL for both web and mobile
    String resolvedBaseUrl;
    if (customBaseUrl != null) {
      resolvedBaseUrl = customBaseUrl;
    } else {
      resolvedBaseUrl = baseUrl; // Always use direct HTTP URL
    }

    final dio = Dio(BaseOptions(
      baseUrl: resolvedBaseUrl,
      connectTimeout: const Duration(seconds: 30),
      receiveTimeout: const Duration(seconds: 30),
      responseType: ResponseType.plain,
    ));

    // Add the same 401 interceptor
    dio.interceptors.add(
      InterceptorsWrapper(
        onError: (DioException error, ErrorInterceptorHandler handler) async {
          // Skip interceptor if this is a MPIN validation or refresh token request to avoid infinite loops
          final path = error.requestOptions.path;
          final skipInterceptor = path.contains('validateMpin') ||
                                  path.contains('refresh') ||
                                  error.requestOptions.extra['skipAuth'] == true;

          // If this request was already retried, do not prompt again
          if (error.requestOptions.extra['retry'] == true) {
            return handler.next(error);
          }

          if (error.response?.statusCode == 401 && !skipInterceptor) {
            debugPrint('[DioClient] 401 detected, attempting MPIN validation and token refresh');

            // Guard: Don't show MPIN dialog if one is already showing
            if (_isMpinDialogShowing) {
              debugPrint('[DioClient] MPIN dialog already showing, skipping retry');
              return handler.next(error);
            }

            // Try to refresh token via MPIN
            final success = await _handleUnauthorized();

            if (success && error.requestOptions.extra['retry'] != true) {
              // Mark this request as retried to avoid infinite loops
              error.requestOptions.extra['retry'] = true;

              // Update the authorization header with new token
              if (getAuthHeader() != null) {
                error.requestOptions.headers['Authorization'] = getAuthHeader();
              }

              try {
                debugPrint('[DioClient] Retrying original request with new token');
                final response = await dio.fetch(error.requestOptions);
                return handler.resolve(response);
              } catch (e) {
                debugPrint('[DioClient] Retry failed: $e');
                return handler.next(error);
              }
            } else {
              debugPrint('[DioClient] Token refresh unsuccessful, not retrying');
            }
          }
          return handler.next(error);
        },
      ),
    );

    return dio;
  }
}
