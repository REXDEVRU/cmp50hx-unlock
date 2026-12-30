#!/usr/bin/env bash
# CMP 50HX (10de:1e09) all-feature installer for
# Ubuntu/Debian. The card is auto-detected; force it with --card.
#
#   curl -fsSL https://raw.githubusercontent.com/REXDEVRU/cmp50hx-unlock/master/install.sh | sudo bash
#
# Options:
#   --card cmp50hx           force the card instead of auto-detecting
#   --idle-governor          also enable the optional idle P-state governor,
#                            which drops idle power to about 2 W (see idle-governor/)
#   --rebar-32g              ask for a 32 GiB BAR1 instead of the default 16 GiB
#                            (selector 9; needs a host that can place the window)
#
# This script installs the Linux kernel/user-space stack only.  For the
# complete source install (Linux stack + Gen3 EFI, optional --tpc EFI) run
# "sudo bash ./install-gen3.sh" from a repository checkout.
#
# What it does, in order:
#   1. detects the card (or takes --card cmp50hx)
#   2. installs build tools and kernel headers
#   3. installs the NVIDIA 610.43.03 userland from the official .run package
#   4. builds the patched kernel modules for the running kernel (build.sh)
#   5. installs the modules with a backup of any previous ones, writes the
#      Gen3/TPC modprobe options and runs depmod
#   6. installs the RM helper, staged cmp50hx-gen3.service trainer (Gen2
#      service disabled) and builds the idle governor, enabled for Gen3
#   7. installs the cmp-tune profile tuning utility
#   8. best-effort live check of the card
#   9. rebuilds and verifies the initramfs for the running kernel
#
# It never reboots or unloads a loaded driver. Reboot after the installer
# reports PASS_CMP_INITRAMFS to load the patched module at boot.
set -Eeuo pipefail

readonly driver_version="610.43.03"
# CMP_REPO_TARBALL overrides the download URL; CMP_LOCAL_REPO_DIR (set by the
# release .run payload) copies that tree instead of downloading anything.
readonly repo_tarball="${CMP_REPO_TARBALL:-https://github.com/REXDEVRU/cmp50hx-unlock/archive/refs/heads/master.tar.gz}"
readonly local_repo_dir="${CMP_LOCAL_REPO_DIR:-}"
readonly nvidia_run_url="https://us.download.nvidia.com/XFree86/Linux-x86_64/${driver_version}/NVIDIA-Linux-x86_64-${driver_version}.run"
# SHA-256 of the .run package above, pinned from the official download.
readonly nvidia_run_sha256="45e2d4c134a23c35e50f253a4aa63e7e5e8d17e3d185d4a07c8a58e9612ed392"
readonly install_dir="${CMP_INSTALL_DIR:-/opt/cmp50hx-unlock}"
readonly krel="$(uname -r)"

log() { printf '[%s] %s\n' "$(date -u +%H:%M:%S)" "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
trap 'die "install failed at line ${LINENO}; see output above"' ERR

card=''
idle_governor=0
rebar_selector=8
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
        -h|--help)
            awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' \
                "${BASH_SOURCE[0]}"
            exit 0
            ;;
        *)
            die "unknown argument: $1 (supported: --card, --idle-governor, --rebar-32g)"
            ;;
    esac
done

[[ ${EUID} -eq 0 ]] || die "run as root (sudo)"
[[ "${install_dir}" == /* && "${install_dir}" != "/" ]] \
    || die "CMP_INSTALL_DIR must be an absolute non-root path (got '${install_dir}')"
[[ -r /etc/os-release ]] || die "cannot read /etc/os-release"
# shellcheck disable=SC1091
. /etc/os-release
case " ${ID:-} ${ID_LIKE:-} " in
    *" ubuntu "*|*" debian "*|*" linuxmint "*) ;;
    *) die "only Ubuntu/Debian and their derivatives are supported (this system is ${ID:-unknown})" ;;
esac

# --- 1. detect the card -------------------------------------------------------

# device id -> card name; one build serves exactly one card type
detect_cards() {
    local dev vendor device
    for dev in /sys/bus/pci/devices/*/; do
        [[ -r "${dev}vendor" && -r "${dev}device" ]] || continue
        read -r vendor < "${dev}vendor"
        read -r device < "${dev}device"
        [[ "${vendor}" == "0x10de" ]] || continue
        case "${device}" in
            0x1e09) echo cmp50hx ;;
        esac
    done | sort -u
}

mapfile -t present_cards < <(detect_cards)
if [[ -n "${card}" ]]; then
    log "card forced by --card: ${card}"
