فقط برای Windows 10/11 x64.
فایل Run-Rahgozar.bat را اجرا کن؛ درخواست UAC را بپذیر.
این نسخه فایل PowerShell را با UTF-8 BOM ذخیره کرده تا Windows PowerShell 5.1 متن فارسی را درست بخواند و خطای Parser ناشی از علامت نقل‌قول‌های خراب‌شده رخ ندهد.
اولین اجرا هسته sing-box را از منبع رسمی دریافت می‌کند (حدود 32MB).
برای استفاده از WireGuard، برنامه رسمی WireGuard for Windows را جداگانه نصب کن.

نسخه ۱٫۰٫۳: آزمون سرعت TCP از آزمون UDP جدا شده است؛ SOCKS5های دارای TCP ولی بدون UDP دیگر در تست دانلود رد نمی‌شوند. وضعیت UDP جداگانه در جدول نمایش داده می‌شود. اسکرول نسخهٔ ۱٫۰٫۲ حفظ شده است.

راهنمای تشخیص پروکسی
-------------------
اگر دانلود TCP موفق است ولی UDP پاسخ نمی‌دهد، اتصال وب می‌تواند کار کند اما بازی‌ها و برنامه‌های مبتنی بر UDP ممکن است کار نکنند. برای UDP سراسری از فایل WireGuard Full Tunnel استفاده کن.

IMPORTANT: Keep ProxyScanWorker.ps1 and ConnectionWorker.ps1 in the same folder as Rahgozar.ps1. They are required for background server tests and background tunnel startup.

نسخه ۱٫۰٫۶: خطای null در خواندن خروجی خالی curl.exe برطرف شده است.
