# Unmount Bar: исследование перед разработкой

Цель: лёгкое приложение для menu bar на macOS 14–27. Оно показывает подключённые хранилища в реальном времени, называет процессы, которые держат том, и извлекает диск. Если диск занят, приложение безопасно завершает эти процессы и извлекает диск. Язык Swift, сборка нативная.

Пометки в документе:
- **[проверено]** — проверено руками на этом Mac (Intel, macOS 15.8.3, Xcode 26.3, SDK 26.2, Swift 6.2.4) на тестовых DMG.
- **[источник]** — взято из документации или статей.
- **[проверить]** — гипотеза, её нужно подтвердить на реальном железе или другой версии ОС.

---

## 1. Платформы и тулчейн

| | macOS 14 Sonoma | macOS 15 Sequoia | macOS 26 Tahoe | macOS 27 Golden Gate |
|---|---|---|---|---|
| Intel | да | да | да (последняя для Intel) | **нет, только Apple Silicon** |
| Apple Silicon | да | да | да | да |
| Стиль UI | материалы (NSVisualEffectView) | материалы | Liquid Glass | Liquid Glass (доработанный) |

- **Universal binary** (`arm64` + `x86_64`). В Xcode это `ARCHS = $(ARCHS_STANDARD)`, по умолчанию для Release. Deployment target **14.0**.
- Liquid Glass появляется, когда приложение собрано с **SDK 26+**. Стандартные контролы (NSAlert, NSPopover, NSMenu, кнопки, MenuBarExtra) переходят на стекло сами. Бинарник с SDK 26 работает на 27 со стеклом. Для 27 отдельный SDK не обязателен, но тестировать на 27 придётся на Apple Silicon.
- Локально стоит **Xcode 26.3 / SDK 26.2**. Для старта этого хватает: можно собрать один бинарник под 14–27 с glass-API за `if #available(macOS 26, *)`.
- **Ограничение dev-машины:** этот Mac на Intel, поэтому macOS 27 на нём не запустить. Проверить на 27 можно только на Mac с Apple Silicon или в виртуальной машине на таком Mac.
- [источник] Rosetta останется в macOS 27, но её убирают в 28. Universal binary снимает этот вопрос.

## 2. Архитектура в одной картинке

```
┌────────────── Unmount Bar.app (LSUIElement, без Dock) ──────────────┐
│  MenuBar UI (SwiftUI)                                            │
│    ├─ VolumeMonitor  ← DiskArbitration callbacks + NSWorkspace   │
│    ├─ BlockerScanner ← libproc (свои процессы, без root)         │
│    ├─ Ejector        ← DADiskUnmount / DADiskEject / FileManager │
│    └─ Terminator     ← NSRunningApplication.terminate / SIGTERM  │
│                 │ XPC (NSXPCConnection, .privileged)             │
└─────────────────┼────────────────────────────────────────────────┘
                  ▼
   UnmountBarHelper (LaunchDaemon, root, SMAppService.daemon)
     ├─ scan(volumePath) → pids + открытые файлы (видит root-процессы)
     └─ terminate(pid, signal)  (с allowlist/denylist и проверкой клиента)
```

Почему нужен helper (**[проверено]**): без root `proc_listpidspath` / `proc_pidinfo` видят **только процессы текущего пользователя**. В тесте на `/` вернулось 785 процессов пользователя и 0 из 206 root-процессов. На `proc_pidinfo(1, …)` пришёл `EPERM`. Главные виновники на внешних HDD как раз root: `mds`, `mds_stores`, `fseventsd`, `backupd`, `systemmigrationd`. Без helper приложение увидит Finder, Терминал, Preview, Photos и т.п., но не Spotlight.

Варианты повышения прав, от лучшего к худшему:
1. **SMAppService.daemon(plistName:)** (macOS 13+). Plist лежит в `Contents/Library/LaunchDaemons/`, бинарник helper внутри бандла. Пользователь один раз одобряет его в «Настройки → Основные → Объекты входа». Связь через XPC Mach service (`NSXPCConnection(machServiceName:options: .privileged)`). Нужна **настоящая подпись Developer ID** (Team ID): helper обязан проверять подпись клиента (`setCodeSigningRequirement` на macOS 13+), а для распространения нужна нотаризация. [источник] SMJobBless устарел, SMAppService его полностью заменяет.
2. **Без helper, по запросу**: `NSAppleScript("do shell script \"kill -TERM 123\" with administrator privileges")` или `AuthorizationExecuteWithPrivileges` (deprecated). Пароль спрашивается каждый раз, зато работает без платного аккаунта. Годится как fallback и для MVP.
3. Режим «только мои процессы» без root. Это деградация: показываем пометку «возможно, диск держит системный процесс».

