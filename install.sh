#!/usr/bin/env bash
# CMP 50HX (10de:1e09) single Linux installer: kernel stack + EFI/NVUU + codec/RT.
# Ubuntu/Debian. One script, one command:
#
#   sudo bash ./install.sh
#   curl -fsSL https://raw.githubusercontent.com/nvlight/cmp50hx-unlock/master/install.sh | sudo bash
#
# What it installs by default:
#   * patched NVIDIA 610.43.03 kernel modules, userland, Gen3 trainer,
#     idle governor and tuning utility (the full Linux stack);
#   * NVUU v2.3.0-rc6 TU10x all-gates (TPC all-off, quadro=false) with the
#     current NVUU payload/assets and a UEFI boot entry;
#   * the codec+RT second-stage EFI (NVDEC0/NVENC0 and OPT_SM_TTU_EN activation)
#     chained from NVUU.
# No reboot is performed. The next boot runs NVUU -> codec+RT EFI -> Ubuntu.
#
# Options:
#   --card cmp50hx           force the card instead of auto-detecting
#   --idle-governor          enable the idle P-state governor explicitly
#   --rebar-32g              request a 32 GiB BAR1 instead of 16 GiB
#   --tpc                    with --repo-efi: build the repository TPC58 EFI;
#                            in default NVUU mode TPC all-off is already enabled
#   --tpc68                  NVUU mode only: use NVUU v2.3.0-rc7 and unlock a
#                            whole fuse-disabled GPC through its two-pass PCIe
#                            FLR (gpc_unlock + explicit tpc_unlock list generated
#                            from the read-only TPC diagnostic; on multi-GPU
#                            hosts a second, config-patched NVUU pass applies
#                            healthy all-off to the remaining cards; see
#                            docs/TPC68.md). Experimental; the diag must run on a
#                            stock/locked boot so it can see the cut map.
#                            With --tpc68, CMP_NVUU_ZIP must be the rc7 zip.
#   --tpc-plan FILE          NVUU mode only: use NVUU v2.3.0-rc7 and deploy a
#                            per-card explicit TPC plan from FILE (one [BDF]
#                            section per CMP 50HX; see docs/TPC72.md). Every
#                            section becomes its own select_bdf-pinned NVUU
#                            pass (tx.ini + t2.ini..t9.ini with patched rc7
#                            copies), so cards with different cut maps never
#                            affect each other. tpc_unlock accepts only explicit
#                            GPCx.TPCy positions (no all-off modes); a whole-GPC
#                            gpc_unlock requires all six TPCs of that GPC.
#                            DEF/CP TPCs must be screened before being named.
#                            Mutually exclusive with --tpc68/--repo-efi/--no-efi.
#                            With --tpc-plan, CMP_NVUU_ZIP must be the rc7 zip.
#   --repo-efi               use the repository-built EFI instead of NVUU
#                            (standard EFI; with --tpc the single-GPU TPC58 EFI).
#                            The codec+RT stage is skipped because this EFI does
#                            not open the NVUU all-gates state.
#   --efi-file FILE          with --repo-efi: deploy this prebuilt/signed EFI
#                            instead of building the repository EFI
#   --no-codec               install/update NVUU but leave chain_target at the
#                            Ubuntu shim (does not build/activate codec+RT stage)
#   --no-efi                 install only the kernel/user-space stack
#   --efi-only               install/update only EFI/NVUU/codec+RT (no kernel stack)
#   --fb-20g                 pass the 20 GiB WPR hint (fb=20g for --repo-efi;
#                            fb_gb = 20 in tx.ini for NVUU)
#   --allow-single-gpu-tpc   with --repo-efi --tpc on a multi-GPU host, allow
#                            the single-GPU repository TPC EFI anyway
#   --dry-run                print the plan without changing the system
#   -h, --help               show this help
#
# Environment:
#   CMP_INSTALL_DIR=/path    installed repository tree (default /opt/cmp50hx-unlock)
#   CMP_LOCAL_REPO_DIR=DIR   use a local repository tree instead of downloading
#   CMP_REPO_TARBALL=URL     override the repository tarball URL
#   CMP_NVUU_ZIP=FILE        use a local NVUU release zip (SHA-256 is verified)
#   CMP_ESP_DIR=DIR          use a specific ESP mount point
#   CMP_SKIP_BOOT_ENTRY=1    test mode: do not call efibootmgr
#
# The default NVUU install needs network access for the pinned NVUU release
# and its pinned inputs, just as the kernel stack downloads the NVIDIA .run.
# Details: docs/NVDEC_NVENC_UNLOCK.md, docs/LINUX-GEN3.md, docs/TPC58.md.
set -Eeuo pipefail

readonly driver_version="610.43.03"
readonly repo_tarball="${CMP_REPO_TARBALL:-https://github.com/nvlight/cmp50hx-unlock/archive/refs/heads/master.tar.gz}"
readonly nvidia_run_url="https://us.download.nvidia.com/XFree86/Linux-x86_64/${driver_version}/NVIDIA-Linux-x86_64-${driver_version}.run"
# SHA-256 of the .run package above, pinned from the official download.
readonly nvidia_run_sha256="45e2d4c134a23c35e50f253a4aa63e7e5e8d17e3d185d4a07c8a58e9612ed392"
readonly install_dir="${CMP_INSTALL_DIR:-/opt/cmp50hx-unlock}"
readonly krel="$(uname -r)"

nvuu_version="v2.3.0-rc6"
nvuu_zip_name="nv-uefi-unlocker-${nvuu_version}.zip"
nvuu_url="https://github.com/physicsdolphin/nv-uefi-unlocker/releases/download/${nvuu_version}/${nvuu_zip_name}"
nvuu_sha256="d5791793de5dd36eee5cfc8e539c4330c2cea7a3aad8136addcc870b05dabb7c"
# NVUU v2.3.0-rc7 adds the whole-GPC two-pass PCIe FLR path (gpc_unlock);
# selected only by --tpc68. Zip SHA-256 from the rc7 SHA256SUMS file.
readonly nvuu_rc7_version="v2.3.0-rc7"
readonly nvuu_rc7_sha256="679641cc7588193a4f94a2cd80376ba98eb647175a001bbf61603a84e44ecc5f"

readonly codec_efi_name="50HXUNLK-CODEC.EFI"
readonly nvuu_efi_name="50HXUNLK-NVUU.EFI"
readonly nvuu2_efi_name="50HXUNLK-NVUU2.EFI"
readonly nvuu2_chain_target='\EFI\50HX\50HXUNLK-NVUU2.EFI'
readonly repo_efi_name="50HXUNLK.EFI"
readonly repo_tpc_efi_name="50HXUNLK_TPC58.EFI"
readonly codec_chain_target='\EFI\50HX\50HXUNLK-CODEC.EFI'
readonly shim_chain_target='\EFI\ubuntu\shimx64.efi'
readonly nvuu_boot_label="50HX Unlock NVUU TPC"
readonly repo_boot_label="50HX Unlock"

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd || true)"
if [[ -n "${CMP_LOCAL_REPO_DIR:-}" ]]; then
    local_repo_dir="${CMP_LOCAL_REPO_DIR}"
elif [[ -n "${script_dir}" && -f "${script_dir}/build.sh" && -d "${script_dir}/patches/cmp50hx" ]]; then
    local_repo_dir="${script_dir}"
else
    local_repo_dir=""
fi

log() { printf '[%s] %s\n' "$(date -u +%H:%M:%S)" "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
trap 'die "install failed at line ${LINENO}; see output above"' ERR

TEMP_DIRS=()
ESP_MNT=""
ESP_DEV=""
ESP_MOUNTED_BY_US=0

cleanup() {
    local d
    if (( ESP_MOUNTED_BY_US == 1 )) && [[ -n "${ESP_MNT}" ]]; then
        umount "${ESP_MNT}" 2>/dev/null || true
    fi
    if (( ${#TEMP_DIRS[@]} > 0 )); then
        for d in "${TEMP_DIRS[@]}"; do
            if [[ -n "${d}" && -d "${d}" ]]; then
                rm -rf "${d}" 2>/dev/null || true
            fi
        done
    fi
}
trap cleanup EXIT

card=''
idle_governor=0
rebar_selector=8
no_efi=0
efi_only=0
repo_efi=0
no_codec=0
tpc=0
tpc68=0
tpc_plan=''
allow_single_gpu_tpc=0
fb_20g=0
dry_run=0
efi_override=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --card)
            card="${2:?--card needs cmp50hx}"
            [[ "${card}" == cmp50hx ]] \
                || die "unknown card: ${card} (supported: cmp50hx)"
            shift 2
            ;;
        --idle-governor)
            idle_governor=1
            shift
            ;;
        --rebar-32g)
            rebar_selector=9
            shift
            ;;
        --tpc)
            tpc=1
            shift
            ;;
        --tpc68)
            tpc68=1
            shift
            ;;
        --tpc-plan)
            tpc_plan="${2:?--tpc-plan needs a file path}"
            shift 2
            ;;
        --allow-single-gpu-tpc)
            allow_single_gpu_tpc=1
            shift
            ;;
        --repo-efi)
            repo_efi=1
            shift
            ;;
        --efi-file)
            efi_override="${2:?--efi-file needs a file path}"
            shift 2
            ;;
        --no-codec)
            no_codec=1
            shift
            ;;
        --no-efi)
            no_efi=1
            shift
            ;;
        --efi-only)
            efi_only=1
            shift
            ;;
        --fb-20g)
            fb_20g=1
            shift
            ;;
        --dry-run)
            dry_run=1
            shift
            ;;
        -h|--help)
            awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' \
                "${BASH_SOURCE[0]}"
            exit 0
            ;;
        *)
            die "unknown argument: $1 (use --help for supported options)"
            ;;
    esac
