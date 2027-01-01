import 'package:flutter/material.dart';

/// مراحل حالة الطلب للعميل
enum CustomerOrderStage {
  pending, // بانتظار قبول الطلب أو التسعير
  preparing, // جاري التجهيز / الاستلام
  onTheWay, // المندوب في الطريق إليك
  delivered, // تم التسليم بنجاح
  cancelled, // ملغي
}

CustomerOrderStage parseCustomerOrderStage(String? rawStatus) {
  final s = (rawStatus ?? '').trim().toLowerCase();
  if (s == 'delivered' || s == 'completed' || s.contains('تم التسليم')) {
    return CustomerOrderStage.delivered;
  }
  if (s == 'ontheway' ||
      s == 'on_the_way' ||
      s == 'arrivedtocustomer' ||
      s == 'arrived' ||
      s == 'delivering' ||
      s == 'picked_up' ||
      s.contains('في الطريق') ||
      s.contains('وصل المندوب')) {
    return CustomerOrderStage.onTheWay;
  }
  if (s == 'acceptedbycourier' ||
      s == 'accepted' ||
      s == 'preparing' ||
      s == 'processing' ||
      s == 'finalpricingsenttocustomer' ||
      s == 'final_pricing_sent_to_customer' ||
      s.contains('التجهيز') ||
      s.contains('تجهيز')) {
    return CustomerOrderStage.preparing;
  }
  if (s == 'cancelled' ||
      s == 'canceled' ||
      s == 'cancelledbycustomer' ||
      s.contains('ملغي')) {
    return CustomerOrderStage.cancelled;
  }
  return CustomerOrderStage.pending;
}

/// بطاقة التتبع البصري المنحنية الذهبية للعميل فقط (بديل نافذة التوضيحات النصية)
/// ملاحظة: التتبع الحي (GPS) يبقى مخصصاً للمندوب والمشرف فقط.
class CustomerCurvedOrderTrackingCard extends StatelessWidget {
  final dynamic orderId;
  final String? formattedOrderCode;
  final String? status;
  final String? courierId;
  final String? courierName;
  final bool isRated;
  final int? existingRating;
  final Future<void> Function(int rating, String comment, List<String> tags)?
      onSubmitRating;

  const CustomerCurvedOrderTrackingCard({
    super.key,
    required this.orderId,
    this.formattedOrderCode,
    required this.status,
    this.courierId,
    this.courierName,
    this.isRated = false,
    this.existingRating,
    this.onSubmitRating,
  });

  double _targetProgress(CustomerOrderStage stage, String? rawStatus) {
    final raw = (rawStatus ?? '').trim().toLowerCase();
    if (raw == 'arrivedtocustomer' || raw == 'arrived') {
      return 0.88;
    }
    switch (stage) {
      case CustomerOrderStage.pending:
        return 0.14;
      case CustomerOrderStage.preparing:
        return 0.42;
      case CustomerOrderStage.onTheWay:
        return 0.74;
      case CustomerOrderStage.delivered:
        return 1.0;
      case CustomerOrderStage.cancelled:
        return 0.0;
    }
  }

  String _headerTitle(CustomerOrderStage stage, String? rawStatus) {
    final raw = (rawStatus ?? '').trim();
    if (raw == 'arrivedToCustomer' || raw == 'arrived') {
      return 'وصل المندوب إلى موقعك';
    }
    if (raw == 'pricingSentToCustomer' || raw == 'pricing_sent_to_customer') {
      return 'بانتظار موافقتك على التسعيرة';
    }
    if (raw == 'finalPricingSentToCustomer' ||
        raw == 'final_pricing_sent_to_customer') {
      return 'بانتظار اعتماد السعر النهائي';
    }
    switch (stage) {
      case CustomerOrderStage.pending:
        return 'بانتظار قبول الطلب';
      case CustomerOrderStage.preparing:
        return 'جاري تجهيز طلبك';
      case CustomerOrderStage.onTheWay:
        return 'المندوب في الطريق إليك';
      case CustomerOrderStage.delivered:
        return 'تم التسليم بنجاح';
      case CustomerOrderStage.cancelled:
        return 'تم إلغاء الطلب';
    }
  }

  String _encouragementText(CustomerOrderStage stage, String? rawStatus) {
    final raw = (rawStatus ?? '').trim();
    if (raw == 'arrivedToCustomer' || raw == 'arrived') {
      return 'المندوب عند موقع التسليم الآن، يرجى الاستلام';
    }
    switch (stage) {
      case CustomerOrderStage.pending:
        return 'تم استلام طلبك وجارٍ إسناده لأقرب مندوب';
      case CustomerOrderStage.preparing:
        return 'يتم تجهيز طلبك بعناية الآن';
      case CustomerOrderStage.onTheWay:
        return 'طلبك في الطريق إليك، يرجى إبقاء هاتفك متاحاً';
      case CustomerOrderStage.delivered:
        return isRated
            ? 'شكراً لتقييمك (${existingRating ?? 5}/5) ⭐'
            : 'بالهناء والشفاء، نتمنى تقييمك';
      case CustomerOrderStage.cancelled:
        return 'نعتذر، تم إلغاء هذا الطلب';
    }
  }

