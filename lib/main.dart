import 'dart:math';
import 'dart:async';
import 'dart:ui' show ImageFilter;
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:http/http.dart' as http;
import 'dart:convert';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:cached_network_image/cached_network_image.dart';
import 'package:shimmer/shimmer.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:local_auth/local_auth.dart';
import 'package:video_player/video_player.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'dart:io' show File;
import 'package:share_plus/share_plus.dart';
import 'package:path_provider/path_provider.dart';
import 'package:image_picker/image_picker.dart';

// ============================================
// CONFIGURATION
// ============================================
const String kVpsBase       = 'https://api.tchipa.co.uk';
const String kAgentTelegram = 'https://t.me/tchipa_UK';
// Build Google Play (--dart-define=PLAY_STORE=true) : sans adresses USDT ni mise à jour par APK.
const bool   kPlayBuild     = bool.fromEnvironment('PLAY_STORE');
// CI passes --dart-define=BUILD_NUMBER=<run number> and publishes version.json next to
// the APK; a local build stays at 0 and never nags about updates.
const int    kBuildNumber   = int.fromEnvironment('BUILD_NUMBER');
const String kApkUrl        = 'https://github.com/tarik9991/tchipa-app/releases/latest/download/app-release.apk';
const String kVersionUrl    = 'https://github.com/tarik9991/tchipa-app/releases/latest/download/version.json';
const double kExchangeRate  = 242.0;

class UserProfile {
  static String name = '';
  static String phone = '';
  static String email = '';
  // Local mirror of /auth/pin-status. Once true, the device knows the user
  // completed PIN setup + email verification for this phone, so we stop
  // prompting at startup. The backend remains the source of truth — if a
  // claim fails with PIN_NOT_SET we re-trigger the setup flow.
  static bool pinSet = false;

  static bool get isEmpty =>
      name.trim().isEmpty || phone.trim().isEmpty;

  static Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    name  = prefs.getString('profile_name')  ?? '';
    phone = prefs.getString('profile_phone') ?? '';
    email = prefs.getString('profile_email') ?? '';
    pinSet = prefs.getBool('profile_pin_set') ?? false;
  }

  static Future<void> save() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('profile_name',  name);
    await prefs.setString('profile_phone', phone);
    await prefs.setString('profile_email', email);
    await prefs.setBool('profile_pin_set', pinSet);
  }
}

// ============================================
// PIN SETUP HELPER — orchestrates setup + email verification UX
// ============================================
class PinSetup {
  // Full first-time flow: confirm we don't already have a verified PIN,
  // collect a 4-digit PIN, send the magic link, then block on a polling
  // "check your email" dialog until the user confirms or cancels.
  // Returns true if pinSet is now true.
  static Future<bool> run(BuildContext context) async {
    final phone = UserProfile.phone.trim();
    final email = UserProfile.email.trim();
    if (phone.isEmpty || email.isEmpty) return false;

    // Reconcile with backend: maybe this device reinstalled and the PIN
    // is already set on this phone server-side.
    try {
      final status = await PinApi.authPinStatus(phone);
      if (status.exists && status.verified) {
        UserProfile.pinSet = true;
        await UserProfile.save();
        if (context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
            content: Text('PIN déjà configuré pour ce numéro.'),
          ));
        }
        return true;
      }
    } catch (_) { /* network — let user retry via the dialog */ }

    if (!context.mounted) return false;
    final pin = await _askForNewPin(context);
    if (pin == null) return false;

    if (!context.mounted) return false;
    try {
      await PinApi.authSetupPin(phone: phone, email: email, pin: pin);
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(e.toString().replaceFirst('Exception: ', '')),
          backgroundColor: Colors.redAccent,
        ));
      }
      return false;
    }

    if (!context.mounted) return false;
    final verified = await _awaitEmailVerification(context, phone: phone, email: email);
    if (verified) {
      UserProfile.pinSet = true;
      await UserProfile.save();
    }
    return verified;
  }

  // Change-PIN flow — assumes pinSet=true. Asks for old PIN + new PIN twice.
  static Future<void> changePinDialog(BuildContext context) async {
    final phone = UserProfile.phone.trim();
    if (phone.isEmpty) return;
    final oldPinCtrl = TextEditingController();
    final newPinCtrl = TextEditingController();
    final confirmCtrl = TextEditingController();
    String? errorMsg;
    bool busy = false;

    await showDialog<void>(
      context: context,
      builder: (dialogCtx) => StatefulBuilder(builder: (dialogCtx, setDlg) {
        Future<void> submit() async {
          final oldPin = oldPinCtrl.text.trim();
          final newPin = newPinCtrl.text.trim();
          final confirm = confirmCtrl.text.trim();
          if (!RegExp(r'^\d{4,6}$').hasMatch(oldPin)) {
            setDlg(() => errorMsg = 'Ancien PIN invalide');
            return;
          }
          if (!RegExp(r'^\d{4,6}$').hasMatch(newPin)) {
            setDlg(() => errorMsg = 'Nouveau PIN: 4 à 6 chiffres');
            return;
          }
          if (newPin != confirm) {
            setDlg(() => errorMsg = 'Confirmation différente');
            return;
          }
          setDlg(() { busy = true; errorMsg = null; });
          try {
            await PinApi.authChangePin(phone: phone, oldPin: oldPin, newPin: newPin);
            if (dialogCtx.mounted) Navigator.of(dialogCtx).pop();
          } catch (e) {
            setDlg(() { busy = false; errorMsg = e.toString().replaceFirst('Exception: ', ''); });
          }
        }
        return AlertDialog(
          backgroundColor: AppColors.surface,
          title: const Text('Changer mon PIN'),
          content: Column(mainAxisSize: MainAxisSize.min, children: [
            _pinField(oldPinCtrl, hint: 'Ancien PIN', enabled: !busy),
            const SizedBox(height: 12),
            _pinField(newPinCtrl, hint: 'Nouveau PIN', enabled: !busy),
            const SizedBox(height: 12),
            _pinField(confirmCtrl, hint: 'Confirmer', enabled: !busy),
            if (errorMsg != null) ...[
              const SizedBox(height: 8),
              Text(errorMsg!,
                  style: const TextStyle(color: Colors.redAccent, fontSize: 12)),
            ],
          ]),
          actions: [
            TextButton(
              onPressed: busy ? null : () => Navigator.of(dialogCtx).pop(),
              child: const Text('Annuler'),
            ),
            ElevatedButton(
              onPressed: busy ? null : submit,
              child: busy
                  ? const SizedBox(width: 16, height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2))
                  : const Text('Enregistrer'),
            ),
          ],
        );
      }),
    );
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
        content: Text('PIN mis à jour'),
      ));
    }
  }

  // ----- internals -----

  static Future<String?> _askForNewPin(BuildContext context) async {
    final pinCtrl = TextEditingController();
    final confirmCtrl = TextEditingController();
    String? errorMsg;
    String? result;
    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (dialogCtx) => StatefulBuilder(builder: (dialogCtx, setDlg) {
        Future<void> submit() async {
          final pin = pinCtrl.text.trim();
          final confirm = confirmCtrl.text.trim();
          if (!RegExp(r'^\d{4,6}$').hasMatch(pin)) {
            setDlg(() => errorMsg = 'PIN: 4 à 6 chiffres');
            return;
          }
          if (pin != confirm) {
            setDlg(() => errorMsg = 'Confirmation différente');
            return;
          }
          result = pin;
          if (dialogCtx.mounted) Navigator.of(dialogCtx).pop();
        }
        return AlertDialog(
          backgroundColor: AppColors.surface,
          title: const Text('Crée ton PIN Tchipa'),
          content: Column(mainAxisSize: MainAxisSize.min, children: [
            Text(
              'Ce PIN est ton secret. Seul toi peux récupérer une carte envoyée à ton numéro. '
              'Ne le partage avec personne, pas même un agent.',
              style: TextStyle(color: AppColors.textSub, fontSize: 12.5),
            ),
            const SizedBox(height: 16),
            _pinField(pinCtrl, hint: 'PIN à 4 chiffres', enabled: true),
            const SizedBox(height: 12),
            _pinField(confirmCtrl, hint: 'Confirmer', enabled: true),
            if (errorMsg != null) ...[
              const SizedBox(height: 8),
              Text(errorMsg!,
                  style: const TextStyle(color: Colors.redAccent, fontSize: 12)),
            ],
          ]),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogCtx).pop(),
              child: const Text('Annuler'),
            ),
            ElevatedButton(onPressed: submit, child: const Text('Continuer')),
          ],
        );
      }),
    );
    return result;
  }

  // Shows a "check your email" panel and polls /auth/pin-status until
  // verified or cancelled. Auto-poll every 4s for up to ~10 minutes.
  static Future<bool> _awaitEmailVerification(
      BuildContext context, {required String phone, required String email}) async {
    bool verified = false;
    Timer? pollTimer;
    String? errorMsg;
    bool busy = false;

    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (dialogCtx) => StatefulBuilder(builder: (dialogCtx, setDlg) {
        Future<void> checkNow() async {
          setDlg(() { busy = true; errorMsg = null; });
          try {
            final s = await PinApi.authPinStatus(phone);
            if (s.exists && s.verified) {
              verified = true;
              if (dialogCtx.mounted) Navigator.of(dialogCtx).pop();
              return;
            }
            setDlg(() { busy = false; errorMsg = 'Email pas encore vérifié.'; });
          } catch (e) {
            setDlg(() { busy = false; errorMsg = e.toString().replaceFirst('Exception: ', ''); });
          }
        }
        pollTimer ??= Timer.periodic(const Duration(seconds: 4), (_) async {
          try {
            final s = await PinApi.authPinStatus(phone);
            if (s.exists && s.verified) {
              verified = true;
              pollTimer?.cancel();
              if (dialogCtx.mounted) Navigator.of(dialogCtx).pop();
            }
          } catch (_) {}
        });
        return AlertDialog(
          backgroundColor: AppColors.surface,
          title: const Text('Vérifie ton email'),
          content: Column(mainAxisSize: MainAxisSize.min, children: [
            Icon(Icons.mark_email_unread_rounded,
                color: const Color(0xFFFF6A00), size: 48),
            const SizedBox(height: 12),
            Text(
              'On t\'a envoyé un lien à\n$email\n\nClique-le, puis reviens ici.',
              textAlign: TextAlign.center,
              style: TextStyle(color: AppColors.textSub, fontSize: 13),
            ),
            if (errorMsg != null) ...[
              const SizedBox(height: 8),
              Text(errorMsg!, textAlign: TextAlign.center,
                  style: const TextStyle(color: Colors.redAccent, fontSize: 12)),
            ],
          ]),
          actions: [
            TextButton(
              onPressed: busy
                  ? null
                  : () {
                      pollTimer?.cancel();
                      Navigator.of(dialogCtx).pop();
                    },
              child: const Text('Plus tard'),
            ),
            ElevatedButton(
              onPressed: busy ? null : checkNow,
              child: busy
                  ? const SizedBox(width: 16, height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2))
                  : const Text('J\'ai cliqué'),
            ),
          ],
        );
      }),
    );
    pollTimer?.cancel();
    return verified;
  }

  static Widget _pinField(TextEditingController c, {required String hint, required bool enabled}) {
    return TextField(
      controller: c,
      enabled: enabled,
      autofocus: true,
      keyboardType: TextInputType.number,
      obscureText: true,
      maxLength: 6,
      textAlign: TextAlign.center,
      style: TextStyle(color: AppColors.inputFg, fontSize: 20, letterSpacing: 6),
      decoration: InputDecoration(counterText: '', hintText: hint),
    );
  }
}

// ============================================
// PIN API (/auth/*) — PIN du solde Tchipa
// ============================================
class PinApi {
  // ----- /auth/* — PIN setup + email magic-link -----

  // Triggers a magic-link email. The backend stores the PIN hash immediately
  // but marks the row unverified until the link is clicked. Throws on
  // PIN_ALREADY_SET so the UI can route to change-pin instead.
  static Future<void> authSetupPin({
    required String phone,
    required String email,
    required String pin,
    String? deviceId,
  }) async {
    final resp = await http
        .post(
          Uri.parse('$kVpsBase/auth/setup-pin'),
          headers: {'Content-Type': 'application/json'},
          body: jsonEncode({
            'phone': phone,
            'email': email,
            'pin':   pin,
            if (deviceId != null) 'device_id': deviceId,
          }),
        )
        .timeout(const Duration(seconds: 20));
    final body = jsonDecode(resp.body) as Map<String, dynamic>;
    if (resp.statusCode == 200) return;
    throw Exception(body['message']?.toString() ?? body['error']?.toString() ?? 'Erreur setup PIN (${resp.statusCode})');
  }

  static Future<({bool exists, bool verified, String? email})> authPinStatus(String phone) async {
    final resp = await http
        .get(Uri.parse('$kVpsBase/auth/pin-status?phone=${Uri.encodeComponent(phone)}'))
        .timeout(const Duration(seconds: 15));
    final body = jsonDecode(resp.body) as Map<String, dynamic>;
    if (resp.statusCode != 200) {
      throw Exception(body['error']?.toString() ?? 'Erreur statut PIN');
    }
    return (
      exists:   body['exists'] == true,
      verified: body['verified'] == true,
      email:    body['email']?.toString(),
    );
  }

  static Future<void> authChangePin({
    required String phone,
    required String oldPin,
    required String newPin,
  }) async {
    final resp = await http
        .post(
          Uri.parse('$kVpsBase/auth/change-pin'),
          headers: {'Content-Type': 'application/json'},
          body: jsonEncode({'phone': phone, 'old_pin': oldPin, 'new_pin': newPin}),
        )
        .timeout(const Duration(seconds: 15));
    final body = jsonDecode(resp.body) as Map<String, dynamic>;
    if (resp.statusCode == 200) return;
    throw Exception(body['error']?.toString() ?? 'Erreur changement PIN (${resp.statusCode})');
  }
}

final ValueNotifier<bool>   darkModeNotifier = ValueNotifier(false);
final ValueNotifier<String> langNotifier     = ValueNotifier('fr');

class AppSettings {
  static const _kDark = 'dark_mode';
  static const _kLang = 'app_lang';

  static Future<void> load() async {
    final p = await SharedPreferences.getInstance();
    darkModeNotifier.value = p.getBool(_kDark) ?? false;
    langNotifier.value     = p.getString(_kLang) ?? 'fr';
    AppColors.update(darkModeNotifier.value);
  }

  static Future<void> setDark(bool v) async {
    darkModeNotifier.value = v;
    AppColors.update(v);
    final p = await SharedPreferences.getInstance();
    await p.setBool(_kDark, v);
  }

  static Future<void> setLang(String v) async {
    langNotifier.value = v;
    final p = await SharedPreferences.getInstance();
    await p.setString(_kLang, v);
  }
}

// ============================================
// SEMANTIC COLORS (theme-aware)
// ============================================
class AppColors {
  static Color bg       = const Color(0xFF0D1117);
  static Color surface  = const Color(0xFF0F1923);
  static Color card     = const Color(0xFF1A2332);
  static Color text     = Colors.white;
  static Color textSub  = Colors.white60;
  static Color textDim  = Colors.white38;
  static Color border   = const Color(0xFF1A2332);
  // Adaptive helpers — always readable on bg/surface/card
  static Color label    = Colors.white;       // primary label on bg
  static Color sublabel = Colors.white60;     // secondary label
  static Color hint     = Colors.white38;     // placeholder / hint
  static Color inputFg  = Colors.white;       // text-field input text
  static Color navUnsel = Colors.white38;     // unselected nav icon/label
  static bool  isDark   = true;

  static void update(bool dark) {
    isDark = dark;
    if (dark) {
      bg       = const Color(0xFF0D1117);
      surface  = const Color(0xFF0F1923);
      card     = const Color(0xFF1A2332);
      text     = Colors.white;
      textSub  = Colors.white60;
      textDim  = Colors.white38;
      border   = const Color(0xFF2A3347);
      label    = Colors.white;
      sublabel = Colors.white60;
      hint     = Colors.white38;
      inputFg  = Colors.white;
      navUnsel = Colors.white38;
    } else {
      // Clair (defaut, 2026-11-05) : blanc facon AliExpress/Temu, bords orange pale
      bg       = const Color(0xFFF6F6F6);
      surface  = const Color(0xFFFFFFFF);
      card     = const Color(0xFFFFF4EC);
      text     = const Color(0xFF1A1A1A);
      textSub  = const Color(0xFF4B5563);
      textDim  = const Color(0xFF6B7280);
      border   = const Color(0xFFFFD3B5);
      label    = const Color(0xFF1A1A1A);
      sublabel = const Color(0xFF4B5563);
      hint     = const Color(0xFF9CA3AF);
      inputFg  = const Color(0xFF1A1A1A);
      navUnsel = const Color(0xFF6B7280);
    }
  }
}

// ============================================
// TRANSLATIONS (FR / AR)
// ============================================
class _L {
  final String biometric;
  final String biometricSub;
  final String settings;
  final String language;
  final String lightMode;
  final String darkMode;

  const _L({
    required this.biometric,
    required this.biometricSub,
    required this.settings,
    required this.language,
    required this.lightMode,
    required this.darkMode,
  });
}

const _fr = _L(
  biometric: 'Protection biométrique',
  biometricSub: 'Empreinte / Face ID au démarrage',
  settings: 'Paramètres',
  language: 'Langue',
  lightMode: 'Mode clair',
  darkMode: 'Mode sombre',
);

const _ar = _L(
  biometric: 'الحماية البيومترية',
  biometricSub: 'بصمة الإصبع / Face ID عند التشغيل',
  settings: 'الإعدادات',
  language: 'اللغة',
  lightMode: 'المظهر الفاتح',
  darkMode: 'المظهر الداكن',
);

_L get L => langNotifier.value == 'ar' ? _ar : _fr;

// ============================================
// APP LOCK (biometric / device credentials)
// ============================================
class AppLock {
  static const _kEnabled = 'app_lock_enabled';

  static Future<bool> isEnabled() async {
    final p = await SharedPreferences.getInstance();
    return p.getBool(_kEnabled) ?? false;
  }

  static Future<void> setEnabled(bool v) async {
    final p = await SharedPreferences.getInstance();
    await p.setBool(_kEnabled, v);
  }

  static Future<bool> authenticate(BuildContext context) async {
    final auth = LocalAuthentication();
    try {
      final available = await auth.canCheckBiometrics || await auth.isDeviceSupported();
      if (!available) return true;
      return await auth.authenticate(
        localizedReason: 'Authentifiez-vous pour accéder à Tchipa',
        options: const AuthenticationOptions(
          biometricOnly: false,
          stickyAuth: true,
        ),
      );
    } catch (_) {
      return true;
    }
  }
}

// ============================================
// LOCK SCREEN
// ============================================
class LockScreen extends StatefulWidget {
  const LockScreen({super.key});

  @override
  State<LockScreen> createState() => _LockScreenState();
}

class _LockScreenState extends State<LockScreen> {
  bool _loading = false;
  String? _error;

  Future<void> _tryAuth() async {
    setState(() { _loading = true; _error = null; });
    final ok = await AppLock.authenticate(context);
    if (!mounted) return;
    if (ok) {
      Navigator.of(context).pushReplacement(
        PageRouteBuilder(
          pageBuilder: (_, __, ___) => const MainScreen(),
          transitionDuration: const Duration(milliseconds: 400),
          transitionsBuilder: (_, anim, __, child) =>
              FadeTransition(opacity: anim, child: child),
        ),
      );
    } else {
      setState(() { _loading = false; _error = 'Authentification refusée'; });
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _tryAuth());
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.bg,
      body: Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Container(
              width: 80, height: 80,
              decoration: BoxDecoration(
                gradient: const LinearGradient(colors: [Color(0xFFFF6A00), Color(0xFFFF3D1F)]),
                borderRadius: BorderRadius.circular(22),
              ),
              child: const Center(
                child: Text('T', style: TextStyle(color: Colors.white, fontSize: 40,
                    fontWeight: FontWeight.bold)),
              ),
            ),
            const SizedBox(height: 32),
            Text('Tchipa', style: TextStyle(color: AppColors.text, fontSize: 28,
                fontWeight: FontWeight.bold)),
            const SizedBox(height: 8),
            Text('Veuillez vous authentifier',
                style: TextStyle(color: AppColors.textSub, fontSize: 14)),
            const SizedBox(height: 40),
            if (_loading)
              const CircularProgressIndicator(color: Color(0xFFFF6A00))
            else ...[
              if (_error != null) ...[
                Text(_error!, style: const TextStyle(color: Colors.redAccent, fontSize: 13)),
                const SizedBox(height: 16),
              ],
              GestureDetector(
                onTap: _tryAuth,
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 32, vertical: 14),
                  decoration: BoxDecoration(
                    gradient: const LinearGradient(colors: [Color(0xFFFF6A00), Color(0xFFFF3D1F)]),
                    borderRadius: BorderRadius.circular(14),
                  ),
                  child: const Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.fingerprint_rounded, color: Colors.white, size: 22),
                      SizedBox(width: 10),
                      Text('S\'authentifier', style: TextStyle(color: Colors.white,
                          fontWeight: FontWeight.bold, fontSize: 15)),
                    ],
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await UserProfile.load();
  await AppSettings.load();
  await ShopApi.load();
  await Cart.load();
  runApp(const TchipaApp());
}

