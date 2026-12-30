#!/usr/bin/env bash
# One-command Linux Gen3 installer from a cmp50hx-unlock source checkout.
#
# Installs the complete stack:
#   1. patched NVIDIA 610.43.03 modules and the Gen3 udev/systemd stack
#      (install.sh, including the idle governor and optional TPC handoff);
#   2. builds and deploys the UEFI payload through efi-unlock/install-linux.sh
#      (standard Gen3 build by default, or the opt-in TPC all-off build).
#
# Run from the repository root as root:
#   sudo bash ./install-gen3.sh
#   sudo bash ./install-gen3.sh --tpc
#   sudo bash ./install-gen3.sh --efi-only --tpc
#
# The script never reboots and never writes GPU registers.  The TPC diagnostic
# is read-only.  Production should be rebooted after a successful install.
set -Eeuo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
tpc=0
allow_single_gpu_tpc=0
no_efi=0
efi_only=0
fb_20g=0
rebar_32g=0
dry_run=0

usage() {
    cat <<'EOF'
usage: sudo bash ./install-gen3.sh [options]

Options:
  --tpc          build and deploy the opt-in TPC all-off EFI
                 (50HXUNLK_TPC58.EFI) instead of the standard EFI.
                 Cold boot is required. Values above 60 SM per card are
                 experimental upstream; verify the read-only TPC map first.
                 This EFI applies TPC to the first detected CMP 50HX per
                 boot. On a multi-GPU host use NVUU RC6 with
                 tpc_unlock = all-off and quadro = false so every card is
                 unlocked; see docs/TPC58.md#multi-gpu-hosts. With --no-efi
                 you can stage a multi-GPU loader separately.
  --allow-single-gpu-tpc
                 with --tpc on a host with more than one CMP 50HX, deploy
                 the repository's single-GPU EFI anyway (not recommended;
                 use NVUU RC6 to unlock every card).
  --no-efi       install only the Linux modules and userspace stack;
                 do not build or deploy an EFI payload.
  --efi-only     build and deploy only the EFI payload; skip install.sh.
  --fb-20g       pass --fb-20g to the EFI installer (20 GiB cards with a
                 false WPR latch).
  --rebar-32g    pass --rebar-32g to install.sh (request a 32 GiB BAR1).
  --dry-run      print the planned commands without changing the system.
  -h, --help     show this help.

Environment:
  CMP_INSTALL_DIR=/path  stage the Linux stack in a non-default directory
                         (install.sh default: /opt/cmp50hx-unlock).  Useful
                         to preserve an existing installation tree used by
                         a separate rollback/baseline wrapper.

Standard one-command install:
  sudo bash ./install-gen3.sh

TPC + Gen3 install (the driver stack already includes patch 11 handoff):
  sudo bash ./install-gen3.sh --tpc

The release .run payload installs the same Linux stack from linux/install.sh
and is the preferred distribution path for release users.  This source
installer adds source-build EFI deployment and the explicit TPC option.
EOF
}

log() { printf '[install-gen3] %s\n' "$*"; }
die() { printf '[install-gen3] ERROR: %s\n' "$*" >&2; exit 1; }
run() {
    printf '+ '
    printf '%q ' "$@"
    printf '\n'
    "$@"
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --tpc) tpc=1; shift ;;
        --allow-single-gpu-tpc) allow_single_gpu_tpc=1; shift ;;
        --no-efi) no_efi=1; shift ;;
        --efi-only) efi_only=1; shift ;;
        --fb-20g) fb_20g=1; shift ;;
        --rebar-32g) rebar_32g=1; shift ;;
        --dry-run) dry_run=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) die "unknown option: $1 (use --help)" ;;
    esac
done

[[ -f "$repo_root/install.sh" ]] || die "install.sh is missing in $repo_root"
[[ -f "$repo_root/efi-unlock/build.sh" ]] || die "efi-unlock/build.sh is missing in $repo_root"
if (( no_efi == 1 && efi_only == 1 )); then
    die "--no-efi and --efi-only cannot be combined"
fi
if (( no_efi == 1 && tpc == 1 )); then
    die "--tpc requires EFI deployment; remove --no-efi"
fi
if (( allow_single_gpu_tpc == 1 && tpc == 0 )); then
    die "--allow-single-gpu-tpc requires --tpc"
fi
if (( no_efi == 1 && fb_20g == 1 )); then
    die "--fb-20g requires EFI deployment; remove --no-efi"
fi
if (( efi_only == 1 && rebar_32g == 1 )); then
    die "--rebar-32g only applies to a Linux stack install (drop --efi-only)"
fi

