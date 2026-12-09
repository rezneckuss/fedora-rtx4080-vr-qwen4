#!/usr/bin/env bash
# ==============================================================================
# Diagnostyka Fedora 45 pod Windows 11 KVM/QEMU + GPU Passthrough (RTX 4080) + VR
# TRYB: 100% TYLKO DO ODCZYTU (nie modyfikuje żadnych plików systemowych!)
# Zapisuje kopię raportu do: /tmp/vfio_raport.txt
# ==============================================================================

set -u

export LC_ALL=C.UTF-8 2>/dev/null || export LC_ALL=C

REPORT_FILE="/tmp/vfio_raport.txt"
REAL_USER="${SUDO_USER:-${USER:-$(id -un)}}"
REAL_HOME=$(getent passwd "$REAL_USER" 2>/dev/null | cut -d: -f6)
[ -z "${REAL_HOME:-}" ] && REAL_HOME="${HOME:-/root}"

IS_ROOT=0
[ "$(id -u)" -eq 0 ] && IS_ROOT=1

rm -f "$REPORT_FILE" 2>/dev/null || REPORT_FILE="/tmp/vfio_raport_$$.txt"

sep() {
    echo ""
    echo "======================================================================"
    echo " $1"
    echo "======================================================================"
}

generuj_raport() {
    echo "######################################################################"
    echo "# RAPORT DIAGNOSTYCZNY: FEDORA -> WIN11 VFIO + VR (QUEST 3 / VD)     #"
    echo "######################################################################"
    echo "Data uruchomienia : $(date -Iseconds)"
    echo "Użytkownik        : $REAL_USER (uruchomiono z sudo/root: $([ "$IS_ROOT" -eq 1 ] && echo 'TAK' || echo 'NIE - brak odczytu ReBAR/LnkSta w PCIe'))"

    # --------------------------------------------------------------------------
    # 1. SYSTEM, PŁYTA GŁÓWNA, BIOS, BOOTLOADER
    # --------------------------------------------------------------------------
    sep "1. SYSTEM, PŁYTA GŁÓWNA, UEFI/BIOS I ROZRUCH"

    if [ -f /etc/os-release ]; then
        (
            . /etc/os-release
            echo "System            : ${PRETTY_NAME:-nieznany} (VARIANT=${VARIANT_ID:-standard})"
        )
    fi
    echo "Wariant ostree    : $([ -e /run/ostree-booted ] && echo 'TAK (Atomic/Immutable)' || echo 'NIE (klasyczny DNF)')"
    echo "Kernel            : $(uname -r) ($(uname -m))"

    DMI_DIR="/sys/devices/virtual/dmi/id"
    if [ -d "$DMI_DIR" ]; then
        B_VENDOR=$(cat "$DMI_DIR/board_vendor" 2>/dev/null || echo "?")
        B_NAME=$(cat "$DMI_DIR/board_name" 2>/dev/null || echo "?")
        BIOS_VER=$(cat "$DMI_DIR/bios_version" 2>/dev/null || echo "?")
        BIOS_DATE=$(cat "$DMI_DIR/bios_date" 2>/dev/null || echo "?")
        echo "Płyta główna      : $B_VENDOR | $B_NAME"
        echo "Wersja BIOS/UEFI  : $BIOS_VER ($BIOS_DATE)"
    fi

    echo "Tryb bootowania   : $([ -d /sys/firmware/efi ] && echo 'UEFI' || echo 'Legacy BIOS (CSM)!')"

    if command -v mokutil >/dev/null 2>&1; then
        SB_STATE=$(mokutil --sb-state 2>/dev/null | tr '\n' ' ' || echo "nieznany")
        echo "Secure Boot       : $SB_STATE"
    else
        echo "Secure Boot       : brak mokutil"
    fi

    if command -v getenforce >/dev/null 2>&1; then
        echo "SELinux           : $(getenforce 2>/dev/null)"
    fi

    BOOTLOADER="nieznany"
    [ -f /etc/default/grub ] && BOOTLOADER="GRUB2 (/etc/default/grub)"
    if command -v bootctl >/dev/null 2>&1 && bootctl is-installed >/dev/null 2>&1; then
        BOOTLOADER="systemd-boot"
    fi
    command -v grubby >/dev/null 2>&1 && BOOTLOADER="$BOOTLOADER + grubby"
    echo "Bootloader        : $BOOTLOADER"
    echo "Kernel cmdline    : $(cat /proc/cmdline 2>/dev/null)"

    echo "--- Istniejące pliki konfiguracyjne VFIO / NVIDIA w modprobe i dracut ---"
    FOUND_CFG=0
    for f in /etc/modprobe.d/* /etc/dracut.conf.d/*; do
        [ -f "$f" ] || continue
        if grep -qiE 'vfio|nvidia|nouveau|kvm' "$f" 2>/dev/null; then
            FOUND_CFG=1
            echo "  Plik: $f"
            grep -vE '^[[:space:]]*(#|$)' "$f" 2>/dev/null | sed 's/^/    /' || true
        fi
    done
    [ "$FOUND_CFG" -eq 0 ] && echo "  Brak niestandardowych wpisów VFIO/NVIDIA w modprobe.d / dracut.conf.d"

    echo "--- Sesja graficzna ($REAL_USER) ---"
    if command -v loginctl >/dev/null 2>&1; then
        FOUND_SES=0
        while read -r sid _ usr _; do
            [ "$usr" != "$REAL_USER" ] && continue
            stype=$(loginctl show-session "$sid" -p Type --value 2>/dev/null)
            sdesk=$(loginctl show-session "$sid" -p Desktop --value 2>/dev/null)
            sstate=$(loginctl show-session "$sid" -p State --value 2>/dev/null)
            if [ -n "$stype" ] && [ "$stype" != "tty" ]; then
                echo "Sesja $sid: Typ=$stype | Desktop=${sdesk:-?} | Stan=$sstate"
                FOUND_SES=1
            fi
        done < <(loginctl list-sessions --no-legend 2>/dev/null)
        [ "$FOUND_SES" -eq 0 ] && echo "XDG_SESSION_TYPE=${XDG_SESSION_TYPE:-?} | XDG_CURRENT_DESKTOP=${XDG_CURRENT_DESKTOP:-?}"
    fi

    # --------------------------------------------------------------------------
    # 2. PROCESOR, WIRTUALIZACJA, TOPOLOGIA CACHE/RDZENI I ZEGAR TSC
    # --------------------------------------------------------------------------
    sep "2. CPU, WIRTUALIZACJA, TOPOLOGIA RDZENI/CACHE I TSC"

    if command -v lscpu >/dev/null 2>&1; then
        lscpu | grep -E '^(Architecture|Vendor ID|Model name|CPU\(s\)|Thread\(s\) per core|Core\(s\) per socket|Socket\(s\)|NUMA node|Virtualization|L1d|L2|L3):' || true
    fi

    CPU_FLAGS=$(grep -m1 '^flags' /proc/cpuinfo 2>/dev/null || true)
    echo "--- Kluczowe flagi CPU ---"
    for flag in svm vmx npt ept avic vnmi pdpe1gb constant_tsc nonstop_tsc tsc_reliable invtsc topoext x2apic; do
        if echo "$CPU_FLAGS" | grep -qw "$flag"; then
            printf "  [TAK] %s\n" "$flag"
        fi
    done

    echo "--- Status KVM ---"
    echo "/dev/kvm          : $([ -e /dev/kvm ] && ls -l /dev/kvm || echo 'BRAK /dev/kvm!')"
    for mod in kvm_amd kvm_intel; do
        if [ -d "/sys/module/$mod/parameters" ]; then
            echo "Moduł $mod aktywny. Parametry:"
            for p in nested avic npt sev ept apicv; do
                if [ -f "/sys/module/$mod/parameters/$p" ]; then
                    echo "  $p = $(cat "/sys/module/$mod/parameters/$p" 2>/dev/null)"
                fi
            done
        fi
    done

    echo "--- Zegar systemowy (Clocksource / TSC) ---"
    CS_DIR="/sys/devices/system/clocksource/clocksource0"
    echo "Aktualny zegar    : $(cat "$CS_DIR/current_clocksource" 2>/dev/null || echo '?')"
    echo "Dostępne zegary   : $(cat "$CS_DIR/available_clocksource" 2>/dev/null || echo '?')"
    if [ "$IS_ROOT" -eq 1 ]; then
        dmesg 2>/dev/null | grep -iE 'tsc:|clocksource' | head -n 8 | sed 's/^/  dmesg: /' || true
    fi

    echo "--- Topologia wątków CPU (pod CPU Pinning dla VR) ---"
    if command -v lscpu >/dev/null 2>&1; then
        lscpu -e=CPU,CORE,SOCKET,NODE,CACHE,MAXMHZ 2>/dev/null || lscpu -e
    fi

    # --------------------------------------------------------------------------
    # 3. KARTY GRAFICZNE (GPU), WYJŚCIA MONITORÓW I RESIZABLE BAR
    # --------------------------------------------------------------------------
    sep "3. KARTY GRAFICZNE (GPU), MONITORY I PCIE / RESIZABLE BAR"

    echo "--- Urządzenia GPU i towarzyszące funkcje na tym samym slocie PCI ---"
    if command -v lspci >/dev/null 2>&1; then
        GPU_SLOTS=$(lspci -Dn | awk '$2 ~ /^03(00|02|80):/ {split($1,a,"."); print a[1]}' | sort -u)
        if [ -z "$GPU_SLOTS" ]; then
            echo "Nie wykryto kart graficznych przez lspci!"
        else
            for slot in $GPU_SLOTS; do
                echo ">>> Urządzenia na slocie PCI $slot.* :"
                lspci -Dnnk -s "${slot}." | sed 's/^/  /'
                for devpath in /sys/bus/pci/devices/${slot}.*; do
                    [ -e "$devpath" ] || continue
                    bdf=$(basename "$devpath")
                    boot_vga=$(cat "$devpath/boot_vga" 2>/dev/null || echo "n/a")
                    iommu_grp="brak"
                    [ -L "$devpath/iommu_group" ] && iommu_grp=$(basename "$(readlink "$devpath/iommu_group")")
                    echo "  [$bdf] boot_vga=$boot_vga | Grupa IOMMU=$iommu_grp"
                done

                echo "  --- Szczegóły PCIe i BAR (${slot}.0) ---"
                lspci -vv -s "${slot}.0" 2>/dev/null | grep -E 'Region [0-9]+:|LnkCap:|LnkSta:|Resizable BAR|BAR [0-9]+:|access denied' | sed 's/^[[:space:]]*/    /' || true
                echo ""
            done
        fi
    else
        echo "UWAGA: Brak polecenia lspci (pakiet pciutils)!"
    fi

    echo "--- Załadowane moduły GPU i VFIO ---"
    lsmod 2>/dev/null | grep -E '^(nvidia|nouveau|amdgpu|i915|xe|vfio|kvm)' || echo "Brak dopasowanych modułów"

    echo "--- Podłączone fizyczne monitory (DRM) ---"
    FOUND_DRM=0
    for conn in /sys/class/drm/card*-*; do
        [ -f "$conn/status" ] || continue
        FOUND_DRM=1
        st=$(cat "$conn/status" 2>/dev/null)
        cname=$(basename "$conn")
        card_dev=$(readlink -f "$conn/device" 2>/dev/null || echo "?")
        card_bdf=$(basename "$card_dev")
        mode=$(head -n 1 "$conn/modes" 2>/dev/null || echo "-")
        if [ "$st" = "connected" ]; then
            echo "  [PODŁĄCZONY]   $cname -> GPU $card_bdf (tryb: $mode)"
        else
            echo "  [rozłączony]   $cname -> GPU $card_bdf"
        fi
    done
    [ "$FOUND_DRM" -eq 0 ] && echo "Brak wpisów w /sys/class/drm/card*-*"

    # --------------------------------------------------------------------------
    # 4. IOMMU I GRUPY IOMMU
    # --------------------------------------------------------------------------
    sep "4. IOMMU I GRUPY IOMMU"

    if [ -d /sys/kernel/iommu_groups ]; then
        GRP_COUNT=$(find /sys/kernel/iommu_groups/ -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l)
    else
        GRP_COUNT=0
    fi

    echo "Liczba grup IOMMU : $GRP_COUNT"

    if [ "$GRP_COUNT" -eq 0 ]; then
        echo "[UWAGA!] Grupy IOMMU są puste! Sprawdź w BIOS/UEFI: AMD IOMMU (SVM + IOMMU) lub Intel VT-d."
        if [ "$IS_ROOT" -eq 1 ]; then
            dmesg 2>/dev/null | grep -iE 'DMAR|IOMMU|AMD-Vi' | head -n 15 | sed 's/^/  /' || true
        fi
    else
        for g in $(find /sys/kernel/iommu_groups/ -mindepth 1 -maxdepth 1 -type d | sort -V); do
            gnum=$(basename "$g")
            echo "Grupa IOMMU $gnum:"
            for d in "$g"/devices/*; do
                [ -e "$d" ] || continue
                bdf=$(basename "$d")
                drv="brak"
                [ -L "$d/driver" ] && drv=$(basename "$(readlink "$d/driver")")
                if command -v lspci >/dev/null 2>&1; then
                    desc=$(lspci -Dnn -s "$bdf" 2>/dev/null)
                else
                    desc="$bdf"
                fi
                echo "  $desc [driver: $drv]"
            done
        done
    fi

    # --------------------------------------------------------------------------
    # 5. PAMIĘĆ RAM, SWAP/ZRAM I HUGEPAGES
    # --------------------------------------------------------------------------
    sep "5. PAMIĘĆ RAM, ZRAM/SWAP I HUGEPAGES"

    free -h
    echo "--- Swap / ZRAM ---"
    swapon --show 2>/dev/null || echo "Brak aktywnego swapu"

    echo "--- HugePages ---"
    grep -i 'Huge' /proc/meminfo 2>/dev/null || true
    for hp in /sys/kernel/mm/hugepages/hugepages-*; do
        [ -d "$hp" ] || continue
        echo "  $(basename "$hp"): nr=$(cat "$hp/nr_hugepages" 2>/dev/null), free=$(cat "$hp/free_hugepages" 2>/dev/null)"
    done
    echo "Transparent HugePages: $(cat /sys/kernel/mm/transparent_hugepage/enabled 2>/dev/null || echo '?')"

    # --------------------------------------------------------------------------
    # 6. DYSKI, SYSTEMY PLIKÓW I KONTROLERY NVME
    # --------------------------------------------------------------------------
    sep "6. DYSKI, SYSTEMY PLIKÓW I KONTROLERY NVME"

    lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINTS,MODEL,TRAN 2>/dev/null || lsblk
    echo ""
    df -hT -x tmpfs -x devtmpfs -x efivarfs -x squashfs 2>/dev/null || df -hT

    if command -v findmnt >/dev/null 2>&1; then
        echo "--- Opcje montowania głównych punktów (pod kątem Btrfs NOCOW) ---"
        findmnt -no TARGET,SOURCE,FSTYPE,OPTIONS / /home /var/lib/libvirt/images 2>/dev/null | sed 's/^/  /' || true
    fi
    if [ -d /var/lib/libvirt/images ] && command -v lsattr >/dev/null 2>&1; then
        echo "Atrybuty /var/lib/libvirt/images: $(lsattr -d /var/lib/libvirt/images 2>/dev/null || echo '?')"
    fi

    echo "--- Mapowanie dysków NVMe do PCI i Grup IOMMU ---"
    FOUND_NVME=0
    for nv in /sys/class/nvme/nvme*; do
        [ -e "$nv" ] || continue
        FOUND_NVME=1
        nvname=$(basename "$nv")
        nvmodel=$(cat "$nv/model" 2>/dev/null | sed 's/[[:space:]]*$//')
        nvpci_path=$(readlink -f "$nv/device" 2>/dev/null || echo "?")
        nvpci=$(basename "$nvpci_path")
        nviommu="brak"
        [ -L "$nvpci_path/iommu_group" ] && nviommu=$(basename "$(readlink "$nvpci_path/iommu_group")")
        echo "  /dev/${nvname} ($nvmodel) -> PCI: $nvpci | Grupa IOMMU: $nviommu"
    done
    [ "$FOUND_NVME" -eq 0 ] && echo "  Brak kontrolerów NVMe w /sys/class/nvme/"

    # --------------------------------------------------------------------------
    # 7. SIEĆ (POD KĄTEM QUEST 3 + VIRTUAL DESKTOP NA LAN)
    # --------------------------------------------------------------------------
    sep "7. INTERFEJSY SIECIOWE (POD KĄTEM QUEST 3 / VIRTUAL DESKTOP)"

    echo "--- Interfejsy i prędkości łącza ---"
    for netdev in /sys/class/net/*; do
        [ -e "$netdev" ] || continue
        ifname=$(basename "$netdev")
        [ "$ifname" = "lo" ] && continue
        oper=$(cat "$netdev/operstate" 2>/dev/null || echo "?")
        spd=$(cat "$netdev/speed" 2>/dev/null || echo "-")
        ntype="inne"
        [ -d "$netdev/wireless" ] && ntype="Wi-Fi"
        [ -d "$netdev/bridge" ] && ntype="Bridge"
        if [ -L "$netdev/device" ] && [ "$ntype" = "inne" ]; then
            ntype="Ethernet/Fizyczny"
        fi
        npci="-"
        [ -L "$netdev/device" ] && npci=$(basename "$(readlink -f "$netdev/device")")
        echo "  $ifname: typ=$ntype | stan=$oper | prędkość=${spd}Mb/s | urządzenie=$npci"
    done

    if command -v nmcli >/dev/null 2>&1; then
        echo "--- NetworkManager (urządzenia) ---"
        nmcli -f DEVICE,TYPE,STATE,CONNECTION device status 2>/dev/null || true
    fi

    DEF_IF=$(ip route show default 2>/dev/null | awk '{print $5; exit}')
    echo "Domyślny interfejs wyjściowy: ${DEF_IF:-brak}"
    echo "Lokalne podsieci IPv4 (tylko prywatne RFC1918):"
    ip -4 -o addr show 2>/dev/null | awk '{print "  " $2 ": " $4}' | grep -E ' (10\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[0-1])\.)' || echo "  Brak prywatnych adresów IPv4"

    # --------------------------------------------------------------------------
    # 8. KONTROLERY USB I PODŁĄCZONE URZĄDZENIA
    # --------------------------------------------------------------------------
    sep "8. KONTROLERY USB -> MAGISTRALE -> URZĄDZENIA"

    for usb_bus in /sys/bus/usb/devices/usb*; do
        [ -e "$usb_bus" ] || continue
        busnum=$(cat "$usb_bus/busnum" 2>/dev/null || continue)
        pci_path=$(readlink -f "$usb_bus/.." 2>/dev/null || echo "?")
        pci_bdf=$(basename "$pci_path")
        usb_iommu="brak"
        [ -L "$pci_path/iommu_group" ] && usb_iommu=$(basename "$(readlink "$pci_path/iommu_group")")
        pci_desc="$pci_bdf"
        command -v lspci >/dev/null 2>&1 && pci_desc=$(lspci -Dnn -s "$pci_bdf" 2>/dev/null)
        printf "Magistrala USB %03d -> PCI %s [Grupa IOMMU: %s]\n" "$busnum" "$pci_desc" "$usb_iommu"
        if command -v lsusb >/dev/null 2>&1; then
            lsusb -s "${busnum}:" 2>/dev/null | grep -v 'root hub' | sed 's/^/    /' || true
        fi
    done

    # --------------------------------------------------------------------------
    # 9. PAKIETY WIRTUALIZACJI, OVMF, USŁUGI, UPRAWNIENIA I OBRAZY ISO
    # --------------------------------------------------------------------------
    sep "9. PAKIETY WIRTUALIZACJI, FIRMWARE OVMF, USŁUGI I PLIKI ISO"

    PKGS=(
        qemu-kvm
        libvirt-daemon-kvm
        libvirt-client
        virt-install
        virt-manager
        edk2-ovmf
        swtpm
        swtpm-tools
        virtio-win
        looking-glass-client
        dnsmasq
        grubby
    )

    echo "--- Status pakietów RPM ---"
    for pkg in "${PKGS[@]}"; do
        if rpm -q "$pkg" >/dev/null 2>&1; then
            printf "  [ZAINSTALOWANY] %-22s (%s)\n" "$pkg" "$(rpm -q "$pkg" | head -n1)"
        else
            printf "  [BRAK]          %-22s\n" "$pkg"
        fi
    done

    echo "--- Dostępne pliki firmware UEFI (OVMF) ---"
    if [ -d /usr/share/edk2/ovmf ]; then
        ls -1 /usr/share/edk2/ovmf/OVMF_CODE* /usr/share/edk2/ovmf/OVMF_VARS* 2>/dev/null | sed 's/^/  /' || echo "  Brak plików OVMF_CODE*"
    else
        echo "  Katalog /usr/share/edk2/ovmf jeszcze nie istnieje (pakiet edk2-ovmf nieobecny)"
    fi

    echo "--- Usługi libvirt ---"
    for svc in libvirtd.service virtqemud.socket virtnetworkd.socket; do
        en=$(systemctl is-enabled "$svc" 2>/dev/null || true)
        [ -z "$en" ] && en="brak"
        ac=$(systemctl is-active "$svc" 2>/dev/null || true)
        [ -z "$ac" ] && ac="nieaktywna"
        printf "  %-22s : enabled=%-12s | active=%s\n" "$svc" "$en" "$ac"
    done

    echo "--- Grupy użytkownika ($REAL_USER) ---"
    id "$REAL_USER" 2>/dev/null || true

    echo "--- Serwer dźwięku ---"
    pgrep -u "$REAL_USER" -la 'pipewire|wireplumber|pulseaudio' 2>/dev/null || echo "Brak aktywnego procesu PipeWire/PulseAudio dla $REAL_USER"

    echo "--- Wykryte pliki .iso (Pobrane / Downloads / libvirt) ---"
    FOUND_ISO=0
    for dir in "$REAL_HOME/Pobrane" "$REAL_HOME/Downloads" "/var/lib/libvirt/images"; do
        if [ -d "$dir" ]; then
            while IFS= read -r iso; do
                [ -n "$iso" ] || continue
                FOUND_ISO=1
                du -h "$iso" 2>/dev/null | sed 's/^/  /'
            done < <(find "$dir" -maxdepth 2 -type f -iname "*.iso" 2>/dev/null)
        fi
    done
    [ "$FOUND_ISO" -eq 0 ] && echo "  Nie znaleziono plików .iso w standardowych katalogach."

    # --------------------------------------------------------------------------
    # 10. SZYBKIE PODSUMOWANIE WSTĘPNE
    # --------------------------------------------------------------------------
    sep "10. PODSUMOWANIE WSTĘPNE"

    GPU_COUNT=0
    command -v lspci >/dev/null 2>&1 && GPU_COUNT=$(lspci -Dn | awk '$2 ~ /^03(00|02|80):/' | wc -l)

    echo "1. Tryb UEFI                 : $([ -d /sys/firmware/efi ] && echo 'OK' || echo 'BRAK (wymagane UEFI!)')"
    echo "2. Urządzenie /dev/kvm       : $([ -e /dev/kvm ] && echo 'OK' || echo 'BRAK (włącz SVM / VT-x w BIOS!)')"
    echo "3. Aktywne grupy IOMMU       : $([ "$GRP_COUNT" -gt 0 ] && echo "OK ($GRP_COUNT grup)" || echo 'BRAK (włącz IOMMU / VT-d w BIOS!)')"
    if [ "$GPU_COUNT" -ge 2 ]; then
        GPU_MSG="Dual-GPU możliwe (np. iGPU dla Fedory + RTX 4080 dla Windows) - idealnie!"
    elif [ "$GPU_COUNT" -eq 1 ]; then
        GPU_MSG="1 GPU wykryte - Single-GPU passthrough lub wyłączone iGPU w BIOS"
    else
        GPU_MSG="nie wykryto (sprawdź pakiet pciutils / lspci)"
    fi
    echo "4. Liczba wykrytych GPU      : $GPU_COUNT ($GPU_MSG)"
    echo "5. Odczyt PCIe ReBAR (sudo)  : $([ "$IS_ROOT" -eq 1 ] && echo 'OK (pełny odczyt)' || echo 'OGRANICZONY (uruchom z sudo dla sprawdzenia ReBAR i prędkości PCIe)')"
    echo ""
    echo "Raport został zapisany w pliku: $REPORT_FILE"
    if command -v wl-copy >/dev/null 2>&1; then
        echo "Wskazówka (Wayland): skopiuj cały raport do schowka jednym poleceniem:"
        echo "  wl-copy < $REPORT_FILE"
    elif command -v xclip >/dev/null 2>&1; then
        echo "Wskazówka (X11): skopiuj cały raport do schowka jednym poleceniem:"
        echo "  xclip -selection clipboard < $REPORT_FILE"
    fi
    echo "######################################################################"
}

generuj_raport 2>&1 | tee "$REPORT_FILE"

if [ "$IS_ROOT" -eq 1 ] && [ -f "$REPORT_FILE" ]; then
    REAL_GRP=$(id -gn "$REAL_USER" 2>/dev/null || echo "$REAL_USER")
    chown "$REAL_USER:$REAL_GRP" "$REPORT_FILE" 2>/dev/null || true
fi