**Решение по подписи принимать сразу:** без Apple Developer Program ($99/год) нет Developer ID и нотаризации. На Sequoia+ неподписанное приложение открывается только через «Настройки → Конфиденциальность и безопасность → Всё равно открыть», и SMAppService-daemon, скорее всего, не заработает [проверить].

**App Store не подходит.** Sandbox запрещает libproc по чужим процессам, kill чужих процессов и privileged helper.

## 3. Список хранилищ в реальном времени (DiskArbitration)

**[проверено]** API работает из Swift без bridging header (`import DiskArbitration`).

```swift
let session = DASessionCreate(kCFAllocatorDefault)!
DASessionSetDispatchQueue(session, .main)
DARegisterDiskAppearedCallback(session, kDADiskDescriptionMatchVolumeMountable.takeUnretainedValue(), cb, ctx)
DARegisterDiskDisappearedCallback(session, nil, cb, ctx)
DARegisterDiskDescriptionChangedCallback(session, nil, kDADiskDescriptionWatchVolumePath.takeUnretainedValue(), cb, ctx) // mount/unmount
```
Дополнительно подписаться на `NSWorkspace.didMountNotification / didUnmountNotification / didRenameVolumeNotification`.

Полезные ключи `DADiskCopyDescription` (**[проверено]**, вывод с тестового DMG):

| Ключ | Пример | Зачем |
|---|---|---|
| `DAVolumeName`, `DAVolumePath` | WLTest, /Volumes/WLTest | имя и путь |
| `DAVolumeKind` / `DAVolumeType` | hfs / Mac OS Extended | ФС: apfs, hfs, msdos (FAT), exfat, ntfs |
| `DAMediaBSDName` | disk8s1 | идентификатор |
| `DAMediaWhole`, `DAMediaContent` | 1 / GUID_partition_scheme | физический диск или раздел |
| `DADeviceInternal` | nil/false | **фильтр «внешний»** |
| `DAMediaRemovable`, `DAMediaEjectable` | 1 / 1 | можно ли извлекать |
| `DADeviceProtocol` | USB / Thunderbolt / SATA / Virtual Interface | иконка и тип (Virtual = DMG) |
| `DAVolumeNetwork` | true для SMB/AFP | сеть: только unmount, без eject |
| `DADeviceModel`, `DAMediaSize` | | подпись, «WD Elements 2 TB» |

Иконка: `NSWorkspace.shared.icon(forFile: mountPath)`. Свободное место: `URLResourceValues.volumeAvailableCapacityForImportantUsage` / `volumeTotalCapacity`.

Что показывать: тома с `DADeviceInternal == false`, плюс DMG (Virtual Interface) и сетевые. Тома группируются по физическому диску, так как у одного HDD бывает несколько разделов. Системные `nobrowse` тома не показываем (Preboot, VM, тома симуляторов; см. `mount` на этом Mac).

### Особенность APFS (**[проверено]**, важно)
APFS на внешнем диске даёт два диска: физический `disk8` (раздел `disk8s1` = Apple_APFS) и **синтезированный контейнер** `disk9`, на котором и лежит том. `DADiskEject` на синтезированном `disk9` возвращает OK, **но физический диск остаётся подключённым**. Извлекать нужно физический whole disk. Путь к нему:

```swift
let whole = DADiskCopyWholeDisk(volumeDisk)!            // disk9 (synthesized)
let media = DADiskCopyIOMedia(whole)
IORegistryEntryCreateIterator(media, kIOServicePlane,
    IOOptionBits(kIORegistryIterateParents | kIORegistryIterateRecursively), &it)
// первый родительский IOMedia с "Whole" == true → disk8  [проверено: disk8s1 (whole=false) → disk8 (whole=true)]
```
Порядок: `DADiskUnmount(physicalWhole, kDADiskUnmountOptionWhole)` → `DADiskEject(physicalWhole)`. Для HFS+/exFAT/FAT/NTFS whole disk получается напрямую через `DADiskCopyWholeDisk`.

## 4. Кто держит том

Блокировщики бывают двух разных типов. Обрабатывать нужно оба.

**A. Открытые файлы / cwd / mmap.** Ядро возвращает EBUSY. Ищется через libproc.
**B. Dissenter в DiskArbitration.** Процесс зарегистрировал unmount-approval callback (`DARegisterDiskUnmountApprovalCallback`) и вернул отказ. Так делают Time Machine (backupd), Photos/photolibraryd, systemmigrationd. **У такого процесса может вообще не быть открытых файлов на томе**, поэтому lsof его не покажет [источник: Bombich, eclecticlight].

