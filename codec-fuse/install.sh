#!/usr/bin/env bash
# Install or revert the CMP 50HX NVDEC/NVENC second-stage EFI on an NVUU-booted host.
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ESP="${ESP:-/boot/efi}"
DO_BUILD=1
DO_REVERT=0
DRY_RUN=0
EFI_OVERRIDE=""

usage() {
    cat <<'USAGE'
usage: sudo ./install.sh [options]

Installs the second-stage codec EFI on the ESP and points NVUU's tx.ini
chain_target at it.  The NVUU all-gates loader must already be installed and
configured (tpc_unlock = all-off, quadro = false, Ubuntu shim target present).

Options:
  --esp DIR      ESP mount point (default: $ESP or /boot/efi)
  --efi FILE     use an already built EFI instead of running build.sh
  --no-build     use ./50HXCODEC.EFI from this directory without rebuilding
  --dry-run      print planned actions without writing anything
  --revert       restore tx.ini from tx.ini.bak-pre-codec (reboot required)
  -h, --help     show this help

After a successful install, reboot once.  The next NVUU boot runs TPC all-off,
then this codec stage, then Ubuntu.  Use verify.sh after reboot.
USAGE
}

die() { echo "install-codec: $*" >&2; exit 1; }
say() { echo "install-codec: $*"; }

while [[ $# -gt 0 ]]; do
    case "$1" in
        --esp) ESP="${2:?missing value for --esp}"; shift 2 ;;
        --efi) EFI_OVERRIDE="${2:?missing value for --efi}"; DO_BUILD=0; shift 2 ;;
        --no-build) DO_BUILD=0; shift ;;
        --dry-run) DRY_RUN=1; shift ;;
        --revert) DO_REVERT=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) die "unknown option: $1 (try --help)" ;;
    esac
done

TX="$ESP/tx.ini"
BACKUP="$ESP/tx.ini.bak-pre-codec"
EFI_DST="$ESP/EFI/50HX/50HXUNLK-CODEC.EFI"
TARGET='\EFI\50HX\50HXUNLK-CODEC.EFI'

if (( DRY_RUN == 0 && EUID != 0 )); then
    die "run as root (sudo) to modify $ESP"
fi
[[ -d "$ESP" ]] || die "ESP directory not found: $ESP"
[[ -f "$TX" ]] || die "NVUU tx.ini not found: $TX (install NVUU all-gates layout first)"

if (( DO_REVERT == 1 )); then
    [[ -f "$BACKUP" ]] || die "backup not found: $BACKUP"
    if (( DRY_RUN == 1 )); then
        say "would restore $BACKUP -> $TX"
        exit 0
    fi
    cp -a "$BACKUP" "$TX"
    say "restored $TX from $BACKUP; codec stage is now disabled until re-enabled"
    say "reboot required before the old chain takes effect"
    exit 0
fi

[[ -f "$ESP/EFI/50HX/50HXUNLK-NVUU.EFI" ]] || die "NVUU EFI not found under $ESP/EFI/50HX; install NVUU RC6 first"

if (( DO_BUILD == 1 )); then
    if (( DRY_RUN == 1 )); then
        say "would build $SCRIPT_DIR/50HXCODEC.EFI with $SCRIPT_DIR/build.sh"
        EFI_SRC="$SCRIPT_DIR/50HXCODEC.EFI"
    else
        (cd "$SCRIPT_DIR" && bash ./build.sh)
        EFI_SRC="$SCRIPT_DIR/50HXCODEC.EFI"
    fi
else
    EFI_SRC="${EFI_OVERRIDE:-$SCRIPT_DIR/50HXCODEC.EFI}"
fi

if (( DRY_RUN == 0 )); then
    [[ -s "$EFI_SRC" ]] || die "codec EFI missing: $EFI_SRC"
fi

# Show what tx.ini will become and create the original backup exactly once.
if ! grep -q '^chain_target = ' "$TX" && ! grep -q $'^chain_target = .*\r$' "$TX"; then
    die "tx.ini has no chain_target line: $TX"
fi
if [[ ! -f "$BACKUP" ]] && (( DRY_RUN == 0 )); then
    cp -a "$TX" "$BACKUP"
    say "saved original tx.ini to $BACKUP"
fi

if (( DRY_RUN == 1 )); then
    say "would install $EFI_SRC -> $EFI_DST"
    say "would set chain_target = $TARGET in $TX"
    if [[ -f "$BACKUP" ]]; then
        say "existing backup kept: $BACKUP"
    else
        say "would create backup: $BACKUP"
    fi
    exit 0
fi

install -D -m 0644 "$EFI_SRC" "$EFI_DST"
python3 - "$TX" "$TARGET" <<'PY'
import re
import sys
from pathlib import Path

path = Path(sys.argv[1])
target = sys.argv[2]
data = path.read_bytes()
new, n = re.subn(rb'(?m)^chain_target = [^\r\n]*',
                 lambda _m: ('chain_target = ' + target).encode(), data, count=1)
if n != 1:
    raise SystemExit("chain_target line not found; refusing to edit tx.ini")
if new != data:
    path.write_bytes(new)
    print("install-codec: updated chain_target in tx.ini")
else:
    print("install-codec: chain_target already points at codec EFI")
PY

say "installed $EFI_DST (sha256 $(sha256sum "$EFI_DST" | awk '{print $1}'))"
say "original tx.ini backup: $BACKUP"
say "reboot once, then run: sudo codec-fuse/verify.sh"
