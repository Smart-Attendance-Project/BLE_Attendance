import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

// ---------------------------------------------------------------------------
// Visual Theme Tokens (Light & Dark Material 3 Palettes)
// ---------------------------------------------------------------------------

const Color kNavyPrimary = Color(0xFF0F294A);
const Color kCobaltAccent = Color(0xFF1565C0);
const Color kEmeraldSuccess = Color(0xFF15803D);
const Color kEmeraldSoft = Color(0xFFF0FDF4);
const Color kEmeraldBorder = Color(0xFFBBF7D0);
const Color kAmberWarning = Color(0xFFB45309);
const Color kAmberSoft = Color(0xFFFFFBEB);
const Color kAmberBorder = Color(0xFFFDE68A);
const Color kCrimsonDanger = Color(0xFFB91C1C);
const Color kCrimsonSoft = Color(0xFFFEF2F2);
const Color kCrimsonBorder = Color(0xFFFECACA);
const Color kCanvasBg = Color(0xFFF6F8FB);
const Color kBorderHairline = Color(0xFFE2E8F0);
const Color kMutedSlate = Color(0xFF64748B);

@immutable
class AppPalette extends ThemeExtension<AppPalette> {
  const AppPalette({
    required this.canvasBg,
    required this.surface,
    required this.surfaceSubtle,
    required this.border,
    required this.borderStrong,
    required this.heading,
    required this.accent,
    required this.primaryBtnBg,
    required this.primaryBtnFg,
    required this.muted,
    required this.body,
    required this.subtleText,
    required this.emeraldText,
    required this.emeraldSoft,
    required this.emeraldBorder,
    required this.amberText,
    required this.amberSoft,
    required this.amberBorder,
    required this.amberBannerText,
    required this.amberDivider,
    required this.crimsonText,
    required this.crimsonSoft,
    required this.crimsonBorder,
    required this.infoText,
    required this.infoSoft,
    required this.infoBorder,
    required this.ringMuted,
    required this.ringInfo,
    required this.disabledBg,
    required this.disabledFg,
    required this.shadow,
  });

  final Color canvasBg;
  final Color surface;
  final Color surfaceSubtle;
  final Color border;
  final Color borderStrong;
  final Color heading;
  final Color accent;
  final Color primaryBtnBg;
  final Color primaryBtnFg;
  final Color muted;
  final Color body;
  final Color subtleText;
  final Color emeraldText;
  final Color emeraldSoft;
  final Color emeraldBorder;
  final Color amberText;
  final Color amberSoft;
  final Color amberBorder;
  final Color amberBannerText;
  final Color amberDivider;
  final Color crimsonText;
  final Color crimsonSoft;
  final Color crimsonBorder;
  final Color infoText;
  final Color infoSoft;
  final Color infoBorder;
  final Color ringMuted;
  final Color ringInfo;
  final Color disabledBg;
  final Color disabledFg;
  final Color shadow;

  static const AppPalette light = AppPalette(
    canvasBg: kCanvasBg,
    surface: Colors.white,
    surfaceSubtle: Color(0xFFF1F5F9),
    border: kBorderHairline,
    borderStrong: Color(0xFFCBD5E1),
    heading: kNavyPrimary,
    accent: kCobaltAccent,
    primaryBtnBg: kNavyPrimary,
    primaryBtnFg: Colors.white,
    muted: kMutedSlate,
    body: Color(0xFF475569),
    subtleText: Color(0xFF94A3B8),
    emeraldText: kEmeraldSuccess,
    emeraldSoft: kEmeraldSoft,
    emeraldBorder: kEmeraldBorder,
    amberText: kAmberWarning,
    amberSoft: kAmberSoft,
    amberBorder: kAmberBorder,
    amberBannerText: Color(0xFF92400E),
    amberDivider: Color(0x66FDE68A),
    crimsonText: kCrimsonDanger,
    crimsonSoft: kCrimsonSoft,
    crimsonBorder: kCrimsonBorder,
    infoText: kCobaltAccent,
    infoSoft: Color(0xFFEFF4FF),
    infoBorder: Color(0xFFBFDBFE),
    ringMuted: Color(0xFFCBD5E1),
    ringInfo: Color(0xFFBFDBFE),
    disabledBg: Color(0xFFE2E8F0),
    disabledFg: Color(0xFF94A3B8),
    shadow: Color(0x220F294A),
  );

