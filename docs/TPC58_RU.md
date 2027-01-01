# CMP 50HX +2 SM (56 → 58) через floorsweep TPC

[English version](TPC58.md)

Опциональная (**opt-in**) pre-OS UEFI-сборка, восстанавливающая **все
здоровые TPC**, отключённые по OPT/фьюзу (`[OFF]`, никогда не `[DEF]`), на
CMP 50HX (TU102, `10de:1e09`) — та же политика `tpc_unlock=all-off`, что в
`physicsdolphin/nv-uefi-unlocker` RC6. Без патчей ядра, без прошивки
VBIOS/SPI, без программирования eFuse: летучие переопределения теней фьюзов
воспроизводятся EFI с ESP при каждой загрузке.

Проверено на железе 30.12.2026 на двух CMP 50HX 20 ГБ
(`10de:1e09 / 10de:1554`, VBIOS `90.02.60.00.1a`,
`PMC_BOOT_0=0x162000a1`, Windows 10 21H2, драйвер 616.92 / GSP 615.71.08,
WSL2): карта A даёт **58 SM**, карта B — **60 SM (30/36 TPC, 3840 CUDA)**.

## Почему это покартно

TU102 имеет `6 GPC × 6 TPC × 2 SM = 36 TPC / 72 SM` полного кристалла.
CMP 50HX поставляется с 8 отрезанными TPC; **часть срезов — SKU/OPT `[OFF]`
(здоровая логика), часть — `[DEF]` (реальный производственный дефект)**.
Разрешено включать только `[OFF]` с `DEFECTIVE=0` и `DISABLE_CP=0`.
Принудительное открытие `[DEF]` даёт `CUDA_ERROR_ILLEGAL_ADDRESS`, FP16
NaN/Inf, Xid 31 или зависание PRI-ring (`0xbadf2025` → Xid 120/119/154 →
жёсткий ресет), как задокументировано в `physicsdolphin/nv-uefi-unlocker` rc5.

**Карта срезов различается даже у карт одного SKU.** Матрица проверенного
хоста до правки (`ssdiag 0.9.14`):

```text
        TPC0  TPC1  TPC2  TPC3  TPC4  TPC5   active
GPC0  [OFF] [ ON] [OFF] [ ON] [ ON] [ ON]   4 TPC / 8 SM
GPC1  [OFF] [ ON] [ ON] [ ON] [ ON] [ ON]   5 TPC / 10 SM
GPC2  [DEF] [ ON] [ ON] [ ON] [DEF] [ ON]   4 TPC / 8 SM
GPC3  [ ON] [ ON] [ ON] [ ON] [ ON] [DEF]   5 TPC / 10 SM
GPC4  [OFF] [ ON] [ ON] [ ON] [ ON] [ ON]   5 TPC / 10 SM
GPC5  [DEF] [ ON] [ ON] [ ON] [ ON] [ ON]   5 TPC / 10 SM
всего: 28/36 TPC = 56/72 SM
срезы: 4 fuse/OFF, 4 защищённых DEF
```

На **второй** карте 20 ГБ `10de:1e09 / 10de:1554` карта срезов другая:

```text
GPC0  [DEF] [DEF] [DEF] [DEF] [DEF] [DEF]   0 TPC (GPC отключён)
GPC1  [OFF] [ ON] [ ON] [ ON] [ ON] [ ON]   5 TPC / 10 SM
GPC2  [OFF] [ ON] [ ON] [ ON] [ ON] [ ON]   5 TPC / 10 SM
GPC3..GPC5 полностью [ON]                    6 TPC / 12 SM каждый
срезы: 2 fuse/OFF, 6 защищённых DEF
```

Для сравнения: на образце `ArseniiGoPro10/cmp50hx-display-unlock` HS56
чистый `[OFF]` был в `GPC2.TPC5` (+2 SM), а `GPC5.TPC1` давал потери в DXR —
то есть адреса **не переносятся** на другую карту без чтения матрицы.

