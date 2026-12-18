<div align="center">

# Wilson GRE v3

**یک سرور ورودی، چند تونل GRE، یک مقصد برای هر پورت**

IPv4 · TCP / UDP · systemd · Linux

[راهنمای فارسی](#fa) · [English guide](#en) · [gre.sh](./gre.sh) · [Issues](https://github.com/AliWils0n/GRE/issues)

</div>

<a name="fa"></a>
<div dir="rtl">

## ⚡ نصب سریع

با **Wilson GRE** می‌توانید پورت‌های یک سرور ایران را بین حداکثر **۵۵ سرور خارج** تقسیم کنید. برای مثال، کاربران به یک IP وصل می‌شوند و پورت `7070` به سرور اول و بازهٔ `11000-11999` به سرور دوم می‌رود. شمارهٔ پورت در مقصد تغییر نمی‌کند.

روی **هر سرور خارج** و سپس روی **سرور ایران**، در Bash با دسترسی روت اجرا کنید. اگر با کاربر عادی وارد شده‌اید، ابتدا `sudo -i` را بزنید.

</div>

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/AliWils0n/GRE/main/gre.sh)
```

<div dir="rtl">

فقط فایل [gre.sh](./gre.sh) برای نصب لازم است. در آخرین مرحله، برای ذخیرهٔ تنظیمات، اجرای تونل و فعال‌سازی آن هنگام بوت، **`y`** را وارد کنید. زدن Enter در این مرحله نصب را لغو می‌کند.

## 📋 پیش‌نیازها

- لینوکس با پشتیبانی از GRE، دسترسی روت، `systemd`، `Bash` و `Python 3.8+`. نیازی به `pip` نیست.
- ابزارهای `ip`، `ss`، `iptables` و `iptables-restore`. برای دریافت فایل از اینترنت به `curl` و برای عیب‌یابی به `ping` نیاز دارید.
- آدرس IPv4 محلی هر سرور باید روی همان سرور تنظیم شده باشد. مسیر ارتباط با طرف مقابل باید از رابط دارای این آدرس عبور کند.
- در فایروال میزبان و دیتاسنتر، **پروتکل IP شمارهٔ ۴۷ (GRE)** را بین دو سر تونل مجاز کنید. باز کردن پورت TCP یا UDP شمارهٔ ۴۷ کافی نیست.

در اوبونتو و دبیان می‌توانید وابستگی‌ها را با این دستورها نصب کنید. بستهٔ `conntrack` برای نمایش آمار تکمیلی اختیاری است.

</div>

```bash
sudo apt-get update
sudo apt-get install -y bash curl python3 iproute2 iptables iputils-ping
```

<details>
<summary>📥 دانلود، بررسی سورس و نصب دستی</summary>

```bash
curl -fsSL https://raw.githubusercontent.com/AliWils0n/GRE/main/gre.sh -o gre.sh
less gre.sh
sudo bash gre.sh
```

<div dir="rtl">

اگر مخزن را با Git دریافت می‌کنید، از ریشهٔ مخزن `sudo bash gre.sh` را اجرا کنید. برای به‌روزرسانی، نسخهٔ جدید را بگیرید و نصب را دوباره اجرا کنید. دستور `wilson-gre-v3 setup` از نسخهٔ نصب‌شده استفاده می‌کند.

</div>
</details>

<div dir="rtl">

## 🗺️ نمونهٔ تقسیم پورت بین سه سرور

این مثال از IPهای مستنداتی استفاده می‌کند. آن‌ها را با IPهای واقعی سرورهای خودتان جایگزین کنید. اگر فقط یک سرور خارج دارید، ردیف اول کافی است.

</div>

```text
Clients → 192.0.2.20 (IRAN)
             │
             ├── wilson1 → 198.51.100.11   7070,9090,10000-10999
             ├── wilson2 → 198.51.100.12   2087,8443,11000-11999
             └── wilson3 → 198.51.100.13   443,993,12000-12999
