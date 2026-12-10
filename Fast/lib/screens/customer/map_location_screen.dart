import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:http/http.dart' as http;
import 'package:latlong2/latlong.dart';
import 'package:geolocator/geolocator.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../utils/constants.dart';

class _TaizLandmark {
  final String name;
  final LatLng point;
  final List<String> aliases;

  const _TaizLandmark({
    required this.name,
    required this.point,
    this.aliases = const [],
  });
}

class MapLocationScreen extends StatefulWidget {
  final LatLng? initialPoint;
  final LatLng? customerLocation;
  final String? orderId;
  final String? courierId;
  final String? initialAddress;
  final bool showCourierLive;

  const MapLocationScreen({
    super.key,
    this.initialPoint,
    this.customerLocation,
    this.orderId,
    this.courierId,
    this.initialAddress,
    this.showCourierLive = true,
  });

  @override
  State<MapLocationScreen> createState() => _MapLocationScreenState();
}

class _MapLocationScreenState extends State<MapLocationScreen> {
  static const LatLng _taizCenter = LatLng(13.5795, 44.0209);
  static const double _taizMinLat = 13.42;
  static const double _taizMaxLat = 13.76;
  static const double _taizMinLng = 43.82;
  static const double _taizMaxLng = 44.25;

  final MapController _mapController = MapController();

  static const List<String> _tileUrls = [
    'https://server.arcgisonline.com/ArcGIS/rest/services/World_Street_Map/MapServer/tile/{z}/{y}/{x}',
    'https://a.basemaps.cartocdn.com/rastertiles/voyager/{z}/{x}/{y}.png',
    'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
  ];

  static const List<_TaizLandmark> _taizLandmarks = [
    _TaizLandmark(
      name: 'شارع جمال - وسط المدينة، تعز',
      point: LatLng(13.5795, 44.0209),
      aliases: ['جمال', 'وسط المدينة', 'شارع جمال تعز', 'شارع جمال'],
    ),
    _TaizLandmark(
      name: 'التحرير الأسفل / شارع التحرير، تعز',
      point: LatLng(13.5778, 44.0122),
      aliases: ['التحرير', 'التحرير الاسفل', 'التحرير الأعلى', 'شارع التحرير'],
    ),
    _TaizLandmark(
      name: 'باب موسى، تعز',
      point: LatLng(13.5735, 44.0145),
      aliases: ['باب موسى', 'سوق باب موسى'],
    ),
    _TaizLandmark(
      name: 'الباب الكبير، تعز',
      point: LatLng(13.5720, 44.0205),
      aliases: ['الباب الكبير', 'باب الكبير'],
    ),
    _TaizLandmark(
      name: 'منطقة دي لوكس، تعز',
      point: LatLng(13.5725, 44.0025),
      aliases: ['دي لوكس', 'ديلوكس'],
    ),
    _TaizLandmark(
      name: 'حي المسبح، تعز',
      point: LatLng(13.5685, 44.0190),
      aliases: ['المسبح', 'حي المسبح تعز', 'حي المسبح'],
    ),
    _TaizLandmark(
      name: 'حي الروضة، تعز',
      point: LatLng(13.5885, 44.0285),
      aliases: ['الروضة', 'حي الروضة تعز', 'حي الروضة'],
    ),
    _TaizLandmark(
      name: 'منطقة الحصب، تعز',
      point: LatLng(13.5840, 43.9865),
      aliases: ['الحصب', 'الحصب تعز', 'منطقة الحصب'],
    ),
    _TaizLandmark(
      name: 'منطقة نقطة الرابع، تعز',
      point: LatLng(13.5610, 44.0125),
      aliases: ['نقطة الرابع', 'الرابع'],
    ),
    _TaizLandmark(
      name: 'بير باشا، تعز',
      point: LatLng(13.5760, 43.9940),
      aliases: ['بير باشا', 'بئر باشا'],
    ),
    _TaizLandmark(
      name: 'الجحملية، تعز',
      point: LatLng(13.5740, 44.0340),
      aliases: ['الجحملية', 'جحملية'],
    ),
    _TaizLandmark(
      name: 'عصيفرة، تعز',
      point: LatLng(13.6050, 44.0180),
      aliases: ['عصيفرة', 'عصيفره'],
    ),
    _TaizLandmark(
      name: 'وادي القاضي، تعز',
      point: LatLng(13.5850, 44.0160),
      aliases: ['وادي القاضي', 'وادي القاضي تعز'],
    ),
    _TaizLandmark(
      name: 'جولة سنان، تعز',
      point: LatLng(13.5665, 44.0055),
      aliases: ['جولة سنان', 'سنان'],
    ),
    _TaizLandmark(
      name: 'جولة وادي القاضي، تعز',
      point: LatLng(13.5832, 44.0145),
      aliases: ['جولة وادي القاضي'],
    ),
    _TaizLandmark(
      name: 'شارع المغتربين، تعز',
      point: LatLng(13.5808, 44.0068),
      aliases: ['المغتربين', 'شارع المغتربين'],
    ),
    _TaizLandmark(
      name: 'حي الشماسي، تعز',
      point: LatLng(13.5775, 44.0275),
      aliases: ['الشماسي', 'حي الشماسي'],
    ),
    _TaizLandmark(
      name: 'حي الأشرفية، تعز',
      point: LatLng(13.5688, 44.0102),
      aliases: ['الأشرفية', 'الاشرفية', 'حي الأشرفية'],
    ),
    _TaizLandmark(
      name: 'حي صينة، تعز',
      point: LatLng(13.5625, 44.0235),
      aliases: ['صينة', 'صينه', 'حي صينة'],
    ),
    _TaizLandmark(
      name: 'منطقة الضبوعة، تعز',
      point: LatLng(13.5712, 44.0265),
      aliases: ['الضبوعة', 'الضبوعه'],
    ),
    _TaizLandmark(
      name: 'حي الثورة، تعز',
      point: LatLng(13.5915, 44.0210),
      aliases: ['الثورة', 'مستشفى الثورة', 'حي الثورة'],
    ),
    _TaizLandmark(
      name: 'حي الزهراء، تعز',
      point: LatLng(13.5945, 44.0265),
      aliases: ['الزهراء', 'حي الزهراء'],
    ),
    _TaizLandmark(
      name: 'منطقة كلابة، تعز',
      point: LatLng(13.5975, 44.0365),
      aliases: ['كلابة', 'كلابه'],
    ),
    _TaizLandmark(
      name: 'الحوبان، تعز',
      point: LatLng(13.6285, 44.0840),
      aliases: ['الحوبان', 'جولة القصر', 'القصر'],
    ),
    _TaizLandmark(
      name: 'جولة المرور / المرور، تعز',
      point: LatLng(13.5785, 43.9990),
      aliases: ['المرور', 'جولة المرور'],
    ),
  ];

