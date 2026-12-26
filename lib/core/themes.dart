import 'package:material_ui/material_ui.dart';

enum TurboThemeId {
  turboNeon,
  amoledBlack,
  arcticMinimal,
  emeraldRoyale,
  solarVelocity,
}

class TurboThemeSpec {
  const TurboThemeSpec({
    required this.id,
    required this.nameAr,
    required this.nameEn,
    required this.subtitleAr,
    required this.subtitleEn,
    required this.brightness,
    required this.background,
    required this.surface,
    required this.surfaceElevated,
    required this.primary,
    required this.secondary,
    required this.accent,
    required this.textPrimary,
    required this.textSecondary,
    required this.border,
    required this.danger,
    required this.success,
  });

  final TurboThemeId id;
  final String nameAr;
  final String nameEn;
  final String subtitleAr;
  final String subtitleEn;
  final Brightness brightness;
  final Color background;
  final Color surface;
  final Color surfaceElevated;
  final Color primary;
  final Color secondary;
  final Color accent;
  final Color textPrimary;
  final Color textSecondary;
  final Color border;
  final Color danger;
  final Color success;

  LinearGradient get heroGradient => LinearGradient(
    colors: [primary, secondary],
    begin: Alignment.topLeft,
    end: Alignment.bottomRight,
  );

  ThemeData toThemeData() {
    final isDark = brightness == Brightness.dark;
    final scheme = ColorScheme(
      brightness: brightness,
      primary: primary,
      onPrimary: isDark ? const Color(0xFF041016) : Colors.white,
      secondary: secondary,
      onSecondary: Colors.white,
      error: danger,
      onError: Colors.white,
      surface: surface,
      onSurface: textPrimary,
    );

    return ThemeData(
      useMaterial3: true,
      brightness: brightness,
      colorScheme: scheme,
      scaffoldBackgroundColor: background,
      cardColor: surface,
      dividerColor: border,
      appBarTheme: AppBarTheme(
        backgroundColor: background,
        foregroundColor: textPrimary,
        elevation: 0,
        scrolledUnderElevation: 0,
        centerTitle: false,
      ),
      navigationBarTheme: NavigationBarThemeData(
        backgroundColor: surface,
        indicatorColor: primary.withValues(alpha: 0.18),
        labelTextStyle: WidgetStateProperty.resolveWith((states) {
          final selected = states.contains(WidgetState.selected);
          return TextStyle(
            fontSize: 11,
            fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
            color: selected ? primary : textSecondary,
          );
        }),
        iconTheme: WidgetStateProperty.resolveWith((states) {
          final selected = states.contains(WidgetState.selected);
          return IconThemeData(
            color: selected ? primary : textSecondary,
            size: 22,
          );
        }),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: surfaceElevated,
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(14),
          borderSide: BorderSide(color: border),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(14),
          borderSide: BorderSide(color: border),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(14),
          borderSide: BorderSide(color: primary, width: 1.6),
        ),
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          backgroundColor: primary,
          foregroundColor: isDark ? const Color(0xFF041016) : Colors.white,
          padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
          ),
          textStyle: const TextStyle(fontWeight: FontWeight.w700),
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          foregroundColor: textPrimary,
          side: BorderSide(color: border),
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
          ),
        ),
      ),
      textTheme: TextTheme(
        headlineMedium: TextStyle(
          color: textPrimary,
          fontWeight: FontWeight.w800,
          letterSpacing: -0.4,
        ),
        titleLarge: TextStyle(color: textPrimary, fontWeight: FontWeight.w700),
        titleMedium: TextStyle(color: textPrimary, fontWeight: FontWeight.w700),
        bodyLarge: TextStyle(color: textPrimary),
        bodyMedium: TextStyle(color: textSecondary),
        labelSmall: TextStyle(color: textSecondary),
      ),
    );
  }
}