// ============================================
// APP
// ============================================
class TchipaApp extends StatelessWidget {
  const TchipaApp({super.key});

  ThemeData _buildTheme(bool dark) {
    final brightness = dark ? Brightness.dark : Brightness.light;
    return ThemeData(
      brightness: brightness,
      scaffoldBackgroundColor: AppColors.bg,
      primaryColor: const Color(0xFFFF6A00),
      cardColor: AppColors.surface,
      colorScheme: ColorScheme.fromSeed(
        seedColor: const Color(0xFFFF6A00),
        brightness: brightness,
        surface: AppColors.surface,
        onSurface: AppColors.text,
      ),
      fontFamily: 'SF Pro Display',
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: AppColors.surface,
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(14),
          borderSide: BorderSide.none,
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(14),
          borderSide: const BorderSide(color: Color(0xFFFF6A00)),
        ),
        contentPadding:
            const EdgeInsets.symmetric(horizontal: 18, vertical: 16),
        hintStyle: TextStyle(color: AppColors.textDim),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([darkModeNotifier, langNotifier]),
      builder: (_, __) {
        final isAr = langNotifier.value == 'ar';
        return MaterialApp(
          debugShowCheckedModeBanner: false,
          title: 'Tchipa',
          locale: Locale(langNotifier.value),
          supportedLocales: const [Locale('fr'), Locale('ar')],
          localizationsDelegates: const [
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
            GlobalCupertinoLocalizations.delegate,
          ],
          theme: _buildTheme(darkModeNotifier.value),
          builder: (ctx, child) => Directionality(
            textDirection: isAr ? TextDirection.rtl : TextDirection.ltr,
            child: child ?? const SizedBox.shrink(),
          ),
          home: const SplashScreen(),
        );
      },
    );
  }
}

// ============================================
// INTRO VIDEO — after the spinning T: full film (city → TCHIPA DZ tower →
// Mena at the reception) on first launch, then only Mena's 6 s greeting.
// ============================================
const String kIntroFullAsset  = 'assets/intro/intro.mp4';
const String kIntroShortAsset = 'assets/intro/intro_court.mp4';
const String kIntroSeenKey    = 'intro_seen';

class IntroVideoScreen extends StatefulWidget {
  final String asset;
  final Widget next;
  const IntroVideoScreen({super.key, required this.asset, required this.next});

  @override
  State<IntroVideoScreen> createState() => _IntroVideoScreenState();
}

class _IntroVideoScreenState extends State<IntroVideoScreen> {
  late final VideoPlayerController _ctrl;
  bool _done = false;
  // Browsers (PWA) refuse to autoplay with sound: start muted there and
  // offer a sound button instead of failing.
  bool _muted = kIsWeb;

  @override
  void initState() {
    super.initState();
    _ctrl = VideoPlayerController.asset(widget.asset);
    // Never leave the user on a black screen if the decoder doesn't start.
    Future.delayed(const Duration(seconds: 5), () {
      if (mounted && !_ctrl.value.isInitialized) _finish();
    });
    _ctrl.initialize().then((_) async {
      if (!mounted) return;
      await _ctrl.setVolume(_muted ? 0 : 1);
      setState(() {});
      await _ctrl.play();
    }).catchError((Object _) { _finish(); });
    _ctrl.addListener(() {
      final v = _ctrl.value;
      if (v.hasError) _finish();
      if (v.isInitialized && !v.isPlaying && v.duration > Duration.zero &&
          v.position >= v.duration) {
        _finish();
      }
    });
  }

  Future<void> _finish() async {
    if (_done) return;
    _done = true;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(kIntroSeenKey, true);
    if (!mounted) return;
    Navigator.of(context).pushReplacement(PageRouteBuilder(
      pageBuilder: (_, __, ___) => widget.next,
      transitionDuration: const Duration(milliseconds: 600),
      transitionsBuilder: (_, anim, __, child) =>
          FadeTransition(opacity: anim, child: child),
    ));
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  Widget _pill(String label, VoidCallback onTap) => Material(
        color: Colors.black.withValues(alpha: 0.45),
        shape: const StadiumBorder(
            side: BorderSide(color: Color(0x40FFFFFF))),
        child: InkWell(
          customBorder: const StadiumBorder(),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
            child: Text(label,
                style: const TextStyle(
                    color: Colors.white,
                    fontWeight: FontWeight.w600,
                    fontSize: 14)),
          ),
        ),
      );

  @override
  Widget build(BuildContext context) {
    final v = _ctrl.value;
    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(fit: StackFit.expand, children: [
        if (v.isInitialized)
          FittedBox(
            fit: BoxFit.cover,
            clipBehavior: Clip.hardEdge,
            child: SizedBox(
              width: v.size.width,
              height: v.size.height,
              child: VideoPlayer(_ctrl),
            ),
          ),
        Positioned(
          right: 16,
          bottom: 16 + MediaQuery.of(context).padding.bottom,
          child: Row(children: [
            if (_muted) ...[
              _pill('🔊 Son', () {
                setState(() => _muted = false);
                _ctrl.setVolume(1);
              }),
              const SizedBox(width: 10),
            ],
            _pill('Passer ›', _finish),
          ]),
        ),
      ]),
    );
  }
}

// ============================================
// SPLASH SCREEN
// ============================================
class SplashScreen extends StatefulWidget {
  const SplashScreen({super.key});

  @override
  State<SplashScreen> createState() => _SplashScreenState();
}

class _SplashScreenState extends State<SplashScreen>
    with TickerProviderStateMixin {
  late AnimationController _flagCtrl;
  late Animation<double> _flagAnim;
  late AnimationController _logoSpinCtrl;
  late AnimationController _logoPulseCtrl;
  late Animation<double> _logoPulse;
  late AnimationController _imgCtrl;
  late Animation<double> _imgFade;
  late AnimationController _overlayCtrl;
  late Animation<double> _overlayFade;
  late Animation<Offset> _overlaySlide;

  @override
  void initState() {
    super.initState();
    _flagCtrl = AnimationController(
        vsync: this, duration: const Duration(seconds: 4))
      ..repeat();
    _flagAnim =
        Tween<double>(begin: 0, end: 2 * pi).animate(_flagCtrl);
    _logoSpinCtrl = AnimationController(
        vsync: this, duration: const Duration(seconds: 9))
      ..repeat();
    _logoPulseCtrl = AnimationController(
        vsync: this, duration: const Duration(milliseconds: 2400))
      ..repeat(reverse: true);
    _logoPulse = Tween<double>(begin: 0.94, end: 1.06).animate(
        CurvedAnimation(parent: _logoPulseCtrl, curve: Curves.easeInOut));

    _imgCtrl = AnimationController(
        vsync: this,
        duration: const Duration(milliseconds: 900));
    _imgFade =
        CurvedAnimation(parent: _imgCtrl, curve: Curves.easeIn);

    _overlayCtrl = AnimationController(
        vsync: this,
        duration: const Duration(milliseconds: 600));
    _overlayFade = CurvedAnimation(
        parent: _overlayCtrl, curve: Curves.easeIn);
    _overlaySlide = Tween<Offset>(
            begin: const Offset(0, 0.12), end: Offset.zero)
        .animate(CurvedAnimation(
            parent: _overlayCtrl, curve: Curves.easeOut));

    _imgCtrl.forward().then((_) => _overlayCtrl.forward());
    Future.delayed(const Duration(milliseconds: 3200), () async {
      if (!mounted) return;
      final lockEnabled = await AppLock.isEnabled();
      final prefs = await SharedPreferences.getInstance();
      final introSeen = prefs.getBool(kIntroSeenKey) ?? false;
      if (!mounted) return;
      final Widget next =
          lockEnabled ? const LockScreen() : const MainScreen();
      Navigator.of(context).pushReplacement(PageRouteBuilder(
        // The website plays its own intro, and the video never showed up in
        // the Flutter web build (PWA) during testing: native only.
        pageBuilder: (_, __, ___) => kIsWeb
            ? next
            : IntroVideoScreen(
                asset: introSeen ? kIntroShortAsset : kIntroFullAsset,
                next: next,
              ),
        transitionDuration: const Duration(milliseconds: 600),
        transitionsBuilder: (_, anim, __, child) =>
            FadeTransition(opacity: anim, child: child),
      ));
    });
  }

  @override
  void dispose() {
    _flagCtrl.dispose();
    _logoSpinCtrl.dispose();
    _logoPulseCtrl.dispose();
    _imgCtrl.dispose();
    _overlayCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.of(context).size;
    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(fit: StackFit.expand, children: [
        Center(
          child: FadeTransition(
            opacity: _imgFade,
            child: SizedBox(
              width: 280, height: 280,
              child: Stack(alignment: Alignment.center, children: [
                AnimatedBuilder(
                  animation: _flagCtrl,
                  builder: (_, __) => CustomPaint(
                    size: const Size(280, 280),
                    painter: _ElectricLogoPainter(_flagAnim.value),
                  ),
                ),
                // Rotating + breathing Tchipa "T" mark, centered inside the
                // electric-arc painter. The arcs spin in their own frame; the
                // logo turns on its vertical axis (like a coin) at a slower
                // cadence with a gentle pulse.
                AnimatedBuilder(
                  animation: Listenable.merge([_logoSpinCtrl, _logoPulseCtrl]),
                  builder: (_, __) {
                    return Transform.scale(
                      scale: _logoPulse.value,
                      child: Transform(
                        alignment: Alignment.center,
                        transform: Matrix4.identity()
                          ..setEntry(3, 2, 0.001)
                          ..rotateY(_logoSpinCtrl.value * 2 * pi),
                        child: Container(
                          decoration: const BoxDecoration(
                            shape: BoxShape.circle,
                            boxShadow: [
                              BoxShadow(
                                color: Color(0x59FF6A00),
                                blurRadius: 40,
                                spreadRadius: 8,
                              ),
                              BoxShadow(
                                color: Color(0x33FF3D1F),
                                blurRadius: 60,
                                spreadRadius: 4,
                              ),
                            ],
                          ),
                          child: Image.asset(
                            'assets/tchipa_logo.png',
                            width: 150, height: 150,
                            fit: BoxFit.contain,
                          ),
                        ),
                      ),
                    );
                  },
                ),
              ]),
            ),
          ),
        ),
        Positioned(
          left: 0, right: 0, bottom: 0,
          height: size.height * 0.45,
          child: DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [
                  Colors.transparent,
                  Colors.black.withValues(alpha: 0.85),
                ],
              ),
            ),
          ),
        ),
        Positioned(
          left: 0, right: 0, bottom: 52,
          child: SlideTransition(
            position: _overlaySlide,
            child: FadeTransition(
              opacity: _overlayFade,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  ShaderMask(
                    shaderCallback: (b) => const LinearGradient(
                      colors: [Color(0xFFFF6A00), Color(0xFFFF3D1F)],
                    ).createShader(b),
                    child: const Text('tchipa',
                        style: TextStyle(
                          fontSize: 42,
                          fontWeight: FontWeight.w800,
                          color: Colors.white,
                          letterSpacing: 8,
                        )),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    'Carte Virtuelle · Paiements Sécurisés',
                    style: TextStyle(
                      color: Colors.white.withValues(alpha: 0.55),
                      fontSize: 13,
                      letterSpacing: 0.5,
                    ),
                  ),
                  const SizedBox(height: 32),
                  SizedBox(
                    width: 28, height: 28,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      valueColor: AlwaysStoppedAnimation<Color>(
                          const Color(0xFFFF6A00)
                              .withValues(alpha: 0.8)),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ]),
    );
  }
}

// ============================================
// MAIN SCREEN (3-tab shell)
// ============================================
// ── Mise à jour de l'APK ─────────────────────────────────────────────────
// The APK is side-loaded, so nothing updates it for us. On launch we compare our
// build number with the latest release's version.json and offer the new APK:
// same signing key, so Android installs it over the old one (no uninstall).
class UpdateCheck {
  static Future<void> run(BuildContext context) async {
    if (kIsWeb || kPlayBuild || kBuildNumber == 0) return;
    try {
      final r = await http.get(Uri.parse(kVersionUrl)).timeout(const Duration(seconds: 10));
      if (r.statusCode != 200) return;
      final latest = (jsonDecode(r.body)['build'] as num?)?.toInt() ?? 0;
      if (latest <= kBuildNumber || !context.mounted) return;
      final go = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Nouvelle version de Tchipa'),
          content: const Text('Une mise à jour est disponible. Télécharge-la puis appuie sur « Installer » : '
              'ton compte et ton solde sont conservés, pas besoin de désinstaller.'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Plus tard')),
            TextButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Mettre à jour')),
          ],
        ),
      );
      if (go == true) await launchUrl(Uri.parse(kApkUrl), mode: LaunchMode.externalApplication);
    } catch (_) {}
  }
}

class MainScreen extends StatefulWidget {
  const MainScreen({super.key});

  @override
  State<MainScreen> createState() => _MainScreenState();
}

class _MainScreenState extends State<MainScreen> with WidgetsBindingObserver {
  int _idx = 0;
  DateTime _lastUpdateCheck = DateTime.now();

  // Android keeps the app alive in the background for days: also check for a new
  // APK when it comes back to the foreground (at most once every 6 h).
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed &&
        DateTime.now().difference(_lastUpdateCheck) > const Duration(hours: 6)) {
      _lastUpdateCheck = DateTime.now();
      UpdateCheck.run(context);
    }
  }

  // "Commander dans l'app" on tchipa.co.uk opens tchipa://produit/<id> (MainActivity.kt
  // keeps the link until we ask for it) → open that product sheet in the shop.
  static const _deepLinks = MethodChannel('tchipa/deeplink');

  Future<void> _consumeDeepLink() async {
    String? link;
    try {
      link = await _deepLinks.invokeMethod<String>('initial');
    } catch (_) {
      return;
    }
    final m = RegExp(r'produit[/-](\d+)').firstMatch(link ?? '');
    if (m == null || !mounted) return;
    setState(() => _idx = 0);
    Navigator.push(context,
        MaterialPageRoute(builder: (_) => ProductScreen(productId: int.parse(m.group(1)!))));
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    if (!kIsWeb) _deepLinks.setMethodCallHandler(null);
    super.dispose();
  }
  // Boutique first: PayGate/Swype cards are gone (2026-09), the shop is the product.
  static const _screens = [
    ShopScreen(),
    WalletScreen(),
    OrdersScreen(),
    ProfileScreen(),
  ];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) => UpdateCheck.run(context));
    // PWA opened by the iPhone shortcut "Chercher sur Tchipa": ?photo=<search id> → its results.
    final photo = kIsWeb ? Uri.base.queryParameters['photo'] : null;
    if (photo != null && photo.isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) Navigator.push(context, MaterialPageRoute(builder: (_) => LensScreen(searchId: photo)));
      });
    }
    if (!kIsWeb) {
      _deepLinks.setMethodCallHandler((call) async {
        if (call.method == 'ping') _consumeDeepLink();
      });
      WidgetsBinding.instance.addPostFrameCallback((_) => _consumeDeepLink());
    }
    if (UserProfile.isEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        setState(() => _idx = 3);
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Row(children: [
            const Icon(Icons.person_outline, color: Color(0xFFFF6A00)),
            const SizedBox(width: 10),
            Text('Complétez votre profil pour commencer',
                style: TextStyle(color: AppColors.label)),
          ]),
          backgroundColor: AppColors.surface,
          behavior: SnackBarBehavior.floating,
          shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12)),
          duration: const Duration(seconds: 3),
        ));
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      extendBody: true,
      body: IndexedStack(index: _idx, children: _screens),
      // Android 15 draws the app edge-to-edge: lift the bar above the
      // system navigation bar instead of letting it overlap.
      bottomNavigationBar: Padding(
        padding: EdgeInsets.fromLTRB(
            20, 0, 20, max(20.0, MediaQuery.viewPaddingOf(context).bottom + 12)),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(32),
          child: BackdropFilter(
            filter: ImageFilter.blur(sigmaX: 24, sigmaY: 24),
            child: Container(
              height: 68,
              decoration: BoxDecoration(
                color: AppColors.surface.withValues(alpha: AppColors.isDark ? 0.82 : 0.92),
                borderRadius: BorderRadius.circular(32),
                border: Border.all(
                    color: AppColors.border.withValues(alpha: 0.8), width: 1),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.25),
                    blurRadius: 24, offset: const Offset(0, 8)),
                ],
              ),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceAround,
                children: [
                  _NavPill(icon: Icons.storefront_rounded,   label: 'Boutique',  sel: _idx == 0, onTap: () => setState(() => _idx = 0)),
                  _NavPill(icon: Icons.account_balance_wallet_rounded, label: 'Solde', sel: _idx == 1, onTap: () => setState(() => _idx = 1)),
                  _NavPill(icon: Icons.local_shipping_rounded, label: 'Commandes', sel: _idx == 2, onTap: () => setState(() => _idx = 2)),
                  _NavPill(icon: Icons.person_rounded,       label: 'Profil',    sel: _idx == 3, onTap: () => setState(() => _idx = 3)),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _NavPill extends StatelessWidget {
  final IconData icon;
  final String label;
  final bool sel;
  final VoidCallback onTap;
  const _NavPill({required this.icon, required this.label, required this.sel, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      behavior: HitTestBehavior.opaque,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeInOut,
        padding: EdgeInsets.symmetric(horizontal: sel ? 18 : 14, vertical: 8),
        decoration: BoxDecoration(
          gradient: sel ? const LinearGradient(
            colors: [Color(0xFFFF6A00), Color(0xFFFF3D1F)],
          ) : null,
          borderRadius: BorderRadius.circular(20),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 20,
                color: sel ? Colors.white : AppColors.navUnsel),
            if (sel) ...[
              const SizedBox(width: 6),
              Text(label,
                  style: const TextStyle(
                      color: Colors.white,
                      fontSize: 12,
                      fontWeight: FontWeight.w700)),
            ],
          ],
        ),
      ),
    );
  }
}

class ProfileScreen extends StatefulWidget {
  const ProfileScreen({super.key});

  @override
  State<ProfileScreen> createState() => _ProfileScreenState();
}

class _ProfileScreenState extends State<ProfileScreen> {
  final _formKey = GlobalKey<FormState>();
  late TextEditingController _nameCtrl;
  late TextEditingController _phoneCtrl;
  late TextEditingController _emailCtrl;
  bool _saving = false;
  bool _lockEnabled = false;

