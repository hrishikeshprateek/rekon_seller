import 'package:flutter/material.dart';
import '../constants/branding.dart';
import 'package:provider/provider.dart';
import 'package:dio/dio.dart';
import 'dart:convert';
import 'dart:async';
import 'package:url_launcher/url_launcher.dart';

// --- YOUR EXISTING IMPORTS ---
import '../auth_service.dart';
import 'mark_delivered_page.dart';
import '../models/delivery_task_model.dart';
import 'delivery_filter_page.dart';

class DeliveryBookPage extends StatefulWidget {
  const DeliveryBookPage({super.key});

  @override
  State<DeliveryBookPage> createState() => _DeliveryBookPageState();
}

class _DeliveryBookPageState extends State<DeliveryBookPage> {
  static const int _pageSize = 10;

  final ScrollController _scrollController = ScrollController();
  final List<DeliveryBill> _bills = [];
  List<DeliveryBill> _filteredBills = [];

  bool _isLoading = false;
  int _pageNo = 1;
  bool _hasMore = true;

  // True while a /getdeleveredbillList request is in flight. Scrolling must not
  // start another one meanwhile, or the same page is fetched and appended twice.
  bool _isFetching = false;
  // Bumped by every reset (search, filter, refresh). A response that arrives
  // after a newer reset belongs to the old list and is dropped.
  int _loadGeneration = 0;

  // API Filters
  List<Map<String, dynamic>> _apiFilters = [];
  bool _sortByLocation = true;
  String _searchQuery = '';
  Timer? _searchDebounceTimer;
  late TextEditingController _searchController;


  @override
  void initState() {
    super.initState();
    _searchController = TextEditingController();
    _searchController.addListener(_onSearchChanged);
    _scrollController.addListener(_onScroll);

    _loadBills(reset: true);
  }

  @override
  void dispose() {
    _scrollController.dispose();
    _searchDebounceTimer?.cancel();
    _searchController.dispose();
    super.dispose();
  }

  void _onScroll() {
    if (_scrollController.position.pixels >=
        _scrollController.position.maxScrollExtent - 200 &&
        !_isFetching &&
        _hasMore) {
      _loadBills();
    }
  }

  void _onSearchChanged() {
    final newQuery = _searchController.text.trim();

    // Apply local filtering immediately for smooth typing (no UI jank)
    if (mounted) {
      setState(() {
        _filterBillsLocally(newQuery);
      });
    }

    // Cancel previous timer
    _searchDebounceTimer?.cancel();

    debugPrint('[DeliveryBook] Search typed: "$newQuery"');

    // Debounce API call - wait 500ms before making API call to backend
    _searchDebounceTimer = Timer(const Duration(milliseconds: 500), () {
      if (mounted && _searchQuery != newQuery) {
        _searchQuery = newQuery;
        debugPrint('[DeliveryBook] Search query finalized: $_searchQuery');
        // Call API search with reset - only refreshes results, not header
        _loadBillsViaAPI(reset: true);
      }
    });
  }

  // Local filtering - instant, no API call
  void _filterBillsLocally(String query) {
    if (query.isEmpty) {
      _filteredBills = List.from(_bills);
    } else {
      final lowerQuery = query.toLowerCase();
      _filteredBills = _bills.where((bill) {
        return bill.acname.toLowerCase().contains(lowerQuery) ||
            bill.billno.toLowerCase().contains(lowerQuery) ||
            bill.area.toLowerCase().contains(lowerQuery) ||
            bill.station.toLowerCase().contains(lowerQuery) ||
            bill.acno.toLowerCase().contains(lowerQuery) ||
            bill.mobile.toLowerCase().contains(lowerQuery);
      }).toList();
    }
    debugPrint('[DeliveryBook] Local filter applied: ${_filteredBills.length}/${_bills.length} bills match "$query"');
  }

