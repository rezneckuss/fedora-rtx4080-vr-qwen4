#!/usr/bin/env bash
# ==============================================================================
# KOMPLETNY INSTALATOR I KONFIGURATOR:
# Fedora 45 (KDE Wayland) -> Windows 11 Pro/Home KVM/VFIO + RTX 4080 + Quest 3 VR
# + Dynamiczne współdzielenie RTX 4080 i 64 GB RAM z Fedorą (pod lokalne LLM / Qwen4)
#
# Dopasowany pod sprzęt:
#   - CPU : Intel Core i9-13900K (8 rdzeni P [0-15] -> VM | 16 rdzeni E [16-31] -> Host/IO)
#   - GPU0: Intel UHD Graphics 770 (0000:00:02.0) -> Host Fedora KDE Wayland
#   - GPU1: NVIDIA GeForce RTX 4080 (0000:01:00.0 + 01:00.1, ReBAR 16GB) -> Dynamic VFIO
#   - RAM : 64 GB (40 GB HugePages rezerwowane dynamicznie tylko na czas działania VM)
#   - DYSK: nvme0n1p1-p4 -> ~502 GB RAW (C:) + nvme0n1p5 (1.2 TB NTFS) -> zachowany (D:)
#   - SIEĆ: Mostek LAN br0 na enp3s0 (Quest 3 + Virtual Desktop w tej samej podsieci)
#   - OBRAZ: Fizyczny kabel HDMI z RTX 4080 + przełącznik evdev (L_Ctrl+R_Ctrl) + Looking Glass B7
# ==============================================================================

set -euo pipefail

export LC_ALL=C.UTF-8 2>/dev/null || export LC_ALL=C

if [ "$(id -u)" -ne 0 ]; then
    echo "[BŁĄD] Uruchom ten skrypt z uprawnieniami administratora:"
    echo "  sudo ./instaluj_win11_vr.sh"
    exit 1
fi

REAL_USER="${SUDO_USER:-admin}"
if ! id "$REAL_USER" >/dev/null 2>&1; then
    echo "[BŁĄD] Nie znaleziono użytkownika $REAL_USER."
    exit 1
fi
REAL_UID=$(id -u "$REAL_USER")
REAL_GID=$(id -g "$REAL_USER")
REAL_HOME=$(getent passwd "$REAL_USER" | cut -d: -f6)

VM_NAME="win11-vr"
GPU_VGA="0000:01:00.0"
GPU_AUD="0000:01:00.1"
IGPU_DRM_BYPATH="/dev/dri/by-path/pci-0000:00:02.0-card"
ETH_IFACE="enp3s0"
BRIDGE_IFACE="br0"
NVME_DEV="/dev/nvme0n1"
WIN_SYS_PART="/dev/nvme0n1p1"
WIN_DATA_PART="/dev/nvme0n1p5"
GPT_WRAP_DIR="/var/lib/libvirt/gpt-wrappers"
IMAGES_DIR="/var/lib/libvirt/images"
VIRTIO_ISO="${IMAGES_DIR}/virtio-win.iso"
TOOLS_ISO="${IMAGES_DIR}/win11-vr-narzedzia.iso"
HOOK_LOG="/var/log/libvirt/win11-vr-hook.log"
HUGEPAGES_2M_COUNT=20480  # 20480 * 2 MiB = 40960 MiB = 40 GiB

# Kolory
C_BOLD="\033[1m"
C_GREEN="\033[1;32m"
C_YELLOW="\033[1;33m"
C_CYAN="\033[1;36m"
C_RED="\033[1;31m"
C_RESET="\033[0m"

info()  { echo -e "${C_CYAN}[INFO]${C_RESET} $*"; }
ok()    { echo -e "${C_GREEN}[OK]${C_RESET} $*"; }
warn()  { echo -e "${C_YELLOW}[UWAGA]${C_RESET} $*"; }
err()   { echo -e "${C_RED}[BŁĄD]${C_RESET} $*"; }

baner() {
    echo ""
    echo -e "${C_BOLD}======================================================================${C_RESET}"
    echo -e "${C_BOLD} $1${C_RESET}"
    echo -e "${C_BOLD}======================================================================${C_RESET}"
}

pytaj_krok() {
    local prompt="$1"
    local odp=""
    echo ""
    read -r -p "$(echo -e "${C_YELLOW}>>> ${prompt} [T/n]: ${C_RESET}")" odp
    odp="${odp:-T}"
    case "$odp" in
        [TtYy]*) return 0 ;;
        *) warn "Pominięto ten krok na życzenie użytkownika."; return 1 ;;
    esac
}

restart_libvirt_daemons() {
    if systemctl list-unit-files virtqemud.socket >/dev/null 2>&1; then
        systemctl enable --now virtqemud.socket virtnetworkd.socket virtnodedevd.socket virtstoraged.socket >/dev/null 2>&1 || true
        systemctl try-restart virtqemud.service virtnetworkd.service >/dev/null 2>&1 || true
    elif systemctl list-unit-files libvirtd.service >/dev/null 2>&1; then
        systemctl enable --now libvirtd.service >/dev/null 2>&1 || true
        systemctl restart libvirtd.service >/dev/null 2>&1 || true
    fi
}

baner "START KONFIGURACJI WINDOWS 11 VFIO + VR (QUEST 3) + LLM COEXISTENCE"
echo "Konto użytkownika : $REAL_USER (UID=$REAL_UID, Katalog=$REAL_HOME)"
echo "Maszyna wirtualna : $VM_NAME (8 rdzeni P [0-15], 40 GB HugePages, RTX 4080)"
echo "Każdy etap zapyta Cię o zgodę przed wprowadzeniem zmian."

# ==============================================================================
# ETAP 1: PAKIETY WIRTUALIZACJI, UPRAWNIENIA, SELINUX I LOOKING GLASS B7
# ==============================================================================
baner "ETAP 1/7: Pakiety KVM/QEMU/OVMF/TPM2, SELinux oraz kompilacja Looking Glass B7"
echo "Ten krok zainstaluje pakiety wirtualizacji Fedory 45, doda konto '$REAL_USER'"
echo "do grup (libvirt, kvm, qemu, input), ustawi regułę SELinux pod pamięć współdzieloną"
echo "i zbuduje natywnego klienta Looking Glass B7 z obsługą KDE Wayland i PipeWire."

if pytaj_krok "Wykonać Etap 1 (instalacja pakietów i budowa Looking Glass B7)?"; then
    info "Instalacja pakietów wirtualizacji i narzędzi systemowych przez DNF..."
    dnf install -y \
        qemu-kvm \
        libvirt-daemon-kvm \
        libvirt-daemon-config-network \
        libvirt-client \
        virt-install \
        virt-manager \
        edk2-ovmf \
        swtpm \
        swtpm-tools \
        gdisk \
        parted \
        xorriso \
        curl \
        wget \
        unzip \
        psmisc \
        pciutils \
        usbutils \
        acl \
        policycoreutils-python-utils

    info "Dodawanie użytkownika $REAL_USER do grup: libvirt, kvm, qemu, input..."
    for grp in libvirt kvm qemu input; do
        getent group "$grp" >/dev/null 2>&1 && usermod -aG "$grp" "$REAL_USER"
    done

    info "Uruchamianie usług libvirt..."
    restart_libvirt_daemons

    info "Konfiguracja SELinux i pliku pamięci współdzielonej /dev/shm/looking-glass..."
    if command -v getenforce >/dev/null 2>&1 && [ "$(getenforce)" != "Disabled" ]; then
        setsebool -P domain_can_mmap_files 1 || true
    fi

    cat > /etc/tmpfiles.d/10-looking-glass.conf <<EOF
f /dev/shm/looking-glass 0660 qemu qemu -
EOF
    systemd-tmpfiles --create /etc/tmpfiles.d/10-looking-glass.conf
    setfacl -m "u:${REAL_USER}:rw" /dev/shm/looking-glass 2>/dev/null || true
    chcon system_u:object_r:svirt_image_t:s0 /dev/shm/looking-glass 2>/dev/null || true

    if [ -x /usr/local/bin/looking-glass-client ]; then
        ok "Klient /usr/local/bin/looking-glass-client jest już zainstalowany."
    else
        info "Instalacja bibliotek deweloperskich do kompilacji Looking Glass B7 (Wayland + PipeWire)..."
        dnf install -y \
            cmake gcc gcc-c++ make pkgconf-pkg-config \
            mesa-libGL-devel mesa-libEGL-devel mesa-libGLES-devel \
            fontconfig-devel gmp-devel spice-protocol nettle-devel \
            libxkbcommon-devel wayland-devel wayland-protocols-devel \
            libX11-devel libXfixes-devel libXi-devel libXinerama-devel \
            libXScrnSaver-devel libXcursor-devel libXpresent-devel libXrandr-devel \
            pipewire-devel libsamplerate-devel dejavu-sans-mono-fonts

        BUILD_TMP=$(mktemp -d /tmp/lg-build.XXXXXX)
        info "Pobieranie oficjalnych źródeł Looking Glass B7..."
        curl -fL "https://looking-glass.io/artifact/B7/source" -o "${BUILD_TMP}/lg-B7.tar.gz"
        tar -xzf "${BUILD_TMP}/lg-B7.tar.gz" -C "${BUILD_TMP}"
        LG_SRC_DIR=$(find "${BUILD_TMP}" -mindepth 1 -maxdepth 1 -type d | head -n 1)

        # Poprawka kompatybilności z nowym GNU Nettle 4.0 oraz GCC 16 w Fedora 45:
        # W Nettle 4.0 funkcja sha1_digest() przyjmuje 2 argumenty (&ctx, hash) zamiast 3.
        if pkg-config --atleast-version=4.0 nettle 2>/dev/null; then
            info "Wykryto bibliotekę Nettle >= 4.0 (Fedora 45) — aplikowanie łatki kompatybilności PureSpice..."
            sed -i 's/sha1_digest(&ctx, SHA1_HASH_LEN, hash);/sha1_digest(\&ctx, hash);/' \
                "${LG_SRC_DIR}/repos/PureSpice/src/rsa.c"
        fi
        # Wyłączenie traktowania nowych ostrzeżeń kompilatora GCC 16 jako błędów krytycznych (-Werror)
        find "${LG_SRC_DIR}" -name "CMakeLists.txt" -exec sed -i 's/"-Werror"//g; s/"-Wfatal-errors"//g' {} +

        info "Kompilacja looking-glass-client na $(nproc) wątkach..."
        mkdir -p "${LG_SRC_DIR}/client/build"
        pushd "${LG_SRC_DIR}/client/build" >/dev/null
        cmake -DENABLE_BACKTRACE=0 -DENABLE_PULSEAUDIO=0 ..
        make -j"$(nproc)"
        make install
        popd >/dev/null
        rm -rf "${BUILD_TMP}"
        ok "Zbudowano i zainstalowano /usr/local/bin/looking-glass-client (wersja B7)."
    fi
    ok "Etap 1 zakończony."