  int _tileUrlIndex = 0;
  int _tileErrorStreak = 0;
  Key _tileLayerKey = const ValueKey('tile_layer_0');

  LatLng? _selectedPoint;
  LatLng? _customerPoint;
  LatLng? _courierLocation;
  String? _resolvedCourierId;
  bool _followCourier = false;

  RealtimeChannel? _courierChannel;
  Timer? _courierPollTimer;

  bool _gettingLocation = false;
  bool _searchingPlace = false;
  bool _isResolvingAddress = false;
  String? _error;
  bool _isServiceDisabled = false;
  bool _isPermissionDeniedForever = false;
  String _detectedAreaLabel = 'موقع محدد في تعز 📍';
  Timer? _geocodeDebounce;
  int _geocodeRequestSeq = 0;

  bool _userEditedAddressManually = false;
  bool _isProgrammaticAddressUpdate = false;

  final TextEditingController _customAddressController = TextEditingController();
  final TextEditingController _searchController = TextEditingController();
  final FocusNode _addressFocus = FocusNode();

  bool _isInsideTaizBounds(LatLng point) {
    return point.latitude >= _taizMinLat &&
        point.latitude <= _taizMaxLat &&
        point.longitude >= _taizMinLng &&
        point.longitude <= _taizMaxLng;
  }

  LatLng? _sanitizeLatLng(double? rawA, double? rawB) {
    if (rawA == null || rawB == null) return null;
    if (rawA == 0.0 || rawB == 0.0) return null;
    if (!rawA.isFinite || !rawB.isFinite) return null;

    double lat = rawA;
    double lng = rawB;

    final bool aLooksLikeLngInYemen = lat >= 41.0 && lat <= 56.0;
    final bool bLooksLikeLatInYemen = lng >= 11.0 && lng <= 20.0;
    if (aLooksLikeLngInYemen && bLooksLikeLatInYemen) {
      lat = rawB;
      lng = rawA;
    } else if (lat.abs() > 90 && lng.abs() <= 90) {
      lat = rawB;
      lng = rawA;
    }

    if (lat.abs() > 90 || lng.abs() > 180) return null;
    return LatLng(lat, lng);
  }

  LatLng? _fromLatLngObj(LatLng? point) {
    if (point == null) return null;
    return _sanitizeLatLng(point.latitude, point.longitude);
  }

  @override
  void initState() {
    super.initState();
    _customAddressController.addListener(_onAddressTextChanged);

    final parsedFromAddress = _extractLatLngFromText(widget.initialAddress);
    _customerPoint = _fromLatLngObj(widget.customerLocation) ??
        _fromLatLngObj(widget.initialPoint) ??
        parsedFromAddress;
    _selectedPoint = _customerPoint ?? _taizCenter;
    _resolvedCourierId = widget.courierId;

    final initialArea = getTaizAreaName(_selectedPoint!);
    _detectedAreaLabel = initialArea;

    if (widget.initialAddress != null &&
        widget.initialAddress!.trim().isNotEmpty) {
      final cleanedInitial = widget.initialAddress!
          .replaceAll(RegExp(r'\(الإحداثيات:.*?\)'), '')
          .trim();
      if (cleanedInitial.isNotEmpty) {
        _autoFillAddressFromLabel(cleanedInitial, force: true);
        _userEditedAddressManually = false;
      } else {
        _autoFillAddressFromLabel(initialArea, force: true);
      }
    } else {
      _autoFillAddressFromLabel(initialArea, force: true);
    }

    unawaited(_reverseGeocodePoint(_selectedPoint!, forceAutoFill: true));

    if (widget.showCourierLive) {
      unawaited(_initLiveTracking());
    }

    WidgetsBinding.instance.addPostFrameCallback((_) {
      _checkInitialLocationStatus();
    });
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

    final a = double.tryParse(rawLat?.toString() ?? '');
    final b = double.tryParse(rawLng?.toString() ?? '');
    return _sanitizeLatLng(a, b);
  }