### A. libproc (**[проверено]**, `import Darwin`, bridging header не нужен)

Быстрый список PID на томе, системный аналог `lsof +D`/`fuser`:
```swift
let flags = UInt32(PROC_LISTPIDSPATH_PATH_IS_VOLUME | PROC_LISTPIDSPATH_EXCLUDE_EVTONLY)
let n = proc_listpidspath(UInt32(PROC_ALL_PIDS), 0, "/Volumes/X", flags, nil, 0)   // размер
var pids = [Int32](repeating: 0, count: Int(n)/4 + 32)
let bytes = proc_listpidspath(UInt32(PROC_ALL_PIDS), 0, "/Volumes/X", flags, &pids, Int32(pids.count*4))
```
- `PATH_IS_VOLUME` даёт все ссылки на том, включая cwd, открытые fd и mmap-регионы (например, запущенный с диска бинарник).
- `EXCLUDE_EVTONLY` **обязателен**. Без него в выдачу попадут наблюдатели через `O_EVTONLY` (kqueue/FSEvents у Finder и т.п.), а они unmount **не блокируют**. Иначе будут ложные срабатывания.
- В header написано «private interfaces… subject to change», но API живёт с 10.5 и на нём построены lsof и fuser. Риск низкий.

Детализация для UI («что именно держит»):
| Что | Вызов |
|---|---|
| имя / путь бинарника | `proc_name`, `proc_pidpath` |
| uid, ppid, статус | `proc_pidinfo(PROC_PIDT_SHORTBSDINFO)` |
| список fd | `proc_pidinfo(PROC_PIDLISTFDS)` → фильтр `PROX_FDTYPE_VNODE` |
| путь и режим fd | `proc_pidfdinfo(PROC_PIDFDVNODEPATHINFO)` → `vip_path`, `pfi.fi_openflags & FWRITE` → **«файл открыт на запись»** |
| cwd / root | `proc_pidinfo(PROC_PIDVNODEPATHINFO)` → `pvi_cdir` (Терминал с `cd /Volumes/X`) |
| mmap | `PROC_PIDREGIONPATHINFO` в цикле по адресам |
| идёт ли запись сейчас | `proc_pid_rusage(RUSAGE_INFO_V4)` → дельта `ri_diskio_byteswritten` за 1 с |
| GUI-приложение? иконка, локализованное имя | `NSRunningApplication(processIdentifier:)` |

Сопоставление fd с томом: `vip_vi.vi_stat.vst_dev` равен `st_dev` из `stat(mountPath)`. Это надёжнее, чем префикс пути.

### B. PID dissenter-а (**[проверено]**)

Тест: HFS-DMG, на нём `sleep` с cwd на томе.
- `diskutil unmount` пишет: `Volume WLTest on disk8s1 failed to unmount: dissented by PID 38748 (/bin/sleep)` / `Dissenter parent PPID 38717 (/bin/zsh)`.
- `DADiskUnmount` → `DADissenterGetStatus = 0xC010` (это `unix_err(EBUSY=16)`), а `DADissenterGetStatusString = nil`. **Публичный DA API PID не отдаёт.**
- **Публичный способ получить PID:** `FileManager.default.unmountVolume(at:options:completionHandler:)` → `NSError` (Cocoa 769) → `userInfo[NSFileManagerUnmountDissentingProcessIdentifierErrorKey]` (macOS 10.11+). **[проверено] вернул правильный PID.**
- Приватный `DADissenterGetProcessID(DADissenterRef) -> pid_t` есть в DiskArbitration (через dlsym тоже вернул верный PID), им пользуется diskutil. Только как fallback, потому что API приватный.
- Любопытное наблюдение [проверить]: после неудачного `unmountVolume(.allPartitionsAndEjectDisk)` и завершения блокировщика DMG **извлёкся сам, без повторного вызова**. У прямого `DADiskUnmount` такого не было. Нужно понять, нормальное ли это поведение и как оно выглядит на реальном USB HDD.

**Итоговый алгоритм поиска:** (1) пробуем unmount; (2) при отказе берём dissenter PID; (3) параллельно `proc_listpidspath` у себя и у helper (root); (4) объединяем, убираем дубли, обогащаем данными (имя, иконка, файлы, на запись ли, GUI или демон).