```

<div dir="rtl">

در این مثال، آدرس ایران برای ارتباط بین سرورها `192.0.2.10` و آدرس ورودی کاربران `192.0.2.20` است. اگر ایران فقط یک IP دارد، برای هر دو فیلد همان IP را وارد کنید.

### ۱. تنظیم هر سرور خارج

1. در گزینهٔ `1 = IRAN, 2 = FOREIGN` عدد **`2`** را انتخاب کنید.
2. در `This server IPv4` آدرس خود سرور خارج را وارد کنید. برای سرور اول مثال، این آدرس `198.51.100.11` است.
3. در `Protected ports` پورت `22` را نگه دارید و سایر پورت‌های SSH و مدیریت محلی را با ویرگول انگلیسی اضافه کنید.
4. در `Tunnel ID` یک شمارهٔ یکتا از `1` تا `55` بدهید. در مثال بالا سرورهای اول تا سوم به‌ترتیب شماره‌های `1`، `2` و `3` دارند.
5. در `IRAN outer IPv4` آدرس ارتباط بین سرورها را وارد کنید. در مثال بالا این آدرس **`192.0.2.10`** است.
6. در `TCP ports` فهرست همان ردیف را وارد کنید. برای سرور اول `7070,9090,10000-10999` را بزنید.
7. در `UDP too?` برای TCP تنها، `n` را بزنید. با `y` همان پورت‌ها برای UDP هم فوروارد می‌شوند. خلاصهٔ تنظیمات را بررسی کنید و در مرحلهٔ آخر `y` بزنید.

### ۲. تنظیم سرور ایران

1. گزینهٔ **`1`** را انتخاب کنید. در `This server IPv4` آدرس ارتباط با سرورهای خارج را وارد کنید. در مثال بالا `192.0.2.10` است.
2. در `Client-facing IPv4` آدرس ورودی کاربران را وارد کنید. در مثال بالا `192.0.2.20` است. اگر می‌خواهید همهٔ آدرس‌های محلی روی رابط WAN ورودی باشند، `*` را وارد کنید.
3. فهرست پورت‌های مدیریت را بررسی کنید. در `Number of FOREIGN servers` **تعداد کل سرورهای خارج** را وارد کنید. در این مثال عدد `3` است.
4. برای هر سرور، شمارهٔ تونل، IP همان سرور خارج، فهرست پورت‌ها و وضعیت UDP را وارد کنید. **شماره، پورت‌ها و وضعیت UDP باید در دو سر هر تونل یکسان باشند.**
5. در پایان، خلاصهٔ مسیرها را بررسی کنید و با `y` ذخیره کنید.

**قواعد پورت‌ها** — بازه‌های `10000-10999` و `10000:10999` معادل‌اند و هر دو سر بازه را شامل می‌شوند. پورت تکراری، بازه‌های هم‌پوشان و تداخل با پورت‌های محافظت‌شده پذیرفته نمی‌شوند. اگر بازه‌ای شامل پورت مدیریت است، آن را به دو بازه تقسیم کنید.

## ✅ بررسی اتصال و راه‌اندازی خودکار

پس از نصب، از روی ایران این فرمان‌ها را با دسترسی روت اجرا کنید. برای بررسی تونل دیگر، شمارهٔ آن را جایگزین `1` کنید.

</div>

```bash
systemctl is-enabled wilson-gre-v3
wilson-gre-v3 --status
wilson-gre-v3 --diagnostics 1
```

<div dir="rtl">

- خروجی `enabled` یعنی سرویس برای بوت فعال است. وضعیت `active (exited)` برای این سرویس طبیعی است.
- فرمان `--status` وضعیت محلی رابط‌ها، مسیرها و قوانین را بررسی می‌کند. برای سنجش ارتباط دو سر تونل از `--diagnostics` استفاده کنید.
- برای اطمینان از فوروارد شدن پورت، از اینترنت یک کاربر به سرویس واقعی روی IP ورودی و پورت انتخاب‌شده وصل شوید.
- اگر هنگام بوت IP یا مسیر شبکه هنوز آماده نباشد، سرویس برای خطاهای موقت پس از ۱۵ ثانیه دوباره تلاش می‌کند. خطای تنظیمات نیاز به اصلاح دارد. سرویس بعد از شروع موفق، تونل را به‌خاطر یک پینگ ناموفق ری‌استارت نمی‌کند.

## 🛠️ مدیریت تونل‌ها

- `wilson-gre-v3 setup` — ویرایش تنظیمات و افزودن یا حذف سرور
- `wilson-gre-v3 --check /etc/wilson-gre-v3/relay.json` — بررسی فایل و نمایش خلاصه بدون اعمال تغییر
- `wilson-gre-v3 --apply` — اعمال دوبارهٔ تنظیمات ذخیره‌شده
- `wilson-gre-v3 --stop` — توقف موقت با حفظ تنظیمات و فعال‌سازی بوت
- `wilson-gre-v3 --start` — شروع سرویس
- `wilson-gre-v3 --restart` — راه‌اندازی مجدد همهٔ تونل‌های این سرور
- `wilson-gre-v3 --help` — نمایش دستورها

**هنگام افزودن سرور، فهرست کامل را نگه دارید.** برای افزودن سرور چهارم به سه سرور قبلی، تعداد را `4` وارد کنید و سه ردیف قبلی را حفظ کنید. ذخیرهٔ فهرست کوتاه‌تر، تونل‌های حذف‌شده را از همین سرور برمی‌دارد. پس از تغییر مقصد یک پورت، با اتصال جدید آزمایش کنید. اسکریپت جدول `conntrack` را پاک نمی‌کند.

## 📈 بررسی کندی و قطعی

پیش از ری‌استارت، یک بار در وضعیت عادی و یک بار هنگام افت سرعت روی هر دو طرف همان تونل گزارش بگیرید.

</div>

```bash
wilson-gre-v3 --diagnostics 1 | tee "/root/wilson-1-$(date +%s).log"
```

<div dir="rtl">

- **`direct`** پینگ IP بیرونی است. اگر فقط این تست جواب نداد، ممکن است ICMP بیرونی محدود باشد.
- **`GRE`** پینگ داخل تونل است. اگر هر دو مسیر هم‌زمان کند شدند، مسیر مشترک و بار دو سرور را بررسی کنید.
- **`GRE DF`** بستهٔ بزرگ را بدون امکان تکه‌تکه شدن می‌فرستد. افت فقط در این تست می‌تواند نشانهٔ محدودیت MTU مسیر باشد.

برای بررسی همهٔ تونل‌ها، `wilson-gre-v3 --diagnostics` را بدون شماره اجرا کنید. شمارنده‌های TCP و conntrack مربوط به کل میزبان‌اند. افزایش آن‌ها به‌تنهایی مشکل یک تونل خاص را ثابت نمی‌کند.

### ثبت دوره‌ای آمار

با `wilson-gre-v3 --monitor-on` روی هر دو سرور، هر پنج دقیقه آمار شبکه، صف، بار سیستم و conntrack ثبت می‌شود. بعد از دو نمونه، حدود شش دقیقه بعد، `wilson-gre-v3 --history` را اجرا کنید. گزارش تا ۷۲ بازهٔ اخیر بوت فعلی را با زمان UTC نشان می‌دهد.

ثبت آمار با بستن SSH ادامه دارد. **تایمر ثبت آمار با ری‌استارت سرور متوقف می‌شود** و در صورت نیاز باید دوباره فعالش کنید. برای توقف دستی از `wilson-gre-v3 --monitor-off` استفاده کنید.

### اگر تونل بعد از بوت بالا نیامد

</div>

```bash
journalctl -u wilson-gre-v3 -b -n 50 --no-pager
ip -4 -br addr
```

<div dir="rtl">

اگر پیام `Waiting for local IP` می‌بینید، آدرس‌های ذخیره‌شده را با خروجی دستور دوم مقایسه کنید. برای خطای `No matching WAN route` مسیر خروجی از آدرس محلی به IP طرف مقابل را بررسی کنید. برای خطای تداخل شبکه، یک شمارهٔ آزاد با زیرشبکهٔ بدون تداخل در هر دو سمت انتخاب کنید.

## 🔐 شبکه و فایروال

- هر شماره یک شبکهٔ خصوصی `/30` دارد. محدوده از `10.200.200.0/30` تا `10.200.254.0/30` است. در تونل اول، ایران `10.200.200.2` و خارج `10.200.200.1` است.
- MTU تونل `1420` است. MSS بزرگ‌تر از `1380` کاهش پیدا می‌کند. رابط بیرونی به MTU حداقل `1444` نیاز دارد.
- اسکریپت از زنجیره‌های اختصاصی `WGR3_*` استفاده می‌کند. قواعد قبلی `INPUT` و `FORWARD` ممکن است زودتر ترافیک را رد کنند. در ایران، پورت‌های انتخاب‌شده را با پورت سرویس‌های محلی یا کانتینرها مشترک نکنید.
- در سمت ایران، فورواردینگ روی رابط‌های مرتبط فعال می‌شود. اسکریپت تنظیمات سراسری TCP، `rp_filter` و conntrack را تغییر نمی‌دهد.
- GRE به‌تنهایی رمزنگاری یا احراز هویت فراهم نمی‌کند. برای داده‌های حساس، رمزنگاری را در سرویس مقصد فعال کنید.

## 🔄 مهاجرت از GRE Simple v2

قبل از مهاجرت، تنظیمات و سرویس قبلی را پاک نکنید. اسکریپت در صورت وجود فایل `/etc/gre-simple/config.env` از مقادیر آن برای پیشنهاد تنظیمات اولیه استفاده می‌کند. پورت‌های سمت خارج را دوباره بررسی کنید. برای حفظ آدرس‌های داخلی قبلی، شمارهٔ `1` را انتخاب کنید.

هنگام تعویض رابط ممکن است اتصال موقتاً قطع شود. نصاب سرویس شناخته‌شدهٔ قبلی را غیرفعال می‌کند و فایل‌های آن را نگه می‌دارد. تنظیمات ذخیره‌شدهٔ `netfilter-persistent` و فایروال دیتاسنتر را جداگانه بررسی کنید.

## 🗑️ حذف نسخهٔ ۳

روی هر سروری که قصد حذف تونل‌هایش را دارید اجرا کنید. این فرمان سرویس، تنظیمات و تونل‌های نسخهٔ ۳ را از همان سرور حذف می‌کند. نسخهٔ ۲ خودکار فعال نمی‌شود.

</div>

```bash
wilson-gre-v3 --uninstall
```

<div dir="rtl">

## 🤝 مشارکت

برای گزارش مشکل یک [Issue](https://github.com/AliWils0n/GRE/issues) باز کنید. نقش سرور، شمارهٔ تونل، نسخهٔ لینوکس و بخش مرتبط لاگ را پس از حذف اطلاعات خصوصی بنویسید. برای پیشنهاد تغییر، [Pull Request](https://github.com/AliWils0n/GRE/pulls) بفرستید.

</div>

---

<a name="en"></a>

## English guide

Wilson GRE v3 forwards selected ports from one IPv4 entry server (`IRAN`) to up to 55 destination servers (`FOREIGN`). Each tunnel has its own private subnet. A connection to port `7070` on the entry server reaches the same port on the destination you choose.

[راهنمای فارسی](#fa) · [Source](./gre.sh) · [Report an issue](https://github.com/AliWils0n/GRE/issues)

### Quick install

Run this in a root Bash shell on **each destination first**, then on the entry server. Use `sudo -i` if needed.

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/AliWils0n/GRE/main/gre.sh)
```