  @override
  void initState() {
    super.initState();
    _nameCtrl  = TextEditingController(text: UserProfile.name);
    _phoneCtrl = TextEditingController(text: UserProfile.phone);
    _emailCtrl = TextEditingController(text: UserProfile.email);
    AppLock.isEnabled().then((v) { if (mounted) setState(() => _lockEnabled = v); });
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    _phoneCtrl.dispose();
    _emailCtrl.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (!_formKey.currentState!.validate()) return;
    setState(() => _saving = true);
    UserProfile.name  = _nameCtrl.text.trim();
    UserProfile.phone = _phoneCtrl.text.trim();
    UserProfile.email = _emailCtrl.text.trim();
    await UserProfile.save();
    setState(() => _saving = false);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Row(children: [
        const Icon(Icons.check_circle_rounded, color: Color(0xFFFF6A00)),
        SizedBox(width: 10),
        Text('Profil enregistré',
            style: TextStyle(color: AppColors.text)),
      ]),
      backgroundColor: AppColors.surface,
      behavior: SnackBarBehavior.floating,
      shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12)),
      duration: const Duration(seconds: 2),
    ));
    // First save with phone+email but no PIN yet → walk the user through
    // setup immediately. Agent transactions require a verified PIN, so
    // surfacing this proactively avoids "ton PIN n'est pas configuré"
    // surprises later.
    if (!UserProfile.pinSet &&
        UserProfile.phone.trim().isNotEmpty &&
        UserProfile.email.trim().isNotEmpty) {
      await PinSetup.run(context);
      if (mounted) setState(() {});
    }
  }

  @override
  Widget build(BuildContext context) {
    final initial = UserProfile.name.isNotEmpty
        ? UserProfile.name[0].toUpperCase()
        : '?';
    return Scaffold(
      backgroundColor: AppColors.bg,
      appBar: AppBar(
        backgroundColor: AppColors.bg,
        elevation: 0,
        title: Text('Mon profil',
            style: TextStyle(
                color: AppColors.label, fontWeight: FontWeight.bold)),
      ),
      body: SingleChildScrollView(
        // Clear the floating bottom nav (extendBody): with 40 the last item,
        // the Espace agent button, stayed hidden behind it.
        padding: EdgeInsets.fromLTRB(
            20, 8, 20, 130 + MediaQuery.viewPaddingOf(context).bottom),
        child: Form(
          key: _formKey,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Center(
                child: Container(
                  width: 80, height: 80,
                  margin: const EdgeInsets.symmetric(vertical: 20),
                  decoration: const BoxDecoration(
                    shape: BoxShape.circle,
                    gradient: LinearGradient(colors: [
                      Color(0xFFFF6A00), Color(0xFFFF3D1F)
                    ]),
                  ),
                  child: Center(
                    child: Text(initial,
                        style: const TextStyle(
                            color: Colors.white,
                            fontSize: 30,
                            fontWeight: FontWeight.bold)),
                  ),
                ),
              ),
              const _FieldLabel('Nom complet *'),
              TextFormField(
                controller: _nameCtrl,
                style: TextStyle(color: AppColors.inputFg),
                textCapitalization: TextCapitalization.words,
                decoration: InputDecoration(
                  hintText: 'Prénom Nom',
                  hintStyle: TextStyle(color: AppColors.hint),
                ),
                validator: (v) =>
                    v?.trim().isEmpty == true ? 'Requis' : null,
              ),
              const SizedBox(height: 16),
              const _FieldLabel('Téléphone *'),
              TextFormField(
                controller: _phoneCtrl,
                keyboardType: TextInputType.phone,
                style: TextStyle(color: AppColors.inputFg),
                decoration: InputDecoration(
                  hintText: '+213 XXX XXX XXX',
                  hintStyle: TextStyle(color: AppColors.hint),
                ),
                validator: (v) =>
                    v?.trim().isEmpty == true ? 'Requis' : null,
              ),
              const SizedBox(height: 16),
              const _FieldLabel('Email *'),
              TextFormField(
                controller: _emailCtrl,
                keyboardType: TextInputType.emailAddress,
                style: TextStyle(color: AppColors.inputFg),
                decoration: InputDecoration(
                  hintText: 'vous@email.com',
                  hintStyle: TextStyle(color: AppColors.hint),
                ),
                validator: (v) {
                  final s = v?.trim() ?? '';
                  if (s.isEmpty) return 'Requis';
                  if (!RegExp(r'^[^\s@]+@[^\s@]+\.[^\s@]+$').hasMatch(s)) return 'Email invalide';
                  return null;
                },
              ),
              const SizedBox(height: 32),
              _GradButton(label: 'Enregistrer', busy: _saving, onTap: _save),
              const SizedBox(height: 28),
              Text(L.settings,
                  style: TextStyle(color: AppColors.textSub, fontSize: 12,
                      fontWeight: FontWeight.w600, letterSpacing: 1.2)),
              const SizedBox(height: 12),
              // — Langue
              _SettingsTile(
                icon: Icons.language_rounded,
                title: L.language,
                trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                  _LangBtn('FR', langNotifier.value == 'fr', () async {
                    await AppSettings.setLang('fr');
                    if (mounted) setState(() {});
                  }),
                  const SizedBox(width: 8),
                  _LangBtn('AR', langNotifier.value == 'ar', () async {
                    await AppSettings.setLang('ar');
                    if (mounted) setState(() {});
                  }),
                ]),
              ),
              const SizedBox(height: 10),
              // — Thème
              _SettingsTile(
                icon: darkModeNotifier.value
                    ? Icons.dark_mode_rounded
                    : Icons.light_mode_rounded,
                title: darkModeNotifier.value ? L.darkMode : L.lightMode,
                trailing: Switch(
                  value: !darkModeNotifier.value,
                  onChanged: (v) async {
                    await AppSettings.setDark(!v);
                    if (mounted) setState(() {});
                  },
                  thumbColor: WidgetStateProperty.all(const Color(0xFFFF6A00)),
                  trackColor: WidgetStateProperty.all(const Color(0xFFFF6A00).withValues(alpha: 0.3)),
                ),
              ),
              // — Biométrique (native only: local_auth has no web plugin, and
              // an app-lock toggle that can never actually lock would mislead)
              if (!kIsWeb) ...[
              const SizedBox(height: 10),
              _SettingsTile(
                icon: Icons.fingerprint_rounded,
                title: L.biometric,
                subtitle: L.biometricSub,
                trailing: Switch(
                  value: _lockEnabled,
                  onChanged: (v) async {
                    if (v) {
                      final ok = await AppLock.authenticate(context);
                      if (!ok) return;
                    }
                    await AppLock.setEnabled(v);
                    if (mounted) setState(() => _lockEnabled = v);
                  },
                  thumbColor: WidgetStateProperty.all(const Color(0xFFFF6A00)),
                  trackColor: WidgetStateProperty.all(const Color(0xFFFF6A00).withValues(alpha: 0.3)),
                ),
              ),
              ],
              const SizedBox(height: 10),
              // — PIN de réception carte (gate /cards/claim-with-pin)
              _SettingsTile(
                icon: Icons.lock_outline_rounded,
                title: UserProfile.pinSet
                    ? 'Changer mon PIN Tchipa'
                    : 'Configurer mon PIN Tchipa',
                subtitle: UserProfile.pinSet
                    ? 'PIN vérifié — seul toi peux récupérer les cartes envoyées à ton numéro.'
                    : 'Obligatoire pour recevoir une carte d\'un agent. Email + PIN à 4 chiffres.',
                trailing: const Icon(Icons.chevron_right_rounded,
                    color: Color(0xFFFF6A00)),
                onTap: () async {
                  if (UserProfile.phone.trim().isEmpty ||
                      UserProfile.email.trim().isEmpty) {
                    ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
                      content: Text('Renseigne et enregistre ton téléphone + email d\'abord.'),
                    ));
                    return;
                  }
                  if (UserProfile.pinSet) {
                    await PinSetup.changePinDialog(context);
                  } else {
                    await PinSetup.run(context);
                  }
                  if (mounted) setState(() {});
                },
              ),
              const SizedBox(height: 10),
              _SettingsTile(
                icon: Icons.telegram,
                title: 'Groupe Telegram Tchipa',
                subtitle: 't.me/tchipa_UK — infos, nouveautés et aide',
                trailing: const Icon(Icons.chevron_right_rounded, color: Color(0xFFFF6A00)),
                onTap: () => launchUrl(Uri.parse(kAgentTelegram), mode: LaunchMode.externalApplication),
              ),
              const SizedBox(height: 20),
              GestureDetector(
                onTap: () => Navigator.push(context,
                    MaterialPageRoute(builder: (_) => const AgentWalletScreen())),
                child: Container(
                  padding: const EdgeInsets.symmetric(vertical: 14),
                  decoration: BoxDecoration(
                    border: Border.all(
                        color: const Color(0xFFFF3D1F).withValues(alpha: 0.30)),
                    borderRadius: BorderRadius.circular(14),
                    color: const Color(0xFFFF3D1F).withValues(alpha: 0.06),
                  ),
                  child: const Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(Icons.support_agent_rounded,
                          color: Color(0xFFFF3D1F), size: 18),
                      SizedBox(width: 10),
                      Text('Espace agent — créditer un client',
                          style: TextStyle(
                              color: Color(0xFFFF3D1F),
                              fontSize: 14,
                              fontWeight: FontWeight.w600,
                              letterSpacing: 0.5)),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 12),
            ],
          ),
        ),
      ),
    );
  }
}

class _SettingsTile extends StatelessWidget {
  final IconData icon;
  final String title;
  final String? subtitle;
  final Widget trailing;
  final VoidCallback? onTap;
  const _SettingsTile({required this.icon, required this.title,
      this.subtitle, required this.trailing, this.onTap});

  @override
  Widget build(BuildContext context) {
    final tile = Container(
      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: AppColors.border),
      ),
      child: Row(children: [
        Icon(icon, color: const Color(0xFFFF6A00), size: 22),
        const SizedBox(width: 14),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(title, style: TextStyle(color: AppColors.text, fontSize: 14,
                fontWeight: FontWeight.w600)),
            if (subtitle != null)
              Text(subtitle!, style: TextStyle(color: AppColors.textDim, fontSize: 11)),
          ]),
        ),
        trailing,
      ]),
    );
    if (onTap == null) return tile;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: tile,
    );
  }
}

class _LangBtn extends StatelessWidget {
  final String label;
  final bool selected;
  final VoidCallback onTap;
  const _LangBtn(this.label, this.selected, this.onTap);

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 200),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
        decoration: BoxDecoration(
          gradient: selected ? const LinearGradient(
              colors: [Color(0xFFFF6A00), Color(0xFFFF3D1F)]) : null,
          color: selected ? null : AppColors.card,
          borderRadius: BorderRadius.circular(20),
        ),
        child: Text(label, style: TextStyle(
            color: selected ? Colors.white : AppColors.textSub,
            fontWeight: FontWeight.bold, fontSize: 13)),
      ),
    );
  }
}

class _FieldLabel extends StatelessWidget {
  final String text;
  const _FieldLabel(this.text);

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Text(text,
          style: const TextStyle(
              color: Color(0xFF8A8F98),
              fontSize: 12,
              letterSpacing: 0.5)),
    );
  }
}

// ============================================
// ELECTRIC LOGO PAINTER
// ============================================
class _ElectricLogoPainter extends CustomPainter {
  final double phase;
  _ElectricLogoPainter(this.phase);

  // Precomputed arc offsets seeded at 42 — always same shape, animated by phase
  static final List<List<Offset>> _arcs = [];

  static List<List<Offset>> _buildArcs(double r0, double r1) {
    if (_arcs.isNotEmpty) return _arcs;
    final rng = Random(42);
    for (int arc = 0; arc < 12; arc++) {
      final baseAngle = (arc / 12) * 2 * pi;
      final pts = <Offset>[];
      double r = r0;
      double a = baseAngle;
      while (r < r1) {
        pts.add(Offset(cos(a) * r, sin(a) * r));
        r += 5 + rng.nextDouble() * 7;
        a += (rng.nextDouble() - 0.5) * 0.55;
      }
      pts.add(Offset(cos(a) * r1, sin(a) * r1));
      _arcs.add(pts);
    }
    return _arcs;
  }

  @override
  void paint(Canvas canvas, Size size) {
    final cx = size.width / 2;
    final cy = size.height / 2;
    final center = Offset(cx, cy);
    final short = size.shortestSide;
    final r0 = short * 0.30;
    final r1 = short * 0.50;
    final t = phase / (2 * pi); // 0..1

    final arcs = _buildArcs(r0, r1);

    // ── Pulsing concentric rings ──
    final ringPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.0;
    for (int i = 0; i < 5; i++) {
      final rt = (t + i * 0.2) % 1.0;
      final radius = r0 + rt * (r1 + short * 0.12 - r0);
      final opacity = (1 - rt) * 0.5;
      ringPaint.color = const Color(0xFFFF6A00).withValues(alpha: opacity);
      canvas.drawCircle(center, radius, ringPaint);
    }

    // ── Electric arcs ──
    final arcPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.3
      ..strokeCap = StrokeCap.round;

    for (int i = 0; i < arcs.length; i++) {
      final arcT = (t * 4 + i / arcs.length) % 1.0;
      final opacity = arcT < 0.5 ? arcT * 2 : (1 - arcT) * 2;
      final isBlue = i % 3 != 0;
      arcPaint.color = (isBlue
              ? const Color(0xFFFF6A00)
              : const Color(0xFFFF3D1F))
          .withValues(alpha: (opacity * 0.85).clamp(0.0, 1.0));

      final pts = arcs[i];
      final path = Path()..moveTo(center.dx + pts[0].dx, center.dy + pts[0].dy);
      for (int j = 1; j < pts.length; j++) {
        path.lineTo(center.dx + pts[j].dx, center.dy + pts[j].dy);
      }
      canvas.drawPath(path, arcPaint);

      // Spark at tip
      final tip = Offset(center.dx + pts.last.dx, center.dy + pts.last.dy);
      canvas.drawCircle(
        tip,
        2.5,
        Paint()
          ..color = const Color(0xFFFF6A00).withValues(alpha: opacity * 0.9)
          ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 3),
      );
    }

    // ── Rotating dashed orbit ring ──
    final orbitPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 0.7
      ..color = const Color(0xFFFF6A00).withValues(alpha: 0.18);
    canvas.drawCircle(center, r0 - 4, orbitPaint);

    // ── Orbiting electron dots ──
    for (int d = 0; d < 3; d++) {
      final angle = phase + d * 2 * pi / 3;
      final pos = Offset(center.dx + cos(angle) * (r0 - 4),
          center.dy + sin(angle) * (r0 - 4));
      canvas.drawCircle(
        pos,
        4.5,
        Paint()
          ..color = const Color(0xFFFF6A00).withValues(alpha: 0.3)
          ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 4),
      );
      canvas.drawCircle(pos, 2.0,
          Paint()..color = const Color(0xFFFF6A00).withValues(alpha: 0.95));
      canvas.drawCircle(pos, 0.8,
          Paint()..color = Colors.white.withValues(alpha: 0.9));
    }

    // ── Central glow halo ──
    final glow = (sin(phase * 2.3) + 1) * 0.5;
    canvas.drawCircle(
      center,
      r0 * 0.85,
      Paint()
        ..color = const Color(0xFFFF6A00).withValues(alpha: 0.06 + glow * 0.08)
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 24),
    );
  }

  @override
  bool shouldRepaint(_ElectricLogoPainter old) => old.phase != phase;
}

// ============================================
// BOUTIQUE 1688 + PORTE-MONNAIE $ (2026-09-28)
// ============================================
// PayGate/Swype are gone: Tchipa now sells clothes (1688 catalogue) paid with
// a USD balance. The balance is credited by a human agent (dinars via
// BaridiMob). Server routes: /shop/*, /wallet/*, /agent/* in backend/server.js.
// The app never sends a price — the server charges the chosen variant's price.

// Product links open the sheet on the website (website/index.html handles #produit-<id>).
const String kShopShareBase = 'https://tchipa.co.uk/#produit-';

const LinearGradient _kShopGrad =
    LinearGradient(colors: [Color(0xFFFF6A00), Color(0xFFFF3D1F)]);

String _usd(num v) => '${v.toStringAsFixed(2)} \$';

String _idemKey() {
  final r = Random.secure();
  return List.generate(24, (_) => r.nextInt(16).toRadixString(16)).join();
}

String _thumb(String? url) =>
    url == null ? '' : (url.contains('alicdn.com') ? '${url}_300x300.jpg' : url);

class ApiError implements Exception {
  final int status;
  final String message;
  final Map<String, dynamic> body;
  ApiError(this.status, this.message, this.body);
  @override
  String toString() => message;
}

class ShopApi {
  static const _tokKey = 'wallet_token', _agentKey = 'agent_token';
  static String? walletToken;
  static String? agentToken;

  static Future<void> load() async {
    final p = await SharedPreferences.getInstance();
    walletToken = p.getString(_tokKey);
    agentToken = p.getString(_agentKey);
  }

  static Future<void> _save(String k, String? v) async {
    final p = await SharedPreferences.getInstance();
    if (v == null) {
      await p.remove(k);
    } else {
      await p.setString(k, v);
    }
  }

  static Future<Map<String, dynamic>> _req(String method, String path,
      {Map<String, dynamic>? body, String? bearer, Duration timeout = const Duration(seconds: 25)}) async {
    final uri = Uri.parse('$kVpsBase$path');
    final h = {
      'Content-Type': 'application/json',
      if (bearer != null) 'Authorization': 'Bearer $bearer',
    };
    http.Response r;
    try {
      r = method == 'GET'
          ? await http.get(uri, headers: h).timeout(timeout)
          : await http.post(uri, headers: h, body: jsonEncode(body ?? {})).timeout(timeout);
    } on TimeoutException {
      throw ApiError(0, 'Le serveur ne répond pas. Réessaie dans un instant.', {});
    } catch (_) {
      throw ApiError(0, 'Pas de connexion internet.', {});
    }
    Map<String, dynamic> d;
    try {
      d = jsonDecode(r.body) as Map<String, dynamic>;
    } catch (_) {
      d = {};
    }
    if (r.statusCode >= 400) {
      if (r.statusCode == 401 && bearer != null && bearer == walletToken) {
        walletToken = null;
        await _save(_tokKey, null);
      }
      throw ApiError(r.statusCode, (d['error'] ?? 'Erreur ${r.statusCode}').toString(), d);
    }
    return d;
  }

  // Client wallet
  static bool get loggedIn => walletToken != null;
  static Future<double> login(String phone, String pin) async {
    final d = await _req('POST', '/wallet/login', body: {'phone': phone, 'pin': pin});
    walletToken = d['token'] as String;
    await _save(_tokKey, walletToken);
    return (d['balanceUsd'] as num).toDouble();
  }

  static Future<Map<String, dynamic>> me() => _req('GET', '/wallet/me', bearer: walletToken);

  static Future<void> logout() async {
    try {
      await _req('POST', '/wallet/logout', bearer: walletToken);
    } catch (_) {}
    walletToken = null;
    await _save(_tokKey, null);
  }

  static Future<void> deleteAccount(String pin) async {
    await _req('POST', '/wallet/delete-account', bearer: walletToken, body: {'pin': pin});
    walletToken = null;
    await _save(_tokKey, null);
  }

  // Shop
  static Future<List<dynamic>> categories() async =>
      (await _req('GET', '/shop/categories'))['categories'] as List;

  static Future<Map<String, dynamic>> products(
      {String? category, String? sub, String q = '', String sort = 'pop', double? max, int page = 1}) {
    final qs = {
      'page': '$page',
      'sort': sort,
      if (category != null) 'category': category,
      if (sub != null) 'sub': sub,
      if (max != null) 'max': '$max',
      if (q.trim().isNotEmpty) 'q': q.trim(),
    };
    return _req('GET', '/shop/products?${Uri(queryParameters: qs).query}');
  }

  static Future<Map<String, dynamic>> product(int id) => _req('GET', '/shop/products/$id');

  // Recherche par photo: the server looks for the same product on 1688 (TMAPI image search, ~5-15 s).
  static Future<List<dynamic>> lensResult(String id) async =>
      (await _req('GET', '/shop/lens/${Uri.encodeComponent(id)}'))['items'] as List;

  static Future<List<dynamic>> lens(List<int> jpeg) async =>
      (await _req('POST', '/shop/lens',
              body: {'image': base64Encode(jpeg)}, timeout: const Duration(seconds: 75)))['items']
          as List;

  static Future<Map<String, dynamic>> placeOrder(
          List<CartLine> lines, Map<String, String> delivery, String idem) =>
      _req('POST', '/shop/orders', bearer: walletToken, body: {
        'items': lines
            .map((l) => {'productId': l.productId, 'variant': l.variant, 'qty': l.qty})
            .toList(),
        'delivery': delivery,
        'idempotencyKey': idem,
      });