done

if (( no_efi == 1 && efi_only == 1 )); then
    die "--no-efi and --efi-only cannot be combined"
fi
if (( no_efi == 1 && repo_efi == 1 )); then
    die "--repo-efi requires EFI deployment; remove --no-efi"
fi
if (( no_efi == 1 && (tpc == 1 || fb_20g == 1 || allow_single_gpu_tpc == 1 || tpc68 == 1) )); then
    die "--tpc, --tpc68, --fb-20g and --allow-single-gpu-tpc require EFI deployment; remove --no-efi"
fi
if (( no_efi == 1 )) && [[ -n "${tpc_plan}" ]]; then
    die "--tpc-plan requires EFI deployment; remove --no-efi"
fi
if (( tpc68 == 1 && repo_efi == 1 )); then
    die "--tpc68 uses the NVUU rc7 two-pass FLR path; remove --repo-efi (the repository EFI has no whole-GPC FLR)"
fi
if (( repo_efi == 1 )) && [[ -n "${tpc_plan}" ]]; then
    die "--tpc-plan uses the NVUU rc7 per-card path; remove --repo-efi"
fi
if (( tpc68 == 1 )) && [[ -n "${tpc_plan}" ]]; then
    die "--tpc-plan and --tpc68 are mutually exclusive"
fi
if [[ -n "${tpc_plan}" ]]; then
    [[ -f "${tpc_plan}" && -r "${tpc_plan}" ]] \
        || die "--tpc-plan file not found or unreadable: ${tpc_plan}"
    tpc_plan="$(readlink -f "${tpc_plan}" 2>/dev/null || printf '%s' "${tpc_plan}")"
fi
if (( tpc68 == 1 )) || [[ -n "${tpc_plan}" ]]; then
    nvuu_version="${nvuu_rc7_version}"
    nvuu_zip_name="nv-uefi-unlocker-${nvuu_version}.zip"
    nvuu_url="https://github.com/physicsdolphin/nv-uefi-unlocker/releases/download/${nvuu_version}/${nvuu_zip_name}"
    nvuu_sha256="${nvuu_rc7_sha256}"
fi
if (( efi_only == 1 && rebar_selector == 9 )); then
    die "--rebar-32g only applies to a Linux stack install (drop --efi-only)"
fi
if (( allow_single_gpu_tpc == 1 && (tpc == 0 || repo_efi == 0) )); then
    die "--allow-single-gpu-tpc requires --repo-efi --tpc"
fi
if [[ -n "${efi_override}" ]]; then
    (( repo_efi == 1 )) || die "--efi-file requires --repo-efi"
    [[ -f "${efi_override}" ]] || die "EFI file not found: ${efi_override}"
    efi_override="$(readlink -f "${efi_override}" 2>/dev/null || echo "${efi_override}")"
fi
[[ "${install_dir}" == /* && "${install_dir}" != "/" ]] \
    || die "CMP_INSTALL_DIR must be an absolute non-root path (got '${install_dir}')"

if (( dry_run == 1 )); then
    display_repo="${local_repo_dir:-${script_dir:-.}}"
    log "dry run: no files, packages, ESP or boot entries will be changed"
    if (( efi_only == 0 )); then
        printf '+ Linux kernel/user-space stack: patched NVIDIA %s modules, Gen3 trainer, idle governor, tuning, initramfs\n' "${driver_version}"
        if (( rebar_selector == 9 )); then
            printf '+ BAR1 selector 9 (32 GiB)\n'
        fi
    fi
    if (( no_efi == 0 )); then
        if (( repo_efi == 1 )); then
            if (( tpc == 1 )); then
                printf '+ python3 %q\n' "${display_repo}/linux-gen3/cmp50hx-tpc-diag.py"
                if [[ -n "${efi_override}" ]]; then
                    printf '+ install prebuilt/signed %q -> ESP:EFI/50HX/%s\n' "${efi_override}" "${repo_efi_name}"
                else
                    printf '+ (cd %q && bash ./build.sh --tpc58)\n' "${display_repo}/efi-unlock"
                    printf '+ install %q -> ESP:EFI/50HX/%s\n' "${display_repo}/efi-unlock/${repo_tpc_efi_name}" "${repo_efi_name}"
                fi
            else
                if [[ -n "${efi_override}" ]]; then
                    printf '+ install prebuilt/signed %q -> ESP:EFI/50HX/%s\n' "${efi_override}" "${repo_efi_name}"
                else
                    printf '+ (cd %q && bash ./build.sh)\n' "${display_repo}/efi-unlock"
                    printf '+ install %q -> ESP:EFI/50HX/%s\n' "${display_repo}/efi-unlock/${repo_efi_name}" "${repo_efi_name}"
                fi
            fi
            printf '+ efibootmgr: create/replace "%s" -> \\EFI\\50HX\\%s, first in BootOrder, BootNext\n' "${repo_boot_label}" "${repo_efi_name}"
            if (( no_codec == 0 )); then
                printf '  (codec+RT stage skipped: --repo-efi does not provide NVUU all-gates)\n'
            fi
        else
            if [[ -n "${CMP_NVUU_ZIP:-}" ]]; then
                printf '+ NVUU package: %s (SHA-256 verified)\n' "${CMP_NVUU_ZIP}"
            else
                printf '+ download NVUU %s: %s (SHA-256 verified)\n' "${nvuu_version}" "${nvuu_url}"
            fi
            printf '+ generate TU10x all-gates NVUU layout in %q using %q\n' "${install_dir}/cache/nvuu" "${display_repo}/efi-unlock/blobs/gsp_rm_boot_dbg.bin"
            printf '+ deploy NVUU EFI/assets to ESP root and EFI/50HX/%s\n' "${nvuu_efi_name}"
            if [[ -n "${tpc_plan}" ]]; then
                plan_rows="$(python3 "${display_repo}/linux-gen3/tpc_plan.py" emit "${tpc_plan}")" \
                    || die "invalid --tpc-plan file: ${tpc_plan}"
                printf '+ per-card NVUU rc7 plan: %s\n' "${tpc_plan}"
                while IFS=$'\t' read -r plan_bdf plan_gpc plan_tpc; do
                    [[ -n "${plan_bdf}" ]] || continue
                    printf '+   [%s] select_bdf=%s tpc_unlock=%s' \
                        "${plan_bdf}" "${plan_bdf}" "${plan_tpc}"
                    if [[ "${plan_gpc}" != "-" ]]; then
                        printf ' gpc_unlock=%s' "${plan_gpc}"
                    fi
                    printf '\n'
                done <<< "${plan_rows}"
                printf '+ one BDF-pinned NVUU pass per card (tx.ini, t2.ini..) with patched rc7 copies;\n'
                printf '+   each pass chains to the next; the last chains to codec+RT (or shim with --no-codec)\n'
                if (( fb_20g == 1 )); then
                    printf '+ every pass config: fb_gb = 20\n'
                fi
            elif (( tpc68 == 1 )); then
                printf '+ python3 %q --tpc68-config  (read-only; needs a stock/locked boot)\n' "${display_repo}/linux-gen3/cmp50hx-tpc-diag.py"
                printf '+ tx.ini: gpc_unlock + explicit tpc_unlock list from the diagnostic (whole-GPC two-pass FLR)\n'
                printf '+ multi-GPU: pass-2 patched NVUU (reads \\t2.ini, tpc_unlock=all-off) chained before the codec stage\n'
            elif (( fb_20g == 1 )); then
                printf '+ tx.ini: tpc_unlock = all-off, quadro = false, fb_gb = 20\n'
            else
                printf '+ tx.ini: tpc_unlock = all-off, quadro = false\n'
            fi
            if (( no_codec == 1 )); then
                printf '+ final chain_target = %s (codec+RT disabled by --no-codec)\n' "${shim_chain_target}"
            else
                printf '+ build/install codec-fuse/50HXCODEC.EFI -> ESP:EFI/50HX/%s\n' "${codec_efi_name}"
                if [[ -n "${tpc_plan}" ]]; then
                    printf '+ final chain_target = %s (after the per-card passes)\n' "${codec_chain_target}"
                else
                    printf '+ tx.ini: chain_target = %s\n' "${codec_chain_target}"
                fi
            fi
            printf '+ efibootmgr: create/replace "%s" -> \\EFI\\50HX\\%s, first in BootOrder, BootNext\n' "${nvuu_boot_label}" "${nvuu_efi_name}"
        fi
    fi
    log "dry run complete"
    exit 0
fi

[[ ${EUID} -eq 0 ]] || die "run as root (sudo)"
[[ -r /etc/os-release ]] || die "cannot read /etc/os-release"
# shellcheck disable=SC1091
. /etc/os-release
case " ${ID:-} ${ID_LIKE:-} " in
    *" ubuntu "*|*" debian "*|*" linuxmint "*) ;;
    *) die "only Ubuntu/Debian and their derivatives are supported (this system is ${ID:-unknown})" ;;
esac

# --- 1. detect the card(s) ---------------------------------------------------

pci_device="0x1e09"
gpu_count=0
cmp_subsystem=''
for dev in /sys/bus/pci/devices/*/; do
    [[ -r "${dev}vendor" && -r "${dev}device" ]] || continue
    read -r vendor < "${dev}vendor"
    read -r device < "${dev}device"
    [[ "${vendor}" == "0x10de" && "${device}" == "${pci_device}" ]] || continue
    gpu_count=$((gpu_count + 1))
    if [[ -z "${cmp_subsystem}" ]]; then
        read -r sv < "${dev}subsystem_vendor"
        read -r sd < "${dev}subsystem_device"
        cmp_subsystem="${sv}:${sd}"
    fi
done

if (( efi_only == 0 )); then
    if [[ -n "${card}" ]]; then
        log "card forced by --card: ${card}"
    elif (( gpu_count > 0 )); then
        card=cmp50hx
        log "detected ${gpu_count} CMP 50HX card(s) (${pci_device})"
    else
        die "no CMP 50HX (10de:1e09) found on the PCI bus; use --card to force"
    fi
    [[ -n "${cmp_subsystem}" ]] || die "no card with device ${pci_device} found on the PCI bus"
    case "${cmp_subsystem}" in
        0x10de:0x1554|0x1462:0x371f)
            log "found CMP 50HX 10de:1e09 subsystem ${cmp_subsystem} (tested board)" ;;
        *)
            log "WARNING: subsystem ${cmp_subsystem} is not a tested board (tested: 10de:1554, 1462:371f); continuing" ;;
    esac

    if [[ -d /sys/firmware/efi ]] && command -v mokutil >/dev/null 2>&1 \
            && mokutil --sb-state 2>/dev/null | grep -q 'Secure Boot enabled'; then
        log "WARNING: Secure Boot is enabled; the unsigned patched module will most likely not load."
        log "         Disable Secure Boot in firmware setup, or sign the module with your own MOK."
    fi
    old_version="$(modinfo -F version nvidia 2>/dev/null || true)"
    if [[ -n "${old_version}" && "${old_version}" != "${driver_version}" ]]; then
        log "note: driver ${old_version} is installed; it is replaced by ${driver_version}, reboot to switch fully"
    fi
