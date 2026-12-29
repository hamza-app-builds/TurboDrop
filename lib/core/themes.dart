import 'package:material_ui/material_ui.dart';

enum TurboThemeId { turboNight, nileSands, hamzaRocket, crystalGlass, focus }

class TurboThemeSpec {
  const TurboThemeSpec({
    required this.id, required this.nameAr, required this.nameEn,
    required this.subtitleAr, required this.subtitleEn,
    required this.brightness, required this.background, required this.surface,
    required this.surfaceElevated, required this.primary, required this.secondary,
    required this.accent, required this.textPrimary, required this.textSecondary,
    required this.border, required this.danger, required this.success,
    this.glass = false, this.focus = false, this.rocket = false,
  });

  final TurboThemeId id;
  final String nameAr, nameEn, subtitleAr, subtitleEn;
  final Brightness brightness;
  final Color background, surface, surfaceElevated, primary, secondary, accent;
  final Color textPrimary, textSecondary, border, danger, success;
  final bool glass, focus, rocket;

  LinearGradient get heroGradient => LinearGradient(
    colors: [primary, secondary],
    begin: Alignment.topLeft, end: Alignment.bottomRight,
  );

  ThemeData toThemeData() {
    final dark = brightness == Brightness.dark;
    final fg = dark ? const Color(0xFF071018) : Colors.white;
    final radius = focus ? 12.0 : 18.0;
    final base = focus ? 17.0 : 14.0;
    final scheme = ColorScheme(
      brightness: brightness,
      primary: primary, onPrimary: fg,
      secondary: secondary, onSecondary: dark ? const Color(0xFF071018) : Colors.white,
      error: danger, onError: dark ? const Color(0xFF071018) : Colors.white,
      surface: surface, onSurface: textPrimary,
    );
    return ThemeData(
      useMaterial3: true,
      brightness: brightness,
      colorScheme: scheme,
      scaffoldBackgroundColor: background,
      cardColor: surface,
      dividerColor: border,
      visualDensity: focus ? VisualDensity.standard : VisualDensity.compact,
      appBarTheme: AppBarTheme(
        backgroundColor: background, foregroundColor: textPrimary,
        elevation: 0, scrolledUnderElevation: 0, centerTitle: false,
      ),
      cardTheme: CardThemeData(
        color: glass ? surface.withValues(alpha: 0.88) : surface,
        elevation: glass ? 0 : 1,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(radius),
          side: BorderSide(color: border, width: glass ? 1.2 : 0.8),
        ),
      ),
      navigationBarTheme: NavigationBarThemeData(
        backgroundColor: surface,
        indicatorColor: primary.withValues(alpha: 0.18),
        labelTextStyle: WidgetStateProperty.resolveWith((states) {
          final selected = states.contains(WidgetState.selected);
          return TextStyle(fontSize: focus ? 13 : 11,
            fontWeight: selected ? FontWeight.w800 : FontWeight.w500,
            color: selected ? primary : textSecondary);
        }),
        iconTheme: WidgetStateProperty.resolveWith((states) {
          final selected = states.contains(WidgetState.selected);
          return IconThemeData(color: selected ? primary : textSecondary,
            size: focus ? 26 : 22);
        }),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true, fillColor: surfaceElevated,
        border: OutlineInputBorder(borderRadius: BorderRadius.circular(radius),
          borderSide: BorderSide(color: border)),
        enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(radius),
          borderSide: BorderSide(color: border)),
        focusedBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(radius),
          borderSide: BorderSide(color: primary, width: 1.8)),
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          minimumSize: Size(0, focus ? 54 : 44),
          backgroundColor: primary, foregroundColor: fg,
          padding: EdgeInsets.symmetric(horizontal: 20, vertical: focus ? 18 : 14),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(radius)),
          textStyle: TextStyle(fontWeight: FontWeight.w800, fontSize: base),
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          minimumSize: Size(0, focus ? 52 : 42),
          foregroundColor: textPrimary, side: BorderSide(color: border),
          padding: EdgeInsets.symmetric(horizontal: 18, vertical: focus ? 16 : 12),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(radius)),
        ),
      ),
      textTheme: TextTheme(
        headlineMedium: TextStyle(color: textPrimary, fontSize: focus ? 30 : 28,
          fontWeight: FontWeight.w900, letterSpacing: -0.4),
        titleLarge: TextStyle(color: textPrimary, fontSize: focus ? 23 : 20, fontWeight: FontWeight.w800),
        titleMedium: TextStyle(color: textPrimary, fontSize: focus ? 19 : 16, fontWeight: FontWeight.w700),
        bodyLarge: TextStyle(color: textPrimary, fontSize: base),
        bodyMedium: TextStyle(color: textSecondary, fontSize: focus ? 16 : 14),
        labelSmall: TextStyle(color: textSecondary, fontSize: focus ? 13 : 11),
      ),
    );
  }
}

