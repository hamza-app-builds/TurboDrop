# ⚡ TurboDrop (تربو دروب)

**أسرع تطبيق نقل ملفات واستنساخ هواتف بالذكاء الصناعي المحلي — صفر إعلانات — لجميع الأجهزة (Android • iPhone iOS • Windows • macOS • Linux • Web Drop).**

**Ad-free cross-platform Hyper-Turbo file sharing & full Phone Clone app with 100% offline On-Device AI.**

---

## 📦 نسختان جاهزتان (Lite & Ultra All-in-One)

| Edition | Description | Android Build Command |
|---|---|---|
| **⚡ TurboDrop Lite** | خفيفة وسريعة مع الذكاء الأساسي المدمج (<2MB) + تحميل حزم الذكاء المتقدمة عند الطلب | `flutter build apk --release --flavor lite --dart-define=TURBODROP_EDITION=lite` |
| **🚀 TurboDrop Ultra (All-in-One)** | **كل المميزات وحزم الذكاء الصناعي مدمجة في ملف APK واحد جاهز 100% بدون نت** | `flutter build apk --release --flavor ultra --dart-define=TURBODROP_EDITION=ultra` |

---

## 🔥 أبرز المميزات (Highlights)

- **🔥 وضع «تربو التربو» (Hyper-Turbo Engine):** حتى 24 مسار نقل متوازي فعلي (و16 في الوضع القياسي) وفق قدرة الجهاز والطرف الآخر + تقسيم الملفات إلى شرائح مستقلة + استكمال من آخر شريحة سليمة + CRC32 لكل شريحة وبصمة كاملة قبل اعتماد الملف.
- **📲 إرسال التطبيق بالبلوتوث + QR Web Drop:** إرسال `TurboDrop.apk` بالبلوتوث لمن لا يملك التطبيق، أو فتح خادم Web Drop المدمج (QR Code) للنقل عبر المتصفح في ثانيتين.
- **🔄 أوضاع التوافق المتعددة:** TurboDrop Native • Universal Web QR Bridge • LocalSend v2 Open Protocol • PC / USB Turbo Bridge.
- **📁 اختيار مجلد الحفظ المباشر:** حفظ مباشر على الذاكرة الداخلية أو كارت الميموري (SD Card).
- **📱 استنساخ الهاتف الكامل (Phone Clone):** الاستوديو كامل بحفظ تواريخ EXIF الأصلية + جهات الاتصال + التطبيقات وملفات Split APKs/OBB + مجلد النسخ الاحتياطي المحلي لواتساب (`Databases` + `Media`).
- **🧠 منظومة الذكاء الصناعي المحلي (On-Device AI — أوفلاين 100%):**
  - AI Turbo Auto-Tuner & Link Medic
  - AI Face-Pick Share & AI Smart Redact (طمس البيانات السرية قبل الإرسال)
  - AI Phone Clone Doctor (تنظيف المكرر والصور المهزوزة ودمج جهات الاتصال)
  - AI APK & Threat Shield (فحص صلاحيات التطبيقات قبل التثبيت)
  - Predictive Zero-Tap Drop & Offline Smart Command Bar (عربي + إنجليزي)
- **🔒 الخزنة السرية (Stealth Vault) + التدمير الذاتي (Burn-After-Read).**
- **🌐 النقل عبر الإنترنت (Remote Drop) مغلق افتراضياً:** صفر ميجابايت استهلاك باقة في الوضع المحلي، ويُفعّل اختيارياً بكود 6 أرقام عند الحاجة.
- **🎨 5 ثيمات مدمجة + عربي (RTL) وإنجليزي (LTR):** Turbo Neon • AMOLED Pitch Black • Arctic Minimal • Emerald Royale • Solar Velocity.

---

## 📄 الوثيقة الشاملة للمشروع

اقرأ الوثيقة الكاملة للمعمارية والمواصفات في [`docs/TURBODROP_BLUEPRINT.md`](docs/TURBODROP_BLUEPRINT.md).

---

## 🛠️ التشغيل والبناء محلياً

```bash
# Run unit & widget tests
flutter test

# Build Android Lite APK
flutter build apk --release --flavor lite --dart-define=TURBODROP_EDITION=lite

# Build Android Ultra All-in-One APK
flutter build apk --release --flavor ultra --dart-define=TURBODROP_EDITION=ultra

# Build Desktop & Web
flutter build windows --release --dart-define=TURBODROP_EDITION=ultra
flutter build macos --release --dart-define=TURBODROP_EDITION=ultra
flutter build linux --release --dart-define=TURBODROP_EDITION=ultra
flutter build ios --release --no-codesign --dart-define=TURBODROP_EDITION=ultra
flutter build web --release --dart-define=TURBODROP_EDITION=ultra
```