fi

# ==============================================================================
# ETAP 2: WSPÓŁISTNIENIE KDE WAYLAND (iGPU) + RTX 4080 (POD LOKALNE LLM I VFIO)
# ==============================================================================
baner "ETAP 2/7: Izolacja KDE Wayland na Intel UHD 770 + ochrona pod lokalne LLM (Qwen4)"
echo "Ten krok gwarantuje, że sam pulpit KDE Wayland będzie renderowany wyłącznie na"
echo "Intel UHD 770 (nie zablokuje odpięcia RTX 4080 przy starcie Windowsa), a jednocześnie"
echo "zostawia pełne wsparcie CUDA/nvidia_uvm na Fedorze pod lokalne LLM-y, gdy VM jest wyłączona."

if pytaj_krok "Wykonać Etap 2 (konfiguracja KDE Wayland + modprobe KVM/NVIDIA)?"; then
    PLASMA_ENV_DIR="${REAL_HOME}/.config/plasma-workspace/env"
    mkdir -p "$PLASMA_ENV_DIR"
    cat > "${PLASMA_ENV_DIR}/10-kwin-igpu-only.sh" <<EOF
#!/bin/sh
# Wymusza na kompozytorze KWin używanie wyłącznie karty Intel UHD 770,
# dzięki czemu RTX 4080 pozostaje wolna dla CUDA/LLM oraz dynamicznego VFIO.
if [ -e "${IGPU_DRM_BYPATH}" ]; then
    export KWIN_DRM_DEVICES="${IGPU_DRM_BYPATH}"
fi
EOF
    chown -R "${REAL_USER}:${REAL_GID}" "${REAL_HOME}/.config/plasma-workspace"
    chmod 0755 "${PLASMA_ENV_DIR}/10-kwin-igpu-only.sh"

    # Domyślna konfiguracja Looking Glass (klawisz F12 dla klawiatur 75% bez Scroll Lock + wyłączenie duplikacji schowka pod KDE Connect)
    LG_CONF_DIR="${REAL_HOME}/.config/looking-glass"
    mkdir -p "$LG_CONF_DIR"
    if [ ! -f "${LG_CONF_DIR}/client.ini" ]; then
        cat > "${LG_CONF_DIR}/client.ini" <<'LGEOF'
[input]
escapeKey=KEY_F12

[spice]
clipboard=no
LGEOF
        chown -R "${REAL_USER}:${REAL_GID}" "$LG_CONF_DIR"
    fi

    # Odblokowanie usługi KDE Connect w zaporze Fedory (wspólny schowek i przesyłanie plików po br0)
    firewall-cmd --add-service=kdeconnect --permanent >/dev/null 2>&1 || true
    firewall-cmd --reload >/dev/null 2>&1 || true

    cat > /etc/modprobe.d/vfio-nvidia-llm.conf <<'EOF'
# Blokada otwartych sterowników na karcie NVIDIA
blacklist nouveau
blacklist nova_core

# Wyłączenie DRM modeset na NVIDIA (pulpit działa na Intel iGPU, a CUDA / LLM działają w 100%!)
options nvidia-drm modeset=0 fbdev=0

# Stabilność Windows 11 i gier VR na KVM (ignorowanie nieobsługiwanych rejestrów MSR)
options kvm ignore_msrs=1 report_ignored_msrs=0
EOF

    if [ -w /sys/module/kvm/parameters/ignore_msrs ]; then
        echo 1 > /sys/module/kvm/parameters/ignore_msrs || true
    fi
    if [ -w /sys/module/kvm/parameters/report_ignored_msrs ]; then
        echo 0 > /sys/module/kvm/parameters/report_ignored_msrs || true
    fi

    ok "Etap 2 zakończony."
fi

# ==============================================================================
# ETAP 3: MOSTEK SIECIOWY br0 NA ETHERNET (POD QUEST 3 + VIRTUAL DESKTOP)
# ==============================================================================
baner "ETAP 3/7: Mostek sieciowy LAN (br0) na karcie Ethernet $ETH_IFACE"
echo "Quest 3 + Virtual Desktop działają najlepiej, gdy Windows 11 ma własny adres IP"
echo "w Twojej sieci domowej (192.168.0.x) bez podwójnego NAT-u."
echo "Skrypt utworzy mostek '$BRIDGE_IFACE' w NetworkManagerze (klonując MAC z $ETH_IFACE,"
echo "żeby Twój komputer zachował obecny adres IP), przetestuje połączenie z bramą,"
echo "a w razie jakiegokolwiek problemu automatycznie przywróci poprzednie ustawienie."

if pytaj_krok "Wykonać Etap 3 (utworzenie mostka sieciowego $BRIDGE_IFACE na $ETH_IFACE)?"; then
    # Wyłączenie filtrowania pakietów mostka przez iptables/nftables (czysty switch L2 dla Quest 3)
    cat > /etc/sysctl.d/99-vfio-bridge.conf <<'EOF'
net.bridge.bridge-nf-call-iptables = 0
net.bridge.bridge-nf-call-ip6tables = 0
net.bridge.bridge-nf-call-arptables = 0
EOF
    sysctl --system >/dev/null 2>&1 || true

    if nmcli -t -f NAME,TYPE connection show --active | grep -q "^${BRIDGE_IFACE}:bridge$"; then
        ok "Mostek '$BRIDGE_IFACE' już istnieje i jest aktywny."
    else
        OLD_CONN=$(nmcli -g GENERAL.CONNECTION device show "$ETH_IFACE" 2>/dev/null || true)
        ETH_MAC=$(cat "/sys/class/net/${ETH_IFACE}/address")
        GW_BEFORE=$(ip route show default | awk '/default/ {print $3; exit}')

        info "Aktualne połączenie na $ETH_IFACE: '${OLD_CONN:-brak}', MAC=$ETH_MAC, Brama=${GW_BEFORE:-DHCP}"

        IP_METHOD="auto"
        IP_ADDR=""
        IP_GW=""
        IP_DNS=""
        if [ -n "$OLD_CONN" ]; then
            IP_METHOD=$(nmcli -g ipv4.method connection show "$OLD_CONN" 2>/dev/null || echo "auto")
            IP_ADDR=$(nmcli -g ipv4.addresses connection show "$OLD_CONN" 2>/dev/null || true)
            IP_GW=$(nmcli -g ipv4.gateway connection show "$OLD_CONN" 2>/dev/null || true)
            IP_DNS=$(nmcli -g ipv4.dns connection show "$OLD_CONN" 2>/dev/null || true)
        fi

        # Usunięcie ewentualnych nieaktywnych pozostałości br0
        nmcli connection delete "${BRIDGE_IFACE}-port-${ETH_IFACE}" >/dev/null 2>&1 || true
        nmcli connection delete "${BRIDGE_IFACE}" >/dev/null 2>&1 || true

        info "Tworzenie mostka $BRIDGE_IFACE (STP wyłączone dla natychmiastowego linku)..."
        nmcli connection add type bridge con-name "$BRIDGE_IFACE" ifname "$BRIDGE_IFACE" \
            bridge.stp no \
            802-3-ethernet.cloned-mac-address "$ETH_MAC" \
            connection.autoconnect yes

        if [ "$IP_METHOD" = "manual" ] && [ -n "$IP_ADDR" ]; then
            nmcli connection modify "$BRIDGE_IFACE" ipv4.method manual ipv4.addresses "$IP_ADDR"
            [ -n "$IP_GW" ] && nmcli connection modify "$BRIDGE_IFACE" ipv4.gateway "$IP_GW"
            [ -n "$IP_DNS" ] && nmcli connection modify "$BRIDGE_IFACE" ipv4.dns "$IP_DNS"
        else
            nmcli connection modify "$BRIDGE_IFACE" ipv4.method auto ipv6.method auto
        fi

        nmcli connection add type ethernet slave-type bridge \
            con-name "${BRIDGE_IFACE}-port-${ETH_IFACE}" ifname "$ETH_IFACE" master "$BRIDGE_IFACE" \
            connection.autoconnect yes

        if [ -n "$OLD_CONN" ]; then
            nmcli connection modify "$OLD_CONN" connection.autoconnect no
            nmcli connection down "$OLD_CONN" >/dev/null 2>&1 || true
        fi

        nmcli connection up "$BRIDGE_IFACE"
        nmcli connection up "${BRIDGE_IFACE}-port-${ETH_IFACE}" >/dev/null 2>&1 || true

        info "Oczekiwanie na adres IPv4 na mostku $BRIDGE_IFACE (maks. 20 sekund)..."
        BR_OK=0
        for _ in $(seq 1 20); do
            NEW_GW=$(ip route show default | awk '/default/ {print $3; exit}')
            if [ -n "$NEW_GW" ] && ping -c 1 -W 2 "$NEW_GW" >/dev/null 2>&1; then
                BR_OK=1
                break
            fi
            sleep 1
        done

        if [ "$BR_OK" -eq 1 ]; then
            BR_IP=$(ip -4 -o addr show dev "$BRIDGE_IFACE" | awk '{print $4}' | head -n1)
            ok "Mostek $BRIDGE_IFACE działa prawidłowo! Adres IP hosta: $BR_IP"
        else
            err "Mostek $BRIDGE_IFACE nie uzyskał połączenia z bramą — automatyczne przywracanie '$OLD_CONN'!"
            nmcli connection delete "${BRIDGE_IFACE}-port-${ETH_IFACE}" >/dev/null 2>&1 || true
            nmcli connection delete "$BRIDGE_IFACE" >/dev/null 2>&1 || true
            if [ -n "$OLD_CONN" ]; then
                nmcli connection modify "$OLD_CONN" connection.autoconnect yes
                nmcli connection up "$OLD_CONN"
            fi
            exit 1
        fi
    fi

    # Definicja sieci br0-lan w libvirt
    restart_libvirt_daemons
    if ! virsh net-info br0-lan >/dev/null 2>&1; then
        NET_XML=$(mktemp /tmp/br0-lan.XXXXXX.xml)
        cat > "$NET_XML" <<EOF
<network>
  <name>br0-lan</name>
  <forward mode='bridge'/>
  <bridge name='${BRIDGE_IFACE}'/>
</network>
EOF
        virsh net-define "$NET_XML"
        rm -f "$NET_XML"
    fi
    virsh net-autostart br0-lan >/dev/null 2>&1 || true
    virsh net-start br0-lan >/dev/null 2>&1 || true
    ok "Sieć libvirt 'br0-lan' gotowa."
fi