  LatLng? _extractLatLngFromText(String? text) {
    if (text == null || text.trim().isEmpty) return null;
    final match = RegExp(
      r'([+-]?\d+(?:\.\d+)?)\s*[,،]\s*([+-]?\d+(?:\.\d+)?)',
    ).firstMatch(text);
    if (match != null) {
      final a = double.tryParse(match.group(1) ?? '');
      final b = double.tryParse(match.group(2) ?? '');
      return _sanitizeLatLng(a, b);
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
        'map_courier_live_${orderId ?? _resolvedCourierId ?? 'default'}';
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
        final areaName = getTaizAreaName(orderLatLng);
        setState(() {
          _customerPoint = orderLatLng;
          if (widget.initialPoint == null && widget.customerLocation == null) {
            _selectedPoint = orderLatLng;
            _detectedAreaLabel = areaName;
          }
        });
        if (widget.initialPoint == null && widget.customerLocation == null) {
          _mapController.move(orderLatLng, 16.5);
          unawaited(_reverseGeocodePoint(orderLatLng, forceAutoFill: true));
        }
      }

      if (_customAddressController.text.trim().isEmpty &&
          addrText != null &&
          addrText.trim().isNotEmpty) {
        final cleanAddr = addrText
            .replaceAll(RegExp(r'\(الإحداثيات:.*?\)'), '')
            .trim();
        if (cleanAddr.isNotEmpty) {
          _autoFillAddressFromLabel(cleanAddr, force: true);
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
      _mapController.move(targetCustomer, 17.0);
      return;
    }
    if (_courierLocation != null && targetCustomer == null) {
      _mapController.move(_courierLocation!, 17.0);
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

  void _onAddressTextChanged() {
    if (_isProgrammaticAddressUpdate) return;
    if (_customAddressController.text.trim().isEmpty) {
      _userEditedAddressManually = false;
    } else {
      _userEditedAddressManually = true;
    }
    if (mounted) {
      setState(() {});
    }
  }

  String _cleanAreaText(String rawLabel) {
    return rawLabel.replaceAll('📍', '').trim();
  }

  void _autoFillAddressFromLabel(String label, {bool force = false}) {
    if (!force && _userEditedAddressManually) return;
    final cleanText = _cleanAreaText(label);
    if (cleanText.isEmpty) return;

    _isProgrammaticAddressUpdate = true;
    _customAddressController.value = TextEditingValue(
      text: cleanText,
      selection: TextSelection.collapsed(offset: cleanText.length),
    );
    _isProgrammaticAddressUpdate = false;
  }

  void _switchToNextTileSource() {
    if (!mounted) return;
    if (_tileUrlIndex + 1 < _tileUrls.length) {
      setState(() {
        _tileUrlIndex++;
        _tileErrorStreak = 0;
        _tileLayerKey = ValueKey('tile_layer_$_tileUrlIndex');
      });
    }
  }

  void _handleTileError(TileImage tile, Object error, StackTrace? stackTrace) {
    _tileErrorStreak++;
    if (_tileErrorStreak >= 3 && _tileUrlIndex + 1 < _tileUrls.length) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _switchToNextTileSource();
      });
    }
  }

  Future<void> _checkInitialLocationStatus() async {
    try {
      final serviceEnabled = await Geolocator.isLocationServiceEnabled();
      final permission = await Geolocator.checkPermission();
      if (!mounted) return;

      if (!serviceEnabled) {
        setState(() {
          _isServiceDisabled = true;
          _error =
              'الموقع غير مفعّل حالياً! يرجى تفعيل الموقع (GPS) لتحديد موقعك بدقة.';
        });
      } else if (permission == LocationPermission.deniedForever) {
        setState(() {
          _isPermissionDeniedForever = true;
          _error =
              'إذن الموقع مغلق من الإعدادات! يرجى تفعيل الموقع من إعدادات الهاتف.';
        });
      } else if (permission == LocationPermission.denied) {
        setState(() {
          _error = 'يرجى السماح بتفعيل الموقع لتحديد عنوانك بدقة.';
        });
      }
    } catch (_) {}
  }

  String getTaizAreaName(LatLng point) {
    final clean = _fromLatLngObj(point) ?? point;
    const distance = Distance();
    _TaizLandmark? nearest;
    double minMeters = double.infinity;

    for (final landmark in _taizLandmarks) {
      final d = distance.as(LengthUnit.Meter, clean, landmark.point);
      if (d < minMeters) {
        minMeters = d;
        nearest = landmark;
      }
    }

    if (nearest != null) {
      if (minMeters <= 350) {
        return '${nearest.name} 📍';
      } else if (minMeters <= 1200) {
        return 'بالقرب من ${nearest.name} 📍';
      } else if (minMeters <= 3500) {
        return 'محيط ${nearest.name} 📍';
      }
    }

    return 'تعز (${clean.latitude.toStringAsFixed(4)}, ${clean.longitude.toStringAsFixed(4)}) 📍';
  }

  _TaizLandmark? _findLocalTaizMatch(String query) {
    final raw = query.trim().toLowerCase();
    if (raw.isEmpty) return null;

    final cleaned = raw
        .replaceAll('تعز', '')
        .replaceAll('حي', '')
        .replaceAll('منطقة', '')
        .replaceAll('شارع', '')
        .replaceAll('جولة', '')
        .trim();

    final candidates = <String>{
      raw,
      if (cleaned.isNotEmpty) cleaned,
    };

    for (final item in _taizLandmarks) {
      final itemName = item.name.toLowerCase();
      for (final q in candidates) {
        if (itemName.contains(q) || q.contains(itemName)) {
          return item;
        }
        for (final alias in item.aliases) {
          final a = alias.toLowerCase();
          if (a.contains(q) || q.contains(a)) {
            return item;
          }
        }
      }
    }
    return null;
  }