Only `gre.sh` is required. Review the [source](./gre.sh) before running it as root. To install from a local checkout, run `sudo bash gre.sh`. To upgrade, download the new script and run it again. The installed `setup` command edits the local configuration.

### Requirements

- Linux with GRE support, systemd, Bash, Python 3.8+ and root access. No pip packages are needed.
- Local IPv4 addresses assigned to the host. The route to each peer must use the interface that owns the tunnel endpoint address.
- Allow **IP protocol 47 (GRE)** between endpoints in both host and provider firewalls. Opening TCP or UDP port 47 does not enable GRE.
- The outer interface must support an MTU of at least `1444`. Tunnel MTU is `1420`, and the script lowers TCP MSS values above `1380`.

On Debian or Ubuntu, install any missing tools. The optional `conntrack` package adds diagnostic counters.

```bash
sudo apt-get update
sudo apt-get install -y bash curl python3 iproute2 iptables iputils-ping
```

### Example with three destinations

Replace the example addresses with your own. The entry server uses `192.0.2.10` for GRE and `192.0.2.20` for incoming client connections. A single address can serve both roles.

```text
ID   Interface   Destination     Ports
1    wilson1     198.51.100.11   7070,9090,10000-10999
2    wilson2     198.51.100.12   2087,8443,11000-11999
3    wilson3     198.51.100.13   443,993,12000-12999
```

