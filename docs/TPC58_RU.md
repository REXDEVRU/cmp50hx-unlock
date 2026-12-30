# CMP 50HX +2 SM (56 → 58) через floorsweep TPC

[English version](TPC58.md)

Опциональная (**opt-in**) pre-OS UEFI-сборка, восстанавливающая один
здоровый TPC, отключённый по OPT/фьюзу (`[OFF]`, не `[DEF]`), на CMP 50HX
(TU102, `10de:1e09`). Активная конфигурация растёт с **28/36 TPC = 56 SM
(3584 CUDA)** до **29/36 TPC = 58 SM (3712 CUDA)**. Без патчей ядра, без
прошивки VBIOS/SPI, без программирования eFuse: летучее переопределение
теней фьюзов воспроизводится EFI с ESP при каждой загрузке.

Проверено на железе 30.12.2026 на CMP 50HX 20 ГБ
(`10de:1e09 / 10de:1554`, VBIOS `90.02.60.00.1a`,
`PMC_BOOT_0=0x162000a1`, Windows 10 21H2, драйвер 616.92 / GSP 615.71.08,
WSL2).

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

Для сравнения: на образце `ArseniiGoPro10/cmp50hx-display-unlock` HS56
чистый `[OFF]` был в `GPC2.TPC5` (+2 SM), а `GPC5.TPC1` давал потери в DXR —
то есть адреса **не переносятся** на другую карту без чтения матрицы.

## Предусловия и проверки

Только для чтения (Windows `ssdiag 0.9.14` или Linux `diag-unlock.py`):

1. `PMC_BOOT_0=0x162000a1` (TU102), 6/6 активных GPC
   (`STATUS_OPT_GPC 0x21C1C=0`, `RING_ENUM_GPC=6`).
2. Найден здоровый `[OFF]` TPC: `STATUS=1`, `OPT=1`, `CTRL=0`,
   `DEFECTIVE=0`, `DISABLE_CP=0`.
3. `FLOORSWEEP_PLM 0x210DC` в ОС закрыт (`0xFFFFFF8F`), поэтому из PL0 тень
   не пишется — запись делает подписанный Booter до ОС.

Карта регистров для проверенного `GPC0.TPC0` (`g` — индекс GPC):

| Роль | Адрес | Сток (проверенная карта) |
|---|---|---|
| `OPT_TPC_GPCx_DISABLE` | `0x21760 + 4*g` | `GPC0 = 0x05` (TPC0 + TPC2) |
| `CTRL_OPT_TPC_GPCx` | `0x21838 + 4*g` | `0x00` |
| `STATUS_OPT_TPC_GPCx` | `0x21C38 + 4*g` | `GPC0 = 0x05` |
| `OPT_TPC_GPCx_DEFECTIVE` (GPC0) | `0x215C8` | `0x00` |
| `OPT_TPC_GPCx_DISABLE_CP` (GPC0) | `0x21230` | `0x00` |
| `FLOORSWEEP_PLM` | `0x210DC` | `0xFFFFFF8F` (закрыт) |
| `EN_SW_OVERRIDE` | `0x21040` | `0x01` |
| `FUSE_WDATA` | `0x2100C` | `0x00` |

## Сборка и установка

```bash
cd efi-unlock
./build.sh --tpc58
```

`--tpc58` использует 6-гейтовый display-payload
(`patch_v67_display_gates.py`: через подписанный Booter ROP открываются
`DEBUGCTRL_PLM`, `XP3G_PLM0`, `FLOORSWEEP_PLM` и три PMGR PLM) плюс
`-DTPC58_DEFAULT -DTPC58_FIRMWARE_HANDOFF`:

- `u40x_tpc58_apply()` вызывается после `u40x_gen3_fuse_clear()`
  (оставляет `EN_SW_OVERRIDE=1`). Требуется **точное** совпадение всех
  предусловий (`FLOORSWEEP_PLM=0xFFFFFFFF`, `EN_SW_OVERRIDE=1`,
  `FUSE_WDATA=0`, `OPT/STATUS=0x05`, `CTRL=0`, `DEF=0`, `CP=0`); при любом
  несовпадении — `NO-GO` и **ноль записей**. Снимается только бит 0
  `0x21760` (`0x05 → 0x04`), проверяется `0x21C38 == 0x04`, при ошибке
  восстанавливается `0x05`; на всех путях гейты закрываются.
  `FUSE_WDATA` остаётся `0`, `CMD_WRITE` не issuing.
- `-DTPC58_FIRMWARE_HANDOFF` заставляет `chainload_preloaded()` сразу
  вернуть `EFI_NOT_FOUND`, и прошивка BDS без POST запускает следующий пункт
  BootOrder (`{bootmgr}`) с диска, без `bootmgfw.efi` из ОЗУ. Это убирает
  ошибку `BL_LOG_ERROR_BM_FE_BOOTAPP_LD: {Bad Image}` в Windows Boot Manager,
  проявившуюся на этом хосте при RAM-chainload.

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
[tpc58] pre fs=ffffffff en=00000001 wdata=00000000 opt=00000005 status=00000005 ctrl=00000000 def=00000000 cp=00000000
[tpc58] PASS (56->58 SM) opt=00000004 status=00000004 ctrl=00000000 wdata=00000000
[tpc58] gates closed fs=ffffffef wdata=00000000
chainload-pre: firmware handoff (no RAM bootmgfw, no POST)
```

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

## Откат и ограничения

- **Летучесть:** полное обесточивание (~5 с) возвращает 56 SM. Копия
  `50HXUNLK.EFI.bak-pre-tpc58` на ESP возвращает обычный 56-SM анлок.
- **S3 несовместим** с обновлённой топологией TPC (драйвер помнит 58 SM, а
  карта после сброса питания возвращается к фьюзной топологии); использовать
  S4 или холодную загрузку.
- После STOP / непроверенного FLR не повторять попытку в той же сессии —
  сначала полное обесточивание.
- Сборка **одного TPC** и жёстко привязана к проверенному `GPC0.TPC0`; для
  другой платы нужно переписать пре-проверку под её readback. На проверенной
  карте осталось ещё **3 здоровых `[OFF]` TPC** (`GPC0.TPC2`, `GPC1.TPC0`,
  `GPC4.TPC0`) — до **64 SM** тем же пошаговым методом.
- **Целый GPC** здесь не поднимается: `GR_TOPO` / `RING_ENUM_GPC` фиксируются
  при reset/DevInit и требуют двухпроходного PCIe FLR (см.
  `physicsdolphin/nv-uefi-unlocker` v2.3.0-rc7, issue #415, подтверждено
  только на TU104). SBR не заменяет FLR.

## Ссылки

- `physicsdolphin/nv-uefi-unlocker` v2.3.0-rc5–rc7
  (`docs/cmp-fuse-shadow.md`, `docs/turing-tpc-unlock-matrix.md`,
  issues #342/#362/#415).
- `ArseniiGoPro10/cmp50hx-display-unlock` HS54/HS56
  (`logs/TPC_UNLOCK_EXPERIMENTS_20261229.md`).
- [`docs/research/CMP50_DISPLAY_UNLOCK.md`](research/CMP50_DISPLAY_UNLOCK.md)
  — источник 6-гейтового display-payload, переиспользованного в `--tpc58`.
