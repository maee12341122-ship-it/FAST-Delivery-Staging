import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../providers/app_state.dart';
import '../../utils/constants.dart';
import '../../widgets/otp_confirm_dialog.dart';
import 'map_location_screen.dart';

class EditProfileScreen extends StatefulWidget {
  const EditProfileScreen({super.key});

  @override
  State<EditProfileScreen> createState() => _EditProfileScreenState();
}

class _EditProfileScreenState extends State<EditProfileScreen> {
  late TextEditingController _nameController;
  late TextEditingController _phoneController;
  late TextEditingController _addressController;

  final FocusNode _nameFocus = FocusNode();
  final FocusNode _phoneFocus = FocusNode();
  final FocusNode _addressFocus = FocusNode();

  String _initialNormalizedPhone = '';
  bool _isSaving = false;

  String _normalizePhoneDigits(String phone) {
    var clean = phone.trim().replaceAll(RegExp(r'[^0-9]'), '');
    if (clean.startsWith('00967') && clean.length > 9) {
      clean = clean.substring(5);
    }
    if (clean.startsWith('967') && clean.length > 9) {
      clean = clean.substring(3);
    }
    if (clean.startsWith('0') && clean.length > 9) {
      clean = clean.substring(1);
    }
    return clean;
  }

  @override
  void initState() {
    super.initState();
    final appState = context.read<AppState>();
    final profile = appState.userProfile;

    final rawPhone = profile?['phone']?.toString() ?? '';
    _initialNormalizedPhone = _normalizePhoneDigits(rawPhone);

    _nameController = TextEditingController(
      text: profile?['name']?.toString() ?? '',
    );
    _phoneController = TextEditingController(
      text: _initialNormalizedPhone.isNotEmpty
          ? _initialNormalizedPhone
          : rawPhone,
    );
    _addressController = TextEditingController(
      text: profile?['address']?.toString() ?? '',
    );
  }

  @override
  void dispose() {
    _nameController.dispose();
    _phoneController.dispose();
    _addressController.dispose();
    _nameFocus.dispose();
    _phoneFocus.dispose();
    _addressFocus.dispose();
    super.dispose();
  }