  static Future<List<dynamic>> myOrders() async =>
      (await _req('GET', '/shop/orders', bearer: walletToken))['orders'] as List;

  // Agent
  static Future<Map<String, dynamic>> agentMe([String? token]) =>
      _req('GET', '/agent/me', bearer: token ?? agentToken);

  static Future<void> setAgentToken(String? t) async {
    agentToken = t;
    await _save(_agentKey, t);
  }

  static Future<String> agentActivate(String phone, String pin) async =>
      (await _req('POST', '/agent/activate', body: {'phone': phone, 'pin': pin}))['token'] as String;

  static Future<Map<String, dynamic>> agentCredit(
          {required String phone,
          required String amount,
          int? dzd,
          String? ref,
          required String idem}) =>
      _req('POST', '/agent/wallet/credit', bearer: agentToken, body: {
        'phone': phone,
        'amountUsd': amount,
        if (dzd != null) 'dzd': dzd,
        if (ref != null && ref.isNotEmpty) 'ref': ref,
        'idempotencyKey': idem,
      });

  static Future<List<dynamic>> agentCredits() async =>
      (await _req('GET', '/agent/credits', bearer: agentToken))['credits'] as List;
}

// ── Panier (persisté sur le téléphone) ──────────────────────────────────
class CartLine {
  final int productId;
  final String title;
  final String? image;
  final String variant; // 1688 props_names, ex. "Color:Black;Size:L"
  final Map<String, dynamic> props;
  final double unitUsd; // prix affiché ; le serveur recalcule au paiement
  int qty;
  CartLine({
    required this.productId,
    required this.title,
    required this.image,
    required this.variant,
    required this.props,
    required this.unitUsd,
    this.qty = 1,
  });

  Map<String, dynamic> toJson() => {
        'productId': productId, 'title': title, 'image': image, 'variant': variant,
        'props': props, 'unitUsd': unitUsd, 'qty': qty,
      };

  factory CartLine.fromJson(Map<String, dynamic> j) => CartLine(
        productId: j['productId'] as int,
        title: j['title'] as String,
        image: j['image'] as String?,
        variant: j['variant'] as String,
        props: Map<String, dynamic>.from(j['props'] as Map? ?? {}),
        unitUsd: (j['unitUsd'] as num).toDouble(),
        qty: j['qty'] as int,
      );

  String get variantLabel => props.values.join(' · ');
}

class Cart {
  static final ValueNotifier<List<CartLine>> lines = ValueNotifier(<CartLine>[]);

  static Future<void> load() async {
    final p = await SharedPreferences.getInstance();
    try {
      final raw = jsonDecode(p.getString('cart_v1') ?? '[]') as List;
      lines.value = raw.map((e) => CartLine.fromJson(Map<String, dynamic>.from(e as Map))).toList();
    } catch (_) {
      lines.value = [];
    }
    _scheduleSync(); // existing carts show up on the purchases page after the update
  }

  static Future<void> _persist() async {
    final p = await SharedPreferences.getInstance();
    await p.setString('cart_v1', jsonEncode(lines.value.map((l) => l.toJson()).toList()));
    _scheduleSync();
  }

  // Mirror of the cart on the server (POST /shop/cart) so Tarik sees on the
  // purchases page what clients are about to buy. Debounced, best effort.
  static Timer? _syncTimer;
  static void _scheduleSync() {
    _syncTimer?.cancel();
    _syncTimer = Timer(const Duration(seconds: 2), _sync);
  }

  static Future<void> _sync() async {
    try {
      final p = await SharedPreferences.getInstance();
      var id = p.getString('device_id');
      if (id == null) {
        final r = Random.secure();
        id = List.generate(32, (_) => r.nextInt(16).toRadixString(16)).join();
        await p.setString('device_id', id);
      }
      await http.post(Uri.parse('$kVpsBase/shop/cart'),
          headers: {
            'Content-Type': 'application/json',
            if (ShopApi.walletToken != null) 'Authorization': 'Bearer ${ShopApi.walletToken}',
          },
          body: jsonEncode({
            'deviceId': id,
            'name': UserProfile.name,
            'phone': UserProfile.phone,
            'items': lines.value
                .map((l) => {'productId': l.productId, 'title': l.title, 'image': l.image,
                             'variant': l.variant, 'qty': l.qty, 'unitUsd': l.unitUsd})
                .toList(),
          })).timeout(const Duration(seconds: 15));
    } catch (_) {/* offline: next change or next launch will retry */}
  }

  static void add(CartLine l) {
    final list = List.of(lines.value);
    final i = list.indexWhere((x) => x.productId == l.productId && x.variant == l.variant);
    if (i >= 0) {
      list[i].qty = min(10, list[i].qty + l.qty);
    } else {
      list.add(l);
    }
    lines.value = list;
    _persist();
  }

  static void setQty(CartLine l, int q) {
    if (q <= 0) return remove(l);
    l.qty = min(10, q);
    lines.value = List.of(lines.value);
    _persist();
  }

  static void remove(CartLine l) {
    lines.value = List.of(lines.value)..remove(l);
    _persist();
  }

  static void clear() {
    lines.value = [];
    _persist();
  }

  static int get count => lines.value.fold(0, (s, l) => s + l.qty);
  static double get total => lines.value.fold(0.0, (s, l) => s + l.unitUsd * l.qty);
}

// ── Petits éléments partagés ─────────────────────────────────────────────
class _GradButton extends StatelessWidget {
  final String label;
  final VoidCallback? onTap;
  final bool busy;
  const _GradButton({required this.label, required this.onTap, this.busy = false});

  @override
  Widget build(BuildContext context) {
    final enabled = onTap != null && !busy;
    return Opacity(
      opacity: enabled ? 1 : 0.5,
      child: GestureDetector(
        onTap: enabled ? onTap : null,
        child: Container(
          height: 52,
          alignment: Alignment.center,
          decoration: BoxDecoration(gradient: _kShopGrad, borderRadius: BorderRadius.circular(16)),
          child: busy
              ? const SizedBox(
                  width: 22, height: 22,
                  child: CircularProgressIndicator(strokeWidth: 2.5, color: Colors.white))
              : Text(label,
                  style: const TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.w700)),
        ),
      ),
    );
  }
}

InputDecoration _field(String label, {String? hint, IconData? icon}) => InputDecoration(
      labelText: label,
      hintText: hint,
      prefixIcon: icon == null ? null : Icon(icon, color: AppColors.hint, size: 20),
      labelStyle: TextStyle(color: AppColors.sublabel),
      hintStyle: TextStyle(color: AppColors.hint),
      filled: true,
      fillColor: AppColors.card,
      border: OutlineInputBorder(borderRadius: BorderRadius.circular(14), borderSide: BorderSide.none),
    );

void _toast(BuildContext context, String msg, {bool error = false}) {
  ScaffoldMessenger.of(context).showSnackBar(SnackBar(
    content: Text(msg),
    backgroundColor: error ? const Color(0xFFB42318) : null,
    behavior: SnackBarBehavior.floating,
  ));
}

Widget _netImage(String? url, {BoxFit fit = BoxFit.cover, bool thumb = true}) {
  if (url == null || url.isEmpty) return Container(color: AppColors.card);
  Widget ph(BuildContext c, String u) => Container(color: AppColors.card);
  return CachedNetworkImage(
    imageUrl: thumb ? _thumb(url) : url,
    fit: fit,
    fadeInDuration: const Duration(milliseconds: 180),
    placeholder: ph,
    errorWidget: (c, u, e) => thumb
        ? CachedNetworkImage(imageUrl: url, fit: fit, placeholder: ph, errorWidget: (c2, u2, e2) => ph(c2, u2))
        : ph(c, u),
  );
}

// Full-screen photo viewer: pinch to zoom (x5), double tap to zoom in/out, swipe between photos.
class PhotoViewerScreen extends StatefulWidget {
  final List<String> images;
  final int initial;
  const PhotoViewerScreen({super.key, required this.images, this.initial = 0});
  @override
  State<PhotoViewerScreen> createState() => _PhotoViewerScreenState();
}

class _PhotoViewerScreenState extends State<PhotoViewerScreen> {
  late final PageController _pc = PageController(initialPage: widget.initial);
  late int _i = widget.initial;
  final Map<int, TransformationController> _tc = {};
  bool _zoomed = false;
  TapDownDetails? _tap;

  TransformationController _ctl(int i) => _tc.putIfAbsent(i, () => TransformationController());

  @override
  void dispose() {
    _pc.dispose();
    for (final c in _tc.values) {
      c.dispose();
    }
    super.dispose();
  }

  void _doubleTap() {
    final c = _ctl(_i);
    if (c.value.getMaxScaleOnAxis() > 1.01) {
      c.value = Matrix4.identity();
    } else if (_tap != null) {
      final p = _tap!.localPosition;
      c.value = Matrix4.identity()
        ..translate(-p.dx * 1.5, -p.dy * 1.5)
        ..scale(2.5);
    }
    setState(() => _zoomed = c.value.getMaxScaleOnAxis() > 1.01);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(children: [
        PageView.builder(
          controller: _pc,
          physics: _zoomed ? const NeverScrollableScrollPhysics() : null,
          itemCount: widget.images.length,
          onPageChanged: (i) => setState(() {
            _ctl(_i).value = Matrix4.identity();
            _i = i;
            _zoomed = false;
          }),
          itemBuilder: (_, i) => GestureDetector(
            onDoubleTapDown: (d) => _tap = d,
            onDoubleTap: _doubleTap,
            child: InteractiveViewer(
              transformationController: _ctl(i),
              minScale: 1,
              maxScale: 5,
              onInteractionEnd: (_) => setState(() => _zoomed = _ctl(i).value.getMaxScaleOnAxis() > 1.01),
              child: Center(child: _netImage(widget.images[i], fit: BoxFit.contain, thumb: false)),
            ),
          ),
        ),
        SafeArea(
          child: Padding(
            padding: const EdgeInsets.all(8),
            child: Row(children: [
              IconButton(
                icon: const Icon(Icons.close_rounded, color: Colors.white, size: 28),
                onPressed: () => Navigator.pop(context),
              ),
              const Spacer(),
              if (widget.images.length > 1)
                Padding(
                  padding: const EdgeInsets.only(right: 12),
                  child: Text('${_i + 1}/${widget.images.length}',
                      style: const TextStyle(color: Colors.white, fontSize: 15, fontWeight: FontWeight.w700)),
                ),
            ]),
          ),
        ),
      ]),
    );
  }
}

// Gallery page for the product video: first photo dimmed + big ▶, tap = full screen.
class _VideoPoster extends StatelessWidget {
  final String? image;
  final VoidCallback onTap;
  const _VideoPoster({required this.image, required this.onTap});
  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Stack(fit: StackFit.expand, children: [
        _netImage(image, thumb: false),
        Container(color: Colors.black.withValues(alpha: 0.35)),
        Center(
          child: Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(color: Colors.black.withValues(alpha: 0.55), shape: BoxShape.circle),
            child: const Icon(Icons.play_arrow_rounded, color: Colors.white, size: 48),
          ),
        ),
        const Positioned(
          left: 0, right: 0, bottom: 44,
          child: Text('Voir la vidéo', textAlign: TextAlign.center,
              style: TextStyle(color: Colors.white, fontWeight: FontWeight.w700, fontSize: 15)),
        ),
      ]),
    );
  }
}

// Full-screen player for 1688 product videos (cloud.video.taobao.com → alicdn mp4).
class VideoViewerScreen extends StatefulWidget {
  final String url;
  const VideoViewerScreen({super.key, required this.url});
  @override
  State<VideoViewerScreen> createState() => _VideoViewerScreenState();
}

class _VideoViewerScreenState extends State<VideoViewerScreen> {
  late final VideoPlayerController _c = VideoPlayerController.networkUrl(Uri.parse(widget.url));
  bool _error = false;

  @override
  void initState() {
    super.initState();
    _c.initialize().then((_) {
      if (!mounted) return;
      _c
        ..setLooping(true)
        ..play();
      setState(() {});
    }).catchError((_) {
      if (mounted) setState(() => _error = true);
    });
    _c.addListener(_onTick);
  }

  void _onTick() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _c.removeListener(_onTick);
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ready = _c.value.isInitialized;
    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(children: [
        Center(
          child: _error
              ? const Padding(
                  padding: EdgeInsets.all(24),
                  child: Text("La vidéo n'a pas pu être chargée. Réessaie plus tard.",
                      textAlign: TextAlign.center, style: TextStyle(color: Colors.white70)))
              : !ready
                  ? const CircularProgressIndicator(color: Colors.white)
                  : GestureDetector(
                      onTap: () => _c.value.isPlaying ? _c.pause() : _c.play(),
                      child: AspectRatio(
                        aspectRatio: _c.value.aspectRatio,
                        child: Stack(alignment: Alignment.center, children: [
                          VideoPlayer(_c),
                          if (!_c.value.isPlaying)
                            Container(
                              padding: const EdgeInsets.all(14),
                              decoration: BoxDecoration(
                                  color: Colors.black.withValues(alpha: 0.55), shape: BoxShape.circle),
                              child: const Icon(Icons.play_arrow_rounded, color: Colors.white, size: 48),
                            ),
                        ]),
                      ),
                    ),
        ),
        if (ready && !_error)
          Positioned(
            left: 16, right: 16,
            bottom: MediaQuery.viewPaddingOf(context).bottom + 20,
            child: VideoProgressIndicator(_c, allowScrubbing: true,
                colors: const VideoProgressColors(playedColor: Color(0xFFFF6A00))),
          ),
        SafeArea(
          child: Padding(
            padding: const EdgeInsets.all(8),
            child: IconButton(
              icon: const Icon(Icons.close_rounded, color: Colors.white, size: 28),
              onPressed: () => Navigator.pop(context),
            ),
          ),
        ),
      ]),
    );
  }
}

class _CartButton extends StatelessWidget {
  const _CartButton();
  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<List<CartLine>>(
      valueListenable: Cart.lines,
      builder: (_, __, ___) => GestureDetector(
        onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const CartScreen())),
        child: Stack(clipBehavior: Clip.none, children: [
          Container(
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(color: AppColors.card, borderRadius: BorderRadius.circular(14)),
            child: Icon(Icons.shopping_bag_outlined, color: AppColors.label),
          ),
          if (Cart.count > 0)
            Positioned(
              right: -4, top: -4,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(gradient: _kShopGrad, borderRadius: BorderRadius.circular(10)),
                child: Text('${Cart.count}',
                    style: const TextStyle(color: Colors.white, fontSize: 11, fontWeight: FontWeight.w800)),
              ),
            ),
        ]),
      ),
    );
  }
}

// ── Connexion au solde (téléphone + PIN créé à l'installation) ──────────
Future<bool> showWalletLogin(BuildContext context) async {
  final ok = await showModalBottomSheet<bool>(
    context: context,
    isScrollControlled: true,
    backgroundColor: AppColors.surface,
    shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
    builder: (_) => const _WalletLoginSheet(),
  );
  return ok == true;
}

class _WalletLoginSheet extends StatefulWidget {
  const _WalletLoginSheet();
  @override
  State<_WalletLoginSheet> createState() => _WalletLoginSheetState();
}

class _WalletLoginSheetState extends State<_WalletLoginSheet> {
  final _phone = TextEditingController(text: UserProfile.phone);
  final _pin = TextEditingController();
  bool _busy = false;
  String? _err;

  Future<void> _go() async {
    setState(() { _busy = true; _err = null; });
    try {
      await ShopApi.login(_phone.text.trim(), _pin.text.trim());
      if (mounted) Navigator.pop(context, true);
    } on ApiError catch (e) {
      var msg = e.message;
      if (e.status == 403 && e.body['attemptsRemaining'] != null) {
        msg = 'PIN incorrect — encore ${e.body['attemptsRemaining']} essai(s).';
      } else if (e.status == 409) {
        msg = "Ce numéro n'a pas encore de PIN Tchipa. Crée-le dans l'onglet Profil.";
      }
      setState(() => _err = msg);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.fromLTRB(20, 20, 20, 20 + MediaQuery.of(context).viewInsets.bottom),
      child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Text('Mon solde Tchipa',
            style: TextStyle(color: AppColors.label, fontSize: 20, fontWeight: FontWeight.w800)),
        const SizedBox(height: 6),
        Text('Connecte-toi avec ton numéro et ton PIN Tchipa.',
            style: TextStyle(color: AppColors.sublabel)),
        const SizedBox(height: 16),
        TextField(controller: _phone, keyboardType: TextInputType.phone,
            style: TextStyle(color: AppColors.inputFg),
            decoration: _field('Téléphone', icon: Icons.phone_rounded)),
        const SizedBox(height: 10),
        TextField(controller: _pin, keyboardType: TextInputType.number, obscureText: true, maxLength: 8,
            style: TextStyle(color: AppColors.inputFg),
            decoration: _field('PIN', icon: Icons.lock_rounded)),
        if (_err != null)
          Padding(padding: const EdgeInsets.only(bottom: 10),
              child: Text(_err!, style: const TextStyle(color: Color(0xFFF97066)))),
        _GradButton(label: 'Se connecter', busy: _busy, onTap: _go),
      ]),
    );
  }
}

// ── Onglet Boutique ──────────────────────────────────────────────────────
// Accueil (« Tout ») : bannières, univers Femme/Homme/Enfants, meilleures ventes,
// petits prix, puis une grille sans fin. Un univers choisi : ses sous-catégories
// en vignettes rondes, tri, grille. Tout vient de /shop/categories et /shop/products.
const _kShopSorts = {'pop': 'Populaires', 'price_asc': 'Prix croissant', 'price_desc': 'Prix décroissant'};

String _soldLabel(num n) {
  if (n >= 10000) return '${(n / 1000).round()}k vendus';
  if (n >= 1000) return '${(n / 1000).toStringAsFixed(1).replaceAll('.0', '')}k vendus';
  return '${n.toInt()} vendus';
}

class ShopScreen extends StatefulWidget {
  const ShopScreen({super.key});
  @override
  State<ShopScreen> createState() => _ShopScreenState();
}

class _ShopScreenState extends State<ShopScreen> {
  final _scroll = ScrollController();
  bool _showTop = false; // "back to top" button, shown once the user is ~2 screens down
  final _search = TextEditingController();
  List<dynamic> _cats = [];
  String? _cat, _sub;
  String _sort = 'pop';
  final List<dynamic> _items = [];
  List<dynamic> _best = [], _cheap = [];
  int _page = 0, _gen = 0;
  bool _hasMore = true, _loading = false;
  String? _err;

  bool get _home => _cat == null && _search.text.trim().isEmpty;

  @override
  void initState() {
    super.initState();
    _scroll.addListener(() {
      if (_scroll.position.pixels > _scroll.position.maxScrollExtent - 900) _more();
      final show = _scroll.offset > 1500;
      if (show != _showTop) setState(() => _showTop = show);
    });
    _reload();
  }

  @override
  void dispose() {
    _scroll.dispose();
    _search.dispose();
    super.dispose();
  }

  Future<void> _reload() async {
    final gen = ++_gen;
    setState(() { _items.clear(); _page = 0; _hasMore = true; _err = null; _loading = false; });
    if (_cats.isEmpty) {
      try {
        final c = await ShopApi.categories();
        if (mounted) setState(() => _cats = c);
      } catch (_) {}
    }
    if (_home && _best.isEmpty) {
      ShopApi.products(sort: 'pop').then((d) {
        if (mounted) setState(() => _best = d['items'] as List);
      }).catchError((_) {});
      ShopApi.products(sort: 'pop', max: 5).then((d) {
        if (mounted) setState(() => _cheap = d['items'] as List);
      }).catchError((_) {});
    }
    if (gen == _gen) await _more();
  }

  Future<void> _more() async {
    if (_loading || !_hasMore) return;
    final gen = _gen;
    setState(() => _loading = true);
    try {
      final d = await ShopApi.products(
          category: _cat, sub: _sub, q: _search.text, sort: _sort, page: _page + (_home ? 2 : 1));
      if (!mounted || gen != _gen) return;
      setState(() {
        _items.addAll(d['items'] as List);
        _page++;
        _hasMore = d['hasMore'] == true;
      });
    } on ApiError catch (e) {
      if (mounted && gen == _gen) setState(() => _err = e.message);
    } finally {
      if (mounted && gen == _gen) setState(() => _loading = false);
    }
  }

