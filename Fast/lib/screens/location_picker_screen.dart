import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:geolocator/geolocator.dart';
import 'package:latlong2/latlong.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../services/location_service.dart';
import '../utils/constants.dart';

class LocationPickerScreen extends StatefulWidget {
  final LatLng? initialPoint;
  final LatLng? customerLocation;
  final String? orderId;
  final String? courierId;
  final String? initialAddress;
  final bool showCourierLive;

  const LocationPickerScreen({
    super.key,
    this.initialPoint,
    this.customerLocation,
    this.orderId,
    this.courierId,
    this.initialAddress,
    this.showCourierLive = true,
  });

  @override
  State<LocationPickerScreen> createState() => _LocationPickerScreenState();
}

class _LocationPickerScreenState extends State<LocationPickerScreen> {
  static const LatLng _taizCenter = LatLng(13.5795, 44.0209);
  final MapController _mapController = MapController();
  final LocationService _locationService = LocationService();

  static const List<String> _tileUrls = [
    'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
    'https://a.basemaps.cartocdn.com/rastertiles/voyager/{z}/{x}/{y}.png',
    'https://server.arcgisonline.com/ArcGIS/rest/services/World_Street_Map/MapServer/tile/{z}/{y}/{x}',
  ];

  int _tileUrlIndex = 0;
  int _tileErrorStreak = 0;
  Key _tileLayerKey = const ValueKey('picker_tile_0');

  LatLng? _selectedPoint;
  LatLng? _customerPoint;
  LatLng? _courierLocation;
  String? _resolvedCourierId;
  bool _followCourier = false;

  RealtimeChannel? _courierChannel;
  Timer? _courierPollTimer;

  bool _gettingLocation = false;
  String? _error;

  // 📝 حقل إدخال العنوان النصي الإضافي للتوافق الكامل مع سلة الطلبات
  final TextEditingController _addressController = TextEditingController();
  final FocusNode _addressFocus = FocusNode();

  @override
  void initState() {
    super.initState();
    final parsedFromAddress = _extractLatLngFromText(widget.initialAddress);
    _customerPoint =
        widget.customerLocation ?? widget.initialPoint ?? parsedFromAddress;
    _selectedPoint = _customerPoint ?? _taizCenter;
    _resolvedCourierId = widget.courierId;

    if (widget.initialAddress != null &&
        widget.initialAddress!.trim().isNotEmpty) {
      final cleanedInitial = widget.initialAddress!
          .replaceAll(RegExp(r'\(الإحداثيات:.*?\)'), '')
          .trim();
      if (cleanedInitial.isNotEmpty) {
        _addressController.text = cleanedInitial;
      }
    }

    if (widget.showCourierLive) {
      unawaited(_initLiveTracking());
    }
  }

  @override
  void dispose() {
    _courierPollTimer?.cancel();
    if (_courierChannel != null) {
      unawaited(Supabase.instance.client.removeChannel(_courierChannel!));
    }
    _addressController.dispose();
    _addressFocus.dispose();
    _mapController.dispose();
    super.dispose();
  }

  LatLng? _extractLatLng(Map<String, dynamic> row) {
    final rawLat = row['lat'] ??
        row['latitude'] ??
        row['courier_lat'] ??
        row['customer_lat'];
    final rawLng = row['lng'] ??
        row['lon'] ??
        row['longitude'] ??
        row['courier_lng'] ??
        row['customer_lng'];

    final lat = double.tryParse(rawLat?.toString() ?? '');
    final lng = double.tryParse(rawLng?.toString() ?? '');
    if (lat != null && lng != null && lat != 0.0 && lng != 0.0) {
      return LatLng(lat, lng);
    }
    return null;
  }

  LatLng? _extractLatLngFromText(String? text) {
    if (text == null || text.isEmpty) return null;
    final match = RegExp(
      r'\(\s*([+-]?\d+(?:\.\d+)?)\s*,\s*([+-]?\d+(?:\.\d+)?)\s*\)',
    ).firstMatch(text);
    if (match != null) {
      final lat = double.tryParse(match.group(1) ?? '');
      final lng = double.tryParse(match.group(2) ?? '');
      if (lat != null && lng != null && lat != 0.0 && lng != 0.0) {
        return LatLng(lat, lng);
      }
    }
    return null;
  }