  Future<bool> _verifyNewPhoneWithOtp(
    AppState appState,
    String newNormalizedPhone,
  ) async {
    try {
      await appState.requestOtpForPhone(newNormalizedPhone);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('تعذر إرسال رمز التحقق OTP: $e')),
        );
      }
      return false;
    }

    if (!mounted) return false;
    final otpController = TextEditingController();
    bool verified = false;

    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) {
        bool isVerifying = false;
        String? errorText;

        return StatefulBuilder(
          builder: (context, setDialogState) {
            return Directionality(
              textDirection: TextDirection.rtl,
              child: AlertDialog(
                backgroundColor: const Color(0xFF1E1E1E),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(14),
                  side: BorderSide(color: AppConstants.gold.withOpacity(0.5)),
                ),
                title: Text(
                  'تأكيد رقم الهاتف الجديد 🔐',
                  style: TextStyle(
                    color: AppConstants.gold,
                    fontWeight: FontWeight.bold,
                    fontSize: 16,
                  ),
                ),
                content: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'تم إرسال رمز التحقق إلى الرقم $newNormalizedPhone لفتح سجل جديد للرقم الجديد.',
                      style: const TextStyle(
                        color: Colors.white70,
                        fontSize: 13,
                      ),
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: otpController,
                      keyboardType: TextInputType.number,
                      style: const TextStyle(color: Colors.white),
                      decoration: InputDecoration(
                        labelText: 'أدخل رمز التحقق (OTP)',
                        labelStyle: const TextStyle(color: Colors.grey),
                        errorText: errorText,
                        filled: true,
                        fillColor: const Color(0xFF121212),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(10),
                        ),
                      ),
                    ),
                  ],
                ),
                actions: [
                  TextButton(
                    onPressed: isVerifying
                        ? null
                        : () {
                            Navigator.pop(dialogContext);
                          },
                    child: const Text(
                      'إلغاء',
                      style: TextStyle(color: Colors.grey),
                    ),
                  ),
                  ElevatedButton(
                    style: ElevatedButton.styleFrom(
                      backgroundColor: AppConstants.gold,
                      foregroundColor: Colors.black,
                    ),
                    onPressed: isVerifying
                        ? null
                        : () async {
                            final code = otpController.text.trim();
                            if (code.isEmpty) {
                              setDialogState(() {
                                errorText = 'الرجاء إدخال رمز التحقق';
                              });
                              return;
                            }
                            setDialogState(() {
                              isVerifying = true;
                              errorText = null;
                            });
                            try {
                              final ok = await appState.verifyOtpAndLogin(
                                newNormalizedPhone,
                                code,
                              );
                              if (ok) {
                                verified = true;
                                if (dialogContext.mounted) {
                                  Navigator.pop(dialogContext);
                                }
                              } else {
                                setDialogState(() {
                                  isVerifying = false;
                                  errorText = 'رمز التحقق غير صحيح';
                                });
                              }
                            } catch (e) {
                              setDialogState(() {
                                isVerifying = false;
                                errorText = e
                                    .toString()
                                    .replaceAll('Exception: ', '');
                              });
                            }
                          },
                    child: isVerifying
                        ? const SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: Colors.black,
                            ),
                          )
                        : const Text(
                            'تحقق وفتح السجل',
                            style: TextStyle(fontWeight: FontWeight.bold),
                          ),
                  ),
                ],
              ),
            );
          },
        );
      },
    );

    otpController.dispose();
    return verified;
  }

  Future<void> _saveProfile() async {
    if (_isSaving) return;

    final name = _nameController.text.trim();
    final rawPhone = _phoneController.text.trim();
    final newNormalizedPhone = _normalizePhoneDigits(rawPhone);
    final address = _addressController.text.trim();

    if (name.isEmpty || newNormalizedPhone.isEmpty || address.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('الرجاء إدخال الاسم ورقم الهاتف والعنوان'),
        ),
      );
      return;
    }

    setState(() => _isSaving = true);
    final appState = context.read<AppState>();

    try {
      final phoneChanged = _initialNormalizedPhone.isNotEmpty &&
          newNormalizedPhone != _initialNormalizedPhone;

      // لا يتم الحفظ إلا بعد تأكيد الرقم برمز OTP، سواء تغيّر الرقم أو بقي كما هو.
      final bool verified = phoneChanged
          ? await _verifyNewPhoneWithOtp(appState, newNormalizedPhone)
          : await confirmPhoneWithOtp(
              context,
              appState,
              newNormalizedPhone,
              title: 'تأكيد حفظ البيانات 🔐',
              message:
                  'لحماية حسابك، تم إرسال رمز التحقق إلى الرقم $newNormalizedPhone. أدخله لتأكيد حفظ التعديلات.',
              confirmLabel: 'تحقق وحفظ',
            );
      if (!verified) {
        if (mounted) {
          setState(() => _isSaving = false);
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('لم يتم حفظ التعديلات لأن رقم الهاتف لم يتم تأكيده.'),
            ),
          );
        }
        return;
      }
      if (phoneChanged) {
        _initialNormalizedPhone = newNormalizedPhone;
      }

      await appState.saveUserProfileDetails(name, address);
      await appState.fetchUserAddressesFromSupabase();

      if (!mounted) return;
      Navigator.pop(context);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            phoneChanged
                ? 'تم التحقق بالرمز وفتح سجل الرقم الجديد وحفظ البيانات ✅'
                : 'تم حفظ وتحديث بيانات الحساب بنجاح! ✅',
          ),
        ),
      );
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('تعذر حفظ البيانات: $e')),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _isSaving = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: () => FocusScope.of(context).unfocus(),
      child: Directionality(
        textDirection: TextDirection.rtl,
        child: Scaffold(
          backgroundColor: const Color(0xFF121212),
          appBar: AppBar(
            title: Text(
              'تعديل الحساب الشخصي ⚙️',
              style: TextStyle(
                color: AppConstants.gold,
                fontWeight: FontWeight.bold,
                fontSize: 16,
              ),
            ),
            backgroundColor: const Color(0xFF1E1E1E),
            iconTheme: IconThemeData(color: AppConstants.gold),
          ),
          body: SingleChildScrollView(
            padding: const EdgeInsets.all(16.0),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                TextField(
                  controller: _nameController,
                  focusNode: _nameFocus,
                  textInputAction: TextInputAction.next,
                  onSubmitted: (_) {
                    FocusScope.of(context).requestFocus(_phoneFocus);
                  },
                  style: const TextStyle(color: Colors.white),
                  decoration: InputDecoration(
                    labelText: 'الاسم الشخصي',
                    labelStyle: const TextStyle(color: Colors.grey),
                    prefixIcon: Icon(Icons.person, color: AppConstants.gold),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                    filled: true,
                    fillColor: const Color(0xFF1E1E1E),
                  ),
                ),
                const SizedBox(height: 15),

                TextField(
                  controller: _phoneController,
                  focusNode: _phoneFocus,
                  keyboardType: TextInputType.phone,
                  textInputAction: TextInputAction.next,
                  onSubmitted: (_) {
                    FocusScope.of(context).requestFocus(_addressFocus);
                  },
                  style: const TextStyle(color: Colors.white),
                  decoration: InputDecoration(
                    labelText: 'رقم الهاتف (تغييره يطلب رمز تحقق OTP)',
                    labelStyle: const TextStyle(color: Colors.grey),
                    prefixIcon: Icon(Icons.phone, color: AppConstants.gold),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                    filled: true,
                    fillColor: const Color(0xFF1E1E1E),
                  ),
                ),
                const SizedBox(height: 15),

                TextField(
                  controller: _addressController,
                  focusNode: _addressFocus,
                  textInputAction: TextInputAction.done,
                  onSubmitted: (_) => _saveProfile(),
                  style: const TextStyle(color: Colors.white),
                  decoration: InputDecoration(
                    labelText: 'العنوان (اكتب عنوانك بالتفصيل)',
                    labelStyle: const TextStyle(color: Colors.grey),
                    prefixIcon: Icon(Icons.home, color: AppConstants.gold),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                    filled: true,
                    fillColor: const Color(0xFF1E1E1E),
                  ),
                ),
                const SizedBox(height: 20),

                Text(
                  'تحديد الموقع الجغرافي على الخريطة 🗺️',
                  style: TextStyle(
                    fontWeight: FontWeight.bold,
                    fontSize: 16,
                    color: AppConstants.gold,
                  ),
                ),
                const SizedBox(height: 5),
                const Text(
                  'انقر على الخريطة أدناه لفتح خريطة جوجل وتحديد موقع منزلك أو نقطة التوصيل بدقة.',
                  style: TextStyle(fontSize: 12, color: Colors.grey),
                ),
                const SizedBox(height: 10),

                GestureDetector(
                  onTap: () async {
                    final result = await Navigator.push(
                      context,
                      MaterialPageRoute(
                        builder: (context) => const MapLocationScreen(),
                      ),
                    );

                    if (result != null && result is Map) {
                      final address = result['address'] as String?;
                      final latLng = result['latLng'];

                      setState(() {
                        if (address != null && address.isNotEmpty) {
                          if (latLng != null) {
                            final lat = latLng.latitude;
                            final lng = latLng.longitude;
                            // 6 خانات عشرية (≈0.1 متر) بدل 4 (≈11 متراً) حتى لا يتحرك
                            // الدبوس عن مكان العميل الحقيقي عند فتحه في خرائط جوجل.
                            final formattedCoords =
                                '(${lat.toStringAsFixed(6)}, ${lng.toStringAsFixed(6)})';

                            // الشاشة السابقة تضيف وسم الإحداثيات للعنوان؛ نزيله هنا
                            // لنتجنب تكرار الإحداثيات بدقتين مختلفتين داخل العنوان.
                            final baseAddress = ((result['cleanAddress'] as String?) ??
                                    address)
                                .replaceAll(
                                    RegExp(
                                        r'\s*\(\s*[+-]?\d+\.\d+\s*,\s*[+-]?\d+\.\d+\s*\)'),
                                    '')
                                .trim();

                            _addressController.text =
                                '$baseAddress (الإحداثيات: $formattedCoords)';
                          } else {
                            _addressController.text = address;
                          }
                        }
                      });

                      if (context.mounted) {
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(
                            content: Text(
                              'تم تحديث العنوان والإحداثيات بنجاح! 📍',
                            ),
                          ),
                        );
                      }
                    }
                  },
                  child: Container(
                    height: 200,
                    width: double.infinity,
                    decoration: BoxDecoration(
                      border: Border.all(color: AppConstants.gold, width: 1.5),
                      borderRadius: BorderRadius.circular(16),
                      color: const Color(0xFF1E1E1E),
                    ),
                    child: Stack(
                      alignment: Alignment.center,
                      children: [
                        Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Icon(Icons.map, size: 50, color: AppConstants.gold),
                            const SizedBox(height: 8),
                            const Text(
                              'اضغط هنا لفتح خريطة جوجل التفاعلية 📍',
                              style: TextStyle(
                                color: Colors.white70,
                                fontWeight: FontWeight.bold,
                                fontSize: 13,
                              ),
                            ),
                          ],
                        ),
                        Positioned(
                          bottom: 12,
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
                              'تحديد الدبوس على موقعك',
                              style: TextStyle(
                                fontSize: 11,
                                color: AppConstants.gold,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 30),

                SizedBox(
                  width: double.infinity,
                  height: 50,
                  child: ElevatedButton(
                    style: ElevatedButton.styleFrom(
                      backgroundColor: AppConstants.gold,
                      foregroundColor: Colors.black,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12),
                      ),
                    ),
                    onPressed: _isSaving ? null : _saveProfile,
                    child: _isSaving
                        ? const SizedBox(
                            width: 22,
                            height: 22,
                            child: CircularProgressIndicator(
                              color: Colors.black,
                              strokeWidth: 2,
                            ),
                          )
                        : const Text(
                            'حفظ التعديلات 🚀',
                            style: TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