  void _openCat(String? c, {String? sub}) {
    _cat = c;
    _sub = sub;
    _sort = 'pop';
    _search.clear();
    FocusScope.of(context).unfocus();
    if (_scroll.hasClients) _scroll.jumpTo(0);
    _reload();
  }

  Map<String, dynamic>? get _catData {
    for (final c in _cats) {
      if (c['name'] == _cat) return Map<String, dynamic>.from(c as Map);
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.bg,
      floatingActionButton: IgnorePointer(
        ignoring: !_showTop,
        child: AnimatedScale(
          scale: _showTop ? 1 : 0.6,
          duration: const Duration(milliseconds: 200),
          child: AnimatedOpacity(
            opacity: _showTop ? 1 : 0,
            duration: const Duration(milliseconds: 200),
            child: Material(
              color: Colors.transparent,
              borderRadius: BorderRadius.circular(24),
              elevation: 6,
              clipBehavior: Clip.antiAlias,
              child: Ink(
                decoration: const BoxDecoration(gradient: _kShopGrad),
                child: InkWell(
                  onTap: () => _scroll.animateTo(0,
                      duration: const Duration(milliseconds: 450), curve: Curves.easeOutCubic),
                  child: const Padding(
                    padding: EdgeInsets.symmetric(horizontal: 16, vertical: 11),
                    child: Row(mainAxisSize: MainAxisSize.min, children: [
                      Icon(Icons.keyboard_arrow_up_rounded, color: Colors.white, size: 22),
                      SizedBox(width: 4),
                      Text('Haut', style: TextStyle(color: Colors.white, fontWeight: FontWeight.w700)),
                    ]),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
      body: SafeArea(
        bottom: false,
        child: RefreshIndicator(
          color: const Color(0xFFFF3D1F),
          onRefresh: () async {
            _best = [];
            _cheap = [];
            _cats = [];
            await _reload();
          },
          child: CustomScrollView(controller: _scroll, slivers: [
            SliverToBoxAdapter(child: _header()),
            SliverPersistentHeader(pinned: true, delegate: _PinnedBar(height: 54, child: _catTabs())),
            if (_home) ..._homeSlivers() else ..._listingHeader(),
            if (_err != null && _items.isEmpty)
              SliverToBoxAdapter(child: _errorBox()),
            if (!_home || _items.isNotEmpty || _loading)
              SliverToBoxAdapter(
                child: _home
                    ? _sectionTitle('Pour toi', 'Les plus achetés cette semaine')
                    : const SizedBox(height: 4),
              ),
            // List prices marked ≈ are prudent estimates (no weight before the sheet): the exact price on the
            // sheet is lower for ~90 % of them — say it, so the list doesn't look dearer than resellers (2026-11-28).
            if (_items.any((p) => (p as Map)['estimated'] == true))
              SliverToBoxAdapter(child: _estimateNote()),
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(14, 6, 14, 0),
              sliver: SliverGrid(
                gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: 2, mainAxisSpacing: 14, crossAxisSpacing: 12, childAspectRatio: 0.58),
                delegate: SliverChildBuilderDelegate(
                  (_, i) => i < _items.length
                      ? _ProductTile(p: _items[i] as Map<String, dynamic>)
                      : const _TileSkeleton(),
                  childCount: _items.length + (_loading ? (_items.isEmpty ? 6 : 2) : 0),
                ),
              ),
            ),
            SliverToBoxAdapter(
              child: Padding(
                padding: EdgeInsets.only(top: 18, bottom: 130 + MediaQuery.viewPaddingOf(context).bottom),
                child: Center(
                  child: (!_hasMore && _items.isEmpty && _err == null && !_loading)
                      ? Column(children: [
                          Icon(Icons.search_off_rounded, size: 46, color: AppColors.hint),
                          const SizedBox(height: 8),
                          Text('Aucun article trouvé', style: TextStyle(color: AppColors.sublabel)),
                        ])
                      : (!_hasMore && _items.isNotEmpty
                          ? Text('Tu as tout vu ✨', style: TextStyle(color: AppColors.hint, fontSize: 12.5))
                          : const SizedBox.shrink()),
                ),
              ),
            ),
          ]),
        ),
      ),
    );
  }

  // ── En-tête : marque + panier, puis recherche ──
  Widget _header() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(18, 12, 18, 6),
      child: Column(children: [
        Row(children: [
          ShaderMask(
            shaderCallback: (r) => _kShopGrad.createShader(r),
            child: const Text('Tchipa',
                style: TextStyle(color: Colors.white, fontSize: 28, fontWeight: FontWeight.w900, letterSpacing: -0.5)),
          ),
          const SizedBox(width: 8),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
            decoration: BoxDecoration(
                color: const Color(0xFFFF3D1F).withValues(alpha: 0.14), borderRadius: BorderRadius.circular(8)),
            child: const Text('Boutique',
                style: TextStyle(color: Color(0xFFFF3D1F), fontSize: 11, fontWeight: FontWeight.w800)),
          ),
          const Spacer(),
          const _CartButton(),
        ]),
        const SizedBox(height: 12),
        Container(
          height: 46,
          decoration: BoxDecoration(
            color: AppColors.surface,
            borderRadius: BorderRadius.circular(23),
            border: Border.all(color: AppColors.border),
          ),
          child: Row(children: [
            const SizedBox(width: 14),
            Icon(Icons.search_rounded, color: AppColors.hint, size: 21),
            const SizedBox(width: 8),
            Expanded(
              child: TextField(
                controller: _search,
                textInputAction: TextInputAction.search,
                onSubmitted: (_) {
                  _cat = null;
                  _sub = null;
                  _reload();
                },
                onChanged: (_) => setState(() {}),
                style: TextStyle(color: AppColors.inputFg, fontSize: 14.5),
                decoration: InputDecoration(
                  isCollapsed: true,
                  filled: false,
                  border: InputBorder.none,
                  enabledBorder: InputBorder.none,
                  focusedBorder: InputBorder.none,
                  hintText: 'Robe longue, pyjama enfant, baskets…',
                  hintStyle: TextStyle(color: AppColors.hint, fontSize: 14),
                ),
              ),
            ),
            if (_search.text.isNotEmpty)
              IconButton(
                icon: Icon(Icons.close_rounded, color: AppColors.hint, size: 20),
                onPressed: () => _openCat(null),
              ),
            IconButton(
              tooltip: 'Recherche par photo',
              icon: const Icon(Icons.photo_camera_outlined, color: Color(0xFFFF3D1F), size: 22),
              onPressed: () => LensScreen.start(context),
            ),
          ]),
        ),
      ]),
    );
  }

  // ── Onglets d'univers (restent collés en haut) ──
  Widget _catTabs() {
    final names = <String?>[null, ..._cats.map((c) => c['name'] as String)];
    return Container(
      color: AppColors.bg,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
        children: [
          for (final n in names)
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: GestureDetector(
                onTap: () => _openCat(n),
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 200),
                  padding: const EdgeInsets.symmetric(horizontal: 18),
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    gradient: _cat == n && _search.text.trim().isEmpty ? _kShopGrad : null,
                    color: _cat == n && _search.text.trim().isEmpty ? null : AppColors.surface,
                    borderRadius: BorderRadius.circular(18),
                    border: Border.all(
                        color: _cat == n && _search.text.trim().isEmpty ? Colors.transparent : AppColors.border),
                  ),
                  child: Text(n ?? 'Accueil',
                      style: TextStyle(
                          color: _cat == n && _search.text.trim().isEmpty ? Colors.white : AppColors.label,
                          fontWeight: FontWeight.w700,
                          fontSize: 13.5)),
                ),
              ),
            ),
        ],
      ),
    );
  }

  // ── Accueil ──
  List<Widget> _homeSlivers() => [
        const SliverToBoxAdapter(child: _PromoCarousel()),
        if (_cats.isNotEmpty) ...[
          SliverToBoxAdapter(child: _sectionTitle('Univers', null)),
          SliverToBoxAdapter(
            child: SizedBox(
              height: 168,
              child: ListView(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: 14),
                children: [
                  for (final c in _cats)
                    _UniverseCard(
                      name: c['name'] as String,
                      count: c['count'] as int,
                      image: c['image'] as String?,
                      onTap: () => _openCat(c['name'] as String),
                    ),
                ],
              ),
            ),
          ),
        ],
        if (_best.isNotEmpty) ...[
          SliverToBoxAdapter(child: _sectionTitle('Meilleures ventes', 'Les favoris des clientes et clients')),
          SliverToBoxAdapter(child: _hList(_best)),
        ],
        if (_cheap.isNotEmpty) ...[
          SliverToBoxAdapter(child: _sectionTitle('Petits prix', 'Moins de 5 \$ — livraison comprise')),
          SliverToBoxAdapter(child: _hList(_cheap)),
        ],
      ];

  Widget _hList(List<dynamic> items) => SizedBox(
        height: 262,
        child: ListView.separated(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.symmetric(horizontal: 14),
          itemCount: items.length,
          separatorBuilder: (_, __) => const SizedBox(width: 12),
          itemBuilder: (_, i) =>
              SizedBox(width: 150, child: _ProductTile(p: items[i] as Map<String, dynamic>)),
        ),
      );

  // ── Univers choisi ou recherche : sous-catégories + tri ──
  List<Widget> _listingHeader() {
    final c = _catData;
    final subs = ((c?['subs'] as List?) ?? []);
    final searching = _search.text.trim().isNotEmpty;
    return [
      if (searching)
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(18, 10, 18, 0),
            child: Text('Résultats pour « ${_search.text.trim()} »',
                style: TextStyle(color: AppColors.label, fontSize: 17, fontWeight: FontWeight.w800)),
          ),
        ),
      if (!searching && subs.isNotEmpty)
        SliverToBoxAdapter(
          child: SizedBox(
            height: 112,
            child: ListView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.fromLTRB(12, 10, 12, 0),
              children: [
                _SubBubble(
                    label: 'Tout',
                    image: c?['image'] as String?,
                    selected: _sub == null,
                    onTap: () => _openCat(_cat)),
                for (final s in subs)
                  _SubBubble(
                    label: s['name'] as String,
                    image: s['image'] as String?,
                    selected: _sub == s['name'],
                    onTap: () => _openCat(_cat, sub: s['name'] as String),
                  ),
              ],
            ),
          ),
        ),
      SliverToBoxAdapter(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(18, 8, 10, 0),
          child: Row(children: [
            Expanded(
              child: Text(
                  _sub ?? (searching ? '' : (c == null ? '' : '${c['name']} · ${c['count']} articles')),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: AppColors.sublabel, fontSize: 13, fontWeight: FontWeight.w600)),
            ),
            PopupMenuButton<String>(
              initialValue: _sort,
              color: AppColors.surface,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
              onSelected: (v) {
                _sort = v;
                _reload();
              },
              itemBuilder: (_) => [
                for (final e in _kShopSorts.entries)
                  PopupMenuItem(
                    value: e.key,
                    child: Row(children: [
                      Icon(e.key == _sort ? Icons.radio_button_checked : Icons.radio_button_off,
                          size: 18, color: e.key == _sort ? const Color(0xFFFF3D1F) : AppColors.hint),
                      const SizedBox(width: 10),
                      Text(e.value, style: TextStyle(color: AppColors.label)),
                    ]),
                  ),
              ],
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                child: Row(children: [
                  Icon(Icons.swap_vert_rounded, size: 19, color: AppColors.label),
                  const SizedBox(width: 4),
                  Text(_kShopSorts[_sort]!,
                      style: TextStyle(color: AppColors.label, fontWeight: FontWeight.w700, fontSize: 13)),
                ]),
              ),
            ),
          ]),
        ),
      ),
    ];
  }

  Widget _sectionTitle(String title, String? sub) => Padding(
        padding: const EdgeInsets.fromLTRB(18, 22, 18, 10),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(title, style: TextStyle(color: AppColors.label, fontSize: 19, fontWeight: FontWeight.w800)),
          if (sub != null) ...[
            const SizedBox(height: 2),
            Text(sub, style: TextStyle(color: AppColors.sublabel, fontSize: 12.5)),
          ],
        ]),
      );

  Widget _errorBox() => Padding(
        padding: const EdgeInsets.all(24),
        child: Column(children: [
          Icon(Icons.wifi_off_rounded, size: 42, color: AppColors.hint),
          const SizedBox(height: 10),
          Text(_err!, textAlign: TextAlign.center, style: TextStyle(color: AppColors.sublabel)),
          const SizedBox(height: 12),
          TextButton(onPressed: _reload, child: const Text('Réessayer')),
        ]),
      );
}

class _PinnedBar extends SliverPersistentHeaderDelegate {
  final double height;
  final Widget child;
  _PinnedBar({required this.height, required this.child});
  @override
  double get minExtent => height;
  @override
  double get maxExtent => height;
  @override
  Widget build(BuildContext context, double shrinkOffset, bool overlapsContent) => child;
  @override
  bool shouldRebuild(_PinnedBar old) => true;
}

// Bannières d'accueil : uniquement des promesses vraies (livraison et douane
// comprises, paiement avec le solde, nouveautés réelles du catalogue).
class _PromoCarousel extends StatefulWidget {
  const _PromoCarousel();
  @override
  State<_PromoCarousel> createState() => _PromoCarouselState();
}

class _PromoCarouselState extends State<_PromoCarousel> {
  final _pc = PageController(viewportFraction: 0.92);
  Timer? _t;
  int _i = 0;
  static const _slides = [
    (
      Icons.local_shipping_rounded,
      'Livré chez toi en Algérie',
      'Livraison et douane comprises dans le prix affiché.',
      [Color(0xFFFF8A00), Color(0xFFE8340C)]
    ),
    (
      Icons.checkroom_rounded,
      'Nouveau : vestes, ados & sacs',
      'Vestes et manteaux pour tous, ados 12-16 ans, sacs femme.',
      [Color(0xFFF472B6), Color(0xFFFF3D1F)]
    ),
    (
      Icons.account_balance_wallet_rounded,
      'Paie avec ton solde Tchipa',
      'Ton agent le recharge en dinars, tu commandes en un geste.',
      [Color(0xFF10B981), Color(0xFF0EA5E9)]
    ),
  ];

  @override
  void initState() {
    super.initState();
    _t = Timer.periodic(const Duration(seconds: 5), (_) {
      if (!_pc.hasClients) return;
      _pc.animateToPage((_i + 1) % _slides.length,
          duration: const Duration(milliseconds: 450), curve: Curves.easeOutCubic);
    });
  }

  @override
  void dispose() {
    _t?.cancel();
    _pc.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Column(children: [
      const SizedBox(height: 8),
      SizedBox(
        height: 132,
        child: PageView.builder(
          controller: _pc,
          itemCount: _slides.length,
          onPageChanged: (i) => setState(() => _i = i),
          itemBuilder: (_, i) {
            final s = _slides[i];
            return Padding(
              padding: const EdgeInsets.symmetric(horizontal: 5),
              child: Container(
                decoration: BoxDecoration(
                  gradient: LinearGradient(colors: s.$4, begin: Alignment.topLeft, end: Alignment.bottomRight),
                  borderRadius: BorderRadius.circular(22),
                ),
                child: Stack(children: [
                  Positioned(
                    right: -18, bottom: -22,
                    child: Icon(s.$1, size: 130, color: Colors.white.withValues(alpha: 0.16)),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(20, 18, 90, 18),
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisAlignment: MainAxisAlignment.center, children: [
                      Text(s.$2,
                          style: const TextStyle(
                              color: Colors.white, fontSize: 19, fontWeight: FontWeight.w900, height: 1.15)),
                      const SizedBox(height: 6),
                      Text(s.$3,
                          style: TextStyle(color: Colors.white.withValues(alpha: 0.9), fontSize: 12.5, height: 1.3)),
                    ]),
                  ),
                ]),
              ),
            );
          },
        ),
      ),
      const SizedBox(height: 10),
      Row(mainAxisAlignment: MainAxisAlignment.center, children: [
        for (var i = 0; i < _slides.length; i++)
          AnimatedContainer(
            duration: const Duration(milliseconds: 250),
            width: i == _i ? 18 : 6,
            height: 6,
            margin: const EdgeInsets.symmetric(horizontal: 3),
            decoration: BoxDecoration(
              gradient: i == _i ? _kShopGrad : null,
              color: i == _i ? null : AppColors.border,
              borderRadius: BorderRadius.circular(3),
            ),
          ),
      ]),
    ]);
  }
}

class _UniverseCard extends StatelessWidget {
  final String name;
  final int count;
  final String? image;
  final VoidCallback onTap;
  const _UniverseCard({required this.name, required this.count, required this.image, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        width: 132,
        margin: const EdgeInsets.only(right: 12),
        clipBehavior: Clip.antiAlias,
        decoration: BoxDecoration(borderRadius: BorderRadius.circular(20), color: AppColors.card),
        child: Stack(fit: StackFit.expand, children: [
          _netImage(image),
          const DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [Colors.transparent, Color(0xCC000000)],
                stops: [0.45, 1],
              ),
            ),
          ),
          Positioned(
            left: 12, right: 12, bottom: 12,
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(name, style: const TextStyle(color: Colors.white, fontSize: 18, fontWeight: FontWeight.w900)),
              Text('$count articles',
                  style: TextStyle(color: Colors.white.withValues(alpha: 0.85), fontSize: 11.5)),
            ]),
          ),
        ]),
      ),
    );
  }
}

class _SubBubble extends StatelessWidget {
  final String label;
  final String? image;
  final bool selected;
  final VoidCallback onTap;
  const _SubBubble({required this.label, required this.image, required this.selected, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: SizedBox(
        width: 78,
        child: Column(children: [
          Container(
            padding: const EdgeInsets.all(2.5),
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              gradient: selected ? _kShopGrad : null,
              color: selected ? null : AppColors.border,
            ),
            child: Container(
              width: 60, height: 60,
              padding: const EdgeInsets.all(2),
              decoration: BoxDecoration(shape: BoxShape.circle, color: AppColors.bg),
              child: ClipOval(child: _netImage(image)),
            ),
          ),
          const SizedBox(height: 6),
          Text(label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: TextStyle(
                  color: selected ? AppColors.label : AppColors.sublabel,
                  fontSize: 11.5,
                  fontWeight: selected ? FontWeight.w800 : FontWeight.w600)),
        ]),
      ),
    );
  }
}

class _ProductTile extends StatefulWidget {
  final Map<String, dynamic> p;
  const _ProductTile({required this.p});
  @override
  State<_ProductTile> createState() => _ProductTileState();
}

class _ProductTileState extends State<_ProductTile> {
  // Opening the sheet gives the exact price: written back into the list item (shared map) so the
  // tile no longer shows the estimate when the client comes back.
  void _exact(num from, num? to) {
    if (!mounted) return;
    setState(() {
      widget.p['priceFrom'] = from;
      widget.p['priceTo'] = to;
      widget.p['estimated'] = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.p;
    final from = (p['priceFrom'] as num).toDouble();
    final to = ((p['priceTo'] as num?) ?? from).toDouble();
    final sold = (p['sold'] as num?) ?? 0;
    final estimated = p['estimated'] == true;
    return GestureDetector(
      onTap: () => Navigator.push(
          context,
          MaterialPageRoute(
              builder: (_) => ProductScreen(
                  productId: p['id'] as int,
                  listPrice: estimated ? from : null,
                  onExactPrice: _exact))),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        AspectRatio(
          aspectRatio: 0.82,
          child: Container(
            clipBehavior: Clip.antiAlias,
            decoration: BoxDecoration(color: AppColors.card, borderRadius: BorderRadius.circular(16)),
            child: Stack(fit: StackFit.expand, children: [
              _netImage(p['image'] as String?),
              if (sold >= 1000)
                Positioned(
                  left: 8, bottom: 8,
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                    decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: 0.55), borderRadius: BorderRadius.circular(8)),
                    child: Row(mainAxisSize: MainAxisSize.min, children: [
                      const Icon(Icons.local_fire_department_rounded, size: 12, color: Color(0xFFFFB020)),
                      const SizedBox(width: 3),
                      Text(_soldLabel(sold),
                          style: const TextStyle(color: Colors.white, fontSize: 10.5, fontWeight: FontWeight.w700)),
                    ]),
                  ),
                ),
            ]),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(2, 8, 2, 0),
          child: Text('${p['title']}',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: AppColors.label, fontSize: 13, fontWeight: FontWeight.w600, height: 1.25)),
        ),
        const Spacer(),
        Padding(
          padding: const EdgeInsets.fromLTRB(2, 4, 2, 2),
          child: Row(crossAxisAlignment: CrossAxisAlignment.baseline, textBaseline: TextBaseline.alphabetic, children: [
            // ≈ : price estimated from the 1688 search page (no weight yet) — exact on the sheet.
            if (estimated)
              Text('≈ ', style: TextStyle(color: AppColors.hint, fontSize: 14, fontWeight: FontWeight.w700))
            else if (to > from + 0.01)
              Text('dès ', style: TextStyle(color: AppColors.hint, fontSize: 11)),
            Text(_usd(from),
                style: TextStyle(color: AppColors.label, fontSize: 16.5, fontWeight: FontWeight.w900)),
          ]),
        ),
      ]),
    );
  }
}