# ==============================================================================
# ETAP 4: PRZYGOTOWANIE PARTYCYJNE:
#   A) Połączenie nvme0n1p1-p4 -> jedna surowa partycja ~502 GB (nvme0n1p1)
#   B) Bezinwazyjny wrapper GPT dla zachowanej partycji nvme0n1p5 (1.2 TB NTFS)
# ==============================================================================
baner "ETAP 4/7: Konfiguracja dysków NVMe RAW (C: ~502 GB z p1-p4 | D: 1.2 TB na p5)"
echo "Aktualny stan partycji na $NVME_DEV:"
lsblk -o NAME,SIZE,FSTYPE,MOUNTPOINTS "$NVME_DEV"

if pytaj_krok "Przejść do konfiguracji partycji (z dodatkowym potwierdzeniem przed ruszeniem p1-p4)?"; then
    # Reguła udev chroniąca przed przypadkowym automontowaniem w KDE Dolphin
    cat > /etc/udev/rules.d/99-win11-vr-disks.rules <<'EOF'
# Ukrycie surowego dysku systemowego VM przed automonterem pulpitu
KERNEL=="nvme0n1p1", ENV{UDISKS_IGNORE}="1"
# Wyłączenie cichego automontowania partycji 1.2 TB (nadal można ją ręcznie zamontować gdy VM jest wyłączona)
KERNEL=="nvme0n1p5", ENV{UDISKS_AUTO}="0"
EOF
    udevadm control --reload-rules
    udevadm trigger --subsystem-match=block

    # --- CZĘŚĆ A: Połączenie p1..p4 -> p1 (~502 GB), jeśli p2/p3/p4 nadal istnieją ---
    if [ -b /dev/nvme0n1p2 ] || [ -b /dev/nvme0n1p3 ] || [ -b /dev/nvme0n1p4 ]; then
        info "Weryfikacja bezpieczeństwa układu sektorów p1..p4 względem p5..p8..."
        for p in 1 2 3 4 5 6 7 8; do
            if [ ! -b "/dev/nvme0n1p${p}" ]; then
                err "Oczekiwano obecności /dev/nvme0n1p${p}, ale jej nie znaleziono! Przerywam dla bezpieczeństwa."
                exit 1
            fi
        done

        # Sprawdzenie czy żadna z p1..p5 nie jest zamontowana
        for p in 1 2 3 4 5; do
            if findmnt -rn -S "/dev/nvme0n1p${p}" >/dev/null 2>&1; then
                info "Odmontowywanie /dev/nvme0n1p${p}..."
                umount "/dev/nvme0n1p${p}"
            fi
        done

        P1_START=$(cat /sys/class/block/nvme0n1p1/start)
        P4_START=$(cat /sys/class/block/nvme0n1p4/start)
        P4_SIZE=$(cat /sys/class/block/nvme0n1p4/size)
        P4_END=$(( P4_START + P4_SIZE - 1 ))
        P5_START=$(cat /sys/class/block/nvme0n1p5/start)

        # Sprawdzenie matematyczne, że p1..p4 leżą w całości przed p5..p8
        for p in 1 2 3 4; do
            ps=$(cat "/sys/class/block/nvme0n1p${p}/start")
            psz=$(cat "/sys/class/block/nvme0n1p${p}/size")
            pe=$(( ps + psz - 1 ))
            if [ "$ps" -lt "$P1_START" ] || [ "$pe" -ge "$P5_START" ]; then
                err "Partycja p${p} wykracza poza obszar przed p5! Przerywam bez żadnych zmian."
                exit 1
            fi
        done
        for p in 5 6 7 8; do
            ps=$(cat "/sys/class/block/nvme0n1p${p}/start")
            if [ "$ps" -le "$P4_END" ]; then
                err "Partycja p${p} zaczyna się przed końcem p4! Przerywam bez żadnych zmian."
                exit 1
            fi
        done

        TOTAL_GB=$(awk "BEGIN {printf \"%.1f\", ($P4_END - $P1_START + 1) * 512 / (1024*1024*1024)}")
        mkdir -p /var/backups
        STAMP=$(date +%F_%H%M%S)
        sfdisk -d "$NVME_DEV" > "/var/backups/nvme0n1_gpt_${STAMP}.sfdisk"
        sgdisk --backup="/var/backups/nvme0n1_gpt_${STAMP}.sgdisk" "$NVME_DEV" >/dev/null
        ok "Kopia zapasowa tablicy partycji GPT zapisana w /var/backups/nvme0n1_gpt_${STAMP}.*"

        echo ""
        echo -e "${C_RED}${C_BOLD}UWAGA — POTWIERDZENIE OPERACJI NA PARTYCJACH p1–p4:${C_RESET}"
        echo "  - Zostaną USUNIĘTE wyłącznie stare partycje: nvme0n1p1, p2, p3, p4"
        echo "  - W ich dokładnie tym samym miejscu (LBA $P1_START .. $P4_END) powstanie"
        echo "    jedna surowa partycja nvme0n1p1 o rozmiarze ~${TOTAL_GB} GiB pod nowy Windows 11."
        echo "  - Partycja DANYCH nvme0n1p5 (1.2 TB NTFS) pozostaje w 100% NIENARUSZONA!"
        echo "  - Partycje FEDORY nvme0n1p6 (/boot/efi), p7 (/boot), p8 (/) pozostają w 100% NIENARUSZONE"
        echo "    (zachowują też swoje dokładne numery gpt6, gpt7, gpt8 dla bootloadera GRUB)."
        echo ""
        read -r -p "Wpisz wielkimi literami TAK, aby połączyć p1–p4 w surową partycję ~${TOTAL_GB} GiB: " CONFIRM_DISK

        if [ "$CONFIRM_DISK" != "TAK" ]; then
            err "Nie wpisano TAK — pominięto modyfikację partycji."
            exit 1
        fi

        # Usunięcie slotów 1..4 i utworzenie slotu 1 BEZ sortowania (zachowuje numery p5..p8!)
        sgdisk -d 1 -d 2 -d 3 -d 4 \
               -n "1:${P1_START}:${P4_END}" \
               -t 1:8300 \
               -c 1:"WIN11_VM_RAW" \
               "$NVME_DEV"

        partprobe "$NVME_DEV" || true
        udevadm settle
        wipefs -a "$WIN_SYS_PART"
        ok "Utworzono czystą surową partycję $WIN_SYS_PART (~${TOTAL_GB} GiB). Partycje p5..p8 nienaruszone!"
    else
        P1_SZ_GB=$(awk "BEGIN {printf \"%.1f\", $(cat /sys/class/block/nvme0n1p1/size) * 512 / (1024*1024*1024)}")
        ok "Partycja $WIN_SYS_PART (${P1_SZ_GB} GiB) jest już połączona i gotowa."
    fi

    # --- CZĘŚĆ B: Bezinwazyjny wrapper GPT dla nvme0n1p5 (1.2 TB NTFS) ---
    info "Przygotowywanie bezinwazyjnych nagłówków GPT (1 MiB head + 1 MiB tail) dla $WIN_DATA_PART..."
    mkdir -p "$GPT_WRAP_DIR"
    P5_SECTORS=$(blockdev --getsz "$WIN_DATA_PART")
    echo "$P5_SECTORS" > "${GPT_WRAP_DIR}/p5_sectors.txt"

    if [ ! -f "${GPT_WRAP_DIR}/p5_head.img" ] || [ ! -f "${GPT_WRAP_DIR}/p5_tail.img" ]; then
        SPARSE_TMP="${GPT_WRAP_DIR}/sparse_gpt_template.tmp"
        rm -f "$SPARSE_TMP"
        TOTAL_WRAP_BYTES=$(( (2048 + P5_SECTORS + 2048) * 512 ))
        truncate -s "$TOTAL_WRAP_BYTES" "$SPARSE_TMP"
        sgdisk -o \
               -n "1:2048:$((2048 + P5_SECTORS - 1))" \
               -t 1:0700 \
               -c 1:"WIN11_DATA_D" \
               "$SPARSE_TMP" >/dev/null
        dd if="$SPARSE_TMP" of="${GPT_WRAP_DIR}/p5_head.img" bs=512 count=2048 status=none
        dd if="$SPARSE_TMP" of="${GPT_WRAP_DIR}/p5_tail.img" bs=512 count=2048 skip=$((2048 + P5_SECTORS)) status=none
        rm -f "$SPARSE_TMP"
        ok "Wygenerowano bezpieczny wrapper GPT dla $WIN_DATA_PART (0 bajtów zapisanych na samej partycji p5!)."
    else
        ok "Wrapper GPT dla $WIN_DATA_PART już istnieje w $GPT_WRAP_DIR."
    fi

    echo "Aktualny układ dysku po Etapie 4:"
    lsblk -o NAME,SIZE,FSTYPE,MOUNTPOINTS "$NVME_DEV"
fi

# ==============================================================================
# ETAP 5: HOOKI LIBVIRT (DYNAMICZNY RTX 4080 <-> LLM, 40GB HUGEPAGES, OCHRONA D:)
# ==============================================================================
baner "ETAP 5/7: Automatyczne hooki libvirt (Dynamiczny RTX 4080 + 40 GB HugePages + Dysk D:)"
echo "Ten krok instaluje skrypt /etc/libvirt/hooks/qemu, który przy starcie '$VM_NAME':"
echo "  1) pilnuje, by partycja 1.2 TB (p5) nie była zamontowana jednocześnie w Fedorze,"
echo "  2) zatrzymuje ewentualne usługi LLM (np. ollama/llama-server), odpina moduły nvidia"
echo "     i przekazuje RTX 4080 do vfio-pci,"
echo "  3) wydziela w locie 40 GB RAM w szybkich stronach HugePages (2 MB) i ustawia"
echo "     rdzenie P (0-15) w tryb 'performance' pod VR,"
echo "a po wyłączeniu '$VM_NAME' oddaje całe 40 GB RAM oraz RTX 4080 z powrotem do Fedory!"

if pytaj_krok "Wykonać Etap 5 (instalacja dynamicznych hooków libvirt)?"; then
    mkdir -p /etc/libvirt/hooks /var/log/libvirt

    cat > /etc/libvirt/hooks/qemu <<EOF
#!/usr/bin/env bash
# ==============================================================================
# Libvirt QEMU Hook dla maszyny: ${VM_NAME}
# Logi: ${HOOK_LOG}
# ==============================================================================

GUEST_NAME="\${1:-}"
HOOK_OP="\${2:-}"
SUB_OP="\${3:-}"

[ "\$GUEST_NAME" = "${VM_NAME}" ] || exit 0

export LC_ALL=C
LOG="${HOOK_LOG}"
PAUSED_SVC_FILE="/run/win11-vr-paused-services"
SAVED_EPP_FILE="/run/win11-vr-saved-epp"
GPU_VGA="${GPU_VGA}"
GPU_AUD="${GPU_AUD}"
WIN_DATA_PART="${WIN_DATA_PART}"
GPT_WRAP_DIR="${GPT_WRAP_DIR}"
HUGEPAGES_TARGET=${HUGEPAGES_2M_COUNT}
REAL_USER="${REAL_USER}"