  static const AppPalette dark = AppPalette(
    canvasBg: Color(0xFF0B1120),
    surface: Color(0xFF131C2E),
    surfaceSubtle: Color(0xFF1C283D),
    border: Color(0xFF263449),
    borderStrong: Color(0xFF364863),
    heading: Color(0xFFF1F5F9),
    accent: Color(0xFF60A5FA),
    primaryBtnBg: Color(0xFF2563EB),
    primaryBtnFg: Colors.white,
    muted: Color(0xFF94A3B8),
    body: Color(0xFFCBD5E1),
    subtleText: Color(0xFF64748B),
    emeraldText: Color(0xFF4ADE80),
    emeraldSoft: Color(0xFF072816),
    emeraldBorder: Color(0xFF166534),
    amberText: Color(0xFFFBBF24),
    amberSoft: Color(0xFF271A06),
    amberBorder: Color(0xFF78350F),
    amberBannerText: Color(0xFFFDE68A),
    amberDivider: Color(0x4DFBBF24),
    crimsonText: Color(0xFFF87171),
    crimsonSoft: Color(0xFF2B0E12),
    crimsonBorder: Color(0xFF7F1D1D),
    infoText: Color(0xFF60A5FA),
    infoSoft: Color(0xFF0F223D),
    infoBorder: Color(0xFF1E3A5F),
    ringMuted: Color(0xFF334155),
    ringInfo: Color(0xFF1E3A5F),
    disabledBg: Color(0xFF1E293B),
    disabledFg: Color(0xFF64748B),
    shadow: Color(0x66000000),
  );

  @override
  AppPalette copyWith({
    Color? canvasBg,
    Color? surface,
    Color? surfaceSubtle,
    Color? border,
    Color? borderStrong,
    Color? heading,
    Color? accent,
    Color? primaryBtnBg,
    Color? primaryBtnFg,
    Color? muted,
    Color? body,
    Color? subtleText,
    Color? emeraldText,
    Color? emeraldSoft,
    Color? emeraldBorder,
    Color? amberText,
    Color? amberSoft,
    Color? amberBorder,
    Color? amberBannerText,
    Color? amberDivider,
    Color? crimsonText,
    Color? crimsonSoft,
    Color? crimsonBorder,
    Color? infoText,
    Color? infoSoft,
    Color? infoBorder,
    Color? ringMuted,
    Color? ringInfo,
    Color? disabledBg,
    Color? disabledFg,
    Color? shadow,
  }) {
    return AppPalette(
      canvasBg: canvasBg ?? this.canvasBg,
      surface: surface ?? this.surface,
      surfaceSubtle: surfaceSubtle ?? this.surfaceSubtle,
      border: border ?? this.border,
      borderStrong: borderStrong ?? this.borderStrong,
      heading: heading ?? this.heading,
      accent: accent ?? this.accent,
      primaryBtnBg: primaryBtnBg ?? this.primaryBtnBg,
      primaryBtnFg: primaryBtnFg ?? this.primaryBtnFg,
      muted: muted ?? this.muted,
      body: body ?? this.body,
      subtleText: subtleText ?? this.subtleText,
      emeraldText: emeraldText ?? this.emeraldText,
      emeraldSoft: emeraldSoft ?? this.emeraldSoft,
      emeraldBorder: emeraldBorder ?? this.emeraldBorder,
      amberText: amberText ?? this.amberText,
      amberSoft: amberSoft ?? this.amberSoft,
      amberBorder: amberBorder ?? this.amberBorder,
      amberBannerText: amberBannerText ?? this.amberBannerText,
      amberDivider: amberDivider ?? this.amberDivider,
      crimsonText: crimsonText ?? this.crimsonText,
      crimsonSoft: crimsonSoft ?? this.crimsonSoft,
      crimsonBorder: crimsonBorder ?? this.crimsonBorder,
      infoText: infoText ?? this.infoText,
      infoSoft: infoSoft ?? this.infoSoft,
      infoBorder: infoBorder ?? this.infoBorder,
      ringMuted: ringMuted ?? this.ringMuted,
      ringInfo: ringInfo ?? this.ringInfo,
      disabledBg: disabledBg ?? this.disabledBg,
      disabledFg: disabledFg ?? this.disabledFg,
      shadow: shadow ?? this.shadow,
    );
  }