Поэтому сборка `--tpc58` **адаптивная `all-off`**: `u40x_tpc58_apply()`
сканирует `g = 0..5` и снимает **все** здоровые `[OFF]`-биты
(`mask = OPT & ~(DEFECTIVE | DISABLE_CP) & 0x3F`, `STATUS == OPT`, `CTRL == 0`)
по одному, с readback и откатом каждого бита (при первом несовпадении
останавливается). Карта A восстанавливает 1 TPC → **58 SM**, карта B —
`GPC1.TPC0` + `GPC2.TPC0` → **60 SM**. Если здоровых `[OFF]` нет — `NO-GO`
и **ноль записей**.

## Предусловия и проверки

Только для чтения (Windows `ssdiag 0.9.14` или Linux `diag-unlock.py`):

1. `PMC_BOOT_0=0x162000a1` (TU102), 6/6 активных GPC
   (`STATUS_OPT_GPC 0x21C1C=0`, `RING_ENUM_GPC=6`).
2. Найден здоровый `[OFF]` TPC: `STATUS=1`, `OPT=1`, `CTRL=0`,
   `DEFECTIVE=0`, `DISABLE_CP=0`.
3. `FLOORSWEEP_PLM 0x210DC` в ОС закрыт (`0xFFFFFF8F`), поэтому из PL0 тень
   не пишется — запись делает подписанный Booter до ОС.

Карта регистров TU102 (`g = 0..5`, таблица `ssdiag 0.9.14`):

| Роль | GPC0 | GPC1 | GPC2 | GPC3 | GPC4 | GPC5 |
|---|---|---|---|---|---|---|
| `OPT_TPC_GPCx_DISABLE` | `0x21760` | `0x21764` | `0x21768` | `0x2176C` | `0x21770` | `0x21774` |
| `CTRL_OPT_TPC_GPCx` | `0x21838` | `0x2183C` | `0x21840` | `0x21844` | `0x21848` | `0x2184C` |
| `STATUS_OPT_TPC_GPCx` | `0x21C38` | `0x21C3C` | `0x21C40` | `0x21C44` | `0x21C48` | `0x21C4C` |
| `OPT_TPC_GPCx_DEFECTIVE` | `0x215C8` | `0x21508` | `0x2150C` | `0x21514` | `0x21564` | `0x215AC` |
| `OPT_TPC_GPCx_DISABLE_CP` | `0x21230` | `0x21504` | `0x215F4` | `0x215A0` | `0x214C4` | `0x214CC` |

Глобальные гейты: `FLOORSWEEP_PLM 0x210DC` (сток закрыт `0xFFFFFF8F`),
`EN_SW_OVERRIDE 0x21040 = 1`, `FUSE_WDATA 0x2100C = 0`.

## Сборка и установка

```bash
cd efi-unlock
./build.sh --tpc58
```

`--tpc58` использует 6-гейтовый display-payload
(`patch_v67_display_gates.py`: через подписанный Booter ROP открываются
`DEBUGCTRL_PLM`, `XP3G_PLM0`, `FLOORSWEEP_PLM` и три PMGR PLM) плюс
`-DTPC58_DEFAULT -DTPC58_DISK_LOAD`:

- `u40x_tpc58_apply()` вызывается после `u40x_gen3_fuse_clear()`
  (оставляет `EN_SW_OVERRIDE=1`). Глобальные предусловия:
  `FLOORSWEEP_PLM=0xFFFFFFFF`, `EN_SW_OVERRIDE=1`, `FUSE_WDATA=0`. Затем
  сканируются все 6 GPC и снимаются **все** здоровые `[OFF]`-биты; после
  каждого проверяются readback `STATUS`/`CTRL`/`FUSE_WDATA`, при ошибке бит
  восстанавливается, правки прекращаются и пишется `PARTIAL_FAIL`. На всех
  путях гейты закрываются. `CMD_WRITE` не issuing.