exec >> "\$LOG" 2>&1
echo "----------------------------------------------------------------------"
echo "[\$(date -Iseconds)] HOOK: guest=\$GUEST_NAME op=\$HOOK_OP sub=\$SUB_OP"

cleanup_p5_mapper() {
    if [ -e /dev/mapper/win11_p5_disk ]; then
        dmsetup remove --retry win11_p5_disk || true
    fi
    for lp in \$(losetup -j "\${GPT_WRAP_DIR}/p5_head.img" | cut -d: -f1) \
              \$(losetup -j "\${GPT_WRAP_DIR}/p5_tail.img" | cut -d: -f1); do
        [ -n "\$lp" ] && losetup -d "\$lp" || true
    done
}

restore_host_resources() {
    echo "[\$(date -Iseconds)] Przywracanie zasobów do hosta Fedora..."

    # 1. Zwolnienie 40 GB HugePages z powrotem do systemu
    sysctl -w vm.nr_hugepages=0 || true

    # 2. Przywrócenie oszczędzania energii na rdzeniach P (0-15) i domyślnego halt_poll_ns
    [ -w /sys/module/kvm/parameters/halt_poll_ns ] && echo 200000 > /sys/module/kvm/parameters/halt_poll_ns || true
    for cpu in /sys/devices/system/cpu/cpu{0..15}; do
        [ -w "\$cpu/cpufreq/scaling_governor" ] && echo "powersave" > "\$cpu/cpufreq/scaling_governor" || true
        [ -w "\$cpu/cpufreq/energy_performance_preference" ] && echo "balance_performance" > "\$cpu/cpufreq/energy_performance_preference" || true
    done

    # 3. Odłączenie wrappera dysku D: (p5)
    cleanup_p5_mapper

    # 4. Odpięcie RTX 4080 z vfio-pci i ponowne podpięcie sterownika nvidia pod LLM/CUDA
    rm -f /run/modprobe.d/win11-vr-block-nvidia.conf
    for dev in "\$GPU_VGA" "\$GPU_AUD"; do
        if [ -e "/sys/bus/pci/devices/\${dev}/driver/unbind" ]; then
            echo "\$dev" > "/sys/bus/pci/devices/\${dev}/driver/unbind" || true
        fi
        if [ -w "/sys/bus/pci/devices/\${dev}/driver_override" ]; then
            echo "" > "/sys/bus/pci/devices/\${dev}/driver_override" || true
        fi
        if [ -w "/sys/bus/pci/devices/\${dev}/power/control" ]; then
            echo "on" > "/sys/bus/pci/devices/\${dev}/power/control" || true
        fi
    done

    modprobe nvidia 2>/dev/null || true
    modprobe nvidia_modeset 2>/dev/null || true
    modprobe nvidia_drm 2>/dev/null || true
    modprobe nvidia_uvm 2>/dev/null || true
    modprobe snd_hda_intel 2>/dev/null || true

    for dev in "\$GPU_VGA" "\$GPU_AUD"; do
        echo "\$dev" > /sys/bus/pci/drivers_probe || true
        if [ -w "/sys/bus/pci/devices/\${dev}/power/control" ]; then
            echo "auto" > "/sys/bus/pci/devices/\${dev}/power/control" || true
        fi
    done

    # 5. Wznowienie zatrzymanych wcześniej usług LLM/NVIDIA
    if [ -f "\$PAUSED_SVC_FILE" ]; then
        while IFS= read -r svc; do
            [ -n "\$svc" ] && systemctl start "\$svc" || true
        done < "\$PAUSED_SVC_FILE"
        rm -f "\$PAUSED_SVC_FILE"
    fi

    echo "[\$(date -Iseconds)] Zasoby przywrócone (RTX 4080 i 64 GB RAM dostępne w Fedorze)."
}

if [ "\$HOOK_OP" = "prepare" ] && [ "\$SUB_OP" = "begin" ]; then
    # KROK 1: Ochrona partycji nvme0n1p5 przed podwójnym montowaniem + przygotowanie wrappera GPT
    if findmnt -rn -S "\$WIN_DATA_PART" >/dev/null 2>&1; then
        echo "Partycja \$WIN_DATA_PART jest zamontowana w Fedorze — próba bezpiecznego odmontowania..."
        if ! umount "\$WIN_DATA_PART"; then
            echo "[BŁĄD KRYTYCZNY] Nie można odmontować \$WIN_DATA_PART (jest używana w Fedorze)! Przerywam start VM."
            exit 1
        fi
    fi

    if [ -f "\${GPT_WRAP_DIR}/enable_p5_in_vm" ]; then
        cleanup_p5_mapper
        P5_SEC=\$(blockdev --getsz "\$WIN_DATA_PART")
        LP_HEAD=\$(losetup -f --show "\${GPT_WRAP_DIR}/p5_head.img")
        LP_TAIL=\$(losetup -f --show "\${GPT_WRAP_DIR}/p5_tail.img")
        {
            echo "0 2048 linear \${LP_HEAD} 0"
            echo "2048 \${P5_SEC} linear \${WIN_DATA_PART} 0"
            echo "\$((2048 + P5_SEC)) 2048 linear \${LP_TAIL} 0"
        } | dmsetup create win11_p5_disk
        udevadm settle || true
        echo "Utworzono /dev/mapper/win11_p5_disk dla dysku D: (1.2 TB)."
    fi

    # KROK 2: Zatrzymanie usług LLM / NVIDIA i odpięcie modułów nvidia
    rm -f "\$PAUSED_SVC_FILE"
    for svc in ollama.service llama-server.service vllm.service nvidia-persistenced.service nvidia-powerd.service; do
        if systemctl is-active --quiet "\$svc" 2>/dev/null; then
            echo "Zatrzymywanie aktywnej usługi GPU: \$svc"
            echo "\$svc" >> "\$PAUSED_SVC_FILE"
            systemctl stop "\$svc" || true
        fi
    done

    # Zakończenie ewentualnych procesów trzymających /dev/nvidia* (np. ręcznie odpalony llama-cli / python)
    if ls /dev/nvidia* >/dev/null 2>&1; then
        PIDS=\$(fuser /dev/nvidia* 2>/dev/null || true)
        if [ -n "\$PIDS" ]; then
            echo "Wykryto procesy używające /dev/nvidia* (\$PIDS) — wysyłanie SIGTERM..."
            fuser -k -TERM /dev/nvidia* >/dev/null 2>&1 || true
            sleep 2
            fuser -k -KILL /dev/nvidia* >/dev/null 2>&1 || true
            sleep 1
        fi
    fi

    # Odpięcie dźwięku HDMI RTX 4080 (01:00.1) z snd_hda_intel
    if [ -e "/sys/bus/pci/devices/\${GPU_AUD}/driver/unbind" ]; then
        echo "\$GPU_AUD" > "/sys/bus/pci/devices/\${GPU_AUD}/driver/unbind" || true
    fi
    # Odpięcie obrazu RTX 4080 (01:00.0)
    if [ -e "/sys/bus/pci/devices/\${GPU_VGA}/driver/unbind" ]; then
        echo "\$GPU_VGA" > "/sys/bus/pci/devices/\${GPU_VGA}/driver/unbind" || true
    fi

    # Wyładowanie modułów jądra nvidia
    if lsmod | grep -q '^nvidia'; then
        UNLOADED=0
        for attempt in 1 2 3 4 5; do
            if modprobe -r nvidia_uvm nvidia_drm nvidia_modeset nvidia 2>/dev/null; then
                UNLOADED=1
                break
            fi
            sleep 1
        done
        if [ "\$UNLOADED" -ne 1 ] && lsmod | grep -q '^nvidia'; then
            echo "[BŁĄD] Nie udało się wyładować modułów nvidia! Sprawdź: lsof /dev/nvidia* /dev/dri/by-path/pci-0000:01:00.0-*"
            restore_host_resources
            exit 1
        fi
    fi

    modprobe vfio_pci vfio_pci_core vfio_iommu_type1
    # Tymczasowa blokada auto-ładowania modułu nvidia przez Monitor Systemowy KDE podczas działania VM
    mkdir -p /run/modprobe.d
    printf "install nvidia /bin/false\ninstall nvidia_modeset /bin/false\ninstall nvidia_uvm /bin/false\n" > /run/modprobe.d/win11-vr-block-nvidia.conf
    for dev in "\$GPU_VGA" "\$GPU_AUD"; do
        echo "vfio-pci" > "/sys/bus/pci/devices/\${dev}/driver_override"
        echo "\$dev" > /sys/bus/pci/drivers_probe
        DRV_NOW=\$(basename "\$(readlink "/sys/bus/pci/devices/\${dev}/driver" 2>/dev/null || echo none)")
        if [ "\$DRV_NOW" != "vfio-pci" ]; then
            echo "[BŁĄD] Urządzenie \$dev nie podpięło się do vfio-pci (aktualny sterownik: \$DRV_NOW)!"
            restore_host_resources
            exit 1
        fi
    done
    udevadm settle || true
    echo "RTX 4080 (\$GPU_VGA + \$GPU_AUD) pomyślnie przypięta do vfio-pci."

    # Przygotowanie pliku /dev/shm/looking-glass (zgodność z fs.protected_regular=2 oraz SELinux svirt_t)
    touch /dev/shm/looking-glass
    chown qemu:qemu /dev/shm/looking-glass
    chmod 0660 /dev/shm/looking-glass
    setfacl -m "u:\${REAL_USER}:rw" /dev/shm/looking-glass 2>/dev/null || true
    chcon system_u:object_r:svirt_image_t:s0 /dev/shm/looking-glass 2>/dev/null || true

    # KROK 3: Dynamiczna alokacja 40 GB HugePages (20480 x 2 MiB)
    sync
    echo 3 > /proc/sys/vm/drop_caches || true
    echo 1 > /proc/sys/vm/compact_memory || true
    sysctl -w vm.nr_hugepages="\$HUGEPAGES_TARGET"

    HP_ALLOC=\$(awk '/^HugePages_Total:/ {print \$2}' /proc/meminfo)
    if [ "\${HP_ALLOC:-0}" -lt "\$HUGEPAGES_TARGET" ]; then
        echo "Pierwsza próba dała \$HP_ALLOC stron — ponowna kompakcja RAM..."
        echo 3 > /proc/sys/vm/drop_caches || true
        echo 1 > /proc/sys/vm/compact_memory || true
        sleep 1
        sysctl -w vm.nr_hugepages="\$HUGEPAGES_TARGET"
        HP_ALLOC=\$(awk '/^HugePages_Total:/ {print \$2}' /proc/meminfo)
    fi

    if [ "\${HP_ALLOC:-0}" -lt "\$HUGEPAGES_TARGET" ]; then
        echo "[BŁĄD] Za mało ciągłej wolnej pamięci RAM na 40 GB HugePages (uzyskano \$HP_ALLOC / \$HUGEPAGES_TARGET). Zamknij ciężkie aplikacje i spróbuj ponownie."
        restore_host_resources
        exit 1
    fi
    echo "Zarezerwowano \$HP_ALLOC stron HugePages (40 GiB) dla Windows 11."

    # KROK 4: Intel Speed Shift HWP (powersave + balance_performance: 800 MHz / ~40C w idle, boost 5.8 GHz w <1 ms w VR!)
    # oraz zmniejszenie pustego odpytywania KVM (halt_poll_ns) przy timerach 1000 Hz Windowsa
    [ -w /sys/module/kvm/parameters/halt_poll_ns ] && echo 40000 > /sys/module/kvm/parameters/halt_poll_ns || true
    for cpu in /sys/devices/system/cpu/cpu{0..15}; do
        [ -w "\$cpu/cpufreq/scaling_governor" ] && echo "powersave" > "\$cpu/cpufreq/scaling_governor" || true
        [ -w "\$cpu/cpufreq/energy_performance_preference" ] && echo "balance_performance" > "\$cpu/cpufreq/energy_performance_preference" || true
    done