else
    card="${card:-cmp50hx}"
    if (( gpu_count == 0 )); then
        log "WARNING: no CMP 50HX (10de:1e09) visible; --efi-only continues"
    else
        log "efi-only: found ${gpu_count} CMP 50HX card(s) (${pci_device})"
    fi
fi

# --- 2. packages ------------------------------------------------------------

export DEBIAN_FRONTEND=noninteractive
if (( efi_only == 0 )); then
    log "installing build tools and kernel headers"
    apt-get update -y
    pkgs=(build-essential curl patch xz-utils kmod binutils ca-certificates mokutil lsb-release python3 pciutils)
    if (( no_efi == 0 )); then
        pkgs+=(gnu-efi efibootmgr unzip util-linux)
    fi
    apt-get install -y "${pkgs[@]}"
    apt-get install -y "linux-headers-${krel}" \
        || die "no linux-headers package for kernel ${krel}; install the matching headers first"
else
    need=0
    for cmd in curl unzip python3 gcc ld objcopy tar sha256sum efibootmgr mokutil lspci; do
        command -v "${cmd}" >/dev/null 2>&1 || need=1
    done
    if [[ ! -d /usr/include/efi || ! -f /usr/lib/crt0-efi-x86_64.o ]]; then
        need=1
    fi
    if (( need == 1 )); then
        log "installing EFI/NVUU dependencies"
        apt-get update -y
        apt-get install -y ca-certificates curl unzip python3 build-essential binutils gnu-efi efibootmgr mokutil pciutils util-linux
    else
        log "EFI/NVUU dependencies already installed"
    fi
fi

# --- 3. stage this repository ------------------------------------------------

ts="$(date -u +%Y%m%dT%H%M%SZ)"
old_install_dir=""

if (( efi_only == 0 )); then
    if [[ -n "${local_repo_dir}" ]]; then
        local_repo_dir="$(readlink -f "${local_repo_dir}" 2>/dev/null || echo "${local_repo_dir}")"
        if [[ "${local_repo_dir}" == "${install_dir}" || "${local_repo_dir}" == "${install_dir}/"* ]]; then
            stage_src="$(mktemp -d)"
            TEMP_DIRS+=("${stage_src}")
            (cd "${local_repo_dir}" && tar \
                --exclude='./cache' --exclude='./artifacts' --exclude='./backups' --exclude='./logs' \
                -cf - .) | tar -C "${stage_src}" -xf -
            local_repo_dir="${stage_src}"
        fi
    fi
    if [[ -d "${install_dir}" ]]; then
        mv "${install_dir}" "${install_dir}.old-${ts}"
        old_install_dir="${install_dir}.old-${ts}"
    fi
    mkdir -p "${install_dir}/logs" "${install_dir}/cache" "${install_dir}/artifacts" "${install_dir}/backups"
else
    mkdir -p "${install_dir}/logs" "${install_dir}/cache"
fi

exec 3>&1 4>&2
exec > >(tee -a "${install_dir}/logs/install-${ts}.log") 2>&1
if (( efi_only == 0 )); then
    log "CMP 50HX full install start: card ${card}, driver ${driver_version}, kernel ${krel}, subsystem ${cmp_subsystem}, gpus=${gpu_count}"
else
    log "CMP 50HX EFI/NVUU/codec+RT install start (--efi-only), gpus=${gpu_count}"
fi

if [[ -n "${old_install_dir}" ]]; then
    for keep in cache artifacts backups; do
        if [[ -e "${old_install_dir}/${keep}" ]]; then
            rm -rf "${install_dir:?}/${keep}"
            mv "${old_install_dir}/${keep}" "${install_dir}/${keep}"
        fi
    done
    rm -rf "${old_install_dir}"
fi

if (( efi_only == 0 )); then
    if [[ -n "${local_repo_dir}" ]]; then
        [[ -f "${local_repo_dir}/build.sh" ]] \
            || die "local repository dir ${local_repo_dir} has no build.sh"
        log "using local repository tree from ${local_repo_dir}"
        cp -a "${local_repo_dir}/." "${install_dir}/"
    else
        repo_tar="$(mktemp)"
        log "downloading repository"
        curl -fsSL --retry 3 -o "${repo_tar}" "${repo_tarball}"
        tar -xzf "${repo_tar}" -C "${install_dir}" --strip-components=1
        rm -f "${repo_tar}"
    fi
    repo_root="${install_dir}"
    [[ -f "${repo_root}/build.sh" ]] || die "repository layout broken: build.sh missing"
else
    if [[ -n "${local_repo_dir}" ]]; then
        repo_root="$(readlink -f "${local_repo_dir}" 2>/dev/null || echo "${local_repo_dir}")"
        log "using local repository tree from ${repo_root} (--efi-only)"
    else
        efi_tmp="$(mktemp -d)"
        TEMP_DIRS+=("${efi_tmp}")
        repo_tar="${efi_tmp}/repo.tar.gz"
        log "downloading repository for EFI/NVUU stage"
        curl -fsSL --retry 3 -o "${repo_tar}" "${repo_tarball}"
        mkdir -p "${efi_tmp}/repo"
        tar -xzf "${repo_tar}" -C "${efi_tmp}/repo" --strip-components=1
        rm -f "${repo_tar}"
        repo_root="${efi_tmp}/repo"
    fi
    [[ -f "${repo_root}/build.sh" ]] || die "repository layout broken: build.sh missing"
fi

# --- 4. EFI / NVUU / codec helpers ------------------------------------------

find_esp() {
    local d
    if [[ -n "${CMP_ESP_DIR:-}" && -d "${CMP_ESP_DIR}" ]]; then
        printf '%s\n' "${CMP_ESP_DIR}"
        return 0
    fi
    for d in /boot/efi /boot /efi; do
        if mountpoint -q "${d}" 2>/dev/null && findmnt -n -o FSTYPE "${d}" 2>/dev/null | grep -qi vfat; then
            printf '%s\n' "${d}"
            return 0
        fi
    done
    while IFS= read -r d; do
        if [[ -n "${d}" && -d "${d}/EFI" ]]; then
            printf '%s\n' "${d}"
            return 0
        fi
    done < <(findmnt -rn -t vfat -o TARGET 2>/dev/null || true)
    return 1
}

ensure_esp() {
    if ESP_MNT="$(find_esp)"; then
        log "ESP found at ${ESP_MNT}"
    else
        local esp_part
        ESP_MNT="/tmp/cmp50hx-esp"
        mkdir -p "${ESP_MNT}"
        esp_part="$(lsblk -rno PATH,PARTTYPE 2>/dev/null | awk '$2=="c12a7328-f81f-11d2-ba4b-00a0c93ec93b"{print $1; exit}' || true)"
        [[ -n "${esp_part}" ]] || die "no mounted ESP and no GPT ESP partition found"
        mount -t vfat "${esp_part}" "${ESP_MNT}" || die "failed to mount ${esp_part}"
        ESP_MOUNTED_BY_US=1
        log "mounted ${esp_part} at ${ESP_MNT}"
    fi
    ESP_DEV="$(findmnt -n -o SOURCE "${ESP_MNT}" 2>/dev/null | head -1 || true)"
}

list_boot_ids() {
    local label="$1" line id text
    while IFS= read -r line; do
        if [[ "${line}" =~ ^Boot([0-9A-F]{4})\*?[[:space:]]+(.*)$ ]]; then
            id="${BASH_REMATCH[1]}"
            text="${BASH_REMATCH[2]}"
            # efibootmgr separates the label from the file path with a TAB
            # ("Boot0006* label<TAB>HD(...)"); strip it or no entry ever matches.
            text="${text%%$'\t'*}"
            if [[ "${text}" == "${label}" ]]; then
                printf '%s\n' "${id}"
            fi
        fi
    done < <(efibootmgr 2>/dev/null || true)
}