Widget _estimateNote() => Padding(
      padding: const EdgeInsets.fromLTRB(14, 4, 14, 2),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
        decoration: BoxDecoration(
            color: const Color(0xFF16A34A).withValues(alpha: 0.10), borderRadius: BorderRadius.circular(12)),
        child: Row(children: [
          const Icon(Icons.trending_down_rounded, size: 18, color: Color(0xFF16A34A)),
          const SizedBox(width: 8),
          Expanded(
            child: Text.rich(
              TextSpan(children: [
                TextSpan(text: '≈ = prix estimé. ', style: TextStyle(color: AppColors.label, fontWeight: FontWeight.w700)),
                TextSpan(
                    text: 'Le prix exact, livraison comprise, est souvent plus bas sur la fiche.',
                    style: TextStyle(color: AppColors.sublabel)),
              ]),
              style: const TextStyle(fontSize: 12.5, height: 1.3),
            ),
          ),
        ]),
      ),
    );

// ── Recherche par photo ─────────────────────────────────────────────────
// The client picks a screenshot (Instagram/TikTok ad, another shop…) or takes a photo; the server
// finds the same product on 1688 and returns it priced like the vitrine (≈ until the sheet is opened).
class LensScreen extends StatefulWidget {
  final List<int>? image;
  final String? searchId; // results of a search already made (iPhone shortcut → PWA ?photo=<id>)
  const LensScreen({super.key, this.image, this.searchId});

  static Future<void> start(BuildContext context) async {
    final src = await showModalBottomSheet<ImageSource>(
      context: context,
      backgroundColor: AppColors.surface,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(22))),
      builder: (c) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(18, 14, 18, 10),
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('Recherche par photo',
                style: TextStyle(color: AppColors.label, fontSize: 17, fontWeight: FontWeight.w800)),
            const SizedBox(height: 4),
            Text("Un article vu sur Instagram, TikTok ou ailleurs ? Envoie la capture : on le cherche "
                "directement chez le fournisseur, livraison en Algérie comprise.",
                style: TextStyle(color: AppColors.sublabel, fontSize: 13, height: 1.3)),
            const SizedBox(height: 12),
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.photo_library_outlined, color: Color(0xFFFF3D1F)),
              title: Text("Choisir une capture d'écran", style: TextStyle(color: AppColors.label)),
              onTap: () => Navigator.pop(c, ImageSource.gallery),
            ),
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.photo_camera_outlined, color: Color(0xFFFF3D1F)),
              title: Text('Prendre une photo', style: TextStyle(color: AppColors.label)),
              onTap: () => Navigator.pop(c, ImageSource.camera),
            ),
          ]),
        ),
      ),
    );
    if (src == null) return;
    XFile? f;
    try {
      // 720 px / q70 keeps the JPEG well under the server's 300 KB limit.
      f = await ImagePicker().pickImage(source: src, maxWidth: 720, maxHeight: 1280, imageQuality: 70);
    } catch (_) {
      f = null;
    }
    if (f == null || !context.mounted) return;
    final bytes = await f.readAsBytes();
    if (!context.mounted) return;
    if (bytes.length > 300 * 1024) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('Image trop lourde, essaie une autre capture.')));
      return;
    }
    Navigator.push(context, MaterialPageRoute(builder: (_) => LensScreen(image: bytes)));
  }

  @override
  State<LensScreen> createState() => _LensScreenState();
}

class _LensScreenState extends State<LensScreen> {
  List<dynamic>? _items;
  String? _err;

  @override
  void initState() {
    super.initState();
    _search();
  }

  Future<void> _search() async {
    setState(() { _items = null; _err = null; });
    try {
      final r = widget.image != null
          ? await ShopApi.lens(widget.image!)
          : await ShopApi.lensResult(widget.searchId ?? '');
      if (mounted) setState(() => _items = r.map((e) => Map<String, dynamic>.from(e as Map)).toList());
    } on ApiError catch (e) {
      if (mounted) setState(() => _err = e.message);
    }
  }

  @override
  Widget build(BuildContext context) {
    final items = _items;
    return Scaffold(
      backgroundColor: AppColors.bg,
      appBar: AppBar(
        backgroundColor: AppColors.bg,
        elevation: 0,
        iconTheme: IconThemeData(color: AppColors.label),
        title: Text('Recherche par photo',
            style: TextStyle(color: AppColors.label, fontWeight: FontWeight.w800, fontSize: 17)),
        actions: const [_CartButton(), SizedBox(width: 8)],
      ),
      body: CustomScrollView(slivers: [
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(14, 4, 14, 8),
            child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              if (widget.image != null) ...[
                ClipRRect(
                  borderRadius: BorderRadius.circular(12),
                  child: Image.memory(Uint8List.fromList(widget.image!), width: 74, height: 96, fit: BoxFit.cover),
                ),
                const SizedBox(width: 12),
              ],
              Expanded(
                child: Text(
                  items == null && _err == null
                      ? 'On cherche cet article chez les fournisseurs…'
                      : (items != null && items.isNotEmpty
                          ? "${items.length} modèles trouvés. Les premiers sont les plus ressemblants : "
                              "ouvre une fiche pour voir les photos et le prix exact livré."
                          : (_err ?? '')),
                  style: TextStyle(color: AppColors.sublabel, fontSize: 13.5, height: 1.35),
                ),
              ),
            ]),
          ),
        ),
        if (items != null && items.any((p) => (p as Map)['estimated'] == true))
          SliverToBoxAdapter(child: _estimateNote()),
        if (_err != null)
          SliverToBoxAdapter(
            child: Center(
              child: TextButton.icon(
                onPressed: _search,
                icon: const Icon(Icons.refresh_rounded, color: Color(0xFFFF3D1F)),
                label: const Text('Réessayer', style: TextStyle(color: Color(0xFFFF3D1F))),
              ),
            ),
          ),
        if (items != null && items.isEmpty)
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.all(30),
              child: Column(children: [
                Icon(Icons.search_off_rounded, size: 46, color: AppColors.hint),
                const SizedBox(height: 8),
                Text('Aucun modèle trouvé. Essaie une capture où l\'article est bien visible.',
                    textAlign: TextAlign.center, style: TextStyle(color: AppColors.sublabel)),
              ]),
            ),
          ),
        if (_err == null && (items == null || items.isNotEmpty))
          SliverPadding(
            padding: EdgeInsets.fromLTRB(14, 6, 14, 40 + MediaQuery.viewPaddingOf(context).bottom),
            sliver: SliverGrid(
              gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: 2, mainAxisSpacing: 14, crossAxisSpacing: 12, childAspectRatio: 0.58),
              delegate: SliverChildBuilderDelegate(
                (_, i) => items == null
                    ? const _TileSkeleton()
                    : _ProductTile(p: items[i] as Map<String, dynamic>),
                childCount: items == null ? 6 : items.length,
              ),
            ),
          ),
      ]),
    );
  }
}

class _TileSkeleton extends StatelessWidget {
  const _TileSkeleton();
  @override
  Widget build(BuildContext context) {
    Widget bar(double w, double h) => Container(
        width: w, height: h,
        decoration: BoxDecoration(color: AppColors.card, borderRadius: BorderRadius.circular(6)));
    return Shimmer.fromColors(
      baseColor: AppColors.card,
      highlightColor: AppColors.surface,
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        AspectRatio(
          aspectRatio: 0.82,
          child: Container(decoration: BoxDecoration(color: AppColors.card, borderRadius: BorderRadius.circular(16))),
        ),
        const SizedBox(height: 10),
        bar(double.infinity, 11),
        const SizedBox(height: 6),
        bar(90, 11),
        const SizedBox(height: 12),
        bar(60, 15),
      ]),
    );
  }
}

// ── Fiche produit : chaque variante (couleur × taille) a son prix ─────────
String _optLabel(String k) {
  final l = k.toLowerCase();
  if (l.contains('colo')) return 'Couleur';
  if (l.contains('height')) return 'Taille (hauteur de l\'enfant)';
  if (l.contains('size')) return 'Taille';
  if (l.contains('length')) return 'Longueur';
  return k;
}

class ProductScreen extends StatefulWidget {
  final int productId;
  final double? listPrice;                       // estimated price shown in the list, if any
  final void Function(num from, num? to)? onExactPrice;
  const ProductScreen({super.key, required this.productId, this.listPrice, this.onExactPrice});
  @override
  State<ProductScreen> createState() => _ProductScreenState();
}

class _ProductScreenState extends State<ProductScreen> {
  Map<String, dynamic>? _p;
  String? _err;
  final Map<String, String> _sel = {};
  int _qty = 1, _img = 0;
  final PageController _pages = PageController();

  List<Map<String, dynamic>> get _variants =>
      ((_p?['variants'] as List?) ?? []).map((e) => Map<String, dynamic>.from(e as Map)).toList();

  // Options built from the variants themselves, so every chip maps to a real variant.
  Map<String, List<String>> get _options {
    final o = <String, List<String>>{};
    for (final v in _variants) {
      (v['props'] as Map).forEach((k, val) {
        final list = o.putIfAbsent('$k', () => []);
        if (!list.contains('$val')) list.add('$val');
      });
    }
    return o;
  }

  Map<String, dynamic>? get _current {
    for (final v in _variants) {
      final props = v['props'] as Map;
      if (_sel.entries.every((e) => '${props[e.key]}' == e.value)) return v;
    }
    return null;
  }

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final d = await ShopApi.product(widget.productId);
      if (!mounted) return;
      setState(() => _p = d);
      final from = d['priceFrom'] as num?;
      if (from != null && d['estimated'] != true) widget.onExactPrice?.call(from, d['priceTo'] as num?);
      if (_variants.isNotEmpty) {
        // Start on the cheapest variant so the sheet shows the same price as the list ("dès").
        final cheapest = _variants.reduce((a, b) => (a['priceUsd'] as num) <= (b['priceUsd'] as num) ? a : b);
        (cheapest['props'] as Map).forEach((k, v) => _sel['$k'] = '$v');
        setState(() {});
      }
    } on ApiError catch (e) {
      if (mounted) setState(() => _err = e.message);
    }
  }

  void _pick(String key, String value) {
    setState(() {
      _sel[key] = value;
      if (_current == null) {
        // Keep the tapped value, move the other options to the first variant that has it.
        final v = _variants.firstWhere((v) => '${(v['props'] as Map)[key]}' == value, orElse: () => {});
        if (v.isNotEmpty) (v['props'] as Map).forEach((k, val) => _sel['$k'] = '$val');
      }
    });
  }

  bool _available(String key, String value) => _variants.any((v) {
        final props = v['props'] as Map;
        if ('${props[key]}' != value) return false;
        return _sel.entries.where((e) => e.key != key).every((e) => '${props[e.key]}' == e.value);
      });

  bool _sharing = false;

  @override
  void dispose() {
    _pages.dispose();
    super.dispose();
  }

  // Share = photo + name + price + link tchipa.co.uk/#produit-<id> (the site opens the
  // product sheet straight away) — agents send it on WhatsApp/Telegram to their clients.
  String get _shareLink => '$kShopShareBase${widget.productId}';

  String _shareText(Map<String, dynamic> p) {
    final from = p['priceFrom'] as num?, to = p['priceTo'] as num?;
    final price = from == null ? '' : (to != null && to > from ? 'dès ${_usd(from)}' : _usd(from));
    final opts = ((p['options'] as Map?) ?? {}).entries
        .map((e) => '${e.key} : ${(e.value as List).take(12).join(', ')}')
        .join('\n');
    return '${p['title']}${price.isEmpty ? '' : ' — $price'}\n'
        '${opts.isEmpty ? '' : '$opts\n'}'
        'Réf. ${widget.productId}\n'
        'Livré en Algérie, douane comprise.\n'
        '$_shareLink';
  }

  Future<void> _share() async {
    final p = _p;
    if (p == null) return;
    final video = (p['video'] is String && (p['video'] as String).startsWith('http')) ? p['video'] as String : null;
    final choice = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: AppColors.surface,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(20))),
      builder: (ctx) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          ListTile(
            leading: const Icon(Icons.photo_library_rounded, color: Color(0xFFFF6A00)),
            title: Text('Partager le produit', style: TextStyle(color: AppColors.label, fontWeight: FontWeight.w700)),
            subtitle: Text(video != null ? 'Les photos, la vidéo, le prix, les tailles et le lien' : 'Toutes les photos, le prix, les tailles et le lien',
                style: TextStyle(color: AppColors.sublabel)),
            onTap: () => Navigator.pop(ctx, 'all'),
          ),
          if (video != null && !kIsWeb)
            ListTile(
              leading: const Icon(Icons.play_circle_fill_rounded, color: Color(0xFFFF6A00)),
              title: Text('Partager la vidéo', style: TextStyle(color: AppColors.label, fontWeight: FontWeight.w700)),
              subtitle: Text('La vidéo du produit, le prix et le lien', style: TextStyle(color: AppColors.sublabel)),
              onTap: () => Navigator.pop(ctx, 'video'),
            ),
          ListTile(
            leading: const Icon(Icons.link_rounded, color: Color(0xFFFF6A00)),
            title: Text('Partager le lien seulement', style: TextStyle(color: AppColors.label, fontWeight: FontWeight.w700)),
            onTap: () => Navigator.pop(ctx, 'text'),
          ),
          ListTile(
            leading: const Icon(Icons.copy_rounded, color: Color(0xFFFF6A00)),
            title: Text('Copier le lien', style: TextStyle(color: AppColors.label, fontWeight: FontWeight.w700)),
            onTap: () => Navigator.pop(ctx, 'copy'),
          ),
        ]),
      ),
    );
    if (choice == null || !mounted) return;
    final text = _shareText(p);
    if (choice == 'copy') {
      await Clipboard.setData(ClipboardData(text: _shareLink));
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Lien copié'), behavior: SnackBarBehavior.floating));
      }
      return;
    }
    setState(() => _sharing = true);
    try {
      // 1688 video: cloud.video.taobao.com redirects to an alicdn mp4 (http follows it).
      Future<XFile?> videoFile(String dir) async {
        try {
          final r = await http.get(Uri.parse(video!)).timeout(const Duration(seconds: 60));
          final type = r.headers['content-type'] ?? '';
          if (r.statusCode != 200 || r.bodyBytes.isEmpty || !type.startsWith('video')) return null;
          final f = File('$dir/tchipa_${widget.productId}_video.mp4');
          await f.writeAsBytes(r.bodyBytes);
          return XFile(f.path, mimeType: 'video/mp4');
        } catch (_) {
          return null;
        }
      }
      if (choice == 'video' && video != null) {
        final f = await videoFile((await getTemporaryDirectory()).path);
        if (f != null) {
          await Share.shareXFiles([f], text: text, subject: '${p['title']}');
        } else {
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
                content: Text('Vidéo indisponible, seul le lien est partagé'), behavior: SnackBarBehavior.floating));
          }
          await Share.share(text, subject: '${p['title']}');
        }
        return;
      }
      final imgs = ((p['images'] as List?) ?? [p['image']]).whereType<String>().take(10).toList();
      if (choice == 'all' && !kIsWeb && (imgs.isNotEmpty || video != null)) {
        final dir = (await getTemporaryDirectory()).path;
        final files = <XFile>[];
        final vid = video != null ? videoFile(dir) : Future<XFile?>.value(null);
        await Future.wait(imgs.asMap().entries.map((e) async {
          try {
            final r = await http.get(Uri.parse(e.value)).timeout(const Duration(seconds: 10));
            if (r.statusCode == 200 && r.bodyBytes.isNotEmpty) {
              final f = File('$dir/tchipa_${widget.productId}_${e.key}.jpg');
              await f.writeAsBytes(r.bodyBytes);
              files.add(XFile(f.path, mimeType: 'image/jpeg'));
            }
          } catch (_) {/* skip this photo */}
        }));
        files.sort((a, b) => a.path.compareTo(b.path));
        final v = await vid;
        if (v != null) files.add(v);
        if (files.isNotEmpty) {
          await Share.shareXFiles(files, text: text, subject: '${p['title']}');
          return;
        }
      }
      await Share.share(text, subject: '${p['title']}');
    } finally {
      if (mounted) setState(() => _sharing = false);
    }
  }

  void _add() {
    final v = _current;
    if (v == null) return;
    Cart.add(CartLine(
      productId: widget.productId,
      title: '${_p!['title']}',
      image: _p!['image'] as String?,
      variant: '${v['name']}',
      props: Map<String, dynamic>.from(v['props'] as Map),
      unitUsd: (v['priceUsd'] as num).toDouble(),
      qty: _qty,
    ));
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: const Text('Ajouté au panier'),
      behavior: SnackBarBehavior.floating,
      action: SnackBarAction(
          label: 'Voir le panier',
          onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const CartScreen()))),
    ));
  }

  @override
  Widget build(BuildContext context) {
    final p = _p;
    return Scaffold(
      backgroundColor: AppColors.bg,
      appBar: AppBar(
        backgroundColor: AppColors.bg,
        foregroundColor: AppColors.label,
        elevation: 0,
        scrolledUnderElevation: 0,
        title: Text(p == null ? '' : '${p['sub'] ?? p['category'] ?? ''}',
            style: TextStyle(color: AppColors.label, fontSize: 16, fontWeight: FontWeight.w700)),
        actions: [
          if (p != null)
            IconButton(
              tooltip: 'Partager',
              icon: _sharing
                  ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.share_rounded),
              onPressed: _sharing ? null : _share,
            ),
          const Padding(padding: EdgeInsets.only(right: 12), child: _CartButton()),
        ],
      ),
      body: p == null
          ? Center(
              child: _err != null
                  ? Text(_err!, style: TextStyle(color: AppColors.sublabel))
                  : const CircularProgressIndicator())
          : _body(p),
    );
  }

  Widget _body(Map<String, dynamic> p) {
    final images = ((p['images'] as List?) ?? []).cast<String>();
    // 1688 video (when the product has one) = last page of the gallery, as on the site.
    final video = (p['video'] is String && (p['video'] as String).startsWith('http')) ? p['video'] as String : null;
    final pageCount = images.length + (video != null ? 1 : 0);
    void openVideo() => Navigator.push(context, MaterialPageRoute(builder: (_) => VideoViewerScreen(url: video!)));
    final v = _current;
    final opts = _options;
    final hasSize = opts.keys.any((k) => k.toLowerCase().contains('size') || k.toLowerCase().contains('height'));
    final sold = (p['sold'] as num?) ?? 0;
    return Column(children: [
      Expanded(
        child: ListView(padding: EdgeInsets.zero, children: [
          AspectRatio(
            aspectRatio: 0.9,
            child: Stack(children: [
              PageView.builder(
                controller: _pages,
                itemCount: max(1, pageCount),
                onPageChanged: (i) => setState(() => _img = i),
                itemBuilder: (_, i) => i >= images.length && video != null
                    ? _VideoPoster(image: images.isEmpty ? null : images.first, onTap: openVideo)
                    : GestureDetector(
                  onTap: images.isEmpty
                      ? null
                      : () => Navigator.push(context, MaterialPageRoute(
                          builder: (_) => PhotoViewerScreen(images: images, initial: i))),
                  child: _netImage(images.isEmpty ? null : images[i], thumb: false),
                ),
              ),
              if (images.isNotEmpty && _img < images.length)
                Positioned(
                  left: 14, bottom: 14,
                  child: IgnorePointer(
                    child: Container(
                      padding: const EdgeInsets.all(6),
                      decoration: BoxDecoration(
                          color: Colors.black.withValues(alpha: 0.5), borderRadius: BorderRadius.circular(12)),
                      child: const Icon(Icons.zoom_in_rounded, color: Colors.white, size: 18),
                    ),
                  ),
                ),
              if (pageCount > 1)
                Positioned(
                  right: 14, bottom: 14,
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                    decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: 0.5), borderRadius: BorderRadius.circular(12)),
                    child: Text(_img >= images.length ? 'Vidéo' : '${_img + 1}/${images.length}',
                        style: const TextStyle(color: Colors.white, fontSize: 12, fontWeight: FontWeight.w700)),
                  ),
                ),
            ]),
          ),
          if (pageCount > 1)
            SizedBox(
              height: 64,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
                itemCount: pageCount,
                separatorBuilder: (_, __) => const SizedBox(width: 8),
                itemBuilder: (_, i) => GestureDetector(
                 onTap: () => _pages.animateToPage(i,
                     duration: const Duration(milliseconds: 250), curve: Curves.easeOut),
                 child: Container(
                  width: 54,
                  clipBehavior: Clip.antiAlias,
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(
                        color: i == _img ? const Color(0xFFFF3D1F) : Colors.transparent, width: 2),
                  ),
                  child: i >= images.length
                      ? Container(color: Colors.black,
                          child: const Icon(Icons.play_arrow_rounded, color: Colors.white, size: 30))
                      : _netImage(images[i]),
                 ),
                ),
              ),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 16, 20, 0),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
                ShaderMask(
                  shaderCallback: (r) => _kShopGrad.createShader(r),
                  child: Text(v == null ? '—' : _usd(v['priceUsd'] as num),
                      style: const TextStyle(color: Colors.white, fontSize: 30, fontWeight: FontWeight.w900)),
                ),
                const Spacer(),
                if (sold > 0)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 6),
                    child: Row(children: [
                      const Icon(Icons.local_fire_department_rounded, size: 16, color: Color(0xFFFFB020)),
                      const SizedBox(width: 3),
                      Text(_soldLabel(sold),
                          style: TextStyle(color: AppColors.sublabel, fontSize: 12.5, fontWeight: FontWeight.w600)),
                    ]),
                  ),
              ]),
              if (v == null)
                Text('Cette combinaison n\'est pas disponible',
                    style: TextStyle(color: AppColors.sublabel, fontSize: 12.5)),
              // The list showed an estimate (≈): say why the price changed instead of letting it look like a bug.
              if (widget.listPrice != null && p['priceFrom'] != null &&
                  ((p['priceFrom'] as num) - widget.listPrice!).abs() >= 0.5)
                Padding(
                  padding: const EdgeInsets.only(top: 2),
                  child: Text(
                      'Prix exact calculé pour ce modèle (poids réel). '
                      'La liste affichait une estimation ≈ ${_usd(widget.listPrice!)}.',
                      style: TextStyle(color: AppColors.sublabel, fontSize: 12.5)),
                ),
              const SizedBox(height: 8),
              Text('${p['title']}',
                  style: TextStyle(color: AppColors.label, fontSize: 18, fontWeight: FontWeight.w700, height: 1.3)),
              const SizedBox(height: 4),
              // Product reference = catalogue id (same number as in the share link and the
              // purchases page) so clients/agents can quote it on WhatsApp.
              SelectableText('Réf. ${widget.productId}',
                  style: TextStyle(color: AppColors.sublabel, fontSize: 13, fontWeight: FontWeight.w600)),
              const SizedBox(height: 14),
              Container(
                padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 6),
                decoration: BoxDecoration(
                  color: AppColors.surface,
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(color: AppColors.border),
                ),
                child: const Row(children: [
                  _Perk(icon: Icons.local_shipping_rounded, text: 'Livré en\nAlgérie'),
                  _Perk(icon: Icons.verified_user_rounded, text: 'Douane\ncomprise'),
                  _Perk(icon: Icons.account_balance_wallet_rounded, text: 'Payé avec\nton solde'),
                ]),
              ),
              for (final e in opts.entries) ...[
                const SizedBox(height: 20),
                Row(children: [
                  Text(_optLabel(e.key),
                      style: TextStyle(color: AppColors.label, fontWeight: FontWeight.w800, fontSize: 15)),
                  if (_sel[e.key] != null) ...[
                    Text('  ·  ', style: TextStyle(color: AppColors.hint)),
                    Expanded(
                      child: Text(_sel[e.key]!,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(color: AppColors.sublabel, fontSize: 13.5)),
                    ),
                  ],
                ]),
                const SizedBox(height: 10),
                Wrap(spacing: 8, runSpacing: 8, children: [
                  for (final val in e.value)
                    GestureDetector(
                      onTap: () => _pick(e.key, val),
                      child: AnimatedContainer(
                        duration: const Duration(milliseconds: 160),
                        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
                        decoration: BoxDecoration(
                          color: _sel[e.key] == val
                              ? const Color(0xFFFF3D1F).withValues(alpha: 0.12)
                              : AppColors.surface,
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(
                            width: _sel[e.key] == val ? 1.6 : 1,
                            color: _sel[e.key] == val ? const Color(0xFFFF3D1F) : AppColors.border,
                          ),
                        ),
                        child: Text(val,
                            style: TextStyle(
                                color: _available(e.key, val) ? AppColors.label : AppColors.hint,
                                decoration: _available(e.key, val) ? null : TextDecoration.lineThrough,
                                fontWeight: _sel[e.key] == val ? FontWeight.w800 : FontWeight.w600)),
                      ),
                    ),
                ]),
              ],
              if (hasSize)
                Container(
                  margin: const EdgeInsets.only(top: 16),
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                      color: const Color(0xFFF79009).withValues(alpha: 0.10),
                      borderRadius: BorderRadius.circular(12)),
                  child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    const Icon(Icons.straighten_rounded, size: 18, color: Color(0xFFF79009)),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                          'Tailles chinoises : elles taillent petit. Prends 1 à 2 tailles au-dessus de ta taille habituelle.',
                          style: TextStyle(color: AppColors.label, fontSize: 13, height: 1.35)),
                    ),
                  ]),
                ),
              const SizedBox(height: 18),
              Row(children: [
                Text('Quantité', style: TextStyle(color: AppColors.label, fontWeight: FontWeight.w800, fontSize: 15)),
                const Spacer(),
                Container(
                  decoration: BoxDecoration(
                      color: AppColors.surface,
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(color: AppColors.border)),
                  child: Row(children: [
                    IconButton(
                        visualDensity: VisualDensity.compact,
                        onPressed: _qty > 1 ? () => setState(() => _qty--) : null,
                        icon: Icon(Icons.remove_rounded, color: AppColors.label)),
                    Text('$_qty',
                        style: TextStyle(color: AppColors.label, fontSize: 16, fontWeight: FontWeight.w800)),
                    IconButton(
                        visualDensity: VisualDensity.compact,
                        onPressed: _qty < 10 ? () => setState(() => _qty++) : null,
                        icon: Icon(Icons.add_rounded, color: AppColors.label)),
                  ]),
                ),
              ]),
              const SizedBox(height: 28),
            ]),
          ),
        ]),
      ),
      Container(
        decoration: BoxDecoration(
          color: AppColors.surface,
          border: Border(top: BorderSide(color: AppColors.border)),
        ),
        child: SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
            child: Row(children: [
              Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text('Total', style: TextStyle(color: AppColors.hint, fontSize: 11.5)),
                Text(v == null ? '—' : _usd((v['priceUsd'] as num) * _qty),
                    style: TextStyle(color: AppColors.label, fontSize: 19, fontWeight: FontWeight.w900)),
              ]),
              const SizedBox(width: 16),
              Expanded(
                child: _GradButton(
                    label: v == null ? 'Indisponible' : 'Ajouter au panier', onTap: v == null ? null : _add),
              ),
            ]),
          ),
        ),
      ),
    ]);
  }
}