elif [[ ${#present_cards[@]} -eq 1 ]]; then
    card="${present_cards[0]}"
    log "detected card: ${card}"
else
    die "no CMP 50HX (10de:1e09) found on the PCI bus; use --card to force"
fi

readonly pci_device="0x1e09"

cmp_subsystem=''
for dev in /sys/bus/pci/devices/*/; do
    [[ -r "${dev}vendor" && -r "${dev}device" ]] || continue
    read -r vendor < "${dev}vendor"
    read -r device < "${dev}device"
    [[ "${vendor}" == "0x10de" && "${device}" == "${pci_device}" ]] || continue
    read -r sv < "${dev}subsystem_vendor"
    read -r sd < "${dev}subsystem_device"
    cmp_subsystem="${sv}:${sd}"
done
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

# --- 2. packages ------------------------------------------------------------

export DEBIAN_FRONTEND=noninteractive
log "installing build tools and kernel headers"
apt-get update -y
apt-get install -y build-essential curl patch xz-utils kmod binutils ca-certificates mokutil lsb-release python3 pciutils
apt-get install -y "linux-headers-${krel}" \
    || die "no linux-headers package for kernel ${krel}; install the matching headers first"

# --- 3. fetch this repository ----------------------------------------------

ts="$(date -u +%Y%m%dT%H%M%SZ)"
if [[ -d "${install_dir}" ]]; then
    mv "${install_dir}" "${install_dir}.old-${ts}"
fi
mkdir -p "${install_dir}/logs" "${install_dir}/cache" "${install_dir}/artifacts" "${install_dir}/backups"
exec 3>&1 4>&2
exec > >(tee -a "${install_dir}/logs/install-${ts}.log") 2>&1
log "CMP unlock install start: card ${card}, driver ${driver_version}, kernel ${krel}, subsystem ${cmp_subsystem}"

if [[ -d "${install_dir}.old-${ts}" ]]; then
    for keep in cache artifacts backups; do
        if [[ -e "${install_dir}.old-${ts}/${keep}" ]]; then
            rm -rf "${install_dir:?}/${keep}"
            mv "${install_dir}.old-${ts}/${keep}" "${install_dir}/${keep}"
        fi
    done
    rm -rf "${install_dir}.old-${ts}"
fi

if [[ -n "${local_repo_dir}" ]]; then
    [[ -f "${local_repo_dir}/build.sh" ]] \
        || die "local repository dir ${local_repo_dir} has no build.sh"
    log "using local repository tree from ${local_repo_dir} (release payload)"
    cp -a "${local_repo_dir}/." "${install_dir}/"
else
    repo_tar="$(mktemp)"
    log "downloading repository"
    curl -fsSL --retry 3 -o "${repo_tar}" "${repo_tarball}"
    tar -xzf "${repo_tar}" -C "${install_dir}" --strip-components=1
    rm -f "${repo_tar}"
fi
[[ -f "${install_dir}/build.sh" ]] || die "repository layout broken: build.sh missing"

# --- 4. NVIDIA userland (.run, no kernel module) ----------------------------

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

# --- 5. build the patched modules ------------------------------------------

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

# --- 6. install the modules -------------------------------------------------

backup_dir="${install_dir}/backups/modules-${ts}"
dest_dir="/lib/modules/${krel}/updates"
for mod in nvidia nvidia-uvm nvidia-modeset nvidia-drm nvidia-peermem; do
    path="$(modinfo -n "${mod}" 2>/dev/null || true)"
    [[ -n "${path}" && -f "${path}" ]] || continue
    [[ "${path}" == "${dest_dir}/${mod}.ko" ]] && continue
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
# arming the Gen3 target); the staged Gen3 trainer in 6b relies on them.
# cmp50_preunlocked_handoff=1 (patch 11) keeps pre-OS TPC/Gen3 fuse shadows
# intact by skipping the in-driver stockflow ROP once external state is verified.
printf 'options nvidia cmp50_rebar_size=%s cmp50_pcie_gen3=1 cmp50_preunlocked_handoff=1 NVreg_EnablePCIeGen3=1 NVreg_RegistryDwords="RMPcieLinkSpeed=0x5"\n' "${rebar_selector}" \
    > /etc/modprobe.d/cmp50hx-unlock.conf
log "BAR1 selector ${rebar_selector} ($(( 1 << (rebar_selector + 6) )) MiB)"
depmod -a "${krel}"

[[ "$(modinfo -F version nvidia)" == "${driver_version}" ]] || die "installed nvidia.ko has the wrong version"
[[ "$(modinfo -F vermagic nvidia)" == "${krel} "* ]] || die "installed nvidia.ko has the wrong vermagic"

# --- 6a. make the patched module boot-persistent -----------------------------
initramfs_state="SKIPPED"
log "making the patched modules boot-persistent"
if bash "${install_dir}/install-initramfs.sh"; then
    initramfs_state="PASS_CMP_INITRAMFS"
else
    die "initramfs setup failed"
fi

# --- 6b. cmp50hx: PCIe speed boot service (Gen3 trainer, Gen2 fallback) --------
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

# --- 6c. optional idle P-state governor -------------------------------------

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

# --- 6d. tuning utility -----------------------------------------------------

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

# --- 7. best-effort live check (never fatal) --------------------------------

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
    gpu_count="$(nvidia-smi -L 2>/dev/null | grep -c 'CMP 50HX' || true)"
    [[ "${gpu_count}" -ge 1 ]] || gpu_count=1
    live_check="PASS_CMP50HX_ISSUE_RATE_AND_COUNTS"
    for dev_index in $(seq 0 $((gpu_count - 1))); do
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

# --- summary ----------------------------------------------------------------

exec 1>&3 2>&4
[[ -d "${backup_dir}" ]] || backup_dir="(none; fresh system)"
cat <<EOF

PASS_CMP50HX_INSTALL
Modules    : /lib/modules/${krel}/updates/nvidia*.ko (patched ${driver_version})
PCIe speed : cmp50hx-gen3.service staged Gen3 trainer (gen3_trainer=${gen3_trainer}; see docs/LINUX-GEN3.md)
Repository : ${install_dir}
Log        : ${install_dir}/logs/install-${ts}.log
Live check : ${live_check}
Initramfs  : ${initramfs_state}
Idle governor: ${governor_state}
Tuning     : cmp-tune list | cmp-tune status | sudo cmp-tune apply PROFILE

Next steps:
  1. Reboot to load the patched module at boot.

Rollback:
  modules : copy files from ${backup_dir:-${install_dir}/backups/} back to
            their original paths, then run: depmod -a ${krel}
  userland: sh ${run_file} --uninstall
EOF
