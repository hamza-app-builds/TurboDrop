enum AppLang { ar, en }

class S {
  const S(this.lang);

  final AppLang lang;

  bool get isAr => lang == AppLang.ar;

  String t(String ar, String en) => isAr ? ar : en;

  String get appTitle => t('تربو دروب', 'TurboDrop');
  String get appTagline => t(
    'أسرع نقل ملفات واستنساخ بالذكاء الصناعي — صفر إعلانات',
    'Hyper-Turbo AI File Sharing & Phone Clone — Zero Ads',
  );

  // Bottom navigation
  String get navTransfer => t('النقل', 'Transfer');
  String get navClone => t('الاستنساخ', 'Clone');
  String get navAi => t('الذكاء AI', 'AI Brain');
  String get navVault => t('الخزنة وعن بُعد', 'Vault & Web');
  String get navSettings => t('الإعدادات', 'Settings');

  // Speed profiles
  String get speedHyperTitle => t('تربو التربو 🔥', 'Hyper-Turbo 🔥');
  String get speedHyperDesc => t(
    '16 قناة متوازية + 5GHz مباشر + تجميع لحظي للملفات الصغيرة',
    '16 parallel streams + 5GHz Direct + micro-file bundling',
  );
  String get speedTurboTitle => t('تربو قياسي ⚡', 'Turbo Standard ⚡');
  String get speedTurboDesc =>
      t('8 قنوات متوازية متوازنة للأداء والحرارة', '8 balanced parallel streams');
  String get speedEcoTitle => t('اقتصادي هادئ 🌿', 'Eco Background 🌿');
  String get speedEcoDesc =>
      t('نقل في الخلفية بأقل استهلاك للبطارية', 'Low-power background transfer');

  // Compatibility modes
  String get compatNative => t('تربو دروب الأصلي', 'TurboDrop Native');
  String get compatWeb => t('توافق شامل (QR ويب)', 'Universal Web QR');
  String get compatLocalSend => t('وضع LocalSend المفتوح', 'LocalSend Open');
  String get compatPcUsb => t('كمبيوتر / USB تربو', 'PC / USB Turbo');
}