  @override
  AppPalette lerp(ThemeExtension<AppPalette>? other, double t) {
    if (other is! AppPalette) return this;
    return AppPalette(
      canvasBg: Color.lerp(canvasBg, other.canvasBg, t)!,
      surface: Color.lerp(surface, other.surface, t)!,
      surfaceSubtle: Color.lerp(surfaceSubtle, other.surfaceSubtle, t)!,
      border: Color.lerp(border, other.border, t)!,
      borderStrong: Color.lerp(borderStrong, other.borderStrong, t)!,
      heading: Color.lerp(heading, other.heading, t)!,
      accent: Color.lerp(accent, other.accent, t)!,
      primaryBtnBg: Color.lerp(primaryBtnBg, other.primaryBtnBg, t)!,
      primaryBtnFg: Color.lerp(primaryBtnFg, other.primaryBtnFg, t)!,
      muted: Color.lerp(muted, other.muted, t)!,
      body: Color.lerp(body, other.body, t)!,
      subtleText: Color.lerp(subtleText, other.subtleText, t)!,
      emeraldText: Color.lerp(emeraldText, other.emeraldText, t)!,
      emeraldSoft: Color.lerp(emeraldSoft, other.emeraldSoft, t)!,
      emeraldBorder: Color.lerp(emeraldBorder, other.emeraldBorder, t)!,
      amberText: Color.lerp(amberText, other.amberText, t)!,
      amberSoft: Color.lerp(amberSoft, other.amberSoft, t)!,
      amberBorder: Color.lerp(amberBorder, other.amberBorder, t)!,
      amberBannerText: Color.lerp(amberBannerText, other.amberBannerText, t)!,
      amberDivider: Color.lerp(amberDivider, other.amberDivider, t)!,
      crimsonText: Color.lerp(crimsonText, other.crimsonText, t)!,
      crimsonSoft: Color.lerp(crimsonSoft, other.crimsonSoft, t)!,
      crimsonBorder: Color.lerp(crimsonBorder, other.crimsonBorder, t)!,
      infoText: Color.lerp(infoText, other.infoText, t)!,
      infoSoft: Color.lerp(infoSoft, other.infoSoft, t)!,
      infoBorder: Color.lerp(infoBorder, other.infoBorder, t)!,
      ringMuted: Color.lerp(ringMuted, other.ringMuted, t)!,
      ringInfo: Color.lerp(ringInfo, other.ringInfo, t)!,
      disabledBg: Color.lerp(disabledBg, other.disabledBg, t)!,
      disabledFg: Color.lerp(disabledFg, other.disabledFg, t)!,
      shadow: Color.lerp(shadow, other.shadow, t)!,
    );
  }
}

extension AppPaletteContext on BuildContext {
  AppPalette get palette =>
      Theme.of(this).extension<AppPalette>() ??
      (Theme.of(this).brightness == Brightness.dark
          ? AppPalette.dark
          : AppPalette.light);
}