- `-DTPC58_DISK_LOAD` заставляет `chainload_preloaded()` вызвать
  `BS->LoadImage(..., g_bmDp, NULL, 0, ...)` — загрузить `bootmgfw.efi`
  **с диска** по настоящему file device path ESP и передать управление через
  `StartImage`. Это штатный путь пункта `{bootmgr}`: нет ни ошибки chainload
  от BIOS (возврат `EFI_NOT_FOUND`), ни `{Bad Image}` в Windows Boot Manager
  (RAM-загрузка оставлена только fallback'ом).

Установка на ESP (сначала резервная копия):

```powershell
mountvol X: /S
Copy-Item X:\EFI\50HX\50HXUNLK.EFI X:\EFI\50HX\50HXUNLK.EFI.bak-pre-tpc58 -Force
Copy-Item efi-unlock\50HXUNLK_TPC58.EFI X:\EFI\50HX\50HXUNLK.EFI -Force
mountvol X: /D
```

Пункт загрузки `\EFI\50HX\50HXUNLK.EFI` должен быть первым в BootOrder;
Secure Boot выключен (или EFI подписан, а его сертификат занесён в `db`).
Одна перезагрузка.

## Проверка

`\50hx_log.txt` на ESP:

```text
[tpcall] pre fs=ffffffff en=00000001 wdata=00000000
[tpcall] GPC0 opt=0000003f status=0000003f ctrl=00000000 def=0000003f cp=0000003f
[tpcall] ON GPC1.TPC0 opt=00000001->00000000 status=00000000 wdata=00000000
[tpcall] ON GPC2.TPC0 opt=00000001->00000000 status=00000000 wdata=00000000
[tpcall] RESULT PASS edits=2 active_tpcs=30/36 active_sms=60 wdata=00000000
[tpcall] gates closed fs=ffffffef wdata=00000000
chainload-pre: LoadImage from disk \EFI\MICROSOFT\BOOT\BOOTMGFW.EFI...
chainload-pre: StartImage (disk) \EFI\MICROSOFT\BOOT\BOOTMGFW.EFI...
```

`ssdiag` на этой карте: `GR_UNIT_TPC=30`, `active=30/36`,
`[PASS] active_tpcs=30 active_sms=60`, `VERDICT [turing]: UNLOCKED`; CUDA
`MULTIPROCESSOR_COUNT=60`. На карте A та же сборка логирует
`edits=1 active_tpcs=29/36 active_sms=58`.

В ОС:

- CUDA `cuDeviceGetAttribute(CU_DEVICE_ATTRIBUTE_MULTIPROCESSOR_COUNT)` = **58**
  (было 56).
- GPU-Z: `Shaders 3712 Unfused` (было 3584), `ROPs/TMUs 80 / 232`
  (было 80/224), `Texture Fillrate 358.4 GTexture/s` (было ~346.1),
  `Pixel Fillrate` не меняется (`123.6 GPixel/s`).
- `ssdiag` / `diag-unlock.py`: `GR_UNIT_TPC sum=29`,
  `STATUS_OPT_TPC_GPC active=29/36`, `TOPO CHECK consistent`,
  `[PASS] TPC reverse shadow: active_tpcs=29 active_sms=58`,
  `VERDICT [turing]: UNLOCKED`.

## Хосты с несколькими GPU

EFI этого репозитория `50HXUNLK_TPC58.EFI` выполняет одну V67-транзакцию
Booter и применяет TPC только к **первой найденной CMP 50HX за загрузку**.
На хосте с несколькими GPU остальные карты сохраняют стоковое число SM и
проходят обычный stockflow-handoff драйвера. Проверяй блоки `[tpcall]
RESULT` в `50hx_log.txt` и CUDA `multiProcessorCount` для каждого устройства;
один успешный `[tpcall]` не означает, что TPC включён на всех картах.

Установщик `install.sh` по умолчанию уже разворачивает NVUU v2.3.0-rc6 TU10x
`all-gates` для всех карт, пишет `tpc_unlock = all-off` и `quadro = false` и
добавляет codec-этап. Ручные шаги с NVUU/USB-root ниже сохранены для
нестандартных или offline-раскладок.

Чтобы включить TPC на всех картах, используй [nv-uefi-unlocker
(NVUU)](https://github.com/physicsdolphin/nv-uefi-unlocker) `v2.3.0-rc6`: он
обрабатывает все обнаруженные CMP 50HX за одну загрузку. Именно этот
загрузчик использован в трёхкарточной проверке TPC + Gen3. Патченный
стек `610.43.03` с патчем 11 (`cmp50_preunlocked_handoff=1`) принимает его
handoff с открытыми гейтами. Собери раскладку TU10x с 12-записным golden
`all-gates` (он нужен для TPC):

```bash
# Из распакованного релиза nv-uefi-unlocker v2.3.0-rc6
# (сначала проверь релиз и его SHA256SUMS):
bash make-usbroot.sh --family tu10x --tu10x-payload all-gates \
  --auto-run 5 --quiet --chain-target ubuntu --out usbroot

# tx.ini создаёт make-usbroot; добавь multi-GPU TPC:
printf '\r\ntpc_unlock = all-off\r\nquadro = false\r\n' >> usbroot/tx.ini
```

`make-usbroot.sh` скачивает архив `NVIDIA-kernel-module-source` с
закреплённым хешем и умеет брать установленную на целевом хосте прошивку GSP
через `--utils-source local`. Пресет `--chain-target ubuntu` фиксирует
`\EFI\ubuntu\shimx64.efi`; для другого дистрибутива укажи свой путь к
загрузчику ОС. Скопируй файлы NVUU из корня раскладки в корень ESP, а его
`BOOTX64.EFI` положи по отдельному пути, например
`\EFI\50HX\50HXUNLK-NVUU.EFI` (не перезаписывай канонический
`50HXUNLK.EFI` репозитория). Добавь EFI-запись для бинарника NVUU и поставь
её первой в `BootOrder`; штатный Gen3 EFI оставь как fallback. Нужна
холодная загрузка.

В трёхкарточной проверке с такой конфигурацией NVUU записал три результата
`TPC-EDIT: RESULT OK` (56 → 62, 56 → 66 и 56 → 60 SM), все три линка с
патченным драйвером поднялись на Gen3 x16, а 15-секундный CUDA-стресс с
проверкой целочисленного результата прошёл на каждом устройстве без Xid.
Значения выше 60 SM остаются экспериментальными; проверяй топологию хоста
через `diag-unlock.py`, `nvidia-smi` и compute-стресс перед постоянным
использованием.

`install.sh --repo-efi --tpc` не разворачивает single-GPU EFI репозитория,
если обнаружено больше одной CMP 50HX. Используй путь по умолчанию
`sudo bash ./install.sh` (NVUU all-gates с `tpc_unlock = all-off` и
`quadro = false` на всех картах плюс codec); `--allow-single-gpu-tpc` —
только явный override для намеренного теста single-GPU EFI такого
репозитория.

## Откат и ограничения

- **Один GPU за загрузку EFI:** текущий EFI обнаруживает и применяет
  TPC/Gen3-политику только к одной CMP 50HX за загрузку (первой найденной).
  На хосте с несколькими GPU TPC-состояние получает только эта карта;
  проверяй число блоков `[tpcall]` в `50hx_log.txt` и CUDA
  `multiProcessorCount` для каждого устройства. Применение TPC к нескольким
  картам за одну загрузку в этом EFI не реализовано; используй NVUU RC6,
  как описано в разделе [Хосты с несколькими GPU](#хосты-с-несколькими-gpu).
- **Летучесть:** полное обесточивание (~5 с) возвращает 56 SM. Копия
  `50HXUNLK.EFI.bak-pre-tpc58` на ESP возвращает обычный 56-SM анлок.
- **S3 несовместим** с обновлённой топологией TPC (драйвер помнит 58 SM, а
  карта после сброса питания возвращается к фьюзной топологии); использовать
  S4 или холодную загрузку.
- После STOP / непроверенного FLR не повторять попытку в той же сессии —
  сначала полное обесточивание.
- Сборка снимает **все здоровые `[OFF]` TPC** за одну загрузку адаптивно по
  всем шести GPC, поэтому работает на обеих проверенных картах без
  пересборки (58 SM на карте A, 60 SM на карте B). У карты A теоретически
  4 здоровых `[OFF]` TPC → до 64 SM, но максимальный независимо подтверждённый
  upstream результат — 60 SM (`xrip` / NVUU RC6); multi-GPU-тест выше показал
  62/66 SM, но всё выше 60 считать экспериментальным и проверять `ssdiag`,
  compute-стрессом и более длительным прогоном.
- **Целый GPC** этим in-place путём не поднимается: `GR_TOPO` /
  `RING_ENUM_GPC` фиксируются при reset/DevInit и требуют двухпроходного
  PCIe FLR. Такой путь теперь есть через NVUU v2.3.0-rc7 (`gpc_unlock`,
  флаг установщика `--tpc68`) и описан отдельно — см.
  [Разблокировка целого GPC: 60 → 72 SM](TPC68_RU.md), проверено на железе
  01.01.2027 на карте 20 ГБ с целиком DEF GPC. SBR не заменяет FLR.

## Linux: handoff уже разблокированной карты (патч 11)

В Linux пропатченный `nvidia.ko` при загрузке выполняет собственную
stockflow ROP-транзакцию, которая перезаписала бы TPC-тени, выставленные
до ОС. Патч `patches/cmp50hx/11-cmp50-preunlocked-handoff.patch` (порт
`xrip/cmp50hx-unlock` `5e93ffe8`, адаптирован под чтения нашего EFI)
добавляет параметр `cmp50_preunlocked_handoff` (`1` выставляет `install.sh`).
При подтверждённом внешнем pre-OS состоянии — FEAT_PLM `0xFFFFFFFF`
(NVUU RC6) или `0xFFFFFF8F` (postlock нашего EFI), полные SS0/SS1,
`EN_SW_OVERRIDE=1`, `FUSE_WDATA=0`, `FUSE_CTRL` idle, `DEBUGCTRL_PLM` и
`FLOORSWEEP_PLM` с допустимым сбросом бита 4 (`0xFFFFFFEF`) — драйвер
пишет `CMP50_EXTERNAL_PREUNLOCK` и пропускает свой ROP, сохраняя TPC-правки.
Стоковая закрытая карта (`SS0=0`, `EN_SW_OVERRIDE=0`) под проверку не подходит.
Не выгружать/перезагружать модули NVIDIA после записей EFI; холодная загрузка.

Из исходников этого репозитория полная установка TPC + Gen3 выполняется так:

```bash
python3 linux-gen3/cmp50hx-tpc-diag.py --verbose   # карта TPC, только чтение
sudo bash ./install.sh                            # стек + NVUU all-gates + codec + cold boot
```

`install.sh` по умолчанию разворачивает NVUU v2.3.0-rc6 TU10x `all-gates`
(`tpc_unlock = all-off`, `quadro = false`) для всех карт, устанавливает
codec-этап и создаёт загрузочную запись NVUU. Для single-GPU
`50HXUNLK_TPC58.EFI` из репозитория используй
`sudo bash ./install.sh --repo-efi --tpc`; этот режим пропускает codec-этап.
На уже установленном стеке добавь `--efi-only` с теми же режимами.

## Ссылки

- `physicsdolphin/nv-uefi-unlocker` v2.3.0-rc5–rc7
  (`docs/cmp-fuse-shadow.md`, `docs/turing-tpc-unlock-matrix.md`,
  issues #342/#362/#415).
- `ArseniiGoPro10/cmp50hx-display-unlock` HS54/HS56
  (`logs/TPC_UNLOCK_EXPERIMENTS_20261229.md`).
- [`docs/research/CMP50_DISPLAY_UNLOCK.md`](research/CMP50_DISPLAY_UNLOCK.md)
  — источник 6-гейтового display-payload, переиспользованного в `--tpc58`.