1. On each destination, choose **`2 = FOREIGN`**. Enter its own IPv4 address, protected ports, tunnel ID, the entry server's outer IPv4 address (`192.0.2.10`), its port list and whether to forward UDP too. Confirm with **`y`**.
2. On the entry server, choose **`1 = IRAN`**. Enter its outer IPv4 address and the client-facing address. Use `*` only if you want to match all local addresses on the WAN interface.
3. Enter protected ports and the **total** number of destinations. For each row, use the same ID, ports and UDP setting as on that destination. Enter the destination's outer IP. Review the summary and type **`y`** to save, start and enable the boot service. Enter alone cancels this last step.

Keep `22` and all local SSH and administration ports protected. Port ranges are inclusive. Both `10000-10999` and `10000:10999` work. Duplicate ports, overlapping ranges and protected ports are rejected. UDP, when enabled, uses the same ports as TCP.

Each ID from `1` to `55` selects a distinct subnet from `10.200.200.0/30` through `10.200.254.0/30`. ID 1 uses `10.200.200.2` at the entry and `10.200.200.1` at the destination.

### Verify and manage

```bash
systemctl is-enabled wilson-gre-v3
wilson-gre-v3 --status
wilson-gre-v3 --diagnostics 1
```

The service is a systemd oneshot. `active (exited)` is expected after a successful start. The service retries temporary startup failures after 15 seconds. Correct configuration errors manually. Check the actual forwarded service from a client network as well.

