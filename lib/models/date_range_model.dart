import 'package:intl/intl.dart';

/// One preset from GetDateRange, e.g. "This Month" -> 01/Nov/2026 .. 30/Nov/2026.
///
/// The backend owns these windows so the app and the back office agree on what
/// "This Month" means. They are calendar periods, not rolling ones: This Week is
/// Monday to Sunday, This Month is the 1st to the last day, and This Year starts
/// on 1 April (the Indian financial year). The app used to compute rolling
/// windows locally, which disagreed with the server on three of the six.
class DateRangeOption {
  /// Local-only option, not returned by the API: clears the date filter.
  static const String allName = 'All';

  final int id;
  final String name;
  final DateTime? fromDate;
  final DateTime? tillDate;

  const DateRangeOption({
    required this.id,
    required this.name,
    this.fromDate,
    this.tillDate,
  });

  /// "All" — no dates, meaning the full ledger.
  static const DateRangeOption all = DateRangeOption(id: 0, name: allName);

  /// True when the user has to pick the dates (the API's "Custom", which comes
  /// back with empty date strings).
  bool get needsManualDates => fromDate == null || tillDate == null;

  /// The API sends `dd/MMM/yyyy HH:mm:ss`; GetAccountLedger wants `yyyy-MM-dd`.
  static final DateFormat _api = DateFormat('dd/MMM/yyyy HH:mm:ss');

  static DateTime? _parse(dynamic raw) {
    final s = raw?.toString().trim() ?? '';
    if (s.isEmpty) return null;
    try {
      return _api.parse(s);
    } catch (_) {
      // Tolerate a date with no time component.
      try {
        return DateFormat('dd/MMM/yyyy').parse(s);
      } catch (_) {
        return null;
      }
    }
  }

  factory DateRangeOption.fromJson(Map<String, dynamic> json) {
    return DateRangeOption(
      id: int.tryParse(json['id']?.toString() ?? '') ?? 0,
      name: json['name']?.toString() ?? '',
      fromDate: _parse(json['from_date']),
      tillDate: _parse(json['till_date']),
    );
  }

  @override
  String toString() => 'DateRangeOption($id, $name, $fromDate .. $tillDate)';
}