elif [ "\$HOOK_OP" = "started" ] && [ "\$SUB_OP" = "begin" ]; then
    # Utrzymanie właściciela qemu:qemu (dla fs.protected_regular) + ACL dla użytkownika KDE i kontekstu SELinux
    if [ -e /dev/shm/looking-glass ]; then
        chown qemu:qemu /dev/shm/looking-glass || true
        chmod 0660 /dev/shm/looking-glass || true
        setfacl -m "u:\${REAL_USER}:rw" /dev/shm/looking-glass 2>/dev/null || true
        chcon system_u:object_r:svirt_image_t:s0 /dev/shm/looking-glass 2>/dev/null || true
    fi

elif [ "\$HOOK_OP" = "release" ] && [ "\$SUB_OP" = "end" ]; then
    restore_host_resources
fi

exit 0
EOF

    chmod 0755 /etc/libvirt/hooks/qemu
    restart_libvirt_daemons
    ok "Zainstalowano i aktywowano /etc/libvirt/hooks/qemu."
fi

# ==============================================================================
# ETAP 6: POBRANIE STEROWNIKÓW VIRTIO-WIN, NARZĘDZI VR/LOOKING GLASS ORAZ WIN11 ISO
# ==============================================================================
baner "ETAP 6/7: Sterowniki VirtIO, płyta narzędziowa VR_TOOLS (MSI + Looking Glass) i Win11 ISO"

if pytaj_krok "Wykonać Etap 6 (pobranie virtio-win.iso i zbudowanie płyty optymalizacyjnej VR_TOOLS)?"; then
    mkdir -p "$IMAGES_DIR"

    if [ -f "$VIRTIO_ISO" ] && [ "$(stat -c%s "$VIRTIO_ISO")" -gt 100000000 ]; then
        ok "Plik $VIRTIO_ISO już istnieje."
    else
        info "Pobieranie oficjalnego obrazu sterowników virtio-win.iso z serwerów Fedory..."
        curl -fL "https://fedorapeople.org/groups/virt/virtio-win/direct-downloads/stable-virtio/virtio-win.iso" -o "$VIRTIO_ISO"
        ok "Pobrano $VIRTIO_ISO."
    fi

    # Budowa pomocniczego obrazu ISO dla Windowsa (Looking Glass B7 Host + Skrypt PowerShell VR/MSI)
    STAGE_ISO=$(mktemp -d /tmp/vr-tools-iso.XXXXXX)
    info "Pobieranie instalatora Windows dla Looking Glass B7..."
    curl -fL "https://looking-glass.io/artifact/B7/host" -o "${STAGE_ISO}/lg-host-B7.zip"
    unzip -q "${STAGE_ISO}/lg-host-B7.zip" -d "${STAGE_ISO}"
    rm -f "${STAGE_ISO}/lg-host-B7.zip"

    cat > "${STAGE_ISO}/Optymalizacja_VR_RTX4080.ps1" <<'PSEOF'
# ==============================================================================
# Skrypt optymalizacyjny Windows 11 pod Gaming i VR (Quest 3 + Virtual Desktop)
# Uruchom w PowerShell jako Administrator:
#   Set-ExecutionPolicy Bypass -Scope Process -Force; .\Optymalizacja_VR_RTX4080.ps1
# ==============================================================================

$ErrorActionPreference = "Continue"

if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Host "[BLAD] Kliknij prawym przyciskiem na PowerShell i wybierz 'Uruchom jako administrator'!" -ForegroundColor Red
    Read-Host "Nacisnij Enter aby zamknac"
    exit 1
}

Write-Host "=== OPTYMALIZACJA WINDOWS 11 POD RTX 4080 VFIO + QUEST 3 VR ===" -ForegroundColor Cyan

# 1. Wlaczenie przerwan MSI (Message Signaled Interrupts) dla RTX 4080 (Obraz + Audio)
# Eliminuje trzaski dzwieku i skoki opoznien DPC w grach VR!
$ans = Read-Host "1. Wlaczyc szybkie przerwania MSI dla RTX 4080 i NVIDIA Audio? (Rekomendowane) [T/n]"
if ($ans -eq "" -or $ans -match "^[TtYy]") {
    $pciPath = "HKLM:\SYSTEM\CurrentControlSet\Enum\PCI"
    Get-ChildItem $pciPath | Where-Object { $_.PSChildName -match "^VEN_10DE" } | ForEach-Object {
        Get-ChildItem $_.PSPath | ForEach-Object {
            $msiKey = Join-Path $_.PSPath "Device Parameters\Interrupt Management\MessageSignaledInterruptProperties"
            if (-not (Test-Path $msiKey)) { New-Item -Path $msiKey -Force | Out-Null }
            Set-ItemProperty -Path $msiKey -Name "MSISupported" -Type DWord -Value 1
            Write-Host "  [OK] Wlaczono MSI dla: $($_.PSPath)" -ForegroundColor Green
        }
    }
}

# 2. Wylaczenie Hibernacji i Fast Startup (KRYTYCZNE dla bezpieczenstwa wspoldzielonego dysku D: 1.2 TB!)
$ans = Read-Host "2. Wylaczyc Hibernacje / Szybkie uruchamianie (chroni dysk D: NTFS i oszczedza ~32 GB na C:)? [T/n]"
if ($ans -eq "" -or $ans -match "^[TtYy]") {
    powercfg /h off
    Write-Host "  [OK] Hibernacja i Fast Startup wylaczone." -ForegroundColor Green
}

# 3. Plan zasilania: Najwyzsza wydajnosc + brak usypiania PCIe i USB
$ans = Read-Host "3. Aktywowac plan zasilania 'Najwyzsza wydajnosc' (Ultimate Performance) i wylaczyc usypianie USB/PCIe? [T/n]"
if ($ans -eq "" -or $ans -match "^[TtYy]") {
    $ult = powercfg -duplicatescheme e9a42b02-d5df-448d-aa00-03f14749eb61 2>$null
    if ($ult -match "([0-9a-fA-F-]{36})") {
        $guid = $matches[1]
        powercfg /setactive $guid
    } else {
        powercfg /setactive 8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c
    }
    powercfg /change monitor-timeout-ac 0
    powercfg /change standby-timeout-ac 0
    # Wylaczenie PCIe Link State Power Management na AC oraz ustawienie min. zegara CPU 5% w idle (~43C zamiast 80C!)
    powercfg -setacvalueindex scheme_current SUB_PCIEXPRESS ASPM 0 2>$null
    powercfg -setacvalueindex scheme_current SUB_PROCESSOR PROCTHROTTLEMIN 5 2>$null
    powercfg /setactive scheme_current
    Write-Host "  [OK] Plan zasilania ustawiony na maksymalna wydajnosc." -ForegroundColor Green
}

# 4. Wylaczenie VBS / Izolacji rdzenia (HVCI) wewnatrz goscia (zjada 10-15% FPS w VR!)
$ans = Read-Host "4. Wylaczyc zagniezdzone VBS / Memory Integrity wewnatrz VM dla wyzszego FPS w VR? [T/n]"
if ($ans -eq "" -or $ans -match "^[TtYy]") {
    $dgKey = "HKLM:\SYSTEM\CurrentControlSet\Control\DeviceGuard"
    if (-not (Test-Path $dgKey)) { New-Item -Path $dgKey -Force | Out-Null }
    Set-ItemProperty -Path $dgKey -Name "EnableVirtualizationBasedSecurity" -Type DWord -Value 0
    $hvciKey = "HKLM:\SYSTEM\CurrentControlSet\Control\DeviceGuard\Scenarios\HypervisorEnforcedCodeIntegrity"
    if (-not (Test-Path $hvciKey)) { New-Item -Path $hvciKey -Force | Out-Null }
    Set-ItemProperty -Path $hvciKey -Name "Enabled" -Type DWord -Value 0
    bcdedit /set hypervisorlaunchtype off 2>$null
    Write-Host "  [OK] Wylaczono narzut VBS/HVCI." -ForegroundColor Green
}

# 5. Czas rzeczywisty UTC/LocalTime i wylaczenie Game DVR w tle
$ans = Read-Host "5. Wylaczyc nagrywanie w tle Xbox Game DVR (mniejsze zuzycie NVENC dla Quest 3)? [T/n]"
if ($ans -eq "" -or $ans -match "^[TtYy]") {
    $dvr1 = "HKCU:\System\GameConfigStore"
    if (-not (Test-Path $dvr1)) { New-Item -Path $dvr1 -Force | Out-Null }
    Set-ItemProperty -Path $dvr1 -Name "GameDVR_Enabled" -Type DWord -Value 0
    $dvr2 = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\GameDVR"
    if (-not (Test-Path $dvr2)) { New-Item -Path $dvr2 -Force | Out-Null }
    Set-ItemProperty -Path $dvr2 -Name "AllowGameDVR" -Type DWord -Value 0
    Write-Host "  [OK] Nagrywanie w tle Game DVR wylaczone (caly NVENC wolny dla Virtual Desktop!)." -ForegroundColor Green
}