  // Load bills via API - only refreshes results container
  Future<void> _loadBillsViaAPI({bool reset = false}) async {
    if (!reset && _isFetching) return;
    final generation = reset ? ++_loadGeneration : _loadGeneration;
    _isFetching = true;
    try {
      final auth = Provider.of<AuthService>(context, listen: false);
      final dio = auth.getDioClient();

      if (reset) {
        _pageNo = 1;
        _bills.clear();
        _hasMore = true;
      }

      List<int> areaIds = [];
      List<int> routeIds = [];

      for (final filter in _apiFilters) {
        final categoryId = filter['id'] as int;
        final items = filter['items'] as List<dynamic>;

        if (categoryId == 2 && items.isNotEmpty) {
          areaIds = items
              .map((e) => e is int ? e : int.tryParse(e.toString()) ?? 0)
              .toList();
        } else if (categoryId == 3 && items.isNotEmpty) {
          routeIds = items
              .map((e) => e is int ? e : int.tryParse(e.toString()) ?? 0)
              .toList();
        }
      }

      // Payload with search query from API
      final payload = jsonEncode({
        'lLicNo': auth.currentUser?.licenseNumber ?? '',
        'luserid':
            auth.currentUser?.mobileNumber ?? auth.currentUser?.userId ?? '',
        'lPageNo': _pageNo,
        'lSize': _pageSize,
        'laid': areaIds,
        'lrtid': routeIds,
        // Pending only, same as _loadBills — [1] returns already-delivered bills.
        'ldeliveryStatus': [0],
        'lSearch': _searchQuery,
        'lExecuteTotalRows': 1,
      });

      debugPrint('[DeliveryBook-API] ===== API SEARCH REQUEST =====');
      debugPrint('[DeliveryBook-API] Endpoint: /getdeleveredbillList');
      debugPrint('[DeliveryBook-API] Search Query: $_searchQuery');
      debugPrint('[DeliveryBook-API] Payload: $payload');
      debugPrint('[DeliveryBook-API] ===================================');

      final headers = {
        'Content-Type': 'application/json',
        'Authorization': auth.getAuthHeader() ?? '',
        'package_name': auth.packageNameHeader,
      };

      final response = await dio.post('/getdeleveredbillList',
          data: payload, options: Options(headers: headers));
      // A newer search/filter/refresh started while this was loading.
      if (generation != _loadGeneration) return;

      debugPrint('[DeliveryBook-API] ===== RAW RESPONSE =====');
      debugPrint('[DeliveryBook-API] Status Code: ${response.statusCode}');
      debugPrint('[DeliveryBook-API] Raw Data: ${response.data}');
      debugPrint('[DeliveryBook-API] ======================');

      String cleanJson = response.data
          .toString()
          .replaceAll(RegExp(r'[\x00-\x1F\x7F]'), '')
          .trim();
      final decoded = jsonDecode(cleanJson);

      final Map<String, dynamic> root =
          decoded is Map<String, dynamic> ? decoded : {};
      final Map<String, dynamic> container =
          root['data'] is Map<String, dynamic>
              ? root['data'] as Map<String, dynamic>
              : root;

      final bool apiSuccess = root['success'] == true ||
          root['Status'] == true ||
          container['Status'] == true;
      if (!apiSuccess) {
        debugPrint('[DeliveryBook-API] ❌ API returned false/null success');
        throw Exception(root['message'] ?? root['Message'] ?? 'Server failure');
      }

      debugPrint('[DeliveryBook-API] ✅ API Search Success detected');

      List rawList = [];
      if (container['data'] is List) {
        rawList = container['data'] as List;
      } else if (container['DBILL'] is List) {
        rawList = container['DBILL'] as List;
      } else if (container['DeliverBills'] is List) {
        rawList = container['DeliverBills'] as List;
      } else if (root['data'] is List) {
        rawList = root['data'] as List;
      }

      debugPrint('[DeliveryBook-API] Total items from API: ${rawList.length}');

      final newBills = rawList.map((e) {
        if (e is Map<String, dynamic>) {
          return DeliveryBill.fromJson(e);
        }
        try {
          final parsed = (e is String)
              ? jsonDecode(e) as Map<String, dynamic>
              : Map<String, dynamic>.from(e);
          return DeliveryBill.fromJson(parsed);
        } catch (ex) {
          debugPrint('[DeliveryBook-API] ❌ Failed to parse: $ex');
          return DeliveryBill(
              acname: 'Unknown',
              address: 'NA',
              mobile: 'NA',
              billno: 'NA',
              billdate: 'NA',
              billamt: 0.0,
              item: 0,
              qty: 0,
              station: 'NA',
              acno: 'NA',
              remark: 'NA',
              area: 'NA',
              route: 'NA',
              statusName: 'NA',
              status: 'NA',
              keyno: 'NA',
              latitude: null,
              longitude: null);
        }
      }).toList();

      debugPrint('[DeliveryBook-API] Parsed ${newBills.length} bills from API search');

      // Only update the results container, NOT the header
      if (mounted) {
        setState(() {
          _addNewBills(newBills);
          _filteredBills = _bills;  // Show all API results

          _hasMore = newBills.length >= _pageSize;
          if (_hasMore) _pageNo++;
          _isLoading = false;

          debugPrint('[DeliveryBook-API] Results container updated: ${_filteredBills.length} bills');
        });
      }
    } catch (e) {
      if (generation != _loadGeneration) return;
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Search error: $e')),
        );
        setState(() => _isLoading = false);
      }
      debugPrint('[DeliveryBook-API] ❌ Error: $e');
    } finally {
      if (generation == _loadGeneration) _isFetching = false;
    }
  }

  /// Appends only bills not already in the list (keyed on keyno, falling back
  /// to billno), so a page that arrives twice can never show twice.
  void _addNewBills(List<DeliveryBill> newBills) {
    String keyOf(DeliveryBill b) =>
        (b.keyno.isNotEmpty && b.keyno != 'NA') ? 'k:${b.keyno}' : 'b:${b.billno}';
    final seen = _bills.map(keyOf).toSet();
    for (final bill in newBills) {
      if (seen.add(keyOf(bill))) _bills.add(bill);
    }
  }

  // --- API LOADING LOGIC ---
  Future<void> _loadBills({bool reset = false}) async {
    // A page is already loading: don't request (and append) the same page again.
    if (!reset && _isFetching) return;
    final generation = reset ? ++_loadGeneration : _loadGeneration;
    _isFetching = true;

    if (reset) {
      if (mounted) {
        setState(() {
          _isLoading = true;
          _bills.clear();
          _filteredBills.clear();
          _pageNo = 1;
          _hasMore = true;
        });
      }
    }

    try {
      final auth = Provider.of<AuthService>(context, listen: false);
      final dio = auth.getDioClient();

      List<int> areaIds = [];
      List<int> routeIds = [];

      for (final filter in _apiFilters) {
        final categoryId = filter['id'] as int;
        final items = filter['items'] as List<dynamic>;

        if (categoryId == 2 && items.isNotEmpty) {
          areaIds = items
              .map((e) => e is int ? e : int.tryParse(e.toString()) ?? 0)
              .toList();
        } else if (categoryId == 3 && items.isNotEmpty) {
          routeIds = items
              .map((e) => e is int ? e : int.tryParse(e.toString()) ?? 0)
              .toList();
        }
      }

      // Payload with search query
      final payload = jsonEncode({
        'lLicNo': auth.currentUser?.licenseNumber ?? '',
        'luserid':
        auth.currentUser?.mobileNumber ?? auth.currentUser?.userId ?? '',
        'lPageNo': _pageNo,
        'lSize': _pageSize,
        'laid': areaIds,
        'lrtid': routeIds,
        'ldeliveryStatus': [0],
        'lSearch': _searchQuery,
        'lExecuteTotalRows': 1,
      });

      debugPrint('[DeliveryBook] ===== API REQUEST =====');
      debugPrint('[DeliveryBook] Endpoint: /getdeleveredbillList');
      debugPrint('[DeliveryBook] Payload: $payload');
      debugPrint('[DeliveryBook] License: ${auth.currentUser?.licenseNumber}');
      debugPrint('[DeliveryBook] UserId: ${auth.currentUser?.mobileNumber}');
      debugPrint('[DeliveryBook] Page: $_pageNo, Size: $_pageSize');
      debugPrint('[DeliveryBook] Search Query: $_searchQuery');
      debugPrint('[DeliveryBook] Area IDs: $areaIds');
      debugPrint('[DeliveryBook] Route IDs: $routeIds');
      debugPrint('[DeliveryBook] ========================');

      final headers = {
        'Content-Type': 'application/json',
        'Authorization': auth.getAuthHeader() ?? '',
        'package_name': auth.packageNameHeader,
      };

      final response = await dio.post('/getdeleveredbillList',
          data: payload, options: Options(headers: headers));
      // A newer search/filter/refresh started while this was loading.
      if (generation != _loadGeneration) return;

      debugPrint('[DeliveryBook] ===== RAW RESPONSE =====');
      debugPrint('[DeliveryBook] Status Code: ${response.statusCode}');
      debugPrint('[DeliveryBook] Raw Data: ${response.data}');
      debugPrint('[DeliveryBook] ========================');

      String cleanJson = response.data
          .toString()
          .replaceAll(RegExp(r'[\x00-\x1F\x7F]'), '')
          .trim();
      final decoded = jsonDecode(cleanJson);

      debugPrint('[DeliveryBook] ===== DECODED RESPONSE =====');
      debugPrint('[DeliveryBook] Decoded: $decoded');
      debugPrint('[DeliveryBook] Decoded Type: ${decoded.runtimeType}');
      debugPrint('[DeliveryBook] ============================');

      final Map<String, dynamic> root =
      decoded is Map<String, dynamic> ? decoded : {};
      final Map<String, dynamic> container =
      root['data'] is Map<String, dynamic>
          ? root['data'] as Map<String, dynamic>
          : root;

      debugPrint('[DeliveryBook] ===== PARSED DATA =====');
      debugPrint('[DeliveryBook] Root Keys: ${root.keys.toList()}');
      debugPrint('[DeliveryBook] Container Keys: ${container.keys.toList()}');
      debugPrint('[DeliveryBook] Success: ${root['success']}');
      debugPrint('[DeliveryBook] Status: ${root['Status']}');
      debugPrint('[DeliveryBook] Message: ${root['message']}');
      debugPrint('[DeliveryBook] =======================');

      final bool apiSuccess = root['success'] == true ||
          root['Status'] == true ||
          container['Status'] == true;
      if (!apiSuccess) {
        debugPrint('[DeliveryBook] ❌ API returned false/null success');
        throw Exception(root['message'] ?? root['Message'] ?? 'Server failure');
      }

      debugPrint('[DeliveryBook] ✅ API Success detected');

      List rawList = [];
      if (container['data'] is List) {
        rawList = container['data'] as List;
        debugPrint('[DeliveryBook] Found data in container[data]');
      } else if (container['DBILL'] is List) {
        rawList = container['DBILL'] as List;
        debugPrint('[DeliveryBook] Found data in container[DBILL]');
      } else if (container['DeliverBills'] is List) {
        rawList = container['DeliverBills'] as List;
        debugPrint('[DeliveryBook] Found data in container[DeliverBills]');
      } else if (root['data'] is List) {
        rawList = root['data'] as List;
        debugPrint('[DeliveryBook] Found data in root[data]');
      } else {
        debugPrint('[DeliveryBook] ❌ No valid data list found!');
        debugPrint('[DeliveryBook] Container type: ${container.runtimeType}');
        debugPrint('[DeliveryBook] Root[data] type: ${root['data'].runtimeType}');
      }

      debugPrint('[DeliveryBook] Total items from API: ${rawList.length}');

      final newBills = rawList.map((e) {
        if (e is Map<String, dynamic>) {
          final bill = DeliveryBill.fromJson(e);
          debugPrint('[DeliveryBook] ✓ Parsed bill: ${bill.acname} (${bill.billno})');
          return bill;
        }
        try {
          final parsed = (e is String)
              ? jsonDecode(e) as Map<String, dynamic>
              : Map<String, dynamic>.from(e);
          final bill = DeliveryBill.fromJson(parsed);
          debugPrint('[DeliveryBook] ✓ Parsed bill from string: ${bill.acname}');
          return bill;
        } catch (ex) {
          debugPrint('[DeliveryBook] ❌ Failed to parse bill: $ex');
          return DeliveryBill(
              acname: 'Unknown',
              address: 'NA',
              mobile: 'NA',
              billno: 'NA',
              billdate: 'NA',
              billamt: 0.0,
              item: 0,
              qty: 0,
              station: 'NA',
              acno: 'NA',
              remark: 'NA',
              area: 'NA',
              route: 'NA',
              statusName: 'NA',
              status: 'NA',
              keyno: 'NA',
              latitude: null,
              longitude: null);
        }
      }).toList();

      debugPrint('[DeliveryBook] ===== PARSING RESULTS =====');
      debugPrint('[DeliveryBook] Successfully parsed: ${newBills.length} bills');
      debugPrint('[DeliveryBook] =============================');

      if (mounted) {
        setState(() {
          debugPrint('[DeliveryBook] Adding ${newBills.length} bills to _bills (current size: ${_bills.length})');
          _addNewBills(newBills);
          debugPrint('[DeliveryBook] _bills size after add: ${_bills.length}');

          // SORTING
          if (_sortByLocation) {
            _bills.sort((a, b) {
              final areaCompare = a.area.compareTo(b.area);
              if (areaCompare != 0) return areaCompare;
              return a.acname.compareTo(b.acname);
            });
            debugPrint('[DeliveryBook] Sorted by location');
          } else {
            _bills.sort((a, b) => a.acname.compareTo(b.acname));
            debugPrint('[DeliveryBook] Sorted by name');
          }

          // FILTER: Don't filter by status - show all bills returned by API
          debugPrint('[DeliveryBook] NOT filtering - showing all ${_bills.length} bills');
          _filteredBills = _bills;  // Show all bills, don't filter

          debugPrint('[DeliveryBook] ===== FINAL RESULTS =====');
          debugPrint('[DeliveryBook] Total _bills: ${_bills.length}');
          debugPrint('[DeliveryBook] Filtered _filteredBills: ${_filteredBills.length}');
          debugPrint('[DeliveryBook] _hasMore: $_hasMore (newBills.length=${newBills.length} >= _pageSize=$_pageSize)');
          debugPrint('[DeliveryBook] =======================');

          _hasMore = newBills.length >= _pageSize;
          if (_hasMore) _pageNo++;
          _isLoading = false;
        });
      }
    } catch (e) {
      debugPrint('[DeliveryBook] ❌ ERROR in _loadBills: $e');
      if (generation != _loadGeneration) return;
      if (mounted) {
        setState(() => _isLoading = false);
        if (_bills.isEmpty) {
          ScaffoldMessenger.of(context)
              .showSnackBar(SnackBar(content: Text("Error: ${e.toString()}")));
        }
      }
    } finally {
      if (generation == _loadGeneration) _isFetching = false;
    }
  }

  TaskStatus _statusFromBill(DeliveryBill bill) {
    final raw =
    (bill.statusName != 'NA' ? bill.statusName : bill.status).toLowerCase();
    if (raw.contains('return')) return TaskStatus.returnTask;
    if (raw.contains('deliver') ||
        raw.contains('done') ||
        raw.contains('complete')) return TaskStatus.done;
    if (raw == '1') return TaskStatus.done;
    if (raw == '2') return TaskStatus.returnTask;
    // Anything else is Pending
    return TaskStatus.pending;
  }

  Future<void> _openFilterPage() async {
    final result = await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (context) => DeliveryFilterPage(
          initialSelectedFilters: _apiFilters,
        ),
      ),
    );

    if (result != null && result is List<Map<String, dynamic>>) {
      setState(() {
        _apiFilters = result;
      });
      _loadBills(reset: true);
    }
  }

  // --- SIMPLE BUILD METHOD ---
  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    if (_isLoading && _bills.isEmpty) {
      return Scaffold(
        backgroundColor: colorScheme.surface,
        body: const Center(child: CircularProgressIndicator()),
      );
    }

    final bool hasActiveFilters = _apiFilters.isNotEmpty;

    return Scaffold(
      backgroundColor: const Color(0xFFF5F5F5),
      appBar: AppBar(
        title: const Text(
          'ASSIGNED DELIVERIES',
          style: TextStyle(fontWeight: FontWeight.w700, fontSize: 20),
        ),
        centerTitle: true,
        backgroundColor: Branding.primary,
        scrolledUnderElevation: 0,
        leading: IconButton(
          icon: const Icon(Icons.arrow_back_ios_new_rounded, size: 22, color: Colors.white),
          onPressed: () => Navigator.pop(context),
        ),
        actions: [
          Stack(
            alignment: Alignment.center,
            children: [
              IconButton(
                icon: const Icon(Icons.tune, color: Colors.white),
                onPressed: _openFilterPage,
                tooltip: 'Filters',
              ),
              if (hasActiveFilters)
                Positioned(
                  right: 12,
                  top: 12,
                  child: Container(
                    width: 8,
                    height: 8,
                    decoration: const BoxDecoration(
                      color: Colors.red,
                      shape: BoxShape.circle,
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(width: 8),
        ],
      ),
      body: Column(
        children: [
          // Search Bar
          Padding(
            padding: const EdgeInsets.all(16),
            child: TextField(
              controller: _searchController,
              decoration: InputDecoration(
                hintText: 'Search deliveries (Account, Bill No, Area)...',
                hintStyle: TextStyle(
                  fontSize: 14,
                  color: colorScheme.onSurfaceVariant,
                ),
                prefixIcon: Icon(
                  Icons.search,
                  color: Branding.secondary,
                  size: 20,
                ),
                suffixIcon: _searchQuery.isNotEmpty
                    ? IconButton(
                        icon: Icon(Icons.clear, color: Branding.secondary),
                        onPressed: () {
                          _searchController.clear();
                          if (mounted) {
                            setState(() {
                              _searchQuery = '';
                              _filterBillsLocally('');
                            });
                          }
                          _searchDebounceTimer?.cancel();
                          // Call API to fetch all bills without search filter
                          _loadBillsViaAPI(reset: true);
                        },
                      )
                    : null,
                filled: true,
                fillColor: colorScheme.surfaceContainerHighest,
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                  borderSide: BorderSide.none,
                ),
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 12,
                ),
              ),
              style: TextStyle(
                fontSize: 14,
                color: colorScheme.onSurface,
              ),
            ),
          ),
          // Bills List
          Expanded(
            child: _filteredBills.isEmpty
                ? _buildEmptyState(colorScheme)
                : ListView.builder(
              controller: _scrollController,
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
              itemCount: _filteredBills.length +
                  (_hasMore && _filteredBills.isNotEmpty ? 1 : 0),
              itemBuilder: (context, index) {
                if (index == _filteredBills.length) {
                  return _filteredBills.isNotEmpty && _isLoading && _hasMore
                      ? const Center(
                    child: Padding(
                      padding: EdgeInsets.all(24),
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                  )
                      : const SizedBox.shrink();
                }
                return _buildModernTaskCard(
                    _filteredBills[index], index + 1, colorScheme);
              },
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildModernTaskCard(
      DeliveryBill bill, int index, ColorScheme colorScheme) {
    // Styling constants
    final statusBgColor = const Color(0xFFFFF8E1); // Light Amber
    final statusTextColor = const Color(0xFFEF6C00); // Dark Orange
    final typeColor = const Color(0xFF1A237E);

    return Container(
      margin: const EdgeInsets.only(bottom: 16),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(12),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.05),
            blurRadius: 8,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: Column(
        children: [
          // Card Header
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
            decoration: BoxDecoration(
              color: const Color(0xFFFAFAFA),
              borderRadius: const BorderRadius.only(
                topLeft: Radius.circular(12),
                topRight: Radius.circular(12),
              ),
              border: Border(
                bottom: BorderSide(color: Colors.grey.shade200),
              ),
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Row(
                  children: [
                    Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 8, vertical: 4),
                      decoration: BoxDecoration(
                        color: typeColor.withValues(alpha: 0.1),
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Text(
                        "#$index",
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                          color: typeColor,
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Text(
                      bill.billdate != 'NA' ? bill.billdate : '',
                      style: TextStyle(
                        fontSize: 12,
                        color: colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
                Container(
                  padding:
                  const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                  decoration: BoxDecoration(
                    color: statusBgColor,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Text(
                    "PENDING",
                    style: TextStyle(
                      color: statusTextColor,
                      fontWeight: FontWeight.bold,
                      fontSize: 10,
                      letterSpacing: 0.5,
                    ),
                  ),
                )
              ],
            ),
          ),

          // Card Body
          Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  bill.acname,
                  style: const TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.bold,
                    color: Color(0xFF212121),
                  ),
                ),
                const SizedBox(height: 8),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Icon(Icons.location_on_outlined,
                        size: 16, color: Color(0xFF757575)),
                    const SizedBox(width: 4),
                    Expanded(
                      child: Text(
                        '${bill.area != 'NA' ? bill.area : ''} ${bill.area != 'NA' && bill.station != 'NA' ? '•' : ''} ${bill.station != 'NA' ? bill.station : ''}',
                        style: const TextStyle(
                          fontSize: 13,
                          color: Color(0xFF616161),
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                // Area and Route information
                Row(
                  children: [
                    // Area
                    Expanded(
                      child: RichText(
                        text: TextSpan(
                          children: [
                            const TextSpan(
                              text: 'Area: ',
                              style: TextStyle(
                                fontSize: 12,
                                color: Color(0xFF757575),
                                fontWeight: FontWeight.w500,
                              ),
                            ),
                            TextSpan(
                              text: bill.area != 'NA' ? bill.area : 'N/A',
                              style: const TextStyle(
                                fontSize: 12,
                                color: Color(0xFF212121),
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    // Route
                    Expanded(
                      child: RichText(
                        text: TextSpan(
                          children: [
                            const TextSpan(
                              text: 'Route: ',
                              style: TextStyle(
                                fontSize: 12,
                                color: Color(0xFF757575),
                                fontWeight: FontWeight.w500,
                              ),
                            ),
                            TextSpan(
                              text: bill.route != 'NA' ? bill.route : 'N/A',
                              style: const TextStyle(
                                fontSize: 12,
                                color: Color(0xFF212121),
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 16),
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: const Color(0xFFF5F7FA),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      _buildInfoItem("Bill No", bill.billno, false),
                      Container(width: 1, height: 24, color: Colors.grey[300]),
                      _buildInfoItem("Amount",
                          "₹${bill.billamt.toStringAsFixed(0)}", true),
                      Container(width: 1, height: 24, color: Colors.grey[300]),
                      _buildInfoItem("Items", "${bill.item}", false),
                    ],
                  ),
                ),
              ],
            ),
          ),

          // Actions
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
            child: SizedBox(
              width: double.infinity,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  SizedBox(
                    width: 48,
                    height: 48,
                    child: OutlinedButton(
                      onPressed: (bill.latitude != null && bill.longitude != null &&
                                   bill.latitude!.trim().isNotEmpty && bill.longitude!.trim().isNotEmpty)
                          ? () => _openMapsNavigation(bill)
                          : null,
                      style: OutlinedButton.styleFrom(
                        padding: EdgeInsets.zero,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12),
                        ),
                        side: BorderSide(
                            color: (bill.latitude != null && bill.longitude != null &&
                                    bill.latitude!.trim().isNotEmpty && bill.longitude!.trim().isNotEmpty)
                                ? Branding.secondary
                                : Colors.grey.shade200,
                            width: 1.5),
                        foregroundColor: (bill.latitude != null && bill.longitude != null &&
                                         bill.latitude!.trim().isNotEmpty && bill.longitude!.trim().isNotEmpty)
                            ? Branding.secondary
                            : Colors.grey.shade400,
                      ),
                      child: const Icon(Icons.near_me_outlined, size: 20),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: SizedBox(
                      height: 48,
                      child: ElevatedButton.icon(
                        onPressed: () => _navigateToDetails(bill),
                        style: ElevatedButton.styleFrom(
                          backgroundColor: Branding.secondary,
                          foregroundColor: Colors.white,
                          elevation: 0,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(12),
                          ),
                        ),
                        icon: const Icon(Icons.check_circle_outline, size: 20),
                        label: const Text(
                          "Mark Delivered",
                          style: TextStyle(
                              fontWeight: FontWeight.bold, fontSize: 13),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildInfoItem(String label, String value, bool isAmount) {
    return Expanded(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Text(
            label.toUpperCase(),
            style: TextStyle(
              fontSize: 10,
              fontWeight: FontWeight.w600,
              color: Colors.grey[600],
              letterSpacing: 0.5,
            ),
          ),
          const SizedBox(height: 2),
          Text(
            value,
            style: TextStyle(
              fontSize: 14,
              fontWeight: FontWeight.w800,
              color: isAmount ? const Color(0xFF1A237E) : Colors.black87,
            ),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ],
      ),
    );
  }

  Widget _buildEmptyState(ColorScheme colorScheme) {
    return Center(
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(Icons.assignment_turned_in_outlined,
              size: 56, color: Colors.grey[400]),
          const SizedBox(height: 16),
          Text("No pending tasks",
              style: TextStyle(
                  fontSize: 18,
                  color: Colors.grey[800],
                  fontWeight: FontWeight.bold)),
          const SizedBox(height: 8),
          Text("You're all caught up!",
              style: TextStyle(fontSize: 14, color: Colors.grey[600])),
        ],
      ),
    );
  }

  Future<void> _openMapsNavigation(DeliveryBill bill) async {
    try {
      debugPrint('[DeliveryBook] _openMapsNavigation called for: ${bill.acname}');
      debugPrint('[DeliveryBook] Latitude: ${bill.latitude}, Longitude: ${bill.longitude}');

      // Check if coordinates are available
      if (bill.latitude == null || bill.longitude == null) {
        debugPrint('[DeliveryBook] Latitude or longitude is null');
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('Location coordinates not available'),
              backgroundColor: Colors.red,
            ),
          );
        }
        return;
      }

      final lat = bill.latitude!.trim();
      final lng = bill.longitude!.trim();

      debugPrint('[DeliveryBook] Trimmed Latitude: "$lat", Longitude: "$lng"');

      if (lat.isEmpty || lng.isEmpty) {
        debugPrint('[DeliveryBook] Latitude or longitude is empty after trim');
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('Location coordinates not available'),
              backgroundColor: Colors.red,
            ),
          );
        }
        return;
      }

      debugPrint('[DeliveryBook] Opening Google Maps with coordinates: $lat, $lng');

      // Try multiple URL schemes for Google Maps
      final urlSchemes = [
        'google.navigation:q=$lat,$lng&mode=d',  // Google Maps navigation
        'geo:$lat,$lng',                          // Geo URI
        'https://www.google.com/maps/@$lat,$lng,17z', // Web fallback
      ];

      for (final urlScheme in urlSchemes) {
        try {
          debugPrint('[DeliveryBook] Attempting to launch: $urlScheme');
          final uri = Uri.parse(urlScheme);
          debugPrint('[DeliveryBook] Parsed URI: ${uri.toString()}');
          await launchUrl(uri, mode: LaunchMode.externalApplication);
          debugPrint('[DeliveryBook] Successfully launched maps');
          return;
        } catch (e) {
          debugPrint('[DeliveryBook] Failed with scheme: $urlScheme, error: $e');
          continue;
        }
      }

      // All schemes failed
      debugPrint('[DeliveryBook] All URL schemes failed for coordinates');
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Could not open Google Maps. Please check if it is installed.'),
            backgroundColor: Colors.red,
          ),
        );
      }
    } catch (e) {
      debugPrint('[DeliveryBook] Unexpected error opening maps: $e');
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Error: ${e.toString()}'),
            backgroundColor: Colors.red,
          ),
        );
      }
    }
  }

  void _navigateToDetails(DeliveryBill bill) {
    DateTime billDate = DateTime.now();
    if (bill.billdate != "NA") {
      try {
        final parts = bill.billdate.split('/');
        if (parts.length == 3) {
          final day = int.tryParse(parts[0]);
          final monthStr = parts[1].toLowerCase();
          final year = int.tryParse(parts[2]);
          final monthMap = {
            'jan': 1, 'feb': 2, 'mar': 3, 'apr': 4, 'may': 5, 'jun': 6,
            'jul': 7, 'aug': 8, 'sep': 9, 'oct': 10, 'nov': 11, 'dec': 12,
            'january': 1, 'february': 2, 'march': 3, 'april': 4,
            'june': 6, 'july': 7, 'august': 8, 'september': 9,
            'october': 10, 'november': 11, 'december': 12
          };
          final month = monthMap[monthStr];
          if (day != null && month != null && year != null) {
            billDate = DateTime(year, month, day);
          }
        }
      } catch (_) {
        try {
          billDate = DateTime.parse(bill.billdate);
        } catch (_) {}
      }
    }

    Navigator.of(context).push(MaterialPageRoute(
      builder: (context) => MarkDeliveredPage(
        task: DeliveryTask(
          id: bill.keyno,
          type: TaskType.delivery,
          status: _statusFromBill(bill),
          partyName: bill.acname,
          partyId: bill.acno,
          station: bill.station,
          billNo: bill.billno,
          billDate: billDate,
          billAmount: bill.billamt,
          itemCount: bill.item,
          area: bill.area == "NA" ? "" : bill.area,
          latitude: bill.latitude != null ? double.tryParse(bill.latitude!) : null,
          longitude: bill.longitude != null ? double.tryParse(bill.longitude!) : null,
          paymentType: PaymentType.cash,
          mobile: bill.mobile == "NA" ? null : bill.mobile,
        ),
      ),
    )).then((result) {
      // When MarkDeliveredPage returns true (delivery was marked successfully),
      // refresh the delivery list
      if (result == true) {
        debugPrint('[DeliveryBook] Delivery marked successfully, refreshing list...');
        _loadBills(reset: true);
      }
    });
  }
}

// --- DATA MODEL (Unchanged) ---
class DeliveryBill {
  final String acname, billno, billdate, acno, mobile, station;
  final String address, remark, area, route, statusName, status;
  final String keyno;
  final double billamt;
  final int item, qty;
  final String? latitude;
  final String? longitude;

  DeliveryBill({
    required this.acname,
    required this.address,
    required this.mobile,
    required this.billno,
    required this.billdate,
    required this.billamt,
    required this.item,
    required this.qty,
    required this.station,
    required this.acno,
    required this.remark,
    required this.area,
    required this.route,
    required this.statusName,
    required this.status,
    required this.keyno,
    this.latitude,
    this.longitude,
  });

  factory DeliveryBill.fromJson(Map<String, dynamic> json) {
    String str(String key) {
      final val = json[key];
      if (val == null) return 'NA';
      final s = val.toString().trim();
      if (s.toLowerCase() == 'null' || s.isEmpty) return 'NA';
      return s;
    }

    double dbl(String key) {
      if (json[key] == null) return 0.0;
      return double.tryParse(json[key].toString()) ?? 0.0;
    }

    int integer(String key) {
      final v = json[key];
      if (v == null) return 0;
      if (v is int) return v;
      if (v is double) return v.toInt();
      final s = v.toString();
      final i = int.tryParse(s);
      if (i != null) return i;
      final d = double.tryParse(s);
      if (d != null) return d.toInt();
      return 0;
    }

    List<String> validAddrParts = [];
    if (json['address1'] != null)
      validAddrParts.add(json['address1'].toString());
    if (json['address2'] != null)
      validAddrParts.add(json['address2'].toString());
    if (json['address3'] != null)
      validAddrParts.add(json['address3'].toString());

    String fullAddress =
    validAddrParts.where((s) => s.trim().isNotEmpty).join(', ');
    if (fullAddress.isEmpty) fullAddress = "NA";

    String? strNullable(String key) {
      final val = json[key];
      if (val == null) return null;
      final s = val.toString().trim();
      if (s.isEmpty || s.toLowerCase() == 'null') return null;
      return s;
    }

    return DeliveryBill(
      acname: str('acname'),
      address: fullAddress,
      mobile: str('mobile'),
      billno: str('billno'),
      billdate: str('billdate'),
      billamt: dbl('billamt'),
      item: integer('item'),
      qty: integer('qty'),
      station: str('station'),
      acno: str('acno'),
      remark: str('remark'),
      area: str('area'),
      route: str('route'),
      statusName: str('stausname'),
      status: str('status'),
      keyno: str('keyno'),
      latitude: strNullable('latitude'),
      longitude: strNullable('longitude'),
    );
  }
}