class _Perk extends StatelessWidget {
  final IconData icon;
  final String text;
  const _Perk({required this.icon, required this.text});
  @override
  Widget build(BuildContext context) => Expanded(
        child: Column(children: [
          Icon(icon, size: 22, color: const Color(0xFFFF3D1F)),
          const SizedBox(height: 6),
          Text(text,
              textAlign: TextAlign.center,
              style: TextStyle(color: AppColors.sublabel, fontSize: 11.5, height: 1.25, fontWeight: FontWeight.w600)),
        ]),
      );
}

// ── Panier + paiement avec le solde ──────────────────────────────────────
const List<String> kWilayas = [
  'Adrar', 'Chlef', 'Laghouat', 'Oum El Bouaghi', 'Batna', 'Béjaïa', 'Biskra', 'Béchar', 'Blida', 'Bouira',
  'Tamanrasset', 'Tébessa', 'Tlemcen', 'Tiaret', 'Tizi Ouzou', 'Alger', 'Djelfa', 'Jijel', 'Sétif', 'Saïda',
  'Skikda', 'Sidi Bel Abbès', 'Annaba', 'Guelma', 'Constantine', 'Médéa', 'Mostaganem', "M'Sila", 'Mascara',
  'Ouargla', 'Oran', 'El Bayadh', 'Illizi', 'Bordj Bou Arréridj', 'Boumerdès', 'El Tarf', 'Tindouf',
  'Tissemsilt', 'El Oued', 'Khenchela', 'Souk Ahras', 'Tipaza', 'Mila', 'Aïn Defla', 'Naâma',
  'Aïn Témouchent', 'Ghardaïa', 'Relizane', 'Timimoun', 'Bordj Badji Mokhtar', 'Ouled Djellal', 'Béni Abbès',
  'In Salah', 'In Guezzam', 'Touggourt', 'Djanet', "El M'Ghair", 'El Meniaa',
];

class CartScreen extends StatefulWidget {
  const CartScreen({super.key});
  @override
  State<CartScreen> createState() => _CartScreenState();
}

class _CartScreenState extends State<CartScreen> {
  final _name = TextEditingController(text: UserProfile.name);
  final _phone = TextEditingController(text: UserProfile.phone);
  final _commune = TextEditingController();
  final _address = TextEditingController();
  String? _wilaya;
  double? _balance;
  bool _busy = false;
  String _idem = _idemKey(); // one key per checkout attempt: a double tap pays once

  @override
  void initState() {
    super.initState();
    _refreshBalance();
  }

  Future<void> _refreshBalance() async {
    if (!ShopApi.loggedIn) return;
    try {
      final d = await ShopApi.me();
      if (mounted) setState(() => _balance = (d['balanceUsd'] as num).toDouble());
    } catch (_) {}
  }

  bool get _formOk =>
      _name.text.trim().isNotEmpty && _phone.text.trim().length >= 9 && _wilaya != null;

  Future<void> _pay() async {
    if (!ShopApi.loggedIn) {
      if (!await showWalletLogin(context)) return;
      await _refreshBalance();
    }
    setState(() => _busy = true);
    try {
      final d = await ShopApi.placeOrder(Cart.lines.value, {
        'fullName': _name.text.trim(),
        'phone': _phone.text.trim(),
        'wilaya': _wilaya!,
        'commune': _commune.text.trim(),
        'address': _address.text.trim(),
      }, _idem);
      Cart.clear();
      _idem = _idemKey();
      if (!mounted) return;
      await showDialog(
        context: context,
        builder: (_) => AlertDialog(
          backgroundColor: AppColors.surface,
          title: Text('Commande #${d['orderId']} payée',
              style: TextStyle(color: AppColors.label, fontWeight: FontWeight.w800)),
          content: Text(
              'Nous achetons tes articles chez le fournisseur. Suis ta commande dans « Mon solde → Mes commandes ».\n\n'
              'Solde restant : ${_usd(d['balanceUsd'] as num)}',
              style: TextStyle(color: AppColors.sublabel)),
          actions: [TextButton(onPressed: () => Navigator.pop(context), child: const Text('OK'))],
        ),
      );
      if (mounted) {
        Navigator.pushReplacement(context, MaterialPageRoute(builder: (_) => const OrdersScreen()));
      }
    } on ApiError catch (e) {
      if (!mounted) return;
      if (e.status == 402) {
        final missing = (e.body['totalUsd'] as num) - (e.body['balanceUsd'] as num);
        _toast(context, 'Solde insuffisant : il te manque ${_usd(missing)}. Paie ton agent en dinars pour recharger.',
            error: true);
        _refreshBalance();
      } else if (e.status == 401) {
        _toast(context, 'Session expirée, reconnecte-toi.', error: true);
      } else {
        _toast(context, e.message, error: true);
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.bg,
      appBar: AppBar(
          backgroundColor: AppColors.bg, foregroundColor: AppColors.label, elevation: 0,
          title: const Text('Mon panier')),
      body: ValueListenableBuilder<List<CartLine>>(
        valueListenable: Cart.lines,
        builder: (_, lines, __) {
          if (lines.isEmpty) {
            return Center(
                child: Text('Ton panier est vide', style: TextStyle(color: AppColors.sublabel, fontSize: 16)));
          }
          return ListView(padding: const EdgeInsets.all(16), children: [
            for (final l in lines)
              Container(
                margin: const EdgeInsets.only(bottom: 10),
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(color: AppColors.surface, borderRadius: BorderRadius.circular(14)),
                child: Row(children: [
                  ClipRRect(borderRadius: BorderRadius.circular(10),
                      child: SizedBox(width: 70, height: 70, child: _netImage(l.image))),
                  const SizedBox(width: 12),
                  Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(l.title, maxLines: 2, overflow: TextOverflow.ellipsis,
                        style: TextStyle(color: AppColors.label, fontWeight: FontWeight.w600)),
                    Text(l.variantLabel, style: TextStyle(color: AppColors.sublabel, fontSize: 12)),
                    Text('Réf. ${l.productId}', style: TextStyle(color: AppColors.sublabel, fontSize: 12)),
                    Text(_usd(l.unitUsd * l.qty),
                        style: const TextStyle(color: Color(0xFFFF6A00), fontWeight: FontWeight.w800)),
                  ])),
                  Column(children: [
                    Row(mainAxisSize: MainAxisSize.min, children: [
                      IconButton(visualDensity: VisualDensity.compact,
                          onPressed: () => Cart.setQty(l, l.qty - 1),
                          icon: Icon(Icons.remove, color: AppColors.label, size: 18)),
                      Text('${l.qty}', style: TextStyle(color: AppColors.label, fontWeight: FontWeight.w700)),
                      IconButton(visualDensity: VisualDensity.compact,
                          onPressed: () => Cart.setQty(l, l.qty + 1),
                          icon: Icon(Icons.add, color: AppColors.label, size: 18)),
                    ]),
                  ]),
                ]),
              ),
            const SizedBox(height: 8),
            Text('Livraison', style: TextStyle(color: AppColors.label, fontSize: 17, fontWeight: FontWeight.w800)),
            const SizedBox(height: 10),
            TextField(controller: _name, onChanged: (_) => setState(() {}),
                style: TextStyle(color: AppColors.inputFg), decoration: _field('Nom et prénom')),
            const SizedBox(height: 10),
            TextField(controller: _phone, keyboardType: TextInputType.phone, onChanged: (_) => setState(() {}),
                style: TextStyle(color: AppColors.inputFg), decoration: _field('Téléphone pour le livreur')),
            const SizedBox(height: 10),
            DropdownButtonFormField<String>(
              // `value`, not `initialValue`: CI's Flutter predates initialValue.
              // ignore: deprecated_member_use
              value: _wilaya,
              isExpanded: true,
              dropdownColor: AppColors.surface,
              style: TextStyle(color: AppColors.inputFg),
              decoration: _field('Wilaya'),
              items: [
                for (var i = 0; i < kWilayas.length; i++)
                  DropdownMenuItem(value: kWilayas[i], child: Text('${i + 1} — ${kWilayas[i]}')),
              ],
              onChanged: (v) => setState(() => _wilaya = v),
            ),
            const SizedBox(height: 10),
            TextField(controller: _commune, style: TextStyle(color: AppColors.inputFg), decoration: _field('Commune')),
            const SizedBox(height: 10),
            TextField(controller: _address, style: TextStyle(color: AppColors.inputFg),
                decoration: _field('Adresse (rue, quartier, point de repère)')),
            const SizedBox(height: 18),
            Container(
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(color: AppColors.surface, borderRadius: BorderRadius.circular(14)),
              child: Column(children: [
                Row(children: [
                  Text('Total', style: TextStyle(color: AppColors.label, fontSize: 16, fontWeight: FontWeight.w700)),
                  const Spacer(),
                  Text(_usd(Cart.total),
                      style: TextStyle(color: AppColors.label, fontSize: 20, fontWeight: FontWeight.w900)),
                ]),
                const SizedBox(height: 4),
                Row(children: [
                  Text('Mon solde', style: TextStyle(color: AppColors.sublabel)),
                  const Spacer(),
                  Text(_balance == null ? (ShopApi.loggedIn ? '…' : 'non connecté') : _usd(_balance!),
                      style: TextStyle(
                          color: _balance != null && _balance! < Cart.total
                              ? const Color(0xFFF97066)
                              : AppColors.sublabel,
                          fontWeight: FontWeight.w600)),
                ]),
              ]),
            ),
            const SizedBox(height: 16),
            _GradButton(
                label: 'Payer ${_usd(Cart.total)} avec mon solde', busy: _busy, onTap: _formOk ? _pay : null),
            const SizedBox(height: 8),
            Text('Livraison en Algérie et douane comprises. Délai indicatif : 2 à 4 semaines.',
                textAlign: TextAlign.center, style: TextStyle(color: AppColors.hint, fontSize: 12)),
            const SizedBox(height: 30),
          ]);
        },
      ),
    );
  }
}

// ── Onglet Solde ─────────────────────────────────────────────────────────
class WalletScreen extends StatefulWidget {
  const WalletScreen({super.key});
  @override
  State<WalletScreen> createState() => _WalletScreenState();
}

