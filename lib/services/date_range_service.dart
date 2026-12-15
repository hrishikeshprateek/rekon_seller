import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';

import '../constants/api_constants.dart';
import '../models/date_range_model.dart';

/// Fetches the date-range presets (Today, This Week, This Month, ...) from the
/// backend so every screen filters over the same windows the back office uses.
///
/// Cached for the calendar day it was fetched on — the windows move at midnight,
/// so a cache that outlived the day would quietly return yesterday's "Today".
class DateRangeService {
  DateRangeService._();
  static final DateRangeService instance = DateRangeService._();

  static const String path = '/GetDateRange';

  List<DateRangeOption>? _cached;
  DateTime? _cachedOn;

  /// Presets from the server, or an empty list when it cannot be reached.
  /// Callers fall back to their own windows on empty.
  Future<List<DateRangeOption>> load({
    required String packageName,
    String? authHeader,
    bool force = false,
  }) async {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);

    if (!force && _cached != null && _cachedOn == today) {
      return _cached!;
    }

    try {
      final dio = Dio(BaseOptions(
        baseUrl: ApiConstants.baseUrl,
        connectTimeout: const Duration(seconds: 20),
        receiveTimeout: const Duration(seconds: 20),
      ));

      final response = await dio.get(
        path,
        options: Options(
          headers: {
            'package_name': packageName,
            if (authHeader != null && authHeader.isNotEmpty)
              'Authorization': authHeader,
          },
        ),
      );

      final parsed = _asMap(response.data);
      final truthy = parsed['status'] == true ||
          parsed['status']?.toString().toLowerCase() == 'true' ||
          parsed['Status'] == true;
      if (!truthy) {
        debugPrint('[DateRangeService] status not true: ${response.data}');
        return _cached ?? const [];
      }

      final items = (parsed['items'] as List<dynamic>?) ?? const [];
      final options = items
          .whereType<Map<String, dynamic>>()
          .map(DateRangeOption.fromJson)
          .where((o) => o.name.isNotEmpty)
          .toList();

      if (options.isEmpty) return _cached ?? const [];

      _cached = options;
      _cachedOn = today;
      debugPrint('[DateRangeService] loaded ${options.length} presets');
      return options;
    } on DioException catch (e) {
      debugPrint('[DateRangeService] network error: ${e.message}');
      return _cached ?? const [];
    } catch (e) {
      debugPrint('[DateRangeService] failed: $e');
      return _cached ?? const [];
    }
  }

  /// The response arrives as a Map or as a JSON string depending on the
  /// response type the caller's Dio was configured with.
  Map<String, dynamic> _asMap(dynamic raw) {
    if (raw is Map<String, dynamic>) return raw;
    if (raw is String) {
      try {
        final decoded = jsonDecode(raw.replaceAll(RegExp(r'[\x00-\x1F\x7F]'), '').trim());
        if (decoded is Map<String, dynamic>) return decoded;
      } catch (_) {}
    }
    try {
      final decoded = jsonDecode(jsonEncode(raw));
      if (decoded is Map<String, dynamic>) return decoded;
    } catch (_) {}
    return const {};
  }
}