  String _extractDetailedPlaceTitle(Map<String, dynamic> data) {
    final addr = data['address'];
    final parts = <String>[];

    if (addr is Map<String, dynamic>) {
      final amenity = (addr['amenity'] ??
              addr['shop'] ??
              addr['building'] ??
              addr['hospital'] ??
              addr['school'] ??
              addr['university'] ??
              addr['mosque'])
          ?.toString()
          .trim();
      final road = (addr['road'] ??
              addr['street'] ??
              addr['pedestrian'] ??
              addr['residential'])
          ?.toString()
          .trim();
      final area = (addr['suburb'] ??
              addr['neighbourhood'] ??
              addr['quarter'] ??
              addr['city_district'] ??
              addr['village'] ??
              addr['hamlet'])
          ?.toString()
          .trim();

      void addUnique(String? val) {
        if (val == null || val.isEmpty) return;
        if (!parts.any((p) => p == val || p.contains(val) || val.contains(p))) {
          parts.add(val);
        }
      }

      addUnique(amenity);
      addUnique(road);
      addUnique(area);
    }

    final titleCore = parts.isNotEmpty ? parts.take(2).join(' - ') : '';
    if (titleCore.isNotEmpty) {
      return titleCore.contains('تعز') ? titleCore : '$titleCore، تعز';
    }

    final displayName = data['display_name']?.toString().trim() ?? '';
    if (displayName.isNotEmpty) {
      final firstPart = displayName
          .split(',')
          .map((e) => e.trim())
          .firstWhere((e) => e.isNotEmpty && e != 'اليمن', orElse: () => '');
      if (firstPart.isNotEmpty) {
        return firstPart.contains('تعز') ? firstPart : '$firstPart، تعز';
      }
    }

    return '';
  }

  Future<void> _reverseGeocodePoint(
    LatLng point, {
    bool forceAutoFill = false,
  }) async {
    final cleanPoint = _fromLatLngObj(point) ?? point;
    final reqId = ++_geocodeRequestSeq;
    if (mounted) {
      setState(() => _isResolvingAddress = true);
    }

    try {
      final nominatimUri = Uri.parse(
        'https://nominatim.openstreetmap.org/reverse?format=jsonv2&lat=${cleanPoint.latitude}&lon=${cleanPoint.longitude}&zoom=18&addressdetails=1&accept-language=ar',
      );
      final res = await http.get(
        nominatimUri,
        headers: {
          'User-Agent': 'FastDeliveryTaizApp/1.0 (com.fast.taiz)',
          'Accept': 'application/json',
        },
      ).timeout(const Duration(seconds: 5));

      if (!mounted || reqId != _geocodeRequestSeq) return;

      if (res.statusCode == 200) {
        final data = jsonDecode(res.body);
        if (data is Map<String, dynamic>) {
          final placeTitle = _extractDetailedPlaceTitle(data);
          if (placeTitle.isNotEmpty) {
            setState(() {
              _detectedAreaLabel = '$placeTitle 📍';
              _isResolvingAddress = false;
            });
            _autoFillAddressFromLabel(placeTitle, force: forceAutoFill);
            return;
          }
        }
      }

      final bdcUri = Uri.parse(
        'https://api.bigdatacloud.net/data/reverse-geocode-client?latitude=${cleanPoint.latitude}&longitude=${cleanPoint.longitude}&localityLanguage=ar',
      );
      final bdcRes = await http.get(bdcUri).timeout(const Duration(seconds: 4));

      if (!mounted || reqId != _geocodeRequestSeq) return;

      if (bdcRes.statusCode == 200) {
        final bdcData = jsonDecode(bdcRes.body);
        if (bdcData is Map<String, dynamic>) {
          final locality = (bdcData['locality'] ?? '').toString().trim();
          final fallbackTitle = locality.isNotEmpty
              ? (locality.contains('تعز') ? locality : '$locality، تعز')
              : '';
          if (fallbackTitle.isNotEmpty) {
            setState(() {
              _detectedAreaLabel = '$fallbackTitle 📍';
              _isResolvingAddress = false;
            });
            _autoFillAddressFromLabel(fallbackTitle, force: forceAutoFill);
            return;
          }
        }
      }
    } catch (_) {}

    if (!mounted || reqId != _geocodeRequestSeq) return;
    final localLabel = getTaizAreaName(cleanPoint);
    setState(() {
      _detectedAreaLabel = localLabel;
      _isResolvingAddress = false;
    });
    _autoFillAddressFromLabel(localLabel, force: forceAutoFill);
  }