class _WalletScreenState extends State<WalletScreen> {
  Map<String, dynamic>? _me;
  String? _err;
  bool _loading = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    if (!ShopApi.loggedIn) {
      setState(() => _me = null);
      return;
    }
    setState(() { _loading = true; _err = null; });
    try {
      final d = await ShopApi.me();
      if (mounted) setState(() => _me = d);
    } on ApiError catch (e) {
      if (mounted) setState(() => _err = e.message);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  static const _kinds = {
    'agent_credit': ('Recharge par ton agent', Icons.south_west_rounded, Color(0xFF12B76A)),
    'purchase': ('Achat boutique', Icons.shopping_bag_outlined, Color(0xFFF97066)),
    'refund': ('Remboursement', Icons.undo_rounded, Color(0xFF12B76A)),
    'adjust': ('Correction', Icons.tune_rounded, Color(0xFFFF3D1F)),
  };

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.bg,
      body: SafeArea(
        bottom: false,
        child: !ShopApi.loggedIn
            ? _loginPrompt()
            : RefreshIndicator(
                onRefresh: _load,
                child: ListView(padding: EdgeInsets.fromLTRB(20, 16, 20, 120 + MediaQuery.viewPaddingOf(context).bottom), children: [
                  Text('Mon solde',
                      style: TextStyle(color: AppColors.label, fontSize: 28, fontWeight: FontWeight.w800)),
                  const SizedBox(height: 14),
                  Container(
                    padding: const EdgeInsets.all(22),
                    decoration: BoxDecoration(gradient: _kShopGrad, borderRadius: BorderRadius.circular(22)),
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      const Text('SOLDE DISPONIBLE',
                          style: TextStyle(color: Colors.white70, fontSize: 12, letterSpacing: 1.2,
                              fontWeight: FontWeight.w700)),
                      const SizedBox(height: 6),
                      Text(_me == null ? (_loading ? '…' : '—') : _usd(_me!['balanceUsd'] as num),
                          style: const TextStyle(color: Colors.white, fontSize: 38, fontWeight: FontWeight.w900)),
                      const SizedBox(height: 6),
                      Text('${_me?['phone'] ?? ''}', style: const TextStyle(color: Colors.white70)),
                    ]),
                  ),
                  const SizedBox(height: 12),
                  Container(
                    padding: const EdgeInsets.all(14),
                    decoration: BoxDecoration(color: AppColors.surface, borderRadius: BorderRadius.circular(14)),
                    child: Text(
                        'Pour recharger : paie ton agent Tchipa en dinars (BaridiMob). Il crédite ton solde en dollars, '
                        'et tu achètes dans la boutique.',
                        style: TextStyle(color: AppColors.sublabel, fontSize: 13.5)),
                  ),
                  const SizedBox(height: 12),
                  Row(children: [
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: () =>
                            Navigator.push(context, MaterialPageRoute(builder: (_) => const OrdersScreen())),
                        icon: const Icon(Icons.local_shipping_outlined),
                        label: const Text('Mes commandes'),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: () => launchUrl(Uri.parse(kAgentTelegram), mode: LaunchMode.externalApplication),
                        icon: const Icon(Icons.support_agent_rounded),
                        label: const Text('Mon agent'),
                      ),
                    ),
                  ]),
                  if (_err != null)
                    Padding(padding: const EdgeInsets.only(top: 12),
                        child: Text(_err!, style: const TextStyle(color: Color(0xFFF97066)))),
                  const SizedBox(height: 20),
                  Text('Historique',
                      style: TextStyle(color: AppColors.label, fontSize: 17, fontWeight: FontWeight.w800)),
                  const SizedBox(height: 8),
                  if ((_me?['history'] as List? ?? []).isEmpty)
                    Text('Aucune opération pour le moment.', style: TextStyle(color: AppColors.sublabel)),
                  for (final h in (_me?['history'] as List? ?? [])) _historyRow(h as Map<String, dynamic>),
                  const SizedBox(height: 20),
                  TextButton(
                    onPressed: () async {
                      await ShopApi.logout();
                      if (mounted) setState(() => _me = null);
                    },
                    child: Text('Se déconnecter', style: TextStyle(color: AppColors.hint)),
                  ),
                  TextButton(
                    onPressed: _deleteAccount,
                    child: const Text('Supprimer mon compte', style: TextStyle(color: Color(0xFFF97066))),
                  ),
                ]),
              ),
      ),
    );
  }

  // Google Play exige la suppression du compte depuis l'app. Le serveur refuse
  // tant qu'il reste du solde ou une commande en cours.
  Future<void> _deleteAccount() async {
    final pin = TextEditingController();
    String? err;
    bool busy = false;
    final done = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setD) => AlertDialog(
          title: const Text('Supprimer mon compte'),
          content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Text('Ton PIN, ton email et tes sessions seront effacés, ainsi que tes adresses de livraison. '
                'L\'historique des commandes et du solde est gardé de façon anonyme pour la comptabilité. '
                'C\'est définitif.'),
            const SizedBox(height: 12),
            TextField(
              controller: pin,
              obscureText: true,
              keyboardType: TextInputType.number,
              maxLength: 8,
              decoration: const InputDecoration(labelText: 'Ton PIN pour confirmer', counterText: ''),
            ),
            if (err != null)
              Padding(padding: const EdgeInsets.only(top: 8),
                  child: Text(err!, style: const TextStyle(color: Color(0xFFF97066)))),
          ]),
          actions: [
            TextButton(onPressed: busy ? null : () => Navigator.pop(ctx, false), child: const Text('Annuler')),
            TextButton(
              onPressed: busy
                  ? null
                  : () async {
                      setD(() { busy = true; err = null; });
                      try {
                        await ShopApi.deleteAccount(pin.text.trim());
                        if (ctx.mounted) Navigator.pop(ctx, true);
                      } on ApiError catch (e) {
                        setD(() { busy = false; err = e.message; });
                      }
                    },
              child: const Text('Supprimer', style: TextStyle(color: Color(0xFFF97066))),
            ),
          ],
        ),
      ),
    );
    if (done == true && mounted) {
      setState(() => _me = null);
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Ton compte a été supprimé.')));
    }
  }

  Widget _historyRow(Map<String, dynamic> h) {
    final k = _kinds[h['kind']] ?? ('Opération', Icons.swap_horiz_rounded, const Color(0xFFFF3D1F));
    final amt = (h['amountUsd'] as num).toDouble();
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(color: AppColors.surface, borderRadius: BorderRadius.circular(12)),
      child: Row(children: [
        CircleAvatar(radius: 18, backgroundColor: k.$3.withValues(alpha: 0.15), child: Icon(k.$2, color: k.$3, size: 18)),
        const SizedBox(width: 12),
        Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(k.$1, style: TextStyle(color: AppColors.label, fontWeight: FontWeight.w600)),
          Text('${h['ref'] ?? ''} ${(h['at'] ?? '').toString().replaceFirst('T', ' ')}'.trim(),
              style: TextStyle(color: AppColors.hint, fontSize: 12)),
        ])),
        Text('${amt >= 0 ? '+' : ''}${_usd(amt)}',
            style: TextStyle(color: amt >= 0 ? const Color(0xFF12B76A) : AppColors.label,
                fontWeight: FontWeight.w800)),
      ]),
    );
  }

  Widget _loginPrompt() => Padding(
        padding: const EdgeInsets.all(24),
        child: Column(mainAxisAlignment: MainAxisAlignment.center, crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
          Icon(Icons.account_balance_wallet_rounded, size: 64, color: AppColors.hint),
          const SizedBox(height: 16),
          Text('Mon solde Tchipa', textAlign: TextAlign.center,
              style: TextStyle(color: AppColors.label, fontSize: 24, fontWeight: FontWeight.w800)),
          const SizedBox(height: 8),
          Text('Ton argent en dollars pour acheter dans la boutique. Ton agent le recharge quand tu le paies en dinars.',
              textAlign: TextAlign.center, style: TextStyle(color: AppColors.sublabel)),
          const SizedBox(height: 24),
          _GradButton(
              label: 'Me connecter avec mon PIN',
              onTap: () async {
                if (await showWalletLogin(context)) _load();
              }),
        ]),
      );
}

// ── Mes commandes ────────────────────────────────────────────────────────
const Map<String, (String, Color)> kOrderStatus = {
  'payee': ('Payée — en préparation', Color(0xFFFF6A00)),
  'achetee': ('Achetée chez le fournisseur', Color(0xFFFF3D1F)),
  'entrepot': ('À l\'entrepôt en Chine', Color(0xFFFF3D1F)),
  'expediee': ('Expédiée vers l\'Algérie', Color(0xFFF79009)),
  'livree': ('Livrée', Color(0xFF12B76A)),
  'annulee': ('Annulée — remboursée', Color(0xFFF97066)),
};

class OrdersScreen extends StatefulWidget {
  const OrdersScreen({super.key});
  @override
  State<OrdersScreen> createState() => _OrdersScreenState();
}

class _OrdersScreenState extends State<OrdersScreen> {
  List<dynamic>? _orders;
  String? _err;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final o = await ShopApi.myOrders();
      if (mounted) setState(() => _orders = o);
    } on ApiError catch (e) {
      if (mounted) setState(() => _err = e.message);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.bg,
      appBar: AppBar(
          backgroundColor: AppColors.bg, foregroundColor: AppColors.label, elevation: 0,
          title: const Text('Mes commandes')),
      body: _orders == null
          ? Center(child: _err != null
              ? Text(_err!, style: TextStyle(color: AppColors.sublabel))
              : const CircularProgressIndicator())
          : RefreshIndicator(
              onRefresh: _load,
              child: _orders!.isEmpty
                  ? ListView(children: [
                      SizedBox(height: 120 + MediaQuery.viewPaddingOf(context).bottom),
                      Center(child: Text('Pas encore de commande', style: TextStyle(color: AppColors.sublabel))),
                    ])
                  : ListView(padding: const EdgeInsets.all(16), children: [
                      for (final o in _orders!) _order(o as Map<String, dynamic>),
                    ]),
            ),
    );
  }

  Widget _order(Map<String, dynamic> o) {
    final st = kOrderStatus[o['status']] ?? ('${o['status']}', AppColors.hint);
    final items = (o['items'] as List?) ?? [];
    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(color: AppColors.surface, borderRadius: BorderRadius.circular(16)),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Text('Commande #${o['id']}', style: TextStyle(color: AppColors.label, fontWeight: FontWeight.w800)),
          const Spacer(),
          Text(_usd(o['totalUsd'] as num), style: TextStyle(color: AppColors.label, fontWeight: FontWeight.w800)),
        ]),
        const SizedBox(height: 6),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
          decoration: BoxDecoration(color: st.$2.withValues(alpha: 0.14), borderRadius: BorderRadius.circular(8)),
          child: Text(st.$1, style: TextStyle(color: st.$2, fontWeight: FontWeight.w700, fontSize: 12.5)),
        ),
        if (o['tracking'] != null)
          Padding(padding: const EdgeInsets.only(top: 6),
              child: Text('Suivi : ${o['tracking']}', style: TextStyle(color: AppColors.sublabel))),
        const SizedBox(height: 10),
        for (final it in items)
          Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: Row(children: [
              ClipRRect(borderRadius: BorderRadius.circular(8),
                  child: SizedBox(width: 44, height: 44, child: _netImage(it['image'] as String?))),
              const SizedBox(width: 10),
              Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text('${it['qty']} × ${it['title']}', maxLines: 2, overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: AppColors.sublabel, fontSize: 13)),
                if (it['productId'] != null)
                  Text('Réf. ${it['productId']}', style: TextStyle(color: AppColors.textDim, fontSize: 11.5)),
              ])),
            ]),
          ),
      ]),
    );
  }
}

// ── Espace agent : créditer le solde d'un client ─────────────────────────
// Replaces the shared PIN 1234 for money operations: each agent has a personal
// code (created by Tarik via POST /admin/agents). The agent never sees it: they
// type their phone + the one-time 4-digit PIN Tarik gave them, and the app
// receives the code from POST /agent/activate and keeps it. Agents are prepaid: they pay
// Tarik first, Tarik loads their provision, and each client credit is taken
// from it — the server refuses a credit larger than the remaining provision.
class AgentWalletScreen extends StatefulWidget {
  const AgentWalletScreen({super.key});
  @override
  State<AgentWalletScreen> createState() => _AgentWalletScreenState();
}

class _AgentWalletScreenState extends State<AgentWalletScreen> {
  // USDT addresses come from /agent/me; an older backend sends none and the block stays hidden.
  List<Widget> _rechargeSection() {
    final addresses = (_me?['paymentAddresses'] as List?) ?? const [];
    if (kPlayBuild || addresses.isEmpty) return const [];
    final selected = addresses[_payNetwork.clamp(0, addresses.length - 1)] as Map;
    final String network = selected['network'];
    final String address = selected['address'];
    return [
      const SizedBox(height: 14),
      Text('Recharger ma provision', style: TextStyle(color: AppColors.label, fontSize: 15, fontWeight: FontWeight.w800)),
      const SizedBox(height: 8),
      Wrap(spacing: 8, children: [
        for (var i = 0; i < addresses.length; i++)
          ChoiceChip(
              label: Text('USDT ${addresses[i]['network']}'),
              selected: identical(addresses[i], selected),
              onSelected: (_) => setState(() => _payNetwork = i)),
      ]),
      const SizedBox(height: 12),
      Center(
        child: Container(
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(12)),
          child: QrImageView(data: address, size: 180, backgroundColor: Colors.white),
        ),
      ),
      const SizedBox(height: 10),
      SelectableText(address, textAlign: TextAlign.center, style: TextStyle(color: AppColors.label, fontSize: 13)),
      const SizedBox(height: 6),
      Center(
        child: TextButton.icon(
          icon: const Icon(Icons.copy_rounded, size: 18),
          label: const Text('Copier l\'adresse'),
          onPressed: () async {
            final messenger = ScaffoldMessenger.of(context);
            await Clipboard.setData(ClipboardData(text: address));
            messenger.showSnackBar(SnackBar(content: Text('Adresse $network copiée')));
          },
        ),
      ),
      Text('Envoie uniquement de l\'USDT sur le réseau $network : un envoi sur un autre réseau peut être perdu. '
          'Ta provision est chargée après vérification du paiement par Tchipa.',
          style: const TextStyle(color: Color(0xFFF79009), fontSize: 12.5)),
    ];
  }

  final _actPhone = TextEditingController();
  final _pin = TextEditingController();
  final _phone = TextEditingController();
  final _amount = TextEditingController();
  final _dzd = TextEditingController();
  final _ref = TextEditingController();
  Map<String, dynamic>? _me;
  List<dynamic> _credits = [];
  int _payNetwork = 0;
  bool _busy = false;
  String? _err;
  String _idem = _idemKey();

  @override
  void initState() {
    super.initState();
    if (ShopApi.agentToken != null) _refresh();
  }

  Future<void> _refresh() async {
    try {
      final me = await ShopApi.agentMe();
      final c = await ShopApi.agentCredits();
      if (mounted) setState(() { _me = me; _credits = c; _err = null; });
    } on ApiError catch (e) {
      if (e.status == 401) {
        await ShopApi.setAgentToken(null);
        if (mounted) setState(() { _me = null; _err = 'Accès agent désactivé. Demande un nouveau PIN à Tchipa.'; });
      } else if (mounted) {
        setState(() => _err = e.message);
      }
    }
  }

  Future<void> _activate() async {
    setState(() { _busy = true; _err = null; });
    try {
      final t = await ShopApi.agentActivate(_actPhone.text.trim(), _pin.text.trim());
      await ShopApi.setAgentToken(t);
      _actPhone.clear(); _pin.clear();
      await _refresh();
    } on ApiError catch (e) {
      setState(() => _err = e.message);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _credit() async {
    final amount = _amount.text.trim().replaceAll(',', '.');
    final phone = _phone.text.trim();
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => AlertDialog(
        backgroundColor: AppColors.surface,
        title: Text('Confirmer le crédit', style: TextStyle(color: AppColors.label)),
        content: Text('Créditer $amount \$ sur le solde du $phone ?\n\nVérifie bien le numéro : '
            'l\'argent ira sur ce compte.', style: TextStyle(color: AppColors.sublabel)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Annuler')),
          TextButton(onPressed: () => Navigator.pop(context, true), child: const Text('Créditer')),
        ],
      ),
    );
    if (ok != true) return;
    setState(() { _busy = true; _err = null; });
    try {
      await ShopApi.agentCredit(
          phone: phone,
          amount: amount,
          dzd: int.tryParse(_dzd.text.replaceAll(RegExp(r'\s'), '')),
          ref: _ref.text.trim(),
          idem: _idem);
      _idem = _idemKey();
      _phone.clear(); _amount.clear(); _dzd.clear(); _ref.clear();
      if (mounted) _toast(context, 'Crédit de $amount \$ envoyé sur $phone');
      await _refresh();
    } on ApiError catch (e) {
      // Same key is kept: retrying after a network error credits once.
      if (mounted) setState(() => _err = e.message);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.bg,
      appBar: AppBar(
        backgroundColor: AppColors.bg, foregroundColor: AppColors.label, elevation: 0,
        title: const Text('Espace agent'),
        actions: [
          if (ShopApi.agentToken != null)
            IconButton(
              tooltip: 'Déconnecter ce téléphone',
              onPressed: () async {
                await ShopApi.setAgentToken(null);
                setState(() => _me = null);
              },
              icon: const Icon(Icons.logout_rounded),
            ),
        ],
      ),
      body: ListView(padding: const EdgeInsets.all(20), children: [
        if (ShopApi.agentToken == null) ...[
          Text('Entre ton numéro et le PIN à 4 chiffres donné par Tchipa. '
              'Le PIN ne sert qu\'une fois et expire au bout de 48 h.',
              style: TextStyle(color: AppColors.sublabel)),
          const SizedBox(height: 12),
          TextField(controller: _actPhone, keyboardType: TextInputType.phone, onChanged: (_) => setState(() {}),
              style: TextStyle(color: AppColors.inputFg), decoration: _field('Mon téléphone', icon: Icons.phone_rounded)),
          const SizedBox(height: 10),
          TextField(controller: _pin, keyboardType: TextInputType.number, maxLength: 4, obscureText: true,
              onChanged: (_) => setState(() {}),
              style: TextStyle(color: AppColors.inputFg), decoration: _field('PIN agent', hint: '••••', icon: Icons.key_rounded)),
          const SizedBox(height: 12),
          _GradButton(
              label: 'Activer',
              busy: _busy,
              onTap: _actPhone.text.trim().length >= 9 && _pin.text.trim().length == 4 ? _activate : null),
        ] else ...[
          if (_me != null)
            Container(
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(color: AppColors.surface, borderRadius: BorderRadius.circular(16)),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text('${_me!['name']}', style: TextStyle(color: AppColors.label, fontSize: 18, fontWeight: FontWeight.w800)),
                const SizedBox(height: 6),
                Text('Ma provision : ${_usd(_me!['availableUsd'] as num)}',
                    style: const TextStyle(color: Color(0xFF12B76A), fontSize: 16, fontWeight: FontWeight.w700)),
                Text('Chaque crédit client est pris sur ta provision. Pour la recharger, paie Tchipa.',
                    style: TextStyle(color: AppColors.sublabel, fontSize: 12.5)),
                ..._rechargeSection(),
              ]),
            ),
          const SizedBox(height: 18),
          Text('Créditer un client', style: TextStyle(color: AppColors.label, fontSize: 17, fontWeight: FontWeight.w800)),
          const SizedBox(height: 10),
          TextField(controller: _phone, keyboardType: TextInputType.phone, onChanged: (_) => setState(() {}),
              style: TextStyle(color: AppColors.inputFg), decoration: _field('Téléphone du client', icon: Icons.phone_rounded)),
          const SizedBox(height: 10),
          TextField(controller: _amount, keyboardType: const TextInputType.numberWithOptions(decimal: true),
              onChanged: (_) => setState(() {}),
              style: TextStyle(color: AppColors.inputFg), decoration: _field('Montant en dollars', hint: '25.00', icon: Icons.attach_money_rounded)),
          const SizedBox(height: 10),
          TextField(controller: _dzd, keyboardType: TextInputType.number,
              style: TextStyle(color: AppColors.inputFg), decoration: _field('Dinars reçus (facultatif)', icon: Icons.payments_outlined)),
          const SizedBox(height: 10),
          TextField(controller: _ref,
              style: TextStyle(color: AppColors.inputFg), decoration: _field('Référence BaridiMob (facultatif)', icon: Icons.receipt_outlined)),
          if (_err != null)
            Padding(padding: const EdgeInsets.only(top: 10),
                child: Text(_err!, style: const TextStyle(color: Color(0xFFF97066)))),
          const SizedBox(height: 14),
          _GradButton(
              label: 'Créditer',
              busy: _busy,
              onTap: _phone.text.trim().length >= 9 && _amount.text.trim().isNotEmpty ? _credit : null),
          const SizedBox(height: 22),
          Text('Mes derniers crédits', style: TextStyle(color: AppColors.label, fontSize: 17, fontWeight: FontWeight.w800)),
          const SizedBox(height: 8),
          if (_credits.isEmpty) Text('Aucun crédit pour le moment.', style: TextStyle(color: AppColors.sublabel)),
          for (final c in _credits)
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: Text('${c['phone']}', style: TextStyle(color: AppColors.label)),
              subtitle: Text('${c['at']}${c['ref'] != null ? ' · ${c['ref']}' : ''}',
                  style: TextStyle(color: AppColors.hint, fontSize: 12)),
              trailing: Text('+${_usd(c['amountUsd'] as num)}',
                  style: const TextStyle(color: Color(0xFF12B76A), fontWeight: FontWeight.w800)),
            ),
        ],
        if (ShopApi.agentToken == null && _err != null)
          Padding(padding: const EdgeInsets.only(top: 10),
              child: Text(_err!, style: const TextStyle(color: Color(0xFFF97066)))),
      ]),
    );
  }
}