  Future<void> _initLiveTracking() async {
    final orderId = widget.orderId?.trim();
    if (orderId != null && orderId.isNotEmpty) {
      await _syncOrderDetailsFromSupabase(orderId);
    }

    await _fetchLiveCourierLocation();

    final hasFilter = (orderId != null && orderId.isNotEmpty) ||
        (_resolvedCourierId != null && _resolvedCourierId!.trim().isNotEmpty);
    if (!hasFilter) return;

    final channelName =
        'picker_courier_live_${orderId ?? _resolvedCourierId ?? 'default'}';
    _courierChannel = Supabase.instance.client
        .channel(channelName)
        .onPostgresChanges(
          event: PostgresChangeEvent.all,
          schema: 'public',
          table: 'courier_locations',
          callback: (payload) {
            final record = payload.newRecord;
            if (record.isEmpty) return;

            final recOrderId = record['order_id']?.toString().trim();
            final recCourierId = record['courier_id']?.toString().trim();

            final matchesOrder =
                orderId != null && orderId.isNotEmpty && recOrderId == orderId;
            final matchesCourier = _resolvedCourierId != null &&
                _resolvedCourierId!.trim().isNotEmpty &&
                recCourierId == _resolvedCourierId!.trim();

            if (matchesOrder || matchesCourier) {
              final point = _extractLatLng(record);
              if (point != null && mounted) {
                setState(() {
                  _courierLocation = point;
                });
                if (_followCourier) {
                  _mapController.move(point, _mapController.camera.zoom);
                }
              }
            }
          },
        )
        .subscribe();

    _courierPollTimer?.cancel();
    _courierPollTimer = Timer.periodic(
      const Duration(seconds: 6),
      (_) => unawaited(_fetchLiveCourierLocation()),
    );
  }

  Future<void> _syncOrderDetailsFromSupabase(String orderId) async {
    try {
      final orderRow = await Supabase.instance.client
          .from('orders')
          .select()
          .eq('id', orderId)
          .maybeSingle();

      if (orderRow == null || !mounted) return;

      final orderCourierId = orderRow['courier_id']?.toString().trim();
      if ((_resolvedCourierId == null || _resolvedCourierId!.isEmpty) &&
          orderCourierId != null &&
          orderCourierId.isNotEmpty) {
        _resolvedCourierId = orderCourierId;
      }

      final addrText = orderRow['address']?.toString();
      final orderLatLng =
          _extractLatLng(orderRow) ?? _extractLatLngFromText(addrText);

      if (orderLatLng != null) {
        setState(() {
          _customerPoint = orderLatLng;
          if (widget.initialPoint == null && widget.customerLocation == null) {
            _selectedPoint = orderLatLng;
          }
        });
        if (widget.initialPoint == null && widget.customerLocation == null) {
          _mapController.move(orderLatLng, 16.0);
        }
      }

      if (_addressController.text.trim().isEmpty &&
          addrText != null &&
          addrText.trim().isNotEmpty) {
        final cleanAddr = addrText
            .replaceAll(RegExp(r'\(الإحداثيات:.*?\)'), '')
            .trim();
        if (cleanAddr.isNotEmpty) {
          _addressController.text = cleanAddr;
        }
      }
    } catch (_) {}
  }

  Future<void> _fetchLiveCourierLocation() async {
    final orderId = widget.orderId?.trim();
    final courierId = _resolvedCourierId?.trim();

    if ((orderId == null || orderId.isEmpty) &&
        (courierId == null || courierId.isEmpty)) {
      return;
    }

    try {
      List<dynamic> rows;
      try {
        var query = Supabase.instance.client.from('courier_locations').select();
        if (orderId != null && orderId.isNotEmpty) {
          query = query.eq('order_id', orderId);
        } else if (courierId != null && courierId.isNotEmpty) {
          query = query.eq('courier_id', courierId);
        }
        rows = await query.order('updated_at', ascending: false).limit(1);
      } catch (_) {
        var fallbackQuery =
            Supabase.instance.client.from('courier_locations').select();
        if (orderId != null && orderId.isNotEmpty) {
          fallbackQuery = fallbackQuery.eq('order_id', orderId);
        } else if (courierId != null && courierId.isNotEmpty) {
          fallbackQuery = fallbackQuery.eq('courier_id', courierId);
        }
        rows = await fallbackQuery.limit(1);
      }

      if (rows.isNotEmpty && mounted) {
        final first = Map<String, dynamic>.from(rows.first as Map);
        final point = _extractLatLng(first);
        if (point != null) {
          setState(() {
            _courierLocation = point;
          });
          if (_followCourier) {
            _mapController.move(point, _mapController.camera.zoom);
          }
        }
      }
    } catch (_) {}
  }