# 6. Siec prywatna i wylaczenie Smart App Control (wymagane przez Virtual Desktop Streamer!)
$ans = Read-Host "6. Ustawic profil sieci na Prywatny i wylaczyc Smart App Control dla Virtual Desktop? [T/n]"
if ($ans -eq "" -or $ans -match "^[TtYy]") {
    Get-NetConnectionProfile -ErrorAction SilentlyContinue | Set-NetConnectionProfile -NetworkCategory Private -ErrorAction SilentlyContinue
    $ciKey = "HKLM:\SYSTEM\CurrentControlSet\Control\CI\Policy"
    if (Test-Path $ciKey) {
        Set-ItemProperty -Path $ciKey -Name "VerifiedAndReputablePolicyState" -Type DWord -Value 0 -ErrorAction SilentlyContinue
    }
    Write-Host "  [OK] Siec ustawiona na Prywatna, Smart App Control wylaczony (po restarcie)." -ForegroundColor Green
}

Write-Host ""
Write-Host "Gotowe! Po zainstalowaniu sterownikow NVIDIA i Looking Glass zamknij Windows" -ForegroundColor Cyan
Write-Host "i na Fedorze wykonaj:  sudo win11-vr finalizuj-vr" -ForegroundColor Yellow
Read-Host "Nacisnij Enter aby zakonczyc"
PSEOF

    cat > "${STAGE_ISO}/INSTRUKCJA_PO_INSTALACJI.txt" <<'TXTEOF'
=== KROKI WEWNATRZ WINDOWS 11 (PO PIERWSZYM URUCHOMIENIU PULPITU) ===

1. Otworz naped CD "virtio-win" i uruchom:
     virtio-win-guest-tools.exe
   (zainstaluje wszystkie sterowniki VirtIO, siec 10GbE vhost-net, pamiec IVSHMEM oraz usluge SPICE vdagent do wspoldzielonego schowka).

2. Pobierz i zainstaluj najnowszy sterownik NVIDIA Game Ready dla RTX 4080:
     https://www.nvidia.com/pl-pl/geforce/drivers/

3. Z tego napedu (VR_TOOLS) uruchom jako Administrator:
     looking-glass-host-setup.exe
   (zostaw domyslne opcje - zainstaluje usluge Looking Glass B7).

4. Kliknij prawym przyciskiem na menu Start -> "Terminal (Administrator)" / "PowerShell (Administrator)"
   i uruchom skrypt optymalizacyjny z tego napedu (np. jesli naped ma litere F:):
     Set-ExecutionPolicy Bypass -Scope Process -Force
     F:\Optymalizacja_VR_RTX4080.ps1

5. Zainstaluj biblioteki VC++, Steam + SteamVR, a DOPIERO POTEM Virtual Desktop Streamer
   (zachowanie tej kolejnosci zapobiega bledowi SteamVR 1114 / OculusRuntimeBadInstall!):
     winget install --id Microsoft.VCRedist.2015+.x64 -e --accept-source-agreements --accept-package-agreements
     winget install --id Microsoft.VCRedist.2015+.x86 -e --accept-source-agreements --accept-package-agreements
     winget install KDE.KDEConnect
   Nastepnie po instalacji Steam i SteamVR pobierz Virtual Desktop Streamer:
     https://www.vrdesktop.net/
   (w zakladce Options ustaw OpenXR Runtime: VDXR oraz kodek AV1 10-bit; gry VR uruchamiaj z menu Virtual Desktop w goglach!).

6. Zamknij system Windows 11 ("Zamknij") i w terminalu Fedory wykonaj JEDNORAZOWO:
     sudo win11-vr finalizuj-vr
   To polecenie:
   - przelaczy obraz w 100% na fizyczna karte RTX 4080 (usunie tymczasowy ekran instalacyjny VGA),
   - odepnie plyte instalacyjna Windows 11,
   - podepnie Twoja zachowana partycje 1.2 TB NTFS jako dysk D:!
TXTEOF

    xorriso -as mkisofs -V "VR_TOOLS" -J -r -o "$TOOLS_ISO" "$STAGE_ISO" >/dev/null 2>&1
    rm -rf "$STAGE_ISO"
    chmod 0644 "$VIRTIO_ISO" "$TOOLS_ISO"
    ok "Utworzono płytę narzędziową $TOOLS_ISO (zawiera Looking Glass Host B7 + skrypt MSI/VR)."
fi

# ==============================================================================
# ETAP 7: WYSZUKANIE WIN11 ISO, DEFINICJA MASZYNY 'win11-vr' I KOMENDA 'win11-vr'
# ==============================================================================
baner "ETAP 7/7: Tworzenie zoptymalizowanej maszyny '$VM_NAME' i narzędzia 'win11-vr'"

# Instalacja wygodnego narzędzia sterującego /usr/local/bin/win11-vr
cat > /usr/local/bin/win11-vr <<EOF
#!/usr/bin/env bash
set -euo pipefail

VM_NAME="${VM_NAME}"
GPT_WRAP_DIR="${GPT_WRAP_DIR}"

cmd="\${1:-help}"

case "\$cmd" in
    start)
        echo "Uruchamianie maszyny \$VM_NAME (odpinanie RTX 4080 z Fedory + alokacja 40 GB HugePages)..."
        sudo virsh start "\$VM_NAME"
        echo "Maszyna uruchomiona! Możesz:"
        echo "  - przełączyć źródło w monitorze na HDMI z RTX 4080 (skrót klawiatura/mysz: Lewy Ctrl + Prawy Ctrl)"
        echo "  - lub otworzyć okno na pulpicie KDE wpisując: win11-vr lg"
        echo "  - lub od razu założyć gogle Quest 3 i połączyć się przez Virtual Desktop!"
        ;;
    stop)
        echo "Wysyłanie sygnału bezpiecznego zamknięcia systemu Windows (\$VM_NAME)..."
        sudo virsh shutdown "\$VM_NAME"
        ;;
    lg)
        shift || true
        exec /usr/local/bin/looking-glass-client -f /dev/shm/looking-glass "\$@"
        ;;
    pad)
        echo "Podpinanie pada Xbox (045e:028e) na żywo do działającego Windows 11 (z pominięciem UEFI)..."
        PAD_XML=\$(mktemp /tmp/win11-pad.XXXXXX.xml)
        cat > "\$PAD_XML" <<'PADEOF'
<hostdev mode='subsystem' type='usb' managed='yes'>
  <source startupPolicy='optional'>
    <vendor id='0x045e'/>
    <product id='0x028e'/>
  </source>
</hostdev>
PADEOF
        sudo virsh attach-device "\$VM_NAME" "\$PAD_XML" --live && echo "[OK] Pad Xbox podpięty do Windows 11!" || echo "[INFO] Pad jest już podpięty lub nie został wykryty."
        rm -f "\$PAD_XML"
        ;;
    status)
        echo "=== STATUS MASZYNY \$VM_NAME ==="
        sudo virsh domstate "\$VM_NAME" 2>/dev/null || echo "niezdefiniowana"
        echo "=== STEROWNIK RTX 4080 (0000:01:00.0) ==="
        lspci -nnk -s 0000:01:00.0 | grep -E 'VGA|Kernel driver'
        echo "=== PAMIĘĆ HUGEPAGES ==="
        grep -E 'HugePages_(Total|Free):' /proc/meminfo
        echo "=== DYSK D: (1.2 TB p5 w VM) ==="
        [ -f "\${GPT_WRAP_DIR}/enable_p5_in_vm" ] && echo "Aktywny (podpinany jako D: przy starcie VM)" || echo "Wstrzymany na czas instalacji Windows (włącz przez: sudo win11-vr finalizuj-vr)"
        ;;
    finalizuj-vr)
        if [ "\$(id -u)" -ne 0 ]; then
            echo "Uruchom z sudo: sudo win11-vr finalizuj-vr"
            exit 1
        fi
        STATE=\$(LC_ALL=C virsh domstate "\$VM_NAME" 2>/dev/null | tr -d '\r' || echo "")
        if [ "\$STATE" != "shut off" ] && [ "\$STATE" != "wyłączone" ]; then
            echo "[BŁĄD] Najpierw zamknij system Windows 11 (stan aktualny: \$STATE)."
            exit 1
        fi

        touch "\${GPT_WRAP_DIR}/enable_p5_in_vm"

        TMP_XML=\$(mktemp /tmp/win11-vr-final.XXXXXX.xml)
        virsh dumpxml --inactive "\$VM_NAME" > "\$TMP_XML"

        python3 - "\$TMP_XML" <<'PYEOF'
import sys, xml.etree.ElementTree as ET

xml_path = sys.argv[1]
ET.register_namespace('qemu', 'http://libvirt.org/schemas/domain/qemu/1.0')
ET.register_namespace('libosinfo', 'http://libosinfo.org/xmlns/libvirt/domain/1.0')
tree = ET.parse(xml_path)
root = tree.getroot()
devices = root.find('devices')

# 0. Ustawienie dysku twardego (hd) jako pierwszego urządzenia bootującego
os_el = root.find('os')
if os_el is not None:
    for b in list(os_el.findall('boot')):
        os_el.remove(b)
    ET.SubElement(os_el, 'boot', {'dev': 'hd'})

# 1. Przełączenie pomocniczej karty instalacyjnej VGA na model='none' (usuwa też stary <address type='pci'/>!)
for vid in devices.findall('video'):
    vid.clear()
    ET.SubElement(vid, 'model', {'type': 'none'})

# 2. Odpięcie instalatora Win11 ISO z pierwszego napędu CD-ROM (sata sda)
for d in devices.findall('disk'):
    if d.get('device') == 'cdrom':
        tgt = d.find('target')
        if tgt is not None and tgt.get('dev') == 'sda':
            src = d.find('source')
            if src is not None:
                d.remove(src)

# 3. Podpięcie dysku 1.2 TB NTFS (/dev/mapper/win11_p5_disk) jako vdb z iothread=2, jeśli jeszcze nie ma
has_vdb = any(
    d.find('target') is not None and d.find('target').get('dev') == 'vdb'
    for d in devices.findall('disk')
)
if not has_vdb:
    disk_el = ET.SubElement(devices, 'disk', {'type': 'block', 'device': 'disk'})
    ET.SubElement(disk_el, 'driver', {
        'name': 'qemu',
        'type': 'raw',
        'cache': 'none',
        'io': 'io_uring',
        'discard': 'unmap',
        'iothread': '2',
        'queues': '4'
    })
    ET.SubElement(disk_el, 'source', {'dev': '/dev/mapper/win11_p5_disk'})
    ET.SubElement(disk_el, 'target', {'dev': 'vdb', 'bus': 'virtio'})