if (( dry_run == 1 )); then
    log "dry run: no files or boot entries will be changed"
    if (( efi_only == 0 )); then
        cmd=(env "CMP_LOCAL_REPO_DIR=$repo_root" bash "$repo_root/install.sh" --idle-governor)
        (( rebar_32g == 1 )) && cmd+=(--rebar-32g)
        printf '+ '; printf '%q ' "${cmd[@]}"; printf '\n'
    fi
    if (( no_efi == 0 )); then
        if (( tpc == 1 )); then
            printf '+ python3 %q --verbose\n' "$repo_root/linux-gen3/cmp50hx-tpc-diag.py"
            printf '+ (cd %q && bash ./build.sh --tpc58)\n' "$repo_root/efi-unlock"
            efi_file="$repo_root/efi-unlock/50HXUNLK_TPC58.EFI"
        else
            printf '+ (cd %q && bash ./build.sh)\n' "$repo_root/efi-unlock"
            efi_file="$repo_root/efi-unlock/50HXUNLK.EFI"
        fi
        cmd=(bash "$repo_root/efi-unlock/install-linux.sh" --efi "$efi_file" --efi-only)
        (( fb_20g == 1 )) && cmd+=(--fb-20g)
        printf '+ '; printf '%q ' "${cmd[@]}"; printf '\n'
    fi
    log "dry run complete"
    exit 0
fi

[[ ${EUID:-$(id -u)} -eq 0 ]] || die "run as root (sudo)"
[[ -r /etc/os-release ]] || die "cannot read /etc/os-release"
# shellcheck disable=SC1091
. /etc/os-release
case " ${ID:-} ${ID_LIKE:-} " in
    *" ubuntu "*|*" debian "*|*" linuxmint "*) ;;
    *) die "only Ubuntu/Debian and their derivatives are supported (this system is ${ID:-unknown})" ;;
esac

if (( efi_only == 0 )); then
    log "installing patched modules, RM helper, Gen3 trainer and idle governor"
    cmd=(env "CMP_LOCAL_REPO_DIR=$repo_root" bash "$repo_root/install.sh" --idle-governor)
    (( rebar_32g == 1 )) && cmd+=(--rebar-32g)
    run "${cmd[@]}"
fi

if (( no_efi == 0 )); then
    if (( tpc == 1 )); then
        tpc_gpu_count="$(lspci -Dnnd 10de:1e09 2>/dev/null | wc -l || true)"
        if (( tpc_gpu_count > 1 )); then
            if (( allow_single_gpu_tpc == 0 )); then
                die "this repository's TPC EFI applies TPC only to the first detected CMP 50HX (found ${tpc_gpu_count} cards). On a multi-GPU host use NVUU RC6 with tpc_unlock = all-off and quadro = false (docs/TPC58.md#multi-gpu-hosts); pass --allow-single-gpu-tpc to deploy the single-GPU EFI anyway"
            fi
            log "WARNING: deploying the repository's single-GPU TPC EFI on ${tpc_gpu_count} cards because --allow-single-gpu-tpc was given"
        fi
        log "reading current TPC fuse/OPT map (read-only BAR0)"
        python3 "$repo_root/linux-gen3/cmp50hx-tpc-diag.py"
        log "WARNING: TPC all-off is experimental above 60 SM per card; cold boot and validation are required"
    fi

    # EFI build needs gnu-efi; EFI deployment needs efibootmgr.  install.sh has
    # already installed the normal build tools, but these two are EFI-only.
    missing=()
    [[ -d /usr/include/efi ]] || missing+=(gnu-efi)
    command -v efibootmgr >/dev/null 2>&1 || missing+=(efibootmgr)
    command -v mokutil >/dev/null 2>&1 || missing+=(mokutil)
    if (( efi_only == 1 )); then
        for tool in gcc python3 objcopy ld; do
            if ! command -v "$tool" >/dev/null 2>&1; then
                missing+=(build-essential python3 binutils)
                break
            fi
        done
    fi
    if (( ${#missing[@]} > 0 )); then
        log "installing EFI build/deploy dependencies: ${missing[*]}"
        export DEBIAN_FRONTEND=noninteractive
        run apt-get update -y
        run apt-get install -y "${missing[@]}"
    fi

    if (( tpc == 1 )); then
        run bash -c "cd '$repo_root/efi-unlock' && bash ./build.sh --tpc58"
        efi_file="$repo_root/efi-unlock/50HXUNLK_TPC58.EFI"
    else
        run bash -c "cd '$repo_root/efi-unlock' && bash ./build.sh"
        efi_file="$repo_root/efi-unlock/50HXUNLK.EFI"
    fi
    [[ -s "$efi_file" ]] || die "EFI build did not produce $efi_file"

    deploy=(bash "$repo_root/efi-unlock/install-linux.sh" --efi "$efi_file" --efi-only)
    (( fb_20g == 1 )) && deploy+=(--fb-20g)
    log "deploying $efi_file to the ESP and creating the boot entry"
    run "${deploy[@]}"
    log "EFI payload: $efi_file"
fi

log "installation finished; reboot to load the patched module and train the links"
if (( no_efi == 0 )); then
    log "after reboot verify: systemctl status cmp50hx-gen3.service; docs/LINUX-GEN3.md"
else
    log "after reboot verify the existing EFI and: systemctl status cmp50hx-gen3.service"
fi