### Типичные блокировщики (из практики Jettison/Sloth/eclecticlight)
- **Spotlight:** `mds`, `mds_stores`, `mdworker_shared`, `corespotlightd`, `managedcorespotlightd`. Все root, на HDD это **основная причина**. Тома Time Machine Spotlight индексирует всегда, отключить нельзя.
- **Time Machine:** `backupd`, `backupd-helper`. Есть штатная команда `tmutil stopbackup`.
- **Фото и медиа:** `photolibraryd`, `photoanalysisd`, `mediaanalysisd`, `cloudphotod`, `PhotosReliveWidget`.
- **QuickLook:** `QuickLookUIService`, `QuickLookSatellite`. **Музыка/устройства:** `AMPLibraryAgent`, `AMPDevicesAgent`.
- **Прочее:** `fseventsd`, `revisiond`, `systemmigrationd` (иногда залипает после сбоя TM, помогает только перезагрузка).
- **Пользовательские:** Терминал/shell с cwd на диске, Preview, VLC, Word, Photos.app с библиотекой на диске, Finder.
- **Ядро (pid 0):** не процесс, который можно убить. Обычно это **смонтированный DMG или sparsebundle, лежащий файлом на этом HDD**, или swap. Решение: сначала извлечь вложенный образ. Найти его можно через `hdiutil info -plist` (`image-path` начинается с mountPath) или по IOKit-свойству `image-path` у IOMedia образа.

## 5. Безопасное завершение и извлечение

Последовательность от мягкого к жёсткому. Каждый шаг повторяет unmount:

1. `sync()` и сразу обычный unmount. Часто mds/fseventsd отпускают том сами: diskarbitrationd рассылает уведомления, и повторная попытка проходит [источник: «Try again» в Disk Utility часто помогает].
2. **GUI-приложения:** `NSRunningApplication.terminate()` отправляет обычный Quit, приложение может спросить «Сохранить?». Ждём 5–10 с. Если файл открыт на запись, в окне подтверждения это показывается явно.
3. **Time Machine:** `tmutil stopbackup` вместо kill.
4. **Фоновые и системные демоны:** `SIGTERM` (через helper для root) → ждём 2–3 с → retry. launchd перезапустит демон, но к этому моменту том обычно уже свободен. Jettison шлёт именно SIGTERM, а не SIGKILL.
5. **Shell в Терминале с cwd на диске:** `SIGHUP`. Можно не убивать, а предложить пользователю закрыть окно.
6. `SIGKILL` только по отдельному подтверждению и только если процесс не пишет на диск.
7. Крайняя мера: `DADiskUnmount(..., kDADiskUnmountOptionForce)`. Это то же, что `diskutil unmount force`. Перед ним `sync()`. Если кто-то пишет на диск, показываем предупреждение о риске повредить данные.
8. После успешного unmount: `DADiskEject(physicalWhole)`, HDD паркует головы и останавливается. Показываем «Можно отключать».

**Denylist (никогда не убивать):** pid 0, launchd (1), WindowServer, loginwindow, diskarbitrationd, kernel_task, само приложение и helper, процессы `launchd`-сессии входа. Helper должен сам проверять denylist и принимать **только PID из текущего скана** этого тома, чтобы не получилась дыра «убей что угодно от root».

## 6. UI: «как у Apple»

**Каркас.** Сравнение вариантов:
- `MenuBarExtra(.window)` (macOS 13+): минимум кода. Минусы [источник]: нет fade-out при закрытии, плохо меняет размер, `onHover` не работает внутри него на macOS 26 (forum). Из-за этого и появился fluid-menu-bar-extra.
- **Рекомендую `NSStatusItem` + `NSPanel` (или `NSPopover`) с SwiftUI через `NSHostingView`.** Так фон, размер, анимация и закрытие по клику мимо полностью под контролем. Приложение агент: `LSUIElement = YES`, в Dock нет.
- [источник, не проверено] На macOS 27 сообщают, что view внутри кнопки NSStatusItem не получают hover/mouse-moved события. Hover на самой иконке лучше не использовать.

**Материалы по версиям:**
```swift
if #available(macOS 26, *) {
    // SwiftUI: .glassEffect(.regular, in: .rect(cornerRadius: 16)) + GlassEffectContainer
    // AppKit:  NSGlassEffectView (style .regular/.clear), NSGlassEffectContainerView  [SDK 26.2: API_AVAILABLE(macos(26.0))]
} else {
    // NSVisualEffectView(material: .popover или .menu, blendingMode: .behindWindow, state: .active)
}
```
- [источник, WWDC25] NSVisualEffectView **нельзя** класть под стекло на 26: он перекрывает glass. Ветки должны быть взаимоисключающими.
- [источник] На 26.2 есть баг: фон NSGlassEffectView «застывает» при движении окон под ним. Проверять на 26.2+.
- Popover и NSAlert на 26 получают стекло сами при сборке с SDK 26 [проверить на устройстве].