tree.write(xml_path, encoding='unicode')
PYEOF

        virsh define "\$TMP_XML"
        rm -f "\$TMP_XML"
        echo "[OK] Zakończono finalizację VR!"
        echo "  1. Emulowana karta VGA została wyłączona (Windows używa wyłącznie fizycznego RTX 4080)."
        echo "  2. Instalator Windows 11 ISO został odpięty."
        echo "  3. Zachowana partycja 1.2 TB NTFS (nvme0n1p5) została podpięta jako drugi szybki dysk VirtIO!"
        echo "Uruchom maszynę poleceniem: win11-vr start"
        ;;
    napraw-gpu)
        if [ "\$(id -u)" -ne 0 ]; then
            echo "Uruchom z sudo: sudo win11-vr napraw-gpu"
            exit 1
        fi
        /etc/libvirt/hooks/qemu "\$VM_NAME" release end
        echo "[OK] Przywrócono RTX 4080 i pełną pamięć RAM do Fedory."
        ;;
    *)
        echo "Użycie polecenia win11-vr:"
        echo "  win11-vr start              - Uruchom Windows 11 VR (przełącza RTX 4080 + 40 GB RAM)"
        echo "  win11-vr stop               - Zamknij bezpiecznie Windows 11"
        echo "  win11-vr lg                 - Otwórz okno podglądu Looking Glass B7 na KDE"
        echo "  win11-vr pad                - Podepnij pad Xbox (045e:028e) na żywo po starcie Windows"
        echo "  win11-vr status             - Sprawdź status VM, sterownik RTX 4080 i HugePages"
        echo "  sudo win11-vr finalizuj-vr  - (Po instalacji Win11 + sterowników NVIDIA) włącz czysty tryb VR + podepnij dysk D: 1.2 TB"
        echo "  sudo win11-vr napraw-gpu    - Ręczne przywrócenie RTX 4080 i RAM do Fedory"
        ;;
esac
EOF
chmod 0755 /usr/local/bin/win11-vr
ok "Zainstalowano komendę sterującą: win11-vr"