  void _openRatingSheet(BuildContext context) {
    if (onSubmitRating == null || isRated) return;
    final displayCode = (formattedOrderCode != null &&
            formattedOrderCode!.trim().isNotEmpty)
        ? formattedOrderCode!.trim()
        : 'رمز التتبع غير متاح';
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => CourierRatingBottomSheet(
        orderId: orderId,
        displayOrderCode: displayCode,
        courierName: (courierName != null && courierName!.trim().isNotEmpty)
            ? courierName!.trim()
            : 'مندوب التوصيل',
        initialStars: existingRating ?? 5,
        onSubmit: onSubmitRating!,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final stage = parseCustomerOrderStage(status);
    final isDelivered = stage == CustomerOrderStage.delivered;
    final isCancelled = stage == CustomerOrderStage.cancelled;
    final accentColor =
        isCancelled ? const Color(0xFFEF5350) : const Color(0xFFFFC107);
    final canRate = isDelivered && !isRated && onSubmitRating != null;
    final target = _targetProgress(stage, status);

    return Directionality(
      textDirection: TextDirection.rtl,
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.fromLTRB(18, 18, 18, 20),
        decoration: BoxDecoration(
          color: const Color(0xFF181818),
          borderRadius: BorderRadius.circular(20),
          border: Border.all(
            color: accentColor.withValues(alpha: 0.55),
            width: 1.3,
          ),
          boxShadow: [
            BoxShadow(
              color: accentColor.withValues(alpha: 0.10),
              blurRadius: 16,
              spreadRadius: 1,
            ),
          ],
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.start,
              children: [
                Icon(
                  Icons.two_wheeler_rounded,
                  color: accentColor,
                  size: 20,
                ),
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    _headerTitle(stage, status),
                    style: TextStyle(
                      color: accentColor,
                      fontSize: 16,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
                if (isDelivered) ...[
                  const SizedBox(width: 8),
                  Container(
                    padding: const EdgeInsets.all(3),
                    decoration: BoxDecoration(
                      color: const Color(0xFF4CAF50),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: const Icon(
                      Icons.check,
                      color: Colors.white,
                      size: 14,
                    ),
                  ),
                ],
              ],
            ),
            const SizedBox(height: 16),
            SizedBox(
              height: 155,
              width: double.infinity,
              child: TweenAnimationBuilder<double>(
                tween: Tween<double>(begin: 0.0, end: target),
                duration: const Duration(milliseconds: 950),
                curve: Curves.easeOutCubic,
                builder: (context, progress, _) {
                  return LayoutBuilder(
                    builder: (context, constraints) {
                      final size =
                          Size(constraints.maxWidth, constraints.maxHeight);
                      final curvePoint =
                          _GlowingCurvedPathPainter.pointAt(size, progress);

                      return Stack(
                        clipBehavior: Clip.none,
                        children: [
                          CustomPaint(
                            size: size,
                            painter: _GlowingCurvedPathPainter(
                              color: accentColor,
                              progress: isCancelled ? 0.0 : progress,
                            ),
                          ),
                          if (!isCancelled)
                            Positioned(
                              left: curvePoint.dx - 24,
                              top: curvePoint.dy - 24,
                              child: Container(
                                width: 48,
                                height: 48,
                                decoration: BoxDecoration(
                                  color: accentColor,
                                  shape: BoxShape.circle,
                                  boxShadow: [
                                    BoxShadow(
                                      color: accentColor.withValues(alpha: 0.65),
                                      blurRadius: 22,
                                      spreadRadius: 4,
                                    ),
                                  ],
                                ),
                                child: const Icon(
                                  Icons.two_wheeler_rounded,
                                  color: Color(0xFF141414),
                                  size: 26,
                                ),
                              ),
                            ),
                        ],
                      );
                    },
                  );
                },
              ),
            ),
            const SizedBox(height: 10),
            Material(
              color: Colors.transparent,
              child: InkWell(
                onTap: canRate ? () => _openRatingSheet(context) : null,
                borderRadius: BorderRadius.circular(12),
                child: Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 20, vertical: 10),
                  decoration: BoxDecoration(
                    color: const Color(0xFF282828),
                    borderRadius: BorderRadius.circular(12),
                    border: canRate
                        ? Border.all(
                            color: accentColor.withValues(alpha: 0.55),
                            width: 1.1,
                          )
                        : null,
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Flexible(
                        child: Text(
                          _encouragementText(stage, status),
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            color: canRate
                                ? const Color(0xFFE6E6E6)
                                : Colors.grey.shade400,
                            fontSize: 13.5,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      if (canRate) ...[
                        const SizedBox(width: 8),
                        Icon(
                          Icons.star_rounded,
                          color: accentColor,
                          size: 18,
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _GlowingCurvedPathPainter extends CustomPainter {
  final Color color;
  final double progress;

  _GlowingCurvedPathPainter({
    required this.color,
    required this.progress,
  });

  static List<Offset> _controlPoints(Size size) {
    final w = size.width;
    final h = size.height;
    return [
      Offset(w * 0.14, h * 0.78),
      Offset(w * 0.28, h * 0.10),
      Offset(w * 0.72, h * 0.68),
      Offset(w * 0.86, h * 0.18),
    ];
  }

  static Offset pointAt(Size size, double t) {
    final pts = _controlPoints(size);
    final clamped = t.clamp(0.0, 1.0);
    final u = 1.0 - clamped;
    final tt = clamped * clamped;
    final uu = u * u;
    final uuu = uu * u;
    final ttt = tt * clamped;

    final x = uuu * pts[0].dx +
        3 * uu * clamped * pts[1].dx +
        3 * u * tt * pts[2].dx +
        ttt * pts[3].dx;
    final y = uuu * pts[0].dy +
        3 * uu * clamped * pts[1].dy +
        3 * u * tt * pts[2].dy +
        ttt * pts[3].dy;
    return Offset(x, y);
  }

  Path _buildSubPath(List<Offset> pts, double tEnd) {
    final clamped = tEnd.clamp(0.0, 1.0);
    final subPath = Path();
    if (clamped <= 0.0) return subPath;
    const int steps = 40;
    final int activeSteps = (steps * clamped).ceil().clamp(1, steps);
    for (int i = 0; i <= activeSteps; i++) {
      final frac = (i / steps).clamp(0.0, clamped);
      final pt = _evalCubic(pts, frac);
      if (i == 0) {
        subPath.moveTo(pt.dx, pt.dy);
      } else {
        subPath.lineTo(pt.dx, pt.dy);
      }
    }
    return subPath;
  }

  static Offset _evalCubic(List<Offset> pts, double t) {
    final u = 1.0 - t;
    final tt = t * t;
    final uu = u * u;
    final uuu = uu * u;
    final ttt = tt * t;
    return Offset(
      uuu * pts[0].dx +
          3 * uu * t * pts[1].dx +
          3 * u * tt * pts[2].dx +
          ttt * pts[3].dx,
      uuu * pts[0].dy +
          3 * uu * t * pts[1].dy +
          3 * u * tt * pts[2].dy +
          ttt * pts[3].dy,
    );
  }

  @override
  void paint(Canvas canvas, Size size) {
    final pts = _controlPoints(size);
    final fullPath = Path()
      ..moveTo(pts[0].dx, pts[0].dy)
      ..cubicTo(
        pts[1].dx,
        pts[1].dy,
        pts[2].dx,
        pts[2].dy,
        pts[3].dx,
        pts[3].dy,
      );

    final trackPaint = Paint()
      ..color = color.withValues(alpha: 0.16)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 4.0
      ..strokeCap = StrokeCap.round;

    canvas.drawPath(fullPath, trackPaint);

    if (progress > 0.0) {
      final activePath = _buildSubPath(pts, progress);
      final glowPaint = Paint()
        ..color = color.withValues(alpha: 0.42)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 12.0
        ..strokeCap = StrokeCap.round
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 9);

      final linePaint = Paint()
        ..color = color
        ..style = PaintingStyle.stroke
        ..strokeWidth = 5.5
        ..strokeCap = StrokeCap.round;

      canvas.drawPath(activePath, glowPaint);
      canvas.drawPath(activePath, linePaint);
    }
  }

  @override
  bool shouldRepaint(covariant _GlowingCurvedPathPainter oldDelegate) {
    return oldDelegate.color != color || oldDelegate.progress != progress;
  }
}

/// نافذة تقييم المندوب التفاعلية عند التسليم
class CourierRatingBottomSheet extends StatefulWidget {
  final dynamic orderId;
  final String? displayOrderCode;
  final String courierName;
  final int initialStars;
  final Future<void> Function(int rating, String comment, List<String> tags)?
      onSubmit;

  const CourierRatingBottomSheet({
    super.key,
    required this.orderId,
    this.displayOrderCode,
    required this.courierName,
    this.initialStars = 5,
    required this.onSubmit,
  });

  @override
  State<CourierRatingBottomSheet> createState() =>
      _CourierRatingBottomSheetState();
}

class _CourierRatingBottomSheetState extends State<CourierRatingBottomSheet> {
  late int _selectedStars;
  bool _submitting = false;
  final TextEditingController _commentController = TextEditingController();
  final Set<String> _selectedTags = {};

  static const List<String> _quickTags = [
    'سرعة التوصيل',
    'تعامل راقٍ ومحترم',
    'الطلب وصل بحالة ممتازة',
    'التزام بالموعد',
  ];

  @override
  void initState() {
    super.initState();
    _selectedStars = widget.initialStars.clamp(1, 5);
  }

  @override
  void dispose() {
    _commentController.dispose();
    super.dispose();
  }

  Future<void> _handleSend() async {
    if (_submitting) return;
    final submitFn = widget.onSubmit;
    if (submitFn == null) return;
    setState(() => _submitting = true);
    try {
      await submitFn(
        _selectedStars,
        _commentController.text.trim(),
        _selectedTags.toList(),
      );
      if (mounted) Navigator.of(context).pop();
    } catch (e) {
      if (mounted) {
        setState(() => _submitting = false);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('تعذر إرسال التقييم: $e')),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    const gold = Color(0xFFFFC107);
    final bottomInset = MediaQuery.of(context).viewInsets.bottom;
    final codeLabel = (widget.displayOrderCode != null &&
            widget.displayOrderCode!.trim().isNotEmpty)
        ? widget.displayOrderCode!.trim()
        : '#${widget.orderId}';

    return Directionality(
      textDirection: TextDirection.rtl,
      child: Container(
        padding: EdgeInsets.fromLTRB(20, 16, 20, 20 + bottomInset),
        decoration: const BoxDecoration(
          color: Color(0xFF1A1A1A),
          borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 42,
              height: 4,
              decoration: BoxDecoration(
                color: Colors.grey.shade700,
                borderRadius: BorderRadius.circular(4),
              ),
            ),
            const SizedBox(height: 16),
            Text(
              'تقييم المندوب — طلب $codeLabel',
              style: const TextStyle(
                color: gold,
                fontSize: 17,
                fontWeight: FontWeight.bold,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              'كيف كانت تجربتك مع ${widget.courierName}؟',
              style: TextStyle(color: Colors.grey.shade300, fontSize: 14),
            ),
            const SizedBox(height: 16),
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: List.generate(5, (index) {
                final starValue = index + 1;
                final active = starValue <= _selectedStars;
                return IconButton(
                  onPressed: () => setState(() => _selectedStars = starValue),
                  icon: Icon(
                    active ? Icons.star_rounded : Icons.star_outline_rounded,
                    color: active ? gold : Colors.grey.shade600,
                    size: 38,
                  ),
                );
              }),
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              alignment: WrapAlignment.center,
              children: _quickTags.map((tag) {
                final selected = _selectedTags.contains(tag);
                return FilterChip(
                  label: Text(tag),
                  selected: selected,
                  selectedColor: gold.withValues(alpha: 0.22),
                  checkmarkColor: gold,
                  backgroundColor: const Color(0xFF262626),
                  labelStyle: TextStyle(
                    color: selected ? gold : Colors.grey.shade300,
                    fontSize: 12.5,
                  ),
                  side: BorderSide(
                    color: selected ? gold : Colors.grey.shade800,
                  ),
                  onSelected: (val) {
                    setState(() {
                      if (val) {
                        _selectedTags.add(tag);
                      } else {
                        _selectedTags.remove(tag);
                      }
                    });
                  },
                );
              }).toList(),
            ),
            const SizedBox(height: 14),
            TextField(
              controller: _commentController,
              maxLines: 2,
              style: const TextStyle(color: Colors.white),
              decoration: InputDecoration(
                hintText: 'اكتب ملاحظة اختيارية للمندوب...',
                hintStyle: TextStyle(color: Colors.grey.shade500),
                filled: true,
                fillColor: const Color(0xFF242424),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(14),
                  borderSide: BorderSide.none,
                ),
              ),
            ),
            const SizedBox(height: 16),
            SizedBox(
              width: double.infinity,
              height: 48,
              child: ElevatedButton(
                onPressed: _submitting ? null : _handleSend,
                style: ElevatedButton.styleFrom(
                  backgroundColor: gold,
                  foregroundColor: Colors.black,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(14),
                  ),
                ),
                child: _submitting
                    ? const SizedBox(
                        width: 22,
                        height: 22,
                        child: CircularProgressIndicator(
                          strokeWidth: 2.5,
                          color: Colors.black,
                        ),
                      )
                    : const Text(
                        'إرسال التقييم',
                        style: TextStyle(
                          fontSize: 15.5,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