  Future<void> _searchPlaceOnMap() async {
    final query = _searchController.text.trim();
    if (query.isEmpty) return;

    FocusScope.of(context).unfocus();
    setState(() => _searchingPlace = true);

    final localMatch = _findLocalTaizMatch(query);
    if (localMatch != null) {
      _userEditedAddressManually = false;
      setState(() {
        _selectedPoint = localMatch.point;
        _detectedAreaLabel = '${localMatch.name} 📍';
        _searchingPlace = false;
        _followCourier = false;
      });
      _autoFillAddressFromLabel(localMatch.name, force: true);
      _mapController.move(localMatch.point, 16.5);
      return;
    }

    try {
      final viewbox =
          '$_taizMinLng,$_taizMaxLat,$_taizMaxLng,$_taizMinLat';
      final uri = Uri.parse(
        'https://nominatim.openstreetmap.org/search?format=jsonv2&limit=5&countrycodes=ye&bounded=1&viewbox=$viewbox&addressdetails=1&accept-language=ar&q=${Uri.encodeComponent('$query تعز اليمن')}',
      );

      final res = await http.get(
        uri,
        headers: {
          'User-Agent': 'FastDeliveryTaizApp/1.0 (com.fast.taiz)',
          'Accept': 'application/json',
        },
      ).timeout(const Duration(seconds: 4));

      if (!mounted) return;
      if (res.statusCode == 200) {
        final list = jsonDecode(res.body);
        if (list is List && list.isNotEmpty) {
          for (final rawItem in list) {
            if (rawItem is! Map<String, dynamic>) continue;
            final lat = double.tryParse(rawItem['lat']?.toString() ?? '');
            final lon = double.tryParse(rawItem['lon']?.toString() ?? '');
            final target = _sanitizeLatLng(lat, lon);
            if (target != null && _isInsideTaizBounds(target)) {
              final extracted = _extractDetailedPlaceTitle(rawItem);
              final rawFirst = (rawItem['display_name']?.toString() ?? query)
                  .split(',')
                  .first
                  .trim();
              final display = extracted.isNotEmpty
                  ? extracted
                  : (rawFirst.contains('تعز') ? rawFirst : '$rawFirst، تعز');
              _userEditedAddressManually = false;
              setState(() {
                _selectedPoint = target;
                _detectedAreaLabel = '$display 📍';
                _searchingPlace = false;
                _followCourier = false;
              });
              _autoFillAddressFromLabel(display, force: true);
              _mapController.move(target, 16.5);
              return;
            }
          }
        }
      }
    } catch (_) {}

    if (!mounted) return;
    setState(() => _searchingPlace = false);
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text(
            'لم يتم العثور على الموقع ضمن تعز؛ يمكنك تحريك الخريطة وكتابة العنوان بدقة.'),
      ),
    );
  }

  Future<void> _showEnableLocationDialog(
      {required bool openAppSettingsMode}) async {
    if (!mounted) return;
    await showDialog(
      context: context,
      builder: (ctx) => Directionality(
        textDirection: TextDirection.rtl,
        child: AlertDialog(
          backgroundColor: const Color(0xFF1E1E1E),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
            side: BorderSide(color: AppConstants.gold.withOpacity(0.5)),
          ),
          title: const Row(
            children: [
              Icon(Icons.location_off_rounded,
                  color: AppConstants.gold, size: 26),
              SizedBox(width: 8),
              Text(
                'يرجى تفعيل الموقع 📍',
                style: TextStyle(
                    color: AppConstants.gold,
                    fontSize: 16,
                    fontWeight: FontWeight.bold),
              ),
            ],
          ),
          content: Text(
            openAppSettingsMode
                ? 'الموقع غير مفعّل أو تم رفض الإذن سابقاً. يرجى تفعيل الموقع والسماح بالوصول من إعدادات الهاتف لتحديد موقعك بدقة.'
                : 'الموقع غير مفعّل حالياً! يرجى تفعيل خدمة الموقع (GPS) لتحديد موقعك بدقة على الخريطة.',
            style: const TextStyle(
                color: Colors.white70, fontSize: 13, height: 1.5),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('إلغاء', style: TextStyle(color: Colors.grey)),
            ),
            ElevatedButton.icon(
              style: ElevatedButton.styleFrom(
                backgroundColor: AppConstants.gold,
                foregroundColor: Colors.black,
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(10)),
              ),
              onPressed: () async {
                Navigator.pop(ctx);
                if (openAppSettingsMode) {
                  await Geolocator.openAppSettings();
                } else {
                  await Geolocator.openLocationSettings();
                }
              },
              icon: const Icon(Icons.settings_rounded, size: 18),
              label: const Text('تفعيل الموقع',
                  style: TextStyle(fontWeight: FontWeight.bold)),
            ),
          ],
        ),
      ),
    );
  }

  void _saveAndReturn() {
    final addressText = _customAddressController.text.trim();

    if (addressText.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('يرجى كتابة عنوانك التفصيلي أولاً! ⚠️'),
          backgroundColor: Colors.redAccent,
        ),
      );
      return;
    }

    final cleanSelected = _fromLatLngObj(_selectedPoint);
    if (cleanSelected == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('يرجى تحديد موقعك على الخريطة أو عبر GPS! 📍'),
          backgroundColor: Colors.redAccent,
        ),
      );
      return;
    }

    final cleanCustomer = _fromLatLngObj(_customerPoint) ?? cleanSelected;
    final cleanCourier = _fromLatLngObj(_courierLocation);
    final coordsTag =
        '(${cleanSelected.latitude.toStringAsFixed(6)}, ${cleanSelected.longitude.toStringAsFixed(6)})';
    final fullAddressWithCoords =
        addressText.contains(coordsTag) ? addressText : '$addressText $coordsTag';

    Navigator.pop(context, {
      'address': fullAddressWithCoords,
      'cleanAddress': addressText,
      'lat': cleanSelected.latitude,
      'lng': cleanSelected.longitude,
      'latLng': cleanSelected,
      'customerLatLng': cleanCustomer,
      if (cleanCourier != null) 'courierLatLng': cleanCourier,
    });
  }

  /// التقاط موقع GPS بدقة عالية مع فلترة القراءات الضعيفة عند توفر قراءة أدق
  /// التحسين: أخذ عينات متتالية لمدة تصل إلى 15 ثانية واختيار الأدق (أول قراءة
  /// من GPS تكون عادة تقريبية بعشرات الأمتار)، مع رفض آخر موقع معروف القديم.
  Future<Position?> _captureAccuratePosition() async {
    Position? bestPos;

    StreamSubscription<Position>? sampleSub;
    final settled = Completer<void>();
    try {
      sampleSub = Geolocator.getPositionStream(
        locationSettings: const LocationSettings(
          accuracy: LocationAccuracy.best,
          distanceFilter: 0,
        ),
      ).listen(
        (p) {
          final current = bestPos;
          if (current == null ||
              (p.accuracy > 0 && p.accuracy < current.accuracy)) {
            bestPos = p;
          }
          if (p.accuracy > 0 && p.accuracy <= 12 && !settled.isCompleted) {
            settled.complete();
          }
        },
        onError: (_) {
          if (!settled.isCompleted) settled.complete();
        },
      );
      await settled.future.timeout(const Duration(seconds: 15), onTimeout: () {});
    } catch (_) {
    } finally {
      await sampleSub?.cancel();
    }

    final sampled = bestPos;
    if (sampled != null && sampled.accuracy > 0 && sampled.accuracy <= 50) {
      return sampled;
    }

    try {
      final first = await Geolocator.getCurrentPosition(
        desiredAccuracy: LocationAccuracy.bestForNavigation,
        timeLimit: const Duration(seconds: 10),
      );
      if (bestPos == null ||
          (first.accuracy > 0 && first.accuracy < bestPos!.accuracy)) {
        bestPos = first;
      }
      if (first.accuracy > 0 && first.accuracy <= 25) {
        return first;
      }
    } catch (_) {}

    try {
      final second = await Geolocator.getCurrentPosition(
        desiredAccuracy: LocationAccuracy.high,
        timeLimit: const Duration(seconds: 8),
      );
      if (bestPos == null ||
          (second.accuracy > 0 && second.accuracy < bestPos!.accuracy)) {
        bestPos = second;
      }
    } catch (_) {}

    if (bestPos != null) return bestPos;

    // آخر موقع معروف قد يكون قديماً جداً (مكان سابق)؛ لا نقبله إلا إن كان حديثاً.
    try {
      final last = await Geolocator.getLastKnownPosition();
      if (last != null &&
          DateTime.now().difference(last.timestamp).inMinutes <= 2) {
        return last;
      }
    } catch (_) {}
    return null;
  }

  Future<void> _useGps() async {
    setState(() {
      _gettingLocation = true;
      _error = null;
      _isServiceDisabled = false;
      _isPermissionDeniedForever = false;
      _followCourier = false;
    });

    try {
      bool serviceEnabled = await Geolocator.isLocationServiceEnabled();
      if (!serviceEnabled) {
        if (!mounted) return;
        const msg = 'الموقع غير مفعّل! يرجى تفعيل الموقع (GPS) للمتابعة.';
        setState(() {
          _isServiceDisabled = true;
          _error = msg;
        });
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text(msg), backgroundColor: Colors.redAccent),
        );
        await _showEnableLocationDialog(openAppSettingsMode: false);
        return;
      }

      LocationPermission permission = await Geolocator.checkPermission();
      if (permission == LocationPermission.denied) {
        permission = await Geolocator.requestPermission();
        if (permission == LocationPermission.denied) {
          if (!mounted) return;
          const msg =
              'الموقع غير مفعّل! يرجى السماح بتفعيل الموقع لتحديد عنوانك بدقة.';
          setState(() {
            _error = msg;
          });
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text(msg), backgroundColor: Colors.redAccent),
          );
          await _showEnableLocationDialog(openAppSettingsMode: false);
          return;
        }
      }

      if (permission == LocationPermission.deniedForever) {
        if (!mounted) return;
        const msg =
            'الموقع غير مفعّل من الإعدادات! اضغط "تفعيل الموقع" لفتحه من الإعدادات.';
        setState(() {
          _isPermissionDeniedForever = true;
          _error = msg;
        });
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text(msg), backgroundColor: Colors.redAccent),
        );
        await _showEnableLocationDialog(openAppSettingsMode: true);
        return;
      }

      final position = await _captureAccuratePosition();
      if (position == null) {
        if (!mounted) return;
        setState(() {
          _error =
              'تأخر التقاط إشارة الـ GPS؛ يمكنك سحب الدبوس على موقعك مباشرة أو المحاولة مجدداً.';
        });
        return;
      }

      final point = _sanitizeLatLng(position.latitude, position.longitude);
      if (point == null || !mounted) return;

      _userEditedAddressManually = false;
      final localArea = getTaizAreaName(point);
      final accNote = position.accuracy > 0 && position.accuracy > 35
          ? ' (دقة GPS ~${position.accuracy.round()}م؛ يمكنك تحريك السهم لضبط الشارع بدقة)'
          : null;

      setState(() {
        _selectedPoint = point;
        _customerPoint ??= point;
        _detectedAreaLabel = localArea;
        _error = accNote;
      });
      _autoFillAddressFromLabel(localArea, force: true);

      _mapController.move(point, 17.5);
      unawaited(_reverseGeocodePoint(point, forceAutoFill: true));
    } catch (_) {
      if (mounted) {
        setState(() {
          _error =
              'تعذر جلب الموقع تلقائياً حالياً؛ يمكنك تحريك الدبوس على الخريطة يدوياً.';
        });
      }
    } finally {
      if (mounted) setState(() => _gettingLocation = false);
    }
  }

  void _onMapPositionChanged(MapCamera camera, bool hasGesture) {
    if (hasGesture && _followCourier) {
      setState(() => _followCourier = false);
    }
    final center = _fromLatLngObj(camera.center) ?? camera.center;
    final prev = _selectedPoint;
    if (prev == null ||
        (prev.latitude - center.latitude).abs() > 0.00008 ||
        (prev.longitude - center.longitude).abs() > 0.00008) {
      final localArea = getTaizAreaName(center);
      setState(() {
        _selectedPoint = center;
        _detectedAreaLabel = localArea;
      });
      _autoFillAddressFromLabel(localArea);

      _geocodeDebounce?.cancel();
      _geocodeDebounce = Timer(const Duration(milliseconds: 450), () {
        unawaited(_reverseGeocodePoint(center));
      });
    }
  }

  @override
  void dispose() {
    _geocodeDebounce?.cancel();
    _courierPollTimer?.cancel();
    if (_courierChannel != null) {
      unawaited(Supabase.instance.client.removeChannel(_courierChannel!));
    }
    _customAddressController.removeListener(_onAddressTextChanged);
    _customAddressController.dispose();
    _searchController.dispose();
    _addressFocus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    const cardColor = Color(0xFF1E1E1E);
    const backgroundColor = Color(0xFF121212);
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
          backgroundColor: backgroundColor,
          appBar: AppBar(
            backgroundColor: cardColor,
            title: const Text(
              'تحديد موقع التوصيل بدقة فائقة 📍',
              style: TextStyle(
                  color: AppConstants.gold,
                  fontSize: 15,
                  fontWeight: FontWeight.bold),
            ),
            leading: IconButton(
              icon: const Icon(Icons.arrow_forward, color: AppConstants.gold),
              onPressed: () {
                if (_customAddressController.text.trim().isNotEmpty &&
                    _selectedPoint != null) {
                  _saveAndReturn();
                } else {
                  Navigator.maybePop(context);
                }
              },
            ),
            actions: [
              if (_courierLocation != null)
                IconButton(
                  icon: const Icon(Icons.zoom_out_map_rounded,
                      color: AppConstants.gold),
                  tooltip: 'إظهار العميل والمندوب معاً',
                  onPressed: _focusBetweenCustomerAndCourier,
                ),
              IconButton(
                icon: const Icon(Icons.layers_outlined, color: AppConstants.gold),
                tooltip: 'تبديل مصدر الخريطة',
                onPressed: () {
                  setState(() {
                    _tileUrlIndex = (_tileUrlIndex + 1) % _tileUrls.length;
                    _tileErrorStreak = 0;
                    _tileLayerKey = ValueKey('tile_layer_$_tileUrlIndex');
                  });
                },
              ),
            ],
          ),
          body: Column(
            children: [
              Padding(
                padding: const EdgeInsets.all(12.0),
                child: Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: cardColor,
                    borderRadius: BorderRadius.circular(16),
                    border:
                        Border.all(color: AppConstants.gold.withOpacity(0.3)),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: TextField(
                              controller: _searchController,
                              textInputAction: TextInputAction.search,
                              onSubmitted: (_) => _searchPlaceOnMap(),
                              style: const TextStyle(
                                  color: Colors.white, fontSize: 12),
                              decoration: InputDecoration(
                                hintText: 'ابحث عن حي أو شارع أو معلم في تعز...',
                                hintStyle: const TextStyle(color: Colors.grey),
                                isDense: true,
                                filled: true,
                                fillColor: backgroundColor,
                                border: OutlineInputBorder(
                                    borderRadius: BorderRadius.circular(10)),
                                prefixIcon: const Icon(Icons.search,
                                    color: AppConstants.gold, size: 20),
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          ElevatedButton(
                            style: ElevatedButton.styleFrom(
                              backgroundColor: AppConstants.gold,
                              foregroundColor: Colors.black,
                              shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(10)),
                            ),
                            onPressed:
                                _searchingPlace ? null : _searchPlaceOnMap,
                            child: _searchingPlace
                                ? const SizedBox(
                                    width: 16,
                                    height: 16,
                                    child: CircularProgressIndicator(
                                        strokeWidth: 2, color: Colors.black),
                                  )
                                : const Text('بحث',
                                    style:
                                        TextStyle(fontWeight: FontWeight.bold)),
                          ),
                        ],
                      ),
                      const SizedBox(height: 10),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          const Text(
                            'أكتب عنوانك التفصيلي بدقة (مطلوب): *',
                            style: TextStyle(
                                color: Colors.white,
                                fontWeight: FontWeight.bold,
                                fontSize: 13),
                          ),
                          if (_userEditedAddressManually &&
                              _selectedPoint != null)
                            InkWell(
                              onTap: () {
                                _userEditedAddressManually = false;
                                final currentLabel =
                                    _cleanAreaText(_detectedAreaLabel);
                                _autoFillAddressFromLabel(currentLabel,
                                    force: true);
                                unawaited(_reverseGeocodePoint(_selectedPoint!,
                                    forceAutoFill: true));
                                setState(() {});
                              },
                              child: const Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(Icons.sync_rounded,
                                      color: AppConstants.gold, size: 14),
                                  SizedBox(width: 4),
                                  Text(
                                    'مزامنة مع السهم',
                                    style: TextStyle(
                                      color: AppConstants.gold,
                                      fontSize: 11,
                                      fontWeight: FontWeight.bold,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      TextField(
                        controller: _customAddressController,
                        focusNode: _addressFocus,
                        textInputAction: TextInputAction.done,
                        onSubmitted: (_) => _saveAndReturn(),
                        style:
                            const TextStyle(color: Colors.white, fontSize: 13),
                        decoration: InputDecoration(
                          hintText: 'اكتب عنوانك التفصيلي هنا...',
                          hintStyle: const TextStyle(color: Colors.grey),
                          filled: true,
                          fillColor: backgroundColor,
                          border: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(10)),
                          prefixIcon: const Icon(Icons.location_on,
                              color: AppConstants.gold),
                          suffixIcon: _isResolvingAddress
                              ? const Padding(
                                  padding: EdgeInsets.all(12),
                                  child: SizedBox(
                                    width: 16,
                                    height: 16,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                      color: AppConstants.gold,
                                    ),
                                  ),
                                )
                              : (_customAddressController.text.isNotEmpty
                                  ? IconButton(
                                      icon: const Icon(Icons.clear,
                                          color: Colors.grey, size: 18),
                                      tooltip: 'مسح النص',
                                      onPressed: () {
                                        _userEditedAddressManually = false;
                                        _customAddressController.clear();
                                        setState(() {});
                                      },
                                    )
                                  : null),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12.0),
                child: Row(
                  children: [
                    Expanded(
                      child: OutlinedButton.icon(
                        style: OutlinedButton.styleFrom(
                          foregroundColor: AppConstants.gold,
                          side: const BorderSide(color: AppConstants.gold),
                          shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(10)),
                        ),
                        onPressed: _gettingLocation ? null : _useGps,
                        icon: _gettingLocation
                            ? const SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(
                                    strokeWidth: 2, color: AppConstants.gold),
                              )
                            : const Icon(Icons.my_location),
                        label: const Text(
                            'جلب موقعي الحالي بدقة GPS القصوى 🛰️',
                            style: TextStyle(fontWeight: FontWeight.bold)),
                      ),
                    ),
                  ],
                ),
              ),
              if (_courierLocation != null)
                Padding(
                  padding: const EdgeInsets.symmetric(
                      horizontal: 12.0, vertical: 6.0),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 12, vertical: 8),
                    decoration: BoxDecoration(
                      color: Colors.green.withOpacity(0.14),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(
                          color: Colors.greenAccent.withOpacity(0.45)),
                    ),
                    child: Row(
                      children: [
                        const Icon(Icons.delivery_dining_rounded,
                            color: Colors.greenAccent, size: 20),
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
                              _mapController.move(_courierLocation!, 17.0);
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
                  padding: const EdgeInsets.symmetric(
                      horizontal: 12.0, vertical: 6.0),
                  child: Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                    decoration: BoxDecoration(
                      color: Colors.redAccent.withOpacity(0.12),
                      borderRadius: BorderRadius.circular(10),
                      border:
                          Border.all(color: Colors.redAccent.withOpacity(0.4)),
                    ),
                    child: Row(
                      children: [
                        const Icon(Icons.location_disabled,
                            color: Colors.redAccent, size: 18),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            _error!,
                            style: const TextStyle(
                                color: Colors.redAccent,
                                fontSize: 12,
                                fontWeight: FontWeight.bold),
                          ),
                        ),
                        if (_isServiceDisabled || _isPermissionDeniedForever)
                          TextButton(
                            onPressed: () async {
                              if (_isPermissionDeniedForever) {
                                await Geolocator.openAppSettings();
                              } else {
                                await Geolocator.openLocationSettings();
                              }
                            },
                            child: const Text(
                              'تفعيل الموقع',
                              style: TextStyle(
                                  color: AppConstants.gold,
                                  fontWeight: FontWeight.bold,
                                  fontSize: 12),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              const SizedBox(height: 6),
              Expanded(
                child: SizedBox(
                  width: double.infinity,
                  child: Container(
                    margin: const EdgeInsets.symmetric(horizontal: 12),
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: Colors.grey.withOpacity(0.3)),
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: Stack(
                      alignment: Alignment.center,
                      children: [
                        FlutterMap(
                          key: const ValueKey('fast_map_location_view'),
                          mapController: _mapController,
                          options: MapOptions(
                            initialCenter: _fromLatLngObj(widget.customerLocation) ??
                                _fromLatLngObj(widget.initialPoint) ??
                                _taizCenter,
                            initialZoom: 17.0,
                            minZoom: 5.0,
                            maxZoom: 19.0,
                            onPositionChanged: _onMapPositionChanged,
                          ),
                          children: [
                            TileLayer(
                              key: _tileLayerKey,
                              urlTemplate: currentTileUrl,
                              fallbackUrl: nextTileUrl,
                              userAgentPackageName: 'com.fast.taiz',
                              tileProvider: NetworkTileProvider(),
                              minZoom: 5,
                              maxZoom: 19,
                              maxNativeZoom: 18,
                              keepBuffer: 4,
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
                                if (_customerPoint != null)
                                  Marker(
                                    point: _customerPoint!,
                                    width: 110,
                                    height: 68,
                                    child: Column(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Container(
                                          padding: const EdgeInsets.symmetric(
                                              horizontal: 6, vertical: 2),
                                          decoration: BoxDecoration(
                                            color: Colors.blueAccent,
                                            borderRadius:
                                                BorderRadius.circular(8),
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
                                          color: Colors.blueAccent,
                                          size: 36,
                                        ),
                                      ],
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
                                              horizontal: 7, vertical: 2),
                                          decoration: BoxDecoration(
                                            color: Colors.black87,
                                            borderRadius:
                                                BorderRadius.circular(8),
                                            border: Border.all(
                                                color: Colors.greenAccent),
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
                          ],
                        ),
                        const IgnorePointer(
                          child: Padding(
                            padding: EdgeInsets.only(bottom: 35),
                            child: Icon(
                              Icons.location_pin,
                              color: Colors.red,
                              size: 50,
                            ),
                          ),
                        ),
                        Positioned(
                          top: 10,
                          left: 16,
                          right: 16,
                          child: Center(
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 14, vertical: 8),
                              decoration: BoxDecoration(
                                color: Colors.black87,
                                borderRadius: BorderRadius.circular(20),
                                border: Border.all(
                                    color: AppConstants.gold.withOpacity(0.5)),
                              ),
                              child: Text(
                                _selectedPoint != null
                                    ? '$_detectedAreaLabel • (${_selectedPoint!.latitude.toStringAsFixed(4)}, ${_selectedPoint!.longitude.toStringAsFixed(4)})'
                                    : 'اسحب الخريطة لتحديد الموقع بدقة 🎯',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                    color: Colors.amberAccent,
                                    fontSize: 11,
                                    fontWeight: FontWeight.bold),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 12),
              Padding(
                padding: const EdgeInsets.all(12.0),
                child: ElevatedButton(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: AppConstants.gold,
                    foregroundColor: Colors.black,
                    minimumSize: const Size(double.infinity, 50),
                    shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12)),
                  ),
                  onPressed: _saveAndReturn,
                  child: const Text('تثبيت الموقع والعنوان والعودة ✅',
                      style:
                          TextStyle(fontWeight: FontWeight.bold, fontSize: 15)),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