class TurboThemes {
  static const List<TurboThemeSpec> all = [
    TurboThemeSpec(
      id: TurboThemeId.turboNeon,
      nameAr: 'نيون التربو',
      nameEn: 'Turbo Neon',
      subtitleAr: 'أزرق كهربائي وسيان بطابع السرعة الفائقة',
      subtitleEn: 'Electric cyan & deep space speed aesthetic',
      brightness: Brightness.dark,
      background: Color(0xFF060B18),
      surface: Color(0xFF0E172C),
      surfaceElevated: Color(0xFF15223E),
      primary: Color(0xFF00F0FF),
      secondary: Color(0xFF3B82F6),
      accent: Color(0xFFA855F7),
      textPrimary: Color(0xFFF3F7FF),
      textSecondary: Color(0xFF94A3C8),
      border: Color(0xFF1E3258),
      danger: Color(0xFFFF4D6D),
      success: Color(0xFF10E89A),
    ),
    TurboThemeSpec(
      id: TurboThemeId.amoledBlack,
      nameAr: 'أسود AMOLED خالص',
      nameEn: 'AMOLED Pitch Black',
      subtitleAr: 'أسود نقي 100% لتوفير البطارية والأناقة',
      subtitleEn: 'Pure #000000 OLED black for battery efficiency',
      brightness: Brightness.dark,
      background: Color(0xFF000000),
      surface: Color(0xFF0B0D12),
      surfaceElevated: Color(0xFF141821),
      primary: Color(0xFF22D3EE),
      secondary: Color(0xFF0EA5E9),
      accent: Color(0xFF34D399),
      textPrimary: Color(0xFFFFFFFF),
      textSecondary: Color(0xFF8C96A8),
      border: Color(0xFF1F2633),
      danger: Color(0xFFF43F5E),
      success: Color(0xFF22C55E),
    ),
    TurboThemeSpec(
      id: TurboThemeId.arcticMinimal,
      nameAr: 'أبيض زجاجي فاخر',
      nameEn: 'Arctic Minimal',
      subtitleAr: 'تصميم فاتح نظيف وبسيط فائق الوضوح',
      subtitleEn: 'Ultra-clean porcelain & frosted glass precision',
      brightness: Brightness.light,
      background: Color(0xFFF2F6FC),
      surface: Color(0xFFFFFFFF),
      surfaceElevated: Color(0xFFE9F0FA),
      primary: Color(0xFF0066FF),
      secondary: Color(0xFF0EA5E9),
      accent: Color(0xFF6366F1),
      textPrimary: Color(0xFF0F172A),
      textSecondary: Color(0xFF52627A),
      border: Color(0xFFD5E0F0),
      danger: Color(0xFFDC2626),
      success: Color(0xFF059669),
    ),
    TurboThemeSpec(
      id: TurboThemeId.emeraldRoyale,
      nameAr: 'زمردي فخم',
      nameEn: 'Emerald Royale',
      subtitleAr: 'أخضر زمردي داكن مع لمسات ذهبية راقية',
      subtitleEn: 'Deep emerald velvet with champagne gold highlights',
      brightness: Brightness.dark,
      background: Color(0xFF05110D),
      surface: Color(0xFF0B1F18),
      surfaceElevated: Color(0xFF132E24),
      primary: Color(0xFF10B981),
      secondary: Color(0xFFF59E0B),
      accent: Color(0xFF34D399),
      textPrimary: Color(0xFFECFDF5),
      textSecondary: Color(0xFF8EB8A7),
      border: Color(0xFF1D4436),
      danger: Color(0xFFFB7185),
      success: Color(0xFF34D399),
    ),
    TurboThemeSpec(
      id: TurboThemeId.solarVelocity,
      nameAr: 'شفق السرعة',
      nameEn: 'Solar Velocity',
      subtitleAr: 'تدرجات برتقالي وأرجواني جريئة مليئة بالطاقة',
      subtitleEn: 'High-energy sunset orange & magenta gradients',
      brightness: Brightness.dark,
      background: Color(0xFF110814),
      surface: Color(0xFF1D0F24),
      surfaceElevated: Color(0xFF2B1736),
      primary: Color(0xFFFF6B2B),
      secondary: Color(0xFFD946EF),
      accent: Color(0xFFFACC15),
      textPrimary: Color(0xFFFFF7F0),
      textSecondary: Color(0xFFC4A2CE),
      border: Color(0xFF3F214F),
      danger: Color(0xFFFF3B5C),
      success: Color(0xFF2DD4BF),
    ),
  ];

  static TurboThemeSpec byId(TurboThemeId id) =>
      all.firstWhere((t) => t.id == id, orElse: () => all.first);
}