  String _formatDistanceToCourier() {
    if (_courierLocation == null) return '';
    final targetCustomer = _customerPoint ?? _selectedPoint;
    if (targetCustomer == null) return '';

    final meters = const Distance().as(
      LengthUnit.Meter,
      _courierLocation!,
      targetCustomer,
    );

    if (meters < 1000) {
      return '${meters.round()} م';
    }
    return '${(meters / 1000).toStringAsFixed(1)} كم';
  }

  void _focusBetweenCustomerAndCourier() {
    final targetCustomer = _customerPoint ?? _selectedPoint;
    if (_courierLocation == null && targetCustomer != null) {
      _mapController.move(targetCustomer, 16.5);
      return;
    }
    if (_courierLocation != null && targetCustomer == null) {
      _mapController.move(_courierLocation!, 16.5);
      return;
    }
    if (_courierLocation != null && targetCustomer != null) {
      final bounds = LatLngBounds.fromPoints([
        _courierLocation!,
        targetCustomer,
      ]);
      _mapController.fitCamera(
        CameraFit.bounds(
          bounds: bounds,
          padding: const EdgeInsets.all(65),
        ),
      );
    }
  }

  void _handleTileError(TileImage tile, Object error, StackTrace? stackTrace) {
    _tileErrorStreak++;
    if (_tileErrorStreak >= 4 && _tileUrlIndex + 1 < _tileUrls.length) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        setState(() {
          _tileUrlIndex++;
          _tileErrorStreak = 0;
          _tileLayerKey = ValueKey('picker_tile_$_tileUrlIndex');
        });
      });
    }
  }

  Future<void> _useGps() async {
    setState(() {
      _gettingLocation = true;
      _error = null;
      _followCourier = false;
    });
    try {
      final position = await _locationService.getCurrentPosition();
      final point = LatLng(position.latitude, position.longitude);
      if (!mounted) return;
      setState(() {
        _selectedPoint = point;
        _customerPoint ??= point;
      });
      _mapController.move(point, 16.5);
    } catch (error) {
      try {
        final lastKnown = await Geolocator.getLastKnownPosition();
        if (lastKnown != null && mounted) {
          final fallbackPoint = LatLng(lastKnown.latitude, lastKnown.longitude);
          setState(() {
            _selectedPoint = fallbackPoint;
            _customerPoint ??= fallbackPoint;
            _error =
                'تم جلب آخر موقع معروف؛ يمكنك النقر على الخريطة لضبط الدبوس بدقة.';
          });
          _mapController.move(fallbackPoint, 16.0);
          return;
        }
      } catch (_) {}

      if (mounted) {
        setState(() => _error = error.toString().replaceFirst('Bad state: ', ''));
      }
    } finally {
      if (mounted) setState(() => _gettingLocation = false);
    }
  }

  // 💾 دالة الحفظ والإرجاع (ترجع الخريطة والعنوان النصي معاً)
  void _saveAndReturn() {
    final addressText = _addressController.text.trim();
    if (_selectedPoint == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'الرجاء تحديد الموقع على الخريطة أولاً 📍',
            style: TextStyle(color: Colors.white),
          ),
          backgroundColor: Colors.red,
        ),
      );
      return;
    }

    // إرجاع خريطة تحتوي على العنوان والإحداثيات بصيغة موحدة
    Navigator.pop(context, {
      'address': addressText.isNotEmpty ? addressText : 'موقع محدد على الخريطة',
      'latLng': _selectedPoint,
      'customerLatLng': _customerPoint ?? _selectedPoint,
      if (_courierLocation != null) 'courierLatLng': _courierLocation,
    });
  }

  @override
  Widget build(BuildContext context) {
    final currentTileUrl = _tileUrls[_tileUrlIndex];
    final nextTileUrl = _tileUrlIndex + 1 < _tileUrls.length
        ? _tileUrls[_tileUrlIndex + 1]
        : null;
    final activeCustomerPoint = _customerPoint ?? _selectedPoint;
    final distanceLabel = _formatDistanceToCourier();

    return GestureDetector(
      onTap: () => FocusScope.of(context).unfocus(),
      child: Directionality(
        textDirection: TextDirection.rtl,
        child: Scaffold(
          backgroundColor: const Color(0xFF121212),
          appBar: AppBar(
            backgroundColor: const Color(0xFF1E1E1E),
            elevation: 2,
            title: const Text(
              'تحديد موقع التوصيل على الخريطة 🗺️',
              style: TextStyle(
                color: AppConstants.gold,
                fontWeight: FontWeight.bold,
                fontSize: 16,
              ),
            ),
            iconTheme: const IconThemeData(color: AppConstants.gold),
            actions: [
              if (_courierLocation != null)
                IconButton(
                  icon: const Icon(
                    Icons.zoom_out_map_rounded,
                    color: AppConstants.gold,
                  ),
                  tooltip: 'إظهار العميل والمندوب معاً',
                  onPressed: _focusBetweenCustomerAndCourier,
                ),
              IconButton(
                icon: const Icon(
                  Icons.layers_outlined,
                  color: AppConstants.gold,
                ),
                tooltip: 'تبديل مصدر الخريطة',
                onPressed: () {
                  setState(() {
                    _tileUrlIndex = (_tileUrlIndex + 1) % _tileUrls.length;
                    _tileErrorStreak = 0;
                    _tileLayerKey = ValueKey('picker_tile_$_tileUrlIndex');
                  });
                },
              ),
            ],
          ),
          body: Column(
            children: [
              // 📝 حقل كتابة العنوان التفصيلي
              Padding(
                padding: const EdgeInsets.all(12.0),
                child: TextField(
                  controller: _addressController,
                  focusNode: _addressFocus,
                  onChanged: (_) => setState(() {}),
                  style: const TextStyle(color: Colors.white),
                  decoration: InputDecoration(
                    labelText:
                        'اكتب تفاصيل العنوان (مثال: حي الروضة، بجوار البقالة)',
                    labelStyle: const TextStyle(color: Colors.grey),
                    filled: true,
                    fillColor: const Color(0xFF1E1E1E),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                    prefixIcon:
                        const Icon(Icons.location_on, color: AppConstants.gold),
                    suffixIcon: _addressController.text.isNotEmpty
                        ? IconButton(
                            icon: const Icon(
                              Icons.clear,
                              color: Colors.grey,
                              size: 18,
                            ),
                            onPressed: () {
                              _addressController.clear();
                              setState(() {});
                            },
                          )
                        : null,
                  ),
                ),
              ),

              // شريط التحكم العلوي (زر الـ GPS)
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                color: const Color(0xFF1E1E1E),
                child: Row(
                  children: [
                    Expanded(
                      child: OutlinedButton.icon(
                        style: OutlinedButton.styleFrom(
                          foregroundColor: AppConstants.gold,
                          side: const BorderSide(color: AppConstants.gold),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(10),
                          ),
                        ),
                        onPressed: _gettingLocation ? null : _useGps,
                        icon: _gettingLocation
                            ? const SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  color: AppConstants.gold,
                                ),
                              )
                            : const Icon(Icons.my_location),
                        label: const Text(
                          'موقعي الحالي GPS 🛰️',
                          style: TextStyle(fontWeight: FontWeight.bold),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              if (_courierLocation != null)
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12.0,
                    vertical: 6.0,
                  ),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 8,
                    ),
                    decoration: BoxDecoration(
                      color: Colors.green.withOpacity(0.14),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(
                        color: Colors.greenAccent.withOpacity(0.45),
                      ),
                    ),
                    child: Row(
                      children: [
                        const Icon(
                          Icons.delivery_dining_rounded,
                          color: Colors.greenAccent,
                          size: 20,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            distanceLabel.isNotEmpty
                                ? 'المندوب متصل مباشرة • المسافة للعميل: $distanceLabel'
                                : 'المندوب متصل مباشرة على الخريطة',
                            style: const TextStyle(
                              color: Colors.greenAccent,
                              fontSize: 12,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ),
                        TextButton(
                          style: TextButton.styleFrom(
                            padding: const EdgeInsets.symmetric(horizontal: 8),
                            minimumSize: Size.zero,
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          ),
                          onPressed: () {
                            setState(() {
                              _followCourier = !_followCourier;
                            });
                            if (_followCourier && _courierLocation != null) {
                              _mapController.move(_courierLocation!, 16.5);
                            }
                          },
                          child: Text(
                            _followCourier ? 'إيقاف التتبع' : 'تتبع المندوب',
                            style: const TextStyle(
                              color: AppConstants.gold,
                              fontWeight: FontWeight.bold,
                              fontSize: 12,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              if (_error != null)
                Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                  child: Text(
                    _error!,
                    style: const TextStyle(color: Colors.redAccent),
                    textAlign: TextAlign.center,
                  ),
                ),

              // خريطة OpenStreetMap التفاعلية مع تتبع المندوب اللحظي
              Expanded(
                child: Stack(
                  children: [
                    FlutterMap(
                      mapController: _mapController,
                      options: MapOptions(
                        initialCenter:
                            _customerPoint ?? widget.initialPoint ?? _taizCenter,
                        initialZoom:
                            (widget.initialPoint == null &&
                                    _customerPoint == null)
                                ? 14
                                : 16,
                        onTap: (tapPosition, point) {
                          setState(() {
                            _selectedPoint = point;
                            _followCourier = false;
                          });
                        },
                      ),
                      children: [
                        TileLayer(
                          key: _tileLayerKey,
                          urlTemplate: currentTileUrl,
                          fallbackUrl: nextTileUrl,
                          userAgentPackageName: 'com.example.taiz_express',
                          errorTileCallback: _handleTileError,
                        ),
                        if (_courierLocation != null &&
                            activeCustomerPoint != null)
                          PolylineLayer(
                            polylines: [
                              Polyline(
                                points: [
                                  _courierLocation!,
                                  activeCustomerPoint,
                                ],
                                color: AppConstants.gold.withOpacity(0.85),
                                strokeWidth: 3.5,
                              ),
                            ],
                          ),
                        MarkerLayer(
                          markers: [
                            if (_customerPoint != null &&
                                _customerPoint != _selectedPoint)
                              Marker(
                                point: _customerPoint!,
                                width: 105,
                                height: 64,
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 6,
                                        vertical: 2,
                                      ),
                                      decoration: BoxDecoration(
                                        color: Colors.blueAccent,
                                        borderRadius: BorderRadius.circular(8),
                                      ),
                                      child: const Text(
                                        'موقع العميل',
                                        style: TextStyle(
                                          color: Colors.white,
                                          fontSize: 10,
                                          fontWeight: FontWeight.bold,
                                        ),
                                      ),
                                    ),
                                    const Icon(
                                      Icons.person_pin_circle,
                                      size: 34,
                                      color: Colors.blueAccent,
                                    ),
                                  ],
                                ),
                              ),
                            if (_selectedPoint != null)
                              Marker(
                                point: _selectedPoint!,
                                width: 52,
                                height: 52,
                                child: const Icon(
                                  Icons.location_pin,
                                  size: 48,
                                  color: Colors.redAccent,
                                ),
                              ),
                            if (_courierLocation != null)
                              Marker(
                                point: _courierLocation!,
                                width: 110,
                                height: 72,
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 7,
                                        vertical: 2,
                                      ),
                                      decoration: BoxDecoration(
                                        color: Colors.black87,
                                        borderRadius: BorderRadius.circular(8),
                                        border: Border.all(
                                          color: Colors.greenAccent,
                                        ),
                                      ),
                                      child: const Text(
                                        'المندوب 🛵',
                                        style: TextStyle(
                                          color: Colors.greenAccent,
                                          fontSize: 10,
                                          fontWeight: FontWeight.bold,
                                        ),
                                      ),
                                    ),
                                    const SizedBox(height: 2),
                                    Container(
                                      padding: const EdgeInsets.all(6),
                                      decoration: const BoxDecoration(
                                        color: Colors.green,
                                        shape: BoxShape.circle,
                                      ),
                                      child: const Icon(
                                        Icons.delivery_dining_rounded,
                                        color: Colors.white,
                                        size: 24,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                          ],
                        ),
                        const RichAttributionWidget(
                          attributions: [
                            TextSourceAttribution('© OpenStreetMap contributors'),
                          ],
                        ),
                      ],
                    ),
                    if (_selectedPoint != null)
                      Positioned(
                        top: 10,
                        left: 16,
                        right: 16,
                        child: Center(
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 14,
                              vertical: 6,
                            ),
                            decoration: BoxDecoration(
                              color: Colors.black87,
                              borderRadius: BorderRadius.circular(20),
                              border: Border.all(
                                color: AppConstants.gold.withOpacity(0.5),
                              ),
                            ),
                            child: Text(
                              'الإحداثيات المحددة: (${_selectedPoint!.latitude.toStringAsFixed(5)}, ${_selectedPoint!.longitude.toStringAsFixed(5)})',
                              style: const TextStyle(
                                color: Colors.amberAccent,
                                fontSize: 11,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),

              // شريط تأكيد الموقع السفلي
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(16),
                color: const Color(0xFF1E1E1E),
                child: ElevatedButton(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: AppConstants.gold,
                    foregroundColor: Colors.black,
                    minimumSize: const Size(double.infinity, 48),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                  ),
                  onPressed: _selectedPoint == null ? null : _saveAndReturn,
                  child: const Text(
                    'تأكيد واعتماد هذا الموقع 📍',
                    style: TextStyle(fontWeight: FontWeight.bold, fontSize: 15),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