create_boot_entry() {
    local label="$1" relpath="$2" load_options="${3:-}"
    if [[ "${CMP_SKIP_BOOT_ENTRY:-0}" == "1" ]]; then
        log "TEST MODE: skipping efibootmgr for '${label}' -> ${relpath}"
        return 0
    fi
    command -v efibootmgr >/dev/null 2>&1 || die "efibootmgr not found"
    [[ -d /sys/firmware/efi/efivars ]] || die "efivars not mounted; cannot manage UEFI boot entries"
    [[ -n "${ESP_DEV}" ]] || die "cannot determine ESP partition device for ${ESP_MNT}"
    local part disk partnum id rest disk_name
    part="$(readlink -f "${ESP_DEV}" 2>/dev/null || echo "${ESP_DEV}")"
    disk_name="$(lsblk -no PKNAME "${part}" 2>/dev/null | head -1 || true)"
    disk="/dev/${disk_name}"
    partnum="$(lsblk -no PARTN "${part}" 2>/dev/null | head -1 || true)"
    if [[ -z "${partnum}" && -r "/sys/class/block/${part##*/}/partition" ]]; then
        partnum="$(cat "/sys/class/block/${part##*/}/partition")"
    fi
    [[ -b "${disk}" && -n "${partnum}" ]] \
        || die "could not derive disk/partition from ${part} (disk=${disk}, partition=${partnum})"
    while IFS= read -r id; do
        [[ -n "${id}" ]] && efibootmgr -q -B -b "${id}" || true
    done < <(list_boot_ids "${label}")
    local args=(-c -d "${disk}" -p "${partnum}" -L "${label}" -l "${relpath}")
    if [[ -n "${load_options}" ]]; then
        args+=(-u "${load_options}")
    fi
    efibootmgr "${args[@]}" >/dev/null
    id="$(list_boot_ids "${label}" | tail -1)"
    [[ -n "${id}" ]] || die "efibootmgr failed to create boot entry '${label}'"
    rest="$(efibootmgr | sed -nE 's/^BootOrder: //p' | tr ',' '\n' | grep -v "^${id}$" | tr '\n' ',' | sed 's/,$//')"
    if [[ -n "${rest}" ]]; then
        efibootmgr -q -o "${id},${rest}"
    else
        efibootmgr -q -o "${id}"
    fi
    efibootmgr -q -n "${id}"
    log "boot entry Boot${id} '${label}' -> ${relpath} created, first in BootOrder, BootNext=${id}"
}

tx_ini_edit() {
    local tx="$1"
    shift
    python3 - "$tx" "$@" <<'PY'
import re
import sys
from pathlib import Path

path = Path(sys.argv[1])
args = sys.argv[2:]
if not args:
    raise SystemExit(0)
mode = args[0]
values = args[1:]
if not path.is_file():
    if mode == "revert_codec":
        raise SystemExit(0)
    raise SystemExit(f"missing {path}")
data = path.read_bytes()
eol = b"\r\n" if b"\r\n" in data else b"\n"
codec_target = rb"\EFI\50HX\50HXUNLK-CODEC.EFI"
shim_target = rb"\EFI\ubuntu\shimx64.efi"


def set_value(raw, key, value, only_if_missing=False):
    keyb = key.encode()
    valb = value.encode()
    pat = re.compile(rb"(?m)^" + re.escape(keyb) + rb"[ \t]*=[ \t]*[^\r\n]*")
    if pat.search(raw):
        if only_if_missing:
            return raw
        return pat.sub(lambda _m: keyb + b" = " + valb, raw, count=1)
    if raw and not raw.endswith((b"\n", b"\r")):
        raw += eol
    return raw + keyb + b" = " + valb + eol


if mode == "set":
    for item in values:
        key, value = item.split("=", 1)
        data = set_value(data, key, value)
elif mode == "ensure":
    for item in values:
        key, value = item.split("=", 1)
        data = set_value(data, key, value, only_if_missing=True)
elif mode == "revert_codec":
    pat = re.compile(rb"(?m)^chain_target[ \t]*=[ \t]*([^\r\n]*)")
    match = pat.search(data)
    if match and match.group(1) == codec_target:
        data = pat.sub(lambda _m: b"chain_target = " + shim_target, data, count=1)
else:
    raise SystemExit(f"unknown tx.ini mode: {mode}")
path.write_bytes(data)
PY
}

prepare_nvuu() {
    local nvuu_cache="${install_dir}/cache/nvuu"
    local zip pkg gen work log_file proven
    mkdir -p "${nvuu_cache}"
    zip="${nvuu_cache}/${nvuu_zip_name}"
    if [[ -n "${CMP_NVUU_ZIP:-}" ]]; then
        zip="$(readlink -f "${CMP_NVUU_ZIP}" 2>/dev/null || echo "${CMP_NVUU_ZIP}")"
        [[ -f "${zip}" ]] || die "CMP_NVUU_ZIP not found: ${CMP_NVUU_ZIP}"
    elif [[ ! -f "${zip}" ]]; then
        log "downloading NVUU ${nvuu_version} release archive"
        curl -fL --retry 3 --show-error -o "${zip}.part" "${nvuu_url}"
        mv "${zip}.part" "${zip}"
    fi
    printf '%s  %s\n' "${nvuu_sha256}" "${zip}" | sha256sum -c - >/dev/null \
        || die "NVUU archive SHA-256 mismatch: ${zip} (expected ${nvuu_sha256})"

    pkg="${nvuu_cache}/pkg"
    rm -rf "${pkg}"
    mkdir -p "${pkg}"
    unzip -q "${zip}" -d "${pkg}"
    [[ -f "${pkg}/make-usbroot.sh" && -f "${pkg}/assets-x86_64-linux" \
        && -f "${pkg}/EFI/BOOT/BOOTX64.EFI" ]] \
        || die "NVUU archive layout is incomplete"
    chmod +x "${pkg}/make-usbroot.sh" "${pkg}/assets-x86_64-linux"
    # Work around an NVUU generator bug (present in rc6 and rc7): local_gpu_rows() feeds the
    # first four characters of nvidia-smi stdout into family_of_dev(); with
    # no usable GPU, nvidia-smi prints "No devices were found" (stdout), so
    # the device id becomes "node" and generation dies with
    # '0xnode: value too great for base'. Skip non-hex device ids instead;
    # the lspci fallback then enumerates the card correctly.
    python3 - "${pkg}/make-usbroot.sh" <<'PYEOF' \
        || die "failed to patch NVUU make-usbroot.sh for dead-GPU hosts"
import sys
from pathlib import Path
p = Path(sys.argv[1])
s = p.read_text()
old = '            [ "${#dev}" -eq 4 ] || continue\n'
new = old + '            case "$dev" in *[!0-9a-f]*) continue ;; esac\n'
if old not in s:
    sys.exit("make-usbroot.sh: expected device-id guard anchor not found")
p.write_text(s.replace(old, new, 1))
PYEOF

    gen="${nvuu_cache}/usbroot"
    work="${nvuu_cache}/inputs"
    rm -rf "${gen}"
    mkdir -p "${gen}" "${work}"
    proven="${repo_root}/efi-unlock/blobs/gsp_rm_boot_dbg.bin"
    [[ -f "${proven}" ]] || die "missing GSP boot blob: ${proven}"
    log_file="${install_dir}/logs/nvuu-${ts}.log"
    log "generating TU10x NVUU all-gates layout with pinned inputs (log: ${log_file})"
    if ! (
        cd "${pkg}"
        bash ./make-usbroot.sh \
            --family tu10x --tu10x-payload all-gates \
            --out "${gen}" --work "${work}" \
            --assets "${pkg}/assets-x86_64-linux" \
            --boot-efi "${pkg}/EFI/BOOT/BOOTX64.EFI" \
            --proven-blob "${proven}" \
            --skip-gsp-check --no-install-prompt \
            --auto-run 5 --quiet \
            --chain-target "${shim_chain_target}"
    ) >"${log_file}" 2>&1; then
        tail -80 "${log_file}" >&2 || true
        die "NVUU layout generation failed; see ${log_file}"
    fi
    tail -8 "${log_file}" || true
    [[ -s "${gen}/EFI/BOOT/BOOTX64.EFI" && -s "${gen}/tx.ini" ]] \
        || die "NVUU generation produced an incomplete layout"
    NVUU_GEN_DIR="${gen}"
}

# NVUU leaves the FEAT/FLOORSWEEP PLM gates all-open (0xFFFFFFFF). Only the
# patch-11 driver accepts that handoff (cmp50_preunlocked_handoff module
# parameter, set to 1 in /etc/modprobe.d/cmp50hx-unlock.conf by the full
# installer); older builds (patches 01-10) fail GSP-RM init after an NVUU
# boot ("SIGNED_EXACT_STATE_MISMATCH" / "Cannot initialize GSP firmware
# RM") and the GPU disappears from the OS. Refuse to switch the boot entry
# to NVUU until the installed stack can actually consume it.
# CMP_SKIP_BOOT_ENTRY=1 (fake-ESP tests) bypasses this check.
check_nvuu_driver_stack() {
    [[ "${CMP_SKIP_BOOT_ENTRY:-0}" == "1" ]] && return 0
    local mod_path
    mod_path="$(modinfo -n nvidia 2>/dev/null || true)"
    [[ -n "${mod_path}" && -f "${mod_path}" ]] \
        || die "NVUU EFI needs the patched nvidia module (patch 11) but none is installed for kernel ${krel}; run the full installer without --efi-only first"
    modinfo -p nvidia 2>/dev/null | grep -q '^cmp50_preunlocked_handoff' \
        || die "installed nvidia module (${mod_path}) lacks patch 11 (cmp50_preunlocked_handoff); an NVUU boot would leave the GPU unusable by the driver. Rebuild the modules with the full installer (no --efi-only)"
    grep -qs 'cmp50_preunlocked_handoff=1' /etc/modprobe.d/cmp50hx-unlock.conf \
        || die "cmp50_preunlocked_handoff=1 is not set in /etc/modprobe.d/cmp50hx-unlock.conf; an NVUU boot would leave the GPU unusable by the driver. Run the full installer (no --efi-only) so it writes the modprobe options"
    log "NVUU driver stack check PASS: patch 11 present and cmp50_preunlocked_handoff=1"
}

install_nvuu() {
    local gen backup marker ext
    local plan_backup cfg_name efi_name chain_target next_no next_efi idx
    local plan_bdf plan_gpc plan_tpc tpc_plan_raw
    local -a plan_bdfs=() plan_gpcs=() plan_tpcs=()
    if [[ -n "${tpc_plan}" ]]; then
        command -v python3 >/dev/null 2>&1 \
            || die "python3 is required for --tpc-plan"
        python3 "${repo_root}/linux-gen3/tpc_plan.py" validate \
            --cover-system "${tpc_plan}" >/dev/null \
            || die "TPC plan validation failed (syntax/coverage): ${tpc_plan}"
        tpc_plan_raw="$(python3 "${repo_root}/linux-gen3/tpc_plan.py" \
            emit "${tpc_plan}")" \
            || die "could not emit TPC plan: ${tpc_plan}"
        while IFS=$'\t' read -r plan_bdf plan_gpc plan_tpc; do
            [[ -n "${plan_bdf}" ]] || continue
            plan_bdfs+=("${plan_bdf}")
            plan_gpcs+=("${plan_gpc}")
            plan_tpcs+=("${plan_tpc}")
        done <<< "${tpc_plan_raw}"
        (( ${#plan_bdfs[@]} >= 1 && ${#plan_bdfs[@]} <= 9 )) \
            || die "TPC plan must contain 1..9 card sections"
        log "TPC plan validated: ${#plan_bdfs[@]} BDF-pinned pass(es) from ${tpc_plan}"
    fi
    check_nvuu_driver_stack
    prepare_nvuu
    gen="${NVUU_GEN_DIR}"
    ensure_esp

    backup="${install_dir}/backups/nvuu-markers-${ts}"
    for marker in i_know_what_i_am_doing.txt tx-quiet.txt tx-ultrafast.txt \
                  chain-target.txt tx-quadro.txt tx-no-quadro.txt; do
        if [[ -f "${ESP_MNT}/${marker}" ]]; then
            mkdir -p "${backup}"
            mv "${ESP_MNT}/${marker}" "${backup}/${marker}"
            log "moved conflicting NVUU marker ${marker} -> ${backup}/"
        fi
    done
    shopt -s nullglob
    for marker in "${ESP_MNT}"/tx-tpc*.txt; do
        if [[ -f "${marker}" ]]; then
            mkdir -p "${backup}"
            mv "${marker}" "${backup}/$(basename "${marker}")"
            log "moved conflicting NVUU marker $(basename "${marker}") -> ${backup}/"
        fi
    done
    shopt -u nullglob

    install -d "${ESP_MNT}/EFI/50HX"
    for ext in "${gen}"/*; do
        [[ -f "${ext}" ]] || continue
        if [[ "$(basename "${ext}")" == "tx.ini" ]]; then
            continue
        fi
        cp -f "${ext}" "${ESP_MNT}/$(basename "${ext}")"
    done
    install -m 0644 "${gen}/EFI/BOOT/BOOTX64.EFI" "${ESP_MNT}/EFI/50HX/${nvuu_efi_name}"
    cmp -s "${gen}/EFI/BOOT/BOOTX64.EFI" "${ESP_MNT}/EFI/50HX/${nvuu_efi_name}" \
        || die "NVUU EFI copy verification failed"
    if [[ ! -f "${ESP_MNT}/tx.ini" ]]; then
        cp -f "${gen}/tx.ini" "${ESP_MNT}/tx.ini"
    fi
    if [[ -n "${tpc_plan}" ]]; then
        # Per-card configurations (including tx.ini) are written in the plan
        # block after the codec EFI is built; do not touch tx.ini here.
        :
    elif (( tpc68 == 1 )); then
        tx_ini_edit "${ESP_MNT}/tx.ini" ensure "i_know_what_i_am_doing=5" "output=quiet"
        # Whole-GPC two-pass FLR (NVUU rc7): the explicit TPC list comes from
        # the read-only diagnostic of a stock/locked boot and names every TPC
        # of the whole-disabled GPC(s) plus the healthy [OFF] TPCs elsewhere.
        # One tx.ini list cannot describe per-card cut maps, so on multi-GPU
        # hosts pass 1 (this config) FLRs the target card and leaves the
        # others SS-only; the pass-2 block below then applies healthy
        # all-off to every card (docs/TPC68.md).
        local tpc68_cfg
        tpc68_cfg="$(python3 "${repo_root}/linux-gen3/cmp50hx-tpc-diag.py" --tpc68-config)" \
            || die "TPC68 config generation failed (see diagnostic message above); generate it from a stock/locked boot (no NVUU unlock applied yet)"
        log "tx.ini TPC68 lines from diagnostic: ${tpc68_cfg//$'\n'/; }"
        tx_ini_edit "${ESP_MNT}/tx.ini" set \
            "tpc_unlock=$(printf '%s\n' "${tpc68_cfg}" | sed -n 's/^tpc_unlock = //p')" \
            "gpc_unlock=$(printf '%s\n' "${tpc68_cfg}" | sed -n 's/^gpc_unlock = //p')" \
            "quadro=false"
    else
        tx_ini_edit "${ESP_MNT}/tx.ini" ensure "i_know_what_i_am_doing=5" "output=quiet"
        tx_ini_edit "${ESP_MNT}/tx.ini" set "tpc_unlock=all-off" "quadro=false"
    fi
    if (( fb_20g == 1 )) && [[ -z "${tpc_plan}" ]]; then
        tx_ini_edit "${ESP_MNT}/tx.ini" set "fb_gb=20"
        log "tx.ini: fb_gb = 20 (20 GiB WPR hint)"
    fi

    if (( no_codec == 1 )); then
        tx_ini_edit "${ESP_MNT}/tx.ini" revert_codec
        codec_state="DISABLED (--no-codec)"
    else
        [[ -f "${repo_root}/codec-fuse/codec_clear_efi.c" ]] \
            || die "codec-fuse source missing from ${repo_root}/codec-fuse"
        if [[ ! -f "${ESP_MNT}/tx.ini.bak-pre-codec" ]]; then
            cp -a "${ESP_MNT}/tx.ini" "${ESP_MNT}/tx.ini.bak-pre-codec"
            log "saved pre-codec tx.ini as tx.ini.bak-pre-codec"
        fi
        log "building codec-fuse second-stage EFI (NVDEC/NVENC + RT/TTU)"
        if ! (cd "${repo_root}/codec-fuse" && bash ./build.sh) \
                >"${install_dir}/logs/codec-build-${ts}.log" 2>&1; then
            tail -60 "${install_dir}/logs/codec-build-${ts}.log" >&2 || true
            die "codec-fuse build failed"
        fi
        install -m 0644 "${repo_root}/codec-fuse/50HXCODEC.EFI" \
            "${ESP_MNT}/EFI/50HX/${codec_efi_name}"
        cmp -s "${repo_root}/codec-fuse/50HXCODEC.EFI" \
            "${ESP_MNT}/EFI/50HX/${codec_efi_name}" \
            || die "codec+RT EFI copy verification failed"
        tx_ini_edit "${ESP_MNT}/tx.ini" set "chain_target=${codec_chain_target}"
        codec_state="ENABLED (NVDEC/NVENC + RT/TTU via ${codec_efi_name} chained after NVUU)"
    fi

    if [[ -n "${tpc_plan}" ]]; then
        plan_backup="${install_dir}/backups/tpc-plan-configs-${ts}"
        mkdir -p "${plan_backup}"
        for cfg_name in tx.ini t2.ini t3.ini t4.ini t5.ini t6.ini t7.ini \
                        t8.ini t9.ini; do
            if [[ -f "${ESP_MNT}/${cfg_name}" ]]; then
                cp -a "${ESP_MNT}/${cfg_name}" "${plan_backup}/${cfg_name}"
            fi
        done
        log "backed up previous NVUU pass configs to ${plan_backup}/"
        for (( i=1; i<=${#plan_bdfs[@]}; i++ )); do
            if (( i == 1 )); then
                cfg_name="tx.ini"
                efi_name="${nvuu_efi_name}"
            else
                cfg_name="t${i}.ini"
                efi_name="50HXUNLK-NVUU${i}.EFI"
                log "building per-card NVUU pass ${i} (config path \\\\${cfg_name})"
                python3 - "${gen}/EFI/BOOT/BOOTX64.EFI" \
                    "${ESP_MNT}/EFI/50HX/${efi_name}" "${i}" <<'PYEOF' \
                    || die "NVUU pass-${i} binary patch failed (unexpected rc7 string layout)"
import sys
from pathlib import Path

src_path, out_path, index = sys.argv[1], sys.argv[2], int(sys.argv[3])
src = Path(src_path).read_bytes()
narrow = src.count(b"\\tx.ini")
wide = src.count(b"t\x00x\x00.\x00i\x00n\x00i\x00")
if narrow != 7 or wide != 1:
    sys.exit(f"unexpected tx.ini occurrence counts: narrow={narrow} wide={wide}")
new_ascii = ("\\t%d.ini" % index).encode()
new_wide = ("t\x00%d\x00.\x00i\x00n\x00i\x00" % index).encode()
out = src.replace(b"\\tx.ini", new_ascii).replace(
    b"t\x00x\x00.\x00i\x00n\x00i\x00", new_wide
)
if len(out) != len(src):
    sys.exit("patched binary size changed")
Path(out_path).write_bytes(out)
PYEOF
                chmod 0644 "${ESP_MNT}/EFI/50HX/${efi_name}"
                log "NVUU pass-${i} EFI sha256: $(sha256sum "${ESP_MNT}/EFI/50HX/${efi_name}" | awk '{print $1}')"
            fi
            if (( i < ${#plan_bdfs[@]} )); then
                next_no=$((i + 1))
                next_efi="50HXUNLK-NVUU${next_no}.EFI"
                chain_target="\\EFI\\50HX\\${next_efi}"
            elif (( no_codec == 1 )); then
                chain_target="${shim_chain_target}"
            else
                chain_target="${codec_chain_target}"
            fi
            idx=$((i - 1))
            : > "${ESP_MNT}/${cfg_name}"
            tx_ini_edit "${ESP_MNT}/${cfg_name}" ensure \
                "i_know_what_i_am_doing=5" "output=quiet"
            tx_ini_edit "${ESP_MNT}/${cfg_name}" set \
                "select_bdf=${plan_bdfs[${idx}]}" \
                "tpc_unlock=${plan_tpcs[${idx}]}" \
                "quadro=false" \
                "chain_target=${chain_target}"
            if [[ "${plan_gpcs[${idx}]}" != "-" ]]; then
                tx_ini_edit "${ESP_MNT}/${cfg_name}" set \
                    "gpc_unlock=${plan_gpcs[${idx}]}"
            fi
            if (( fb_20g == 1 )); then
                tx_ini_edit "${ESP_MNT}/${cfg_name}" set "fb_gb=20"
            fi
            log "NVUU pass ${i}: [${plan_bdfs[${idx}]}] select_bdf -> ${cfg_name}; chain_target=${chain_target}"
        done
    fi

    if (( tpc68 == 1 && gpu_count > 1 )); then
        # Pass 2: a byte-patched copy of the same rc7 binary whose embedded
        # config path \tx.ini becomes \t2.ini (same length, incl. the wide
        # occurrence). It reads the generic all-off config below, applies
        # healthy [OFF] unlocks to every card (pass 1 left them SS-only),
        # re-opens the gates for the codec stage, and chains onward.
        # Pass 1's card is already fully unlocked, so its pass-2 plan
        # resolves to no changes. Counts are asserted: an rc7 binary with a
        # different string layout aborts the install instead of deploying a
        # silently wrong patch.
        log "building pass-2 NVUU (config path \\\\t2.ini) for ${gpu_count} GPUs"
        python3 - "${gen}/EFI/BOOT/BOOTX64.EFI" "${ESP_MNT}/EFI/50HX/${nvuu2_efi_name}" <<'PYEOF' \
            || die "NVUU pass-2 binary patch failed (unexpected rc7 string layout)"
import sys
from pathlib import Path

src = Path(sys.argv[1]).read_bytes()
narrow = src.count(b"\\tx.ini")
wide = src.count(b"t\x00x\x00.\x00i\x00n\x00i\x00")
if narrow != 7 or wide != 1:
    sys.exit(f"unexpected tx.ini occurrence counts: narrow={narrow} wide={wide}")
out = src.replace(b"\\tx.ini", b"\\t2.ini").replace(
    b"t\x00x\x00.\x00i\x00n\x00i\x00", b"t\x002\x00.\x00i\x00n\x00i\x00"
)
if len(out) != len(src):
    sys.exit("patched binary size changed")
Path(sys.argv[2]).write_bytes(out)
PYEOF
        chmod 0644 "${ESP_MNT}/EFI/50HX/${nvuu2_efi_name}"
        log "NVUU pass-2 EFI sha256: $(sha256sum "${ESP_MNT}/EFI/50HX/${nvuu2_efi_name}" | awk '{print $1}')"
        : > "${ESP_MNT}/t2.ini"
        tx_ini_edit "${ESP_MNT}/t2.ini" ensure "i_know_what_i_am_doing=5" "output=quiet"
        tx_ini_edit "${ESP_MNT}/t2.ini" set "tpc_unlock=all-off" "quadro=false"
        if (( fb_20g == 1 )); then
            tx_ini_edit "${ESP_MNT}/t2.ini" set "fb_gb=20"
        fi
        if (( no_codec == 1 )); then
            tx_ini_edit "${ESP_MNT}/t2.ini" set "chain_target=${shim_chain_target}"
        else
            tx_ini_edit "${ESP_MNT}/t2.ini" set "chain_target=${codec_chain_target}"
        fi
        tx_ini_edit "${ESP_MNT}/tx.ini" set "chain_target=${nvuu2_chain_target}"
        log "tx.ini chain_target -> pass-2 NVUU; t2.ini chain_target -> ${no_codec:+shim}${no_codec:-codec stage}"
    fi

    sync
    create_boot_entry "${nvuu_boot_label}" "\\EFI\\50HX\\${nvuu_efi_name}" ""
    log "NVUU EFI sha256: $(sha256sum "${ESP_MNT}/EFI/50HX/${nvuu_efi_name}" | awk '{print $1}')"
    if (( no_codec == 0 )); then
        log "codec+RT EFI sha256: $(sha256sum "${ESP_MNT}/EFI/50HX/${codec_efi_name}" | awk '{print $1}')"
    fi
    log "tx.ini chain_target: $(grep -aE '^chain_target' "${ESP_MNT}/tx.ini" | tr -d '\r')"
    efi_state="NVUU ${nvuu_version} TU10x all-gates (${nvuu_efi_name})"
    if (( tpc68 == 1 )); then
        efi_state+=" + whole-GPC two-pass FLR (--tpc68)"
        if (( gpu_count > 1 )); then
            efi_state+=" + pass-2 all-off NVUU (${nvuu2_efi_name})"
        fi
    fi
    if [[ -n "${tpc_plan}" ]]; then
        efi_state+=" + per-card plan (${#plan_bdfs[@]} select_bdf-pinned pass(es))"
    fi
}

install_repo_efi() {
    local efi_src load_opts=""
    if (( tpc == 1 )); then
        if (( gpu_count > 1 )); then
            if (( allow_single_gpu_tpc == 0 )); then
                die "the repository TPC EFI applies TPC only to the first CMP 50HX (found ${gpu_count}). Use the default NVUU installer (omit --repo-efi) for multi-GPU TPC+codec+RT, or pass --allow-single-gpu-tpc to deploy the single-GPU EFI anyway"
            fi
            log "WARNING: deploying the single-GPU repository TPC EFI on ${gpu_count} cards (--allow-single-gpu-tpc)"
        fi
        log "reading current TPC fuse/OPT map (read-only BAR0)"
        python3 "${repo_root}/linux-gen3/cmp50hx-tpc-diag.py" || die "TPC diagnostic failed"
    fi
    if [[ -n "${efi_override}" ]]; then
        efi_src="${efi_override}"
        log "using prebuilt EFI ${efi_src}"
    elif (( tpc == 1 )); then
        (cd "${repo_root}/efi-unlock" && bash ./build.sh --tpc58) \
            || die "repository TPC EFI build failed"
        efi_src="${repo_root}/efi-unlock/${repo_tpc_efi_name}"
    else
        (cd "${repo_root}/efi-unlock" && bash ./build.sh) \
            || die "repository EFI build failed"
        efi_src="${repo_root}/efi-unlock/${repo_efi_name}"
    fi
    [[ -s "${efi_src}" ]] || die "EFI build did not produce ${efi_src}"

    ensure_esp
    install -d "${ESP_MNT}/EFI/50HX"
    install -m 0644 "${efi_src}" "${ESP_MNT}/EFI/50HX/${repo_efi_name}"
    cmp -s "${efi_src}" "${ESP_MNT}/EFI/50HX/${repo_efi_name}" \
        || die "repository EFI copy verification failed"
    if (( fb_20g == 1 )); then
        load_opts="fb=20g"
    fi
    sync
    create_boot_entry "${repo_boot_label}" "\\EFI\\50HX\\${repo_efi_name}" "${load_opts}"
    if (( tpc == 1 )); then
        efi_state="repository TPC58 EFI (${repo_tpc_efi_name} installed as ${repo_efi_name})"
    else
        efi_state="repository standard EFI (${repo_efi_name})"
    fi
    if (( no_codec == 0 )); then
        log "repository EFI does not provide NVUU all-gates; codec+RT stage skipped (use the default NVUU installer for NVDEC/NVENC and RT)"
        codec_state="SKIPPED (--repo-efi: requires NVUU all-gates)"
    else
        codec_state="DISABLED (--repo-efi)"
    fi
}

# --- 5. Linux kernel/user-space stack ---------------------------------------

backup_dir=""
run_file=""
artifact_dir=""
initramfs_state="SKIPPED (--efi-only)"
live_check="SKIPPED (--efi-only)"
gen3_trainer="unchanged (--efi-only)"
governor_state="unchanged (--efi-only)"

if (( efi_only == 0 )); then
    # --- 5a. NVIDIA userland (.run, no kernel module) ------------------------

    run_file="${install_dir}/cache/NVIDIA-Linux-x86_64-${driver_version}.run"
    if [[ ! -f "${run_file}" ]]; then
        log "downloading NVIDIA ${driver_version} .run installer (several hundred MB)"
        curl -fL --retry 3 --show-error -o "${run_file}.part" "${nvidia_run_url}"
        mv "${run_file}.part" "${run_file}"
    fi
    if [[ -n "${nvidia_run_sha256}" ]]; then
        printf '%s  %s\n' "${nvidia_run_sha256}" "${run_file}" | sha256sum -c - \
            || die "NVIDIA .run SHA-256 mismatch"
    else
        log "WARNING: the .run SHA-256 is not pinned in this script; continuing over TLS"
    fi

    log "installing NVIDIA userland (the kernel module comes from this repo, not the .run)"
    sh "${run_file}" --silent --no-kernel-modules --no-dkms --no-backup \
        --no-rebuild-initramfs --no-x-check --no-nouveau-check --skip-module-unload

    if ! find /lib/firmware/nvidia -name 'gsp*.bin' -print -quit 2>/dev/null | grep -q .; then
        log "GSP firmware not present; extracting it from the .run package"
        fw_dir="$(mktemp -d)"
        sh "${run_file}" -x --target "${fw_dir}" >/dev/null
        if [[ -d "${fw_dir}/firmware" ]]; then
            cp -a "${fw_dir}/firmware/." /lib/firmware/
        else
            log "WARNING: no firmware directory inside the .run package"
        fi
        rm -rf "${fw_dir}"
    fi

    # --- 5b. build the patched modules --------------------------------------

    # the patch set is part of the artifact identity: editing a patch must force
    # a rebuild instead of silently reusing modules built from the old sources
    patch_hash="$(cat "${install_dir}/patches/${card}"/*.patch | sha256sum | cut -c1-12)"
    artifact_dir="${install_dir}/artifacts/${driver_version}-${krel}-${patch_hash}"
    if [[ -f "${artifact_dir}/checksums.sha256" ]] \
            && (cd "${artifact_dir}" && sha256sum -c checksums.sha256 >/dev/null 2>&1); then
        log "reusing the previous build in ${artifact_dir}"
    else
        rm -rf "${artifact_dir}"
        log "building the patched ${card} modules for kernel ${krel} (this can take a while)"
        (cd "${install_dir}" && KERNEL_RELEASE="${krel}" \
            CMP_UNLOCK_ARTIFACT_DIR="${artifact_dir}" bash build.sh --card "${card}")
    fi

    # --- 5c. install the modules --------------------------------------------

    backup_dir="${install_dir}/backups/modules-${ts}"
    dest_dir="/lib/modules/${krel}/updates"
    for mod in nvidia nvidia-uvm nvidia-modeset nvidia-drm nvidia-peermem; do
        path="$(modinfo -n "${mod}" 2>/dev/null || true)"
        [[ -n "${path}" && -f "${path}" ]] || continue
        if [[ "${path}" == "${dest_dir}/${mod}.ko" ]]; then
            # Previous build already lives at the destination: back it up
            # before overwriting, or a driver rollback becomes impossible.
            mkdir -p "${backup_dir}$(dirname "${path}")"
            cp -a "${path}" "${backup_dir}${path}"
            log "backed up ${path} (previous build at destination)"
            continue
        fi
        mkdir -p "${backup_dir}$(dirname "${path}")"
        case "${path}" in
            "${dest_dir}"/*)
                mv "${path}" "${backup_dir}${path}"
                log "moved ${path} aside (inside updates/, it would shadow the new module)" ;;
            *)
                cp -a "${path}" "${backup_dir}${path}"
                log "backed up ${path}" ;;
        esac
    done
    [[ -d "${backup_dir}" ]] || log "no previous modules to back up (fresh system)"

    mkdir -p "/lib/modules/${krel}/updates"
    for mod in nvidia nvidia-uvm nvidia-modeset nvidia-drm nvidia-peermem; do
        src="${artifact_dir}/${mod}.ko"
        [[ -f "${src}" ]] || continue
        install -m 0644 "${src}" "/lib/modules/${krel}/updates/${mod}.ko"
        log "installed /lib/modules/${krel}/updates/${mod}.ko"
    done

    # nouveau must not claim the card before the patched module at boot
    printf 'blacklist nouveau\n' > /etc/modprobe.d/cmp-unlock.conf

    # the patched cmp50hx module carries the ReBAR size as a module option;
    # cmp50_pcie_gen3=1 targets PCIe Gen3 with automatic Gen2 fallback
    # (set to 0 in /etc/modprobe.d/cmp50hx-unlock.conf for Gen2 only).
    # The two NVreg options let RM accept SET_PCIE_SPEED retrain requests
    # (without them SET(3) returns 0x56 NV_ERR_NOT_SUPPORTED instead of
    # arming the Gen3 target); the staged Gen3 trainer in 5f relies on them.
    # cmp50_preunlocked_handoff=1 (patch 11) keeps pre-OS TPC/Gen3 fuse shadows
    # intact by skipping the in-driver stockflow ROP once external state is verified.
    printf 'options nvidia cmp50_rebar_size=%s cmp50_pcie_gen3=1 cmp50_preunlocked_handoff=1 NVreg_EnablePCIeGen3=1 NVreg_RegistryDwords="RMPcieLinkSpeed=0x5"\n' "${rebar_selector}" \
        > /etc/modprobe.d/cmp50hx-unlock.conf
    log "BAR1 selector ${rebar_selector} ($(( 1 << (rebar_selector + 6) )) MiB)"
    depmod -a "${krel}"

    [[ "$(modinfo -F version nvidia)" == "${driver_version}" ]] || die "installed nvidia.ko has the wrong version"
    [[ "$(modinfo -F vermagic nvidia)" == "${krel} "* ]] || die "installed nvidia.ko has the wrong vermagic"

    # --- 5d. make the patched module boot-persistent -------------------------
    initramfs_state="SKIPPED"
    log "making the patched modules boot-persistent"
    if bash "${install_dir}/install-initramfs.sh"; then
        initramfs_state="PASS_CMP_INITRAMFS"
    else
        die "initramfs setup failed"
    fi

    # --- 5e. cmp50hx: PCIe speed boot service (Gen3 trainer, Gen2 fallback) --
    #
    # The patched driver preserves the adopted Gen3 capability and its own
    # retrain falls back to Gen2; reaching 8 GT/s on Linux needs the staged
    # userspace sequence (docs/LINUX-GEN3.md): wait for forced P8, prime the
    # Gen3 target via RM SET_PCIE_SPEED(2) then SET_PCIE_SPEED(3), then run
    # the policy/root-port retrain helper with CMP50_PCIE_GEN=3. When the
    # linux-gen3/ files are present they replace the plain Gen2 service
    # (which stays installed but disabled; the two units conflict).

    gen3_trainer=0
    if [[ "${card}" == cmp50hx ]]; then
        runtime_dir="${install_dir}/cmp50hx"
        [[ -f "${runtime_dir}/cmp50hx-gen2.sh" ]] || die "repository layout broken: cmp50hx/cmp50hx-gen2.sh missing"
        install -m 0755 "${runtime_dir}/cmp50hx-gen2.sh" /usr/local/sbin/cmp50hx-gen2
        install -m 0644 "${runtime_dir}/cmp50hx-gen2.service" /etc/systemd/system/cmp50hx-gen2.service
        gen3_dir="${install_dir}/linux-gen3"
        if [[ -f "${gen3_dir}/cmp50hx-gen3-train" && -f "${gen3_dir}/cmp50hx-rm-pcie.c" \
                && -f "${gen3_dir}/cmp50hx-gen3.service" ]]; then
            log "building the Linux RM PCIe helper (cmp50hx-rm-pcie)"
            cc -O2 -Wall -Wextra -Werror -std=c11 \
                "${gen3_dir}/cmp50hx-rm-pcie.c" -o "${install_dir}/cmp50hx-rm-pcie" \
                || die "could not build cmp50hx-rm-pcie"
            # the policy/retrain helper the trainer drives is the fork's
            # cmp50hx-gen2.sh (CMP50_PCIE_GEN=3), installed under the name
            # cmp50hx-gen3 just like on the reference host
            install -m 0755 "${runtime_dir}/cmp50hx-gen2.sh" /usr/local/sbin/cmp50hx-gen3
            install -m 0755 "${gen3_dir}/cmp50hx-gen3-train" /usr/local/sbin/cmp50hx-gen3-train
            install -m 0755 "${install_dir}/cmp50hx-rm-pcie" /usr/local/sbin/cmp50hx-rm-pcie
            install -m 0644 "${gen3_dir}/cmp50hx-gen3.service" /etc/systemd/system/cmp50hx-gen3.service
            systemctl daemon-reload
            systemctl stop cmp50hx-gen2.service >/dev/null 2>&1 || true
            systemctl disable cmp50hx-gen2.service >/dev/null 2>&1 || true
            systemctl enable cmp50hx-gen3.service >/dev/null
            gen3_trainer=1
            log "installed and enabled cmp50hx-gen3.service (staged Gen3 training at boot: P8 + RM priming + root-port retrain, Gen2 fallback; NOT started now)"
        else
            systemctl daemon-reload
            systemctl enable cmp50hx-gen2.service >/dev/null
            log "installed and enabled cmp50hx-gen2.service (linux-gen3/ missing; plain policy/retrain service, NOT started now)"
        fi
    fi

    # --- 5f. optional idle P-state governor ----------------------------------

    # CMP cards do not lower their own P-state request, so this supervisor forces
    # P8 while idle and returns to P16 on load. Optional for the basic unlock
    # (unit always installed, enabled on request), but required by the Gen3
    # trainer, which waits for every GPU in forced P8 before RM priming.
    governor_state="installed, NOT enabled (enable: systemctl enable --now cmp-idle-governor)"
    governor_dir="${install_dir}/idle-governor"
    if [[ -f "${governor_dir}/cmp-governor.c" ]]; then
        log "building the single-process C idle governor"
        cc -O2 -Wall -Wextra -Werror -std=c11 \
            "${governor_dir}/cmp-governor.c" -ldl \
            -o "${governor_dir}/cmp-governor" \
            || die "could not build the C idle governor"
        chmod 0755 "${governor_dir}/cmp-governor"
        install -m 0644 "${governor_dir}/cmp-idle-governor.service" \
            /etc/systemd/system/cmp-idle-governor.service
        # The shipped unit default is /opt/cmp50hx-unlock; relocate it when the
        # repository tree was staged elsewhere (CMP_INSTALL_DIR).
        if [[ "${install_dir}" != "/opt/cmp50hx-unlock" ]]; then
            sed -i "s|/opt/cmp50hx-unlock|${install_dir}|g" \
                /etc/systemd/system/cmp-idle-governor.service
        fi
        systemctl daemon-reload
        if [[ "${idle_governor}" -eq 1 || "${gen3_trainer}" -eq 1 ]]; then
            if systemctl enable cmp-idle-governor.service >/dev/null 2>&1 \
                    && systemctl restart cmp-idle-governor.service >/dev/null 2>&1; then
                governor_state="ENABLED and running (idle power should drop within ~30s)"
                log "idle governor enabled and started"
            else
                governor_state="install ok, but enable failed (see: journalctl -u cmp-idle-governor)"
                log "WARNING: could not enable the idle governor"
            fi
        else
            if systemctl is-enabled cmp-idle-governor.service >/dev/null 2>&1; then
                systemctl restart cmp-idle-governor.service >/dev/null 2>&1 || \
                    log "WARNING: could not restart the enabled idle governor"
            fi
            log "idle governor installed but not enabled (pass --idle-governor to enable)"
        fi
    else
        governor_state="not present in this repository copy"
    fi

    # --- 5g. tuning utility --------------------------------------------------

    # Profile-driven power/clock/offset tuning. Ships a default profile file and
    # seeds /etc/cmp-tune.conf once, so later upgrades never clobber local edits.
    tuning_dir="${install_dir}/tuning"
    if [[ -f "${tuning_dir}/cmp-tune" ]]; then
        chmod 0755 "${tuning_dir}/cmp-tune"
        ln -sf "${tuning_dir}/cmp-tune" /usr/local/bin/cmp-tune
        if [[ ! -f /etc/cmp-tune.conf ]]; then
            install -m 0644 "${tuning_dir}/profiles.conf" /etc/cmp-tune.conf
            log "seeded /etc/cmp-tune.conf with the default tuning profiles"
        else
            log "kept the existing /etc/cmp-tune.conf"
        fi
        log "installed cmp-tune (try: cmp-tune list, cmp-tune status)"
    fi

    # --- 5h. best-effort live check (never fatal) ----------------------------

    live_check="SKIPPED"
    if lsmod | grep -q '^nvidia '; then
        log "an nvidia module is already loaded; reboot to test the new one"
    elif lsmod | grep -q '^nouveau '; then
        if rmmod nouveau 2>/dev/null; then
            log "unloaded the nouveau module"
        else
            log "could not unload nouveau; reboot to test"
        fi
    fi
    if ! lsmod | grep -q '^nvidia ' && modprobe nvidia 2>/dev/null; then
        log "loaded nvidia"
        command -v nvidia-modprobe >/dev/null 2>&1 && nvidia-modprobe -c 0 -u || true
        # verify every card, not just the first (multi-GPU hosts)
        live_gpu_count="$(nvidia-smi -L 2>/dev/null | grep -c 'CMP 50HX' || true)"
        [[ "${live_gpu_count}" -ge 1 ]] || live_gpu_count=1
        live_check="PASS_CMP50HX_ISSUE_RATE_AND_COUNTS"
        for dev_index in $(seq 0 $((live_gpu_count - 1))); do
            probe_json="${install_dir}/logs/rm-probe-${ts}-dev${dev_index}.json"
            if timeout 180 "${artifact_dir}/rm-issue-rate" "${dev_index}" >"${probe_json}" \
                    && python3 "${install_dir}/verify/verify.py" "${probe_json}" > /dev/null; then
                log "device ${dev_index}: PASS_CMP50HX_ISSUE_RATE_AND_COUNTS"
            else
                log "device ${dev_index}: verify FAILED (probe kept at ${probe_json})"
                live_check="FAILED (device ${dev_index}; a warm load after a driver swap can fail, reboot usually fixes it)"
            fi
        done
    fi
fi

# --- 6. EFI / NVUU / codec deployment ---------------------------------------

efi_state="SKIPPED (--no-efi)"
codec_state="SKIPPED (--no-efi)"
if (( no_efi == 0 )); then
    if [[ ! -d /sys/firmware/efi && "${CMP_SKIP_BOOT_ENTRY:-0}" != "1" ]]; then
        die "UEFI boot not detected (/sys/firmware/efi missing); cannot deploy EFI/boot entry"
    fi
    if [[ -d /sys/firmware/efi ]] && command -v mokutil >/dev/null 2>&1; then
        sb_state="$(mokutil --sb-state 2>/dev/null || true)"
        if grep -Eiq 'SecureBoot[[:space:]]+enabled|Secure Boot enabled' <<<"${sb_state}"; then
            if (( repo_efi == 1 )) && [[ -n "${efi_override}" ]]; then
                command -v sbverify >/dev/null 2>&1 \
                    || die "Secure Boot is enabled; install sbsigntool (sbverify) or disable Secure Boot"
                sbverify --list "${efi_override}" >/dev/null 2>&1 \
                    || die "Secure Boot is enabled but ${efi_override} has no valid signature"
                log "Secure Boot is enabled; deploying pre-signed EFI ${efi_override}"
            else
                die "Secure Boot is enabled; the NVUU/codec/repository EFI is not signed for firmware db. Disable Secure Boot, or use --repo-efi --efi-file SIGNED.EFI and sign the kernel module separately."
            fi
        fi
    fi
    if (( repo_efi == 1 )); then
        install_repo_efi
    else
        install_nvuu
    fi
fi

# --- summary ----------------------------------------------------------------

exec 1>&3 2>&4
if (( efi_only == 0 )); then
    install_status="PASS_CMP50HX_INSTALL"
    kernel_line="/lib/modules/${krel}/updates/nvidia*.ko (patched ${driver_version})"
else
    install_status="PASS_CMP50HX_EFI_INSTALL"
    kernel_line="SKIPPED (--efi-only)"
fi
if (( efi_only == 0 )); then
    [[ -d "${backup_dir}" ]] || backup_dir="(none; fresh system)"
else
    backup_dir="(not used; --efi-only)"
fi
# Prefer the tree this run actually installed from: with --efi-only the
# /opt tree may be an older release whose verify.sh knows nothing about
# the codec/RT stage that was just deployed.
verify_script="${repo_root}/codec-fuse/verify.sh"
if [[ ! -f "${verify_script}" ]]; then
    verify_script="${install_dir}/codec-fuse/verify.sh"
fi

echo
echo "${install_status}"
echo "Kernel stack : ${kernel_line}"
if (( efi_only == 0 )); then
    echo "PCIe speed   : cmp50hx-gen3.service staged Gen3 trainer (gen3_trainer=${gen3_trainer}; see docs/LINUX-GEN3.md)"
    echo "Initramfs    : ${initramfs_state}"
    echo "Idle governor: ${governor_state}"
    echo "Tuning       : cmp-tune list | cmp-tune status | sudo cmp-tune apply PROFILE"
    echo "Live check   : ${live_check}"
fi
echo "EFI/NVUU     : ${efi_state}"
echo "Codec+RT     : ${codec_state}"
echo "Repository   : ${repo_root}"
echo "Installed dir: ${install_dir}"
echo "Log          : ${install_dir}/logs/install-${ts}.log"
echo
echo "Next steps:"
echo "  1. Reboot to load the patched module (if installed) and run the installed EFI boot entry."
if (( no_efi == 0 && repo_efi == 0 && no_codec == 0 )); then
    echo "  2. After reboot verify codec+RT with: sudo bash ${verify_script} --functional"
fi
echo "     Gen3: systemctl status cmp50hx-gen3.service; cat /sys/bus/pci/devices/*/current_link_speed"
echo
rollback_step=0
if (( efi_only == 0 )); then
    rollback_step=1
    echo
    echo "Rollback:"
    echo "  modules : copy files from ${backup_dir} back to their original paths, then: depmod -a ${krel}"
    echo "  userland: sh ${run_file} --uninstall"
fi
if (( no_efi == 0 && repo_efi == 0 )); then
    (( rollback_step == 1 )) || { echo; echo "Rollback:"; rollback_step=1; }
    echo "  codec/RT: restore ${ESP_MNT:-/boot/efi}/tx.ini from tx.ini.bak-pre-codec (or rerun install.sh --no-codec)"
fi