- `wilson-gre-v3 setup` edits the **full** peer list. Keep existing rows when adding a server. Saving a shorter list removes omitted tunnels from this host.
- `wilson-gre-v3 --check /etc/wilson-gre-v3/relay.json` validates the saved configuration without applying it.
- `wilson-gre-v3 --apply` reapplies the saved configuration. Test port changes with a new connection because existing conntrack entries are retained.
- `wilson-gre-v3 --stop` stops the tunnels until you start them again or reboot. Use `--start` or `--restart` to manage the service.
- `wilson-gre-v3 --uninstall` removes v3 tunnels, service and configuration on this host. It does not reactivate v2.

### Troubleshooting

Run `journalctl -u wilson-gre-v3 -b -n 50 --no-pager` for boot errors. Check assigned addresses with `ip -4 -br addr`. Existing INPUT and FORWARD rules can block traffic before it reaches the Wilson GRE filter chains. Avoid forwarding ports already used by local services or containers. GRE itself provides no encryption or peer authentication.

For intermittent slowdowns, run `wilson-gre-v3 --diagnostics 1` on both endpoints before restarting. Omit the ID to test all tunnels. Compare direct ping, tunnel ping and a full-size tunnel probe with fragmentation disabled. Failure only on the large probe suggests a path MTU issue. Host-wide TCP and conntrack counters include unrelated traffic.

Enable five-minute samples with `wilson-gre-v3 --monitor-on`. After two samples, `wilson-gre-v3 --history` shows up to 72 intervals from the current boot in UTC. Monitoring continues after SSH logout and ends at reboot or when you run `wilson-gre-v3 --monitor-off`.

### Upgrading from GRE Simple v2

Keep the existing service and configuration in place before setup. ID 1 preserves the previous inner addresses. Check the port list on the destination. Switching interfaces can briefly interrupt traffic. The installer disables a recognized legacy service and retains its files. Review any separately persisted firewall rules.

### Contributing

Open an [issue](https://github.com/AliWils0n/GRE/issues) with the server role, tunnel ID, Linux version and relevant logs with private details removed. [Pull requests](https://github.com/AliWils0n/GRE/pulls) are welcome.

Wilson GRE is provided as is, without warranty. Review the configuration before deploying it on a live server.