class ThemeController extends ValueNotifier<ThemeMode> {
  ThemeController({FlutterSecureStorage? storage})
    : _storage = storage ?? const FlutterSecureStorage(),
      super(ThemeMode.system);

  static const String storageKey = 'theme_mode';
  final FlutterSecureStorage _storage;

  Future<void> load() async {
    try {
      final raw = await _storage.read(key: storageKey);
      switch (raw) {
        case 'light':
          value = ThemeMode.light;
        case 'dark':
          value = ThemeMode.dark;
        default:
          value = ThemeMode.system;
      }
    } catch (_) {}
  }

  Future<void> setMode(ThemeMode mode) async {
    value = mode;
    try {
      await _storage.write(key: storageKey, value: mode.name);
    } catch (_) {}
  }

  Future<void> toggleFromBrightness(Brightness currentBrightness) {
    return setMode(
      currentBrightness == Brightness.dark ? ThemeMode.light : ThemeMode.dark,
    );
  }
}

final ThemeController appThemeController = ThemeController();

class AppTheme {
  static ThemeData light() => _build(Brightness.light, AppPalette.light);
  static ThemeData dark() => _build(Brightness.dark, AppPalette.dark);

  static ThemeData _build(Brightness brightness, AppPalette palette) {
    final isDark = brightness == Brightness.dark;
    final colorScheme = ColorScheme.fromSeed(
      seedColor: kNavyPrimary,
      primary: palette.primaryBtnBg,
      onPrimary: palette.primaryBtnFg,
      secondary: palette.accent,
      surface: palette.surface,
      onSurface: palette.heading,
      brightness: brightness,
    );

    return ThemeData(
      colorScheme: colorScheme,
      scaffoldBackgroundColor: palette.canvasBg,
      useMaterial3: true,
      extensions: [palette],
      appBarTheme: AppBarTheme(
        backgroundColor: palette.surface,
        foregroundColor: palette.heading,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        scrolledUnderElevation: 0,
      ),
      dividerTheme: DividerThemeData(
        color: palette.border,
        thickness: 1,
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: palette.surface,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(20),
          side: BorderSide(color: palette.border),
        ),
      ),
      bottomSheetTheme: BottomSheetThemeData(
        backgroundColor: palette.surface,
        surfaceTintColor: Colors.transparent,
      ),
      popupMenuTheme: PopupMenuThemeData(
        color: palette.surface,
        surfaceTintColor: Colors.transparent,
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: isDark ? palette.surfaceSubtle : palette.surface,
        labelStyle: TextStyle(color: palette.muted),
        hintStyle: TextStyle(color: palette.muted),
        prefixIconColor: palette.muted,
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide(color: palette.border),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide(color: palette.border),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide(color: palette.accent, width: 2),
        ),
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 16,
          vertical: 14,
        ),
      ),
      cardTheme: CardThemeData(
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: BorderSide(color: palette.border),
        ),
        color: palette.surface,
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          backgroundColor: palette.primaryBtnBg,
          foregroundColor: palette.primaryBtnFg,
          disabledBackgroundColor: palette.disabledBg,
          disabledForegroundColor: palette.disabledFg,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
          ),
          padding: const EdgeInsets.symmetric(vertical: 14),
          textStyle: const TextStyle(
            fontSize: 15,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          foregroundColor: palette.heading,
          side: BorderSide(color: palette.borderStrong),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
          ),
        ),
      ),
      textButtonTheme: TextButtonThemeData(
        style: TextButton.styleFrom(foregroundColor: palette.accent),
      ),
      segmentedButtonTheme: SegmentedButtonThemeData(
        style: SegmentedButton.styleFrom(
          backgroundColor: palette.surfaceSubtle,
          foregroundColor: palette.heading,
          selectedBackgroundColor: palette.primaryBtnBg,
          selectedForegroundColor: palette.primaryBtnFg,
          side: BorderSide(color: palette.border),
        ),
      ),
    );
  }
}
