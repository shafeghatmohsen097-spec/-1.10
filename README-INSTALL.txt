راه‌گذر ۵٫۳ — انتخاب سرور بر اساس سرعت دانلود

نصب:
۱) ZIP را استخراج کن.
۲) در Chrome به chrome://extensions برو.
۳) Developer mode را روشن کن.
۴) Load unpacked را بزن و پوشه‌ای را انتخاب کن که manifest.json مستقیماً داخل آن است.

تغییر اصلی:
- در نسخه‌های قبل، اسکن به‌محض پیدا کردن اولین پروکسی سالم متوقف می‌شد؛ بنابراین ممکن بود یک سرور بسیار کند انتخاب شود.
- نسخهٔ ۵٫۳ حداکثر ۶ پروکسی را به‌صورت پشت‌سرهم امتحان می‌کند.
- برای سرورهای پاسخ‌گو، دانلود نمونه‌ای حداکثر ۱ مگابایت از مسیر همان پروکسی اندازه‌گیری می‌شود.
- ابتدا سروری که حداقل یکی از سایت‌های هدف را باز می‌کند ترجیح داده می‌شود؛ سپس سرعت دانلود واقعی معیار اصلی است، بعد تعداد سایت‌های قابل‌دسترسی و در نهایت تأخیر.
- آزمون کامل دانلود/آپلود همچنان دکمهٔ جداگانه دارد.

نکته:
- سنجش خودکار برای مقایسه، حدود ۱ مگابایت داده به‌ازای هر سرور سالم مصرف می‌کند و ممکن است زمان اتصال اولیه را کمی بیشتر کند.
- سرعت پروکسی عمومی متغیر است و حتی سریع‌ترین سرور در لحظهٔ آزمایش ممکن است بعداً کند شود.
- پروکسی عمومی ناشناس برای بانکداری، ورود به حساب‌های حساس یا اطلاعات محرمانه مناسب نیست.
- این افزونه خودش سرور VPN ایجاد نمی‌کند.


Rahgozar 5.4.0 notes:
- Extends HTTPS probe timeouts for high-latency public proxies.
- Waits briefly after applying a proxy before testing it.
- Checks the exit-IP response and records the last proxy diagnostic.
- Limits each scan to eight candidates and restores the previous browser proxy if none work.
- Chrome Manifest V3 service workers may become inactive while idle; that is normal and does not mean the extension was disabled.