**Окно «Не удаётся извлечь».** Сначала попробовать **NSAlert**: на 14–15 это ровно системный алерт, на 26–27 он сам становится Liquid Glass. Добавить `accessoryView` со списком процессов (иконка, имя, «пишет на диск» красным) и кнопки «Завершить и извлечь» / «Отмена» / при необходимости «Принудительно». Своё NSPanel со стеклом делать, только если NSAlert не хватит.

**Для неопытного пользователя:** крупный шрифт, понятные формулировки («Диск занят программой "Spotlight" (поиск). Она перезапустится сама — завершить?»), словарь человеческих названий системных демонов, локализация ru/en через String Catalog. Уведомление «Диск можно отключать» через UserNotifications. Хоткей необязателен.

**Иконка в menu bar:** SF Symbol `externaldrive` / `externaldrive.badge.xmark` как template image. Бейдж, когда подключён внешний диск.

## 7. Прочее

- **Автозапуск:** `SMAppService.mainApp.register()` (macOS 13+).
- **Обновления:** Sparkle 2, либо вручную через GitHub Releases.
- **TCC:** libproc и DiskArbitration разрешений не требуют. Приложение не читает файлы на томе, поэтому «Removable Volumes» не должен всплыть, но `statfs`/`stat` по mountPath надо проверить [проверить]. Full Disk Access не нужен.
- **Производительность:** скан блокировщиков (`proc_listpidspath`) делать только при открытом окне (раз в 1–2 с) и при попытке извлечения. В покое работают только DA-callbacks, CPU около 0.
- **Сон:** опционально извлекать диски перед сном (`NSWorkspace.willSleepNotification`), как Jettison.
- **Аналоги для ориентира (код не копировать):** Sloth (open source, lsof-based, показывает root после ввода пароля), Jettison (коммерческий, menu bar, helper для root), `diskutil unmount`.

## 8. Открытые решения для тебя

1. **Apple Developer Program ($99/год)** нужен для Developer ID, нотаризации и нормального SMAppService helper. Без него MVP идёт с запросом пароля через `do shell script … with administrator privileges`.
2. **На каком Mac будет работать программа** (Intel или Apple Silicon, какая macOS)? От этого зависит, нужен ли вообще путь для macOS 27 в первой версии.
3. Каркас UI: NSStatusItem+NSPanel (рекомендую) или MenuBarExtra.

## 9. План MVP

1. Каркас агент-приложения + VolumeMonitor (DA) + список дисков с группировкой и APFS→физический диск.
2. Извлечение через `FileManager.unmountVolume` (PID dissenter-а) с fallback на DA.
3. BlockerScanner на libproc (свои процессы) + детализация файлов.
4. Окно отказа (NSAlert + accessory) и мягкое завершение GUI/user-процессов.
5. Root: сначала `do shell script` fallback, потом SMAppService helper + XPC.
6. Glass/материалы, локализация, автозапуск, README.md + README.ru.md.

## Источники
- SDK headers: `libproc.h`, `sys/proc_info.h`, `DiskArbitration/*.h`, `NSFileManager.h`, `NSGlassEffectView.h` (MacOSX26.2.sdk)
- https://eclecticlight.co/2026/05/21/unmount-a-volume-or-eject-a-disk/
- https://eclecticlight.co/2025/01/24/what-to-do-when-macos-wont-let-you-unmount-a-volume/
- https://support.bombich.com/hc/de/articles/20686422368663
- https://developer.apple.com/documentation/swiftui/menubarextrastyle/window
- https://www.github.com/lfroms/fluid-menu-bar-extra
- https://developer.apple.com/forums/thread/802313 (onHover в MenuBarExtra на 26)
- https://origin-devforums.apple.com/forums/thread/836113 (NSStatusItem hover на 27)
- https://developer.apple.com/forums/thread/810314 (NSGlassEffectView на 26.2)
- https://developer.apple.com/videos/play/wwdc2025/310/
- https://developer.apple.com/forums/thread/725811, /739940 (SMAppService вместо SMJobBless)
- https://www.macrumors.com/2026/06/03/macos-27-wont-run-on-these-macs/ , https://appleinsider.com/articles/26/06/08/macos-27-compatibility-list-focuses-entirely-on-apple-silicon
