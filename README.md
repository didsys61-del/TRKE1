# TRKE1 — نظام إدارة وتتبع التوصيل

مشروع أولي قابل للتوسعة لإدارة السائقين ومتابعة مواقعهم وحساب المسافة اليومية.

## المكونات
- `backend/`: Node.js API + PostgreSQL + Socket.IO.
- `mobile/`: تطبيق Flutter Android بواجهتين للمدير والسائق.
- الاستضافة المقصودة: Railway فقط للخلفية وقاعدة PostgreSQL.

## نشر الخلفية على Railway
1. أنشئ مشروعاً جديداً في Railway وأضف خدمة PostgreSQL.
2. اربط مستودع GitHub `didsys61-del/TRKE1` بخدمة التطبيق.
3. اجعل Root Directory فارغاً، واستخدم ملف `backend/railway.toml` أو اضبط Dockerfile Path إلى `backend/Dockerfile`.
4. أضف متغيرات البيئة: `DATABASE_URL` (مرجع Railway PostgreSQL)، `JWT_SECRET`، `ADMIN_USERNAME`، `ADMIN_PASSWORD`، `ADMIN_FULL_NAME`.
5. أنشئ نطاقاً عاماً للخدمة واختبر `/health`.

## تشغيل تطبيق Flutter
من مجلد `mobile`:
```bash
flutter pub get
flutter run --dart-define=API_URL=https://YOUR-RAILWAY-DOMAIN
```

## حدود النسخة الحالية
- تتبع GPS يعمل أثناء تشغيل التطبيق وفي الواجهة الأمامية؛ ليس خدمة تتبع خلفية دائمة بعد إغلاق التطبيق.
- واجهة المدير تعرض آخر موقع وتحدّث القائمة دورياً. التحديثات الفورية متاحة عبر Socket.IO بالخلفية، ويمكن ربطها بالواجهة في مرحلة لاحقة.
- حساب المسافة اليومي في API يعتمد على نقاط GPS المحفوظة ويحتاج اختباراً ميدانياً وتنقية القفزات GPS.
- لا توجد خرائط مرئية أو إشعارات Push في هذه النسخة.
- لا تضع كلمات المرور أو الأسرار في Git. خزّنها في Railway Variables.