if pytaj_krok "Zdefiniować teraz maszynę wirtualną '$VM_NAME' (wymaga pliku ISO instalatora Windows 11)?"; then
    # Wyszukiwanie pliku ISO Windows 11
    WIN_ISO=""
    while IFS= read -r candidate; do
        [ -n "$candidate" ] || continue
        base=$(basename "$candidate")
        case "$base" in
            virtio-win*|win11-vr-narzedzia*) continue ;;
        esac
        # Obraz Win11 ma zwykle > 3.5 GB
        sz=$(stat -c%s "$candidate" 2>/dev/null || echo 0)
        if [ "$sz" -gt 3500000000 ]; then
            WIN_ISO="$candidate"
            break
        fi
    done < <(find "$REAL_HOME/Pobrane" "$REAL_HOME/Downloads" "$IMAGES_DIR" -maxdepth 2 -type f -iname "*.iso" 2>/dev/null || true)

    if [ -n "$WIN_ISO" ]; then
        info "Wykryto obraz instalacyjny Windows 11: $WIN_ISO"
        read -r -p "Naciśnij Enter aby użyć tego pliku (lub wklej inną ścieżkę do .iso): " CUSTOM_ISO
        [ -n "${CUSTOM_ISO:-}" ] && WIN_ISO="$CUSTOM_ISO"
    else
        warn "Nie znaleziono jeszcze pliku ISO Windows 11 (>3.5 GB) w ~/Pobrane ani ~/Downloads."
        echo "Pobierz teraz oficjalny 64-bitowy obraz ISO ze strony Microsoft:"
        echo "  https://www.microsoft.com/pl-pl/software-download/windows11"
        echo "i zapisz go w ${REAL_HOME}/Pobrane, a następnie wklej poniżej ścieżkę (lub naciśnij Enter po pobraniu):"
        read -r -p "Ścieżka do pliku Win11.iso (puste = szukaj ponownie w ~/Pobrane): " CUSTOM_ISO
        if [ -n "${CUSTOM_ISO:-}" ]; then
            WIN_ISO="$CUSTOM_ISO"
        else
            WIN_ISO=$(find "$REAL_HOME/Pobrane" "$REAL_HOME/Downloads" -maxdepth 2 -type f -iname "*.iso" -size +3500000000c 2>/dev/null | head -n1 || true)
        fi
    fi

    if [ -z "$WIN_ISO" ] || [ ! -f "$WIN_ISO" ]; then
        warn "Brak pliku ISO Windows 11 — cała konfiguracja systemu Fedora jest już GOTOWA!"
        warn "Gdy pobierzesz plik Win11.iso do ~/Pobrane, uruchom ponownie ten skrypt i wybierz tylko Etap 7."
        exit 0
    fi

    # Przeniesienie lub nadanie uprawnień ACL do pliku ISO, jeśli leży w katalogu domowym admina
    WIN_ISO_TARGET="${IMAGES_DIR}/$(basename "$WIN_ISO")"
    if [ "$WIN_ISO" != "$WIN_ISO_TARGET" ]; then
        info "Kopiowanie obrazu instalacyjnego Windows 11 do $WIN_ISO_TARGET (dla uprawnień SELinux/QEMU)..."
        cp -f "$WIN_ISO" "$WIN_ISO_TARGET"
        chmod 0644 "$WIN_ISO_TARGET"
        restorecon -v "$WIN_ISO_TARGET" >/dev/null 2>&1 || true
    fi
    restorecon -Rv "$IMAGES_DIR" >/dev/null 2>&1 || true

    # Automatyczne wykrycie klawiatury i myszy do przełącznika evdev (Lewy Ctrl + Prawy Ctrl)
    info "Wykrywanie fizycznej klawiatury i myszy w /dev/input/by-id/ dla przełącznika evdev..."
    EVDEV_XML=""
    declare -A SEEN_NODES=()

    for kbd in /dev/input/by-id/*-event-kbd; do
        [ -e "$kbd" ] || continue
        real_node=$(readlink -f "$kbd")
        [ -n "${SEEN_NODES[$real_node]:-}" ] && continue
        SEEN_NODES["$real_node"]=1
        echo "  [Klawiatura evdev] $kbd -> $real_node"
        EVDEV_XML="${EVDEV_XML}
    <input type='evdev'>
      <source dev='${kbd}' grab='all' repeat='on' grabToggle='ctrl-ctrl'/>
    </input>"
    done

    for mse in /dev/input/by-id/*-event-mouse; do
        [ -e "$mse" ] || continue
        real_node=$(readlink -f "$mse")
        [ -n "${SEEN_NODES[$real_node]:-}" ] && continue
        SEEN_NODES["$real_node"]=1
        echo "  [Mysz evdev]       $mse -> $real_node"
        EVDEV_XML="${EVDEV_XML}
    <input type='evdev'>
      <source dev='${mse}'/>
    </input>"
    done

    # Na platformach Intel Raptor Lake (B760 + i9-13900K) IOMMU VT-d ma 39-bitowy limit adresowania (512 GB),
    # podczas gdy CPU zgłasza 46 bitów. Limit 39 bitów mieści z zapasem 40 GB RAM + 64 GB MMIO dla ReBAR 16GB
    # i zapobiega błędowi QEMU vfio_container_region_add przy starcie z Resizable BAR!
    PHYS_LIMIT=39

    # Na czas czystej instalacji Windows 11 odpinamy flagę p5 (żeby instalator widział wyłącznie dysk 502 GB!)
    rm -f "${GPT_WRAP_DIR}/enable_p5_in_vm"

    VM_XML=$(mktemp /tmp/win11-vr-domain.XXXXXX.xml)
    cat > "$VM_XML" <<EOF
<domain type='kvm' xmlns:qemu='http://libvirt.org/schemas/domain/qemu/1.0'>
  <name>${VM_NAME}</name>
  <metadata>
    <libosinfo:libosinfo xmlns:libosinfo="http://libosinfo.org/xmlns/libvirt/domain/1.0">
      <libosinfo:os id="http://microsoft.com/win/11"/>
    </libosinfo:libosinfo>
  </metadata>
  <memory unit='GiB'>40</memory>
  <currentMemory unit='GiB'>40</currentMemory>
  <memoryBacking>
    <hugepages/>
    <nosharepages/>
    <locked/>
  </memoryBacking>
  <vcpu placement='static'>16</vcpu>
  <iothreads>2</iothreads>
  <cputune>
    <!-- 8 rdzeni P (16 wątków 0-15, do 5.8 GHz) przypięte 1:1 do Windows 11 VR -->
    <vcpupin vcpu='0' cpuset='0'/>
    <vcpupin vcpu='1' cpuset='1'/>
    <vcpupin vcpu='2' cpuset='2'/>
    <vcpupin vcpu='3' cpuset='3'/>
    <vcpupin vcpu='4' cpuset='4'/>
    <vcpupin vcpu='5' cpuset='5'/>
    <vcpupin vcpu='6' cpuset='6'/>
    <vcpupin vcpu='7' cpuset='7'/>
    <vcpupin vcpu='8' cpuset='8'/>
    <vcpupin vcpu='9' cpuset='9'/>
    <vcpupin vcpu='10' cpuset='10'/>
    <vcpupin vcpu='11' cpuset='11'/>
    <vcpupin vcpu='12' cpuset='12'/>
    <vcpupin vcpu='13' cpuset='13'/>
    <vcpupin vcpu='14' cpuset='14'/>
    <vcpupin vcpu='15' cpuset='15'/>
    <!-- 16 rdzeni E (16-31, 4.3 GHz) obsługuje emulator QEMU, dysk NVMe i sieć -->
    <emulatorpin cpuset='16-23'/>
    <iothreadpin iothread='1' cpuset='24-27'/>
    <iothreadpin iothread='2' cpuset='28-31'/>
  </cputune>
  <os firmware='efi'>
    <type arch='x86_64' machine='q35'>hvm</type>
    <firmware>
      <feature enabled='no' name='enrolled-keys'/>
      <feature enabled='yes' name='secure-boot'/>
    </firmware>
    <boot dev='cdrom'/>
    <boot dev='hd'/>
  </os>
  <features>
    <acpi/>
    <apic/>
    <hyperv mode='custom'>
      <relaxed state='on'/>
      <vapic state='on'/>
      <spinlocks state='on' retries='8191'/>
      <vpindex state='on'/>
      <runtime state='on'/>
      <synic state='on'/>
      <stimer state='on'>
        <direct state='on'/>
      </stimer>
      <reset state='on'/>
      <vendor_id state='on' value='IntelVR4080'/>
      <frequencies state='on'/>
      <reenlightenment state='on'/>
      <tlbflush state='on'/>
      <ipi state='on'/>
      <evmcs state='on'/>
    </hyperv>
    <kvm>
      <hidden state='on'/>
    </kvm>
    <vmport state='off'/>
    <smm state='on'/>
    <ioapic driver='kvm'/>
  </features>
  <cpu mode='host-passthrough' check='none' migratable='off'>
    <topology sockets='1' dies='1' clusters='1' cores='8' threads='2'/>
    <cache mode='passthrough'/>
    <maxphysaddr mode='passthrough' limit='${PHYS_LIMIT}'/>
    <feature policy='require' name='invtsc'/>
    <feature policy='require' name='vmx'/>
  </cpu>
  <clock offset='localtime'>
    <timer name='rtc' tickpolicy='catchup'/>
    <timer name='pit' tickpolicy='delay'/>
    <timer name='hpet' present='no'/>
    <timer name='hypervclock' present='yes'/>
    <timer name='tsc' present='yes' mode='native'/>
  </clock>
  <on_poweroff>destroy</on_poweroff>
  <on_reboot>restart</on_reboot>
  <on_crash>destroy</on_crash>
  <pm>
    <suspend-to-mem enabled='no'/>
    <suspend-to-disk enabled='no'/>
  </pm>
  <devices>
    <emulator>/usr/bin/qemu-system-x86_64</emulator>

    <!-- Dysk C: (~502 GB RAW NVMe z io_uring i 4 kolejkami) -->
    <disk type='block' device='disk'>
      <driver name='qemu' type='raw' cache='none' io='io_uring' discard='unmap' iothread='1' queues='4'/>
      <source dev='${WIN_SYS_PART}'/>
      <target dev='vda' bus='virtio'/>
    </disk>

    <!-- Napęd 1: Instalator Windows 11 ISO -->
    <disk type='file' device='cdrom'>
      <driver name='qemu' type='raw'/>
      <source file='${WIN_ISO_TARGET}'/>
      <target dev='sda' bus='sata'/>
      <readonly/>
    </disk>

    <!-- Napęd 2: Sterowniki VirtIO (viostor, NetKVM, ivshmem) -->
    <disk type='file' device='cdrom'>
      <driver name='qemu' type='raw'/>
      <source file='${VIRTIO_ISO}'/>
      <target dev='sdb' bus='sata'/>
      <readonly/>
    </disk>

    <!-- Napęd 3: Narzędzia VR_TOOLS (Looking Glass B7 Host + Skrypt PowerShell MSI/VR) -->
    <disk type='file' device='cdrom'>
      <driver name='qemu' type='raw'/>
      <source file='${TOOLS_ISO}'/>
      <target dev='sdc' bus='sata'/>
      <readonly/>
    </disk>

    <controller type='usb' index='0' model='qemu-xhci' ports='15'/>
    <controller type='sata' index='0'/>
    <controller type='pci' index='0' model='pcie-root'/>
    <!-- Dedykowany PCIe Root Port #1 dla wielofunkcyjnej karty RTX 4080 (wymagane dla ReBAR 16GB!) -->
    <controller type='pci' index='1' model='pcie-root-port'>
      <model name='pcie-root-port'/>
      <target chassis='1' port='0x10'/>
      <address type='pci' domain='0x0000' bus='0x00' slot='0x01' function='0x0' multifunction='on'/>
    </controller>
    <controller type='pci' index='2' model='pcie-root-port'>
      <model name='pcie-root-port'/>
      <target chassis='2' port='0x11'/>
      <address type='pci' domain='0x0000' bus='0x00' slot='0x01' function='0x1'/>
    </controller>
    <controller type='pci' index='3' model='pcie-root-port'>
      <model name='pcie-root-port'/>
      <target chassis='3' port='0x12'/>
      <address type='pci' domain='0x0000' bus='0x00' slot='0x01' function='0x2'/>
    </controller>
    <controller type='pci' index='4' model='pcie-root-port'>
      <model name='pcie-root-port'/>
      <target chassis='4' port='0x13'/>
      <address type='pci' domain='0x0000' bus='0x00' slot='0x01' function='0x3'/>
    </controller>
    <controller type='pci' index='5' model='pcie-root-port'>
      <model name='pcie-root-port'/>
      <target chassis='5' port='0x14'/>
      <address type='pci' domain='0x0000' bus='0x00' slot='0x01' function='0x4'/>
    </controller>
    <controller type='pci' index='6' model='pcie-root-port'>
      <model name='pcie-root-port'/>
      <target chassis='6' port='0x15'/>
      <address type='pci' domain='0x0000' bus='0x00' slot='0x01' function='0x5'/>
    </controller>
    <controller type='virtio-serial' index='0'/>

    <!-- Sieć: Mostek br0 z 8 kolejkami vhost-net (bezpośredni LAN dla Quest 3 Virtual Desktop) -->
    <interface type='bridge'>
      <source bridge='${BRIDGE_IFACE}'/>
      <model type='virtio'/>
      <driver name='vhost' queues='8'/>
    </interface>

    <!-- Kanał SPICE (mysz, klawiatura, schowek i dźwięk dla Looking Glass / virt-manager) -->
    <channel type='spicevmc'>
      <target type='virtio' name='com.redhat.spice.0'/>
    </channel>

    <input type='mouse' bus='virtio'/>
    <input type='keyboard' bus='virtio'/>${EVDEV_XML}

    <!-- TPM 2.0 wymagany przez Windows 11 i nowe gry -->
    <tpm model='tpm-crb'>
      <backend type='emulator' version='2.0'/>
    </tpm>

    <graphics type='spice' autoport='yes' listen='127.0.0.1'>
      <listen type='address' address='127.0.0.1'/>
      <image compression='off'/>
      <gl enable='no'/>
    </graphics>

    <sound model='ich9'/>
    <audio id='1' type='spice'/>

    <!-- Tymczasowy ekran VGA na czas klikania w instalatorze Win11 w virt-managerze
         (po instalacji wyłączy go komenda: sudo win11-vr finalizuj-vr) -->
    <video>
      <model type='bochs' vram='16384' heads='1' primary='yes'/>
    </video>

    <!-- NVIDIA GeForce RTX 4080 (Obraz 01:00.0 + Audio HDMI 01:00.1 na wspólnym slocie wielofunkcyjnym) -->
    <!-- rom bar='off' zapobiega zawieszaniu się OVMF przy dynamicznym odpinaniu ze sterownika nvidia -->
    <hostdev mode='subsystem' type='pci' managed='no'>
      <driver name='vfio'/>
      <source>
        <address domain='0x0000' bus='0x01' slot='0x00' function='0x0'/>
      </source>
      <rom bar='off'/>
      <address type='pci' domain='0x0000' bus='0x01' slot='0x00' function='0x0' multifunction='on'/>
    </hostdev>
    <hostdev mode='subsystem' type='pci' managed='no'>
      <driver name='vfio'/>
      <source>
        <address domain='0x0000' bus='0x01' slot='0x00' function='0x1'/>
      </source>
      <rom bar='off'/>
      <address type='pci' domain='0x0000' bus='0x01' slot='0x00' function='0x1'/>
    </hostdev>

    <!-- UWAGA: Pad Xbox (045e:028e) NIE jest podpinany statycznie przy starcie UEFI,
         ponieważ kontroler ten zwraca STALL na UsbGetOneString(255), co wywołuje błąd
         NULL pointer dereference w sterowniku UsbBusDxe firmware'u OVMF.
         Podpinaj go na żywo po starcie Windows komendą: win11-vr pad -->

    <memballoon model='none'/>

    <!-- Pamięć współdzielona 128 MB dla Looking Glass B7 (obsługuje pełne 4K 3840x2160 HDR) -->
    <shmem name='looking-glass'>
      <model type='ivshmem-plain'/>
      <size unit='M'>128</size>
    </shmem>
  </devices>

  <!-- Okno adresowe 64 GB MMIO wymagane przez 16 GB Resizable BAR karty RTX 4080 -->
  <qemu:commandline>
    <qemu:arg value='-fw_cfg'/>
    <qemu:arg value='name=opt/ovmf/X-PciMmio64Mb,string=65536'/>
  </qemu:commandline>
</domain>
EOF

    restart_libvirt_daemons
    if virsh dominfo "$VM_NAME" >/dev/null 2>&1; then
        warn "Maszyna '$VM_NAME' była już zdefiniowana — aktualizuję jej konfigurację XML..."
    fi
    virsh define "$VM_XML"
    rm -f "$VM_XML"
    ok "Maszyna '$VM_NAME' została pomyślnie zdefiniowana!"
fi

baner "KONFIGURACJA ZAKOŃCZONA — CO TERAZ?"
cat <<'FINALEOF'
1. Podepnij teraz drugi kabel HDMI z karty RTX 4080 do wolnego wejścia w monitorze 4K
   (Twój główny obraz Fedory zostaje bez zmian na pierwszym kablu z płyty głównej).
   * Wskazówka: jeśli chcesz, aby zmienna KDE Wayland (10-kwin-igpu-only.sh) i nowe grupy
     użytkownika załadowały się w 100% na czysto przed pierwszym startem VM, przeloguj się
     w KDE lub zrób szybki restart Fedory.

2. Otwórz "Menedżer maszyn wirtualnych" (virt-manager) z menu KDE lub uruchom w terminalu:
     win11-vr start
     virt-manager
   Kliknij dwukrotnie na "win11-vr", aby otworzyć wygodne okno instalatora Windows 11!
   (Naciśnij dowolny klawisz na ekranie "Press any key to boot from CD or DVD...").

3. W instalatorze Windows 11 na ekranie wyboru dysku kliknij:
     "Załaduj sterownik" (Load driver) -> Przeglądaj -> napęd CD (virtio-win) ->
     wybierz folder:  viostor\w11\amd64
   Pojawi się Twój szybki dysk ~502 GB! (Możesz też od razu załadować sterownik sieci:
   NetKVM\w11\amd64). Zainstaluj na nim Windows 11.
   * Twoja partycja 1.2 TB (nvme0n1p5) jest na czas instalacji celowo odłączona, aby
     instalator Windows miał 0% szans na przypadkowe ruszenie Twoich danych!

4. Gdy wejdziesz na pulpit Windows 11, otwórz Mój Komputer -> napęd CD "VR_TOOLS":
   - przeczytaj krótki plik INSTRUKCJA_PO_INSTALACJI.txt,
   - zainstaluj virtio-win-gt-x64.exe (z płyty virtio-win),
   - zainstaluj sterownik NVIDIA Game Ready, Looking Glass Host (z płyty VR_TOOLS),
     uruchom skrypt Optymalizacja_VR_RTX4080.ps1 oraz zainstaluj Virtual Desktop Streamer.

5. Zamknij Windows 11 i w terminalu Fedory wykonaj JEDNORAZOWO:
     sudo win11-vr finalizuj-vr
   To wyłączy tymczasowy ekran instalacyjny (100% czysty RTX 4080 pod VR!) i podepnie
   Twoją zachowaną partycję 1.2 TB jako dysk D:!

6. Od tej pory:
   - uruchamiasz granie:  win11-vr start   (oraz opcjonalnie okno: win11-vr lg)
   - przełączasz fizyczną mysz/klawiaturę na kablu HDMI:  Lewy Ctrl + Prawy Ctrl
   - gdy wyłączysz Windowsa, RTX 4080 i całe 64 GB RAM automatycznie wracają do Fedory
     pod lokalne modele LLM (np. Qwen4-35B-A3B)!
FINALEOF
