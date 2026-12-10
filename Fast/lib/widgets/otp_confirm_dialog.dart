import 'package:flutter/material.dart';

import '../providers/app_state.dart';
import '../utils/constants.dart';

/// يرسل رمز OTP إلى [phone] ويطلب من المستخدم إدخاله.
/// يعيد true فقط إذا نجح التحقق، وfalse إذا ألغى المستخدم أو فشل الإرسال.
/// يُستخدم قبل أي حفظ لبيانات الحساب أو العناوين.
Future<bool> confirmPhoneWithOtp(
  BuildContext context,
  AppState appState,
  String phone, {
  String title = 'تأكيد رقم الهاتف 🔐',
  String? message,
  String confirmLabel = 'تحقق وحفظ',
}) async {
  final cleanPhone = phone.trim();
  if (cleanPhone.isEmpty) {
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('لا يوجد رقم هاتف لتأكيده، سجّل الدخول أولاً.')),
    );
    return false;
  }

  try {
    await appState.requestOtpForPhone(cleanPhone);
  } catch (e) {
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            'تعذر إرسال رمز التحقق OTP: ${e.toString().replaceAll('Exception: ', '')}',
          ),
        ),
      );
    }
    return false;
  }

  if (!context.mounted) return false;

  final otpController = TextEditingController();
  bool verified = false;

  await showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (dialogContext) {
      bool isVerifying = false;
      bool isResending = false;
      String? errorText;
      String? infoText;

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
                title,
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
                    message ??
                        'تم إرسال رمز التحقق إلى الرقم $cleanPhone. أدخله لتأكيد حفظ التعديلات.',
                    style: const TextStyle(color: Colors.white70, fontSize: 13),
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
                      helperText: infoText,
                      filled: true,
                      fillColor: const Color(0xFF121212),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(10),
                      ),
                    ),
                  ),
                  Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: TextButton(
                      onPressed: (isVerifying || isResending)
                          ? null
                          : () async {
                              setDialogState(() {
                                isResending = true;
                                errorText = null;
                                infoText = null;
                              });
                              try {
                                await appState.requestOtpForPhone(cleanPhone);
                                setDialogState(() {
                                  isResending = false;
                                  infoText = 'تم إرسال رمز جديد';
                                });
                              } catch (e) {
                                setDialogState(() {
                                  isResending = false;
                                  errorText = e
                                      .toString()
                                      .replaceAll('Exception: ', '');
                                });
                              }
                            },
                      child: Text(
                        'إعادة إرسال الرمز',
                        style: TextStyle(
                          color: AppConstants.gold,
                          fontSize: 12.5,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
              actions: [
                TextButton(
                  onPressed: isVerifying
                      ? null
                      : () => Navigator.pop(dialogContext),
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
                            infoText = null;
                          });
                          try {
                            final ok = await appState.verifyOtpAndLogin(
                              cleanPhone,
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
                              errorText =
                                  e.toString().replaceAll('Exception: ', '');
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
                      : Text(
                          confirmLabel,
                          style: const TextStyle(fontWeight: FontWeight.bold),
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
