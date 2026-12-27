# ⚡ TurboDrop (تربو دروب)

**تطبيق نقل ملفات متعدد المنصات — Android • iPhone iOS • Windows • macOS • Linux • Web Drop.**

**Ad-free cross-platform file sharing.** ميزات النقل والذكاء الصناعي تُعلن كجاهزة فقط بعد اجتياز اختبارات المنصة والأجهزة الفعلية.

---

## 📦 نسختان (Lite & Ultra All-in-One)

| Edition | Description | Android Build Command |
|---|---|---|
| **TurboDrop Lite** | نسخة أخف مع الحزم الأساسية، والحزم الاختيارية حسب دعم الإصدار | `flutter build apk --release --flavor lite --dart-define=TURBODROP_EDITION=lite` |
| **TurboDrop Ultra** | نسخة أكبر تضم الموارد التي يحددها إعداد البناء | `flutter build apk --release --flavor ultra --dart-define=TURBODROP_EDITION=ultra` |

## 🔧 ما تم اختباره آلياً في فرع hardening

- محرك نقل يعتمد على شرائح متوازية مع الاستكمال والتحقق من سلامة البيانات.
- اختبارات Flutter للتحليل والوحدات، واختبارات بناء Android وWindows وLinux وWeb في GitHub Actions.
- واجهة أولوية النقل (النقل أولاً / متوازن / الإنترنت أولاً) وخيارات 4/8/12/16/20 أو تلقائي مرتبطة بمحرك Android/سطح المكتب عبر حدّ تزامن قابل للتفاوض.
- هذه المسارات طلبات تطبيقية متزامنة، وليست قنوات راديو Wi-Fi مستقلة. قياسات RTT وفقد الحزم والحرارة الحية واختبارات عدالة الإنترنت ما زالت تحتاج استكمالاً قبل وصفها بتحكم QoS تكيفي كامل. التفضيلات تُحفظ محلياً وتُستعاد عند بدء التطبيق.
- نجاح البناء الآلي لا يثبت وحده التوافق الكامل مع كل أجهزة Android أو جودة الإنترنت أثناء نقل محلي متزامن.

## 🧠 ميزات الذكاء الاصطناعي

- OCR عربي محلي متاح من معاينة الصور على Android/iOS فقط؛ لم يُدمج بعد في قارئ المستندات أو فهرسة ملفات PDF الممسوحة.
- **AI Face-Pick Share (تجميع صور الشخص نفسه): قيد التنفيذ/التحقق، وليست ميزة معتمدة للاستخدام بعد.** يلزم كاشف وجوه + نموذج بصمة وجه محلي مرخّص + اختبارات دقة وخصوصية على أجهزة فعلية. وجود الاسم في الوثائق لا يعني أن التعرف على الشخص يعمل حالياً.
- لا يتم رفع صور الوجوه إلى خدمة خارجية ضمن التصميم المستهدف. لا تُفعّل معالجة سحابية دون موافقة صريحة.

## 📶 حماية استخدام الإنترنت أثناء النقل

- النقل المحلي لا يرسل الملفات إلى خادم إنترنت، لكن مشاركة نفس شبكة Wi-Fi مع تنزيلات أو مكالمات إنترنت قد تؤثر في الأداء بسبب سعة الراوتر والهواء المحدودة.
- تم تنفيذ أول طبقة **Transfer Priority & Lane Policy** وربط اختيار المسارات بواجهة المستخدم ومحرك نقل Android/سطح المكتب. الحدّ الحالي يُحسب من اختيار المستخدم وقدرة الطرفين وتقدير سرعة الرابط؛ تغذية RTT وفقد الحزم والحرارة الحية، واختبارات ضغط الإنترنت وعدالة الشبكة ما زالت مطلوبة؛ الاختيارات اليدوية تُحفظ محلياً وتُستعاد بين الجلسات.
- لا نعد بتأثير صفري على الإنترنت؛ الهدف هو تقليل التأثير والتكيف معه وقياسه.

## 📄 وثائق المشروع

- [الوثيقة الشاملة للمشروع](docs/TURBODROP_BLUEPRINT.md)
- [مواصفات AI Face-Pick وحماية الإنترنت أثناء النقل](docs/AI_FACE_PICK_AND_NETWORK_QOS.md)
- [خطة تنفيذ جميع الميزات وقبولها وحالة التنفيذ](docs/TURBODROP_ALL_FEATURES_IMPLEMENTATION.md)
- File Center: built-in PDF/Office/CSV/text/Markdown reader, zoomable JPG/JPEG/PNG/WebP/GIF/BMP image preview, ZIP creation, and ZIP/RAR/7z/TAR-family extraction on native platforms. RAR creation is not offered; web archive save integration remains pending.

## 🛠️ البناء والاختبار

```bash
flutter pub get
flutter analyze
flutter test
flutter build apk --release --flavor ultra --dart-define=TURBODROP_EDITION=ultra
```

**تنبيه الإصدار:** لا تعتبر أي APK إصداراً نهائياً قبل التحقق من التوقيع والتثبيت والتشغيل ونقل الملفات والاستكمال على أجهزة حقيقية.