class TurboThemes {
  static const List<TurboThemeId> ids = TurboThemeId.values;
  static List<TurboThemeSpec> get all => ids
      .map((id) => byId(id, brightness: Brightness.dark)).toList(growable: false);

  static TurboThemeSpec byId(TurboThemeId id, {Brightness brightness = Brightness.dark}) {
    final dark = brightness == Brightness.dark;
    switch (id) {
      case TurboThemeId.turboNight:
        return TurboThemeSpec(id:id, nameAr:'توربو ليلي', nameEn:'Turbo Night',
          subtitleAr:'أسود عميق ونيون سماوي ومسارات مضيئة', subtitleEn:'Deep black, cyan neon and glowing transfer lanes',
          brightness:brightness, background:dark?const Color(0xFF05090D):const Color(0xFFF2FAFC),
          surface:dark?const Color(0xFF0C151B):const Color(0xFFFFFFFF),
          surfaceElevated:dark?const Color(0xFF14242D):const Color(0xFFE3F4F8),
          primary:dark?const Color(0xFF00E5FF):const Color(0xFF007C8E),
          secondary:dark?const Color(0xFF00A8CC):const Color(0xFF00A0B8),
          accent:const Color(0xFF8BFAFF),
          textPrimary:dark?const Color(0xFFF1FCFF):const Color(0xFF102A32),
          textSecondary:dark?const Color(0xFF9AB8C0):const Color(0xFF526E76),
          border:dark?const Color(0xFF1D3B46):const Color(0xFFB9DDE4),
          danger:dark?const Color(0xFFFF526B):const Color(0xFFD14358),success:dark?const Color(0xFF18C995):const Color(0xFF108562));
      case TurboThemeId.nileSands:
        return TurboThemeSpec(id:id,nameAr:'رمال النيل',nameEn:'Nile Sands',
          subtitleAr:'ذهبي رملي وأخضر نيل هادئ وبطاقات دافئة',subtitleEn:'Warm sand gold and calm Nile green',
          brightness:brightness,background:dark?const Color(0xFF17160F):const Color(0xFFFAF5E9),
          surface:dark?const Color(0xFF242319):const Color(0xFFFFFCF4),
          surfaceElevated:dark?const Color(0xFF333021):const Color(0xFFF0E5CC),
          primary:dark?const Color(0xFFD9B45B):const Color(0xFF8F6927),
          secondary:dark?const Color(0xFF58A88C):const Color(0xFF287A60),
          accent:const Color(0xFFE7C77A),
          textPrimary:dark?const Color(0xFFF8F0D9):const Color(0xFF332D1F),
          textSecondary:dark?const Color(0xFFC0B48F):const Color(0xFF71664D),
          border:dark?const Color(0xFF51472D):const Color(0xFFE1D3B5),
          danger:dark?const Color(0xFFD36B65):const Color(0xFFC94A43),success:dark?const Color(0xFF50967D):const Color(0xFF348267));
      case TurboThemeId.hamzaRocket:
        return TurboThemeSpec(id:id,nameAr:'صاروخ حمزة',nameEn:'Hamza Rocket',
          subtitleAr:'كحلي وبرتقالي ناري ومراحل إقلاع',subtitleEn:'Navy, flame orange and launch-stage energy',
          brightness:brightness,background:dark?const Color(0xFF081326):const Color(0xFFF0F5FC),
          surface:dark?const Color(0xFF10213A):const Color(0xFFFFFFFF),
          surfaceElevated:dark?const Color(0xFF193252):const Color(0xFFE4ECF8),
          primary:dark?const Color(0xFFFF762E):const Color(0xFFC3440B),
          secondary:dark?const Color(0xFF3B82F6):const Color(0xFF245EB4),
          accent:const Color(0xFFFFB347),
          textPrimary:dark?const Color(0xFFF3F7FF):const Color(0xFF14233B),
          textSecondary:dark?const Color(0xFFA6B8D2):const Color(0xFF5A6B82),
          border:dark?const Color(0xFF294568):const Color(0xFFC8D5E8),
          danger:dark?const Color(0xFFFF4B4B):const Color(0xFFD63F3F),success:dark?const Color(0xFF24C78B):const Color(0xFF18855D),rocket:true);
      case TurboThemeId.crystalGlass:
        return TurboThemeSpec(id:id,nameAr:'زجاج كريستال',nameEn:'Crystal Glass',
          subtitleAr:'طبقات شفافة وحواف مضيئة وألوان حسب نوع الملف',subtitleEn:'Translucent glass surfaces and luminous edges',
          brightness:brightness,background:dark?const Color(0xFF101725):const Color(0xFFEAF2FA),
          surface:dark?const Color(0xCC25364A):const Color(0xDDFEFFFF),
          surfaceElevated:dark?const Color(0xDD30465C):const Color(0xCCFFFFFF),
          primary:dark?const Color(0xFF77D7FF):const Color(0xFF1772AE),
          secondary:dark?const Color(0xFFB69CFF):const Color(0xFF7654BD),
          accent:const Color(0xFF65E7D2),
          textPrimary:dark?const Color(0xFFF5FAFF):const Color(0xFF172B40),
          textSecondary:dark?const Color(0xFFB8C9DA):const Color(0xFF5A7087),
          border:dark?const Color(0x668EDBFF):const Color(0x887AAFD2),
          danger:dark?const Color(0xFFFF6685):const Color(0xFFBE4C63),success:dark?const Color(0xFF35CDA8):const Color(0xFF22836C),glass:true);
      case TurboThemeId.focus:
        return TurboThemeSpec(id:id,nameAr:'وضع التركيز',nameEn:'Focus',
          subtitleAr:'أبيض وأسود بسيط وأزرار كبيرة وتباين عالٍ',subtitleEn:'Minimal monochrome, large controls and high contrast',
          brightness:brightness,background:dark?const Color(0xFF000000):const Color(0xFFFFFFFF),
          surface:dark?const Color(0xFF111111):const Color(0xFFF5F5F5),
          surfaceElevated:dark?const Color(0xFF202020):const Color(0xFFEAEAEA),
          primary:dark?const Color(0xFFFFFFFF):const Color(0xFF000000),
          secondary:dark?const Color(0xFFBDBDBD):const Color(0xFF333333),
          accent:dark?const Color(0xFFFFFFFF):const Color(0xFF000000),
          textPrimary:dark?const Color(0xFFFFFFFF):const Color(0xFF000000),
          textSecondary:dark?const Color(0xFFE0E0E0):const Color(0xFF333333),
          border:dark?const Color(0xFF777777):const Color(0xFF777777),
          danger:dark?const Color(0xFFCB576C):const Color(0xFFB00020),success:dark?const Color(0xFFB7F7C8):const Color(0xFF176B32),focus:true);
    }
  }
}
