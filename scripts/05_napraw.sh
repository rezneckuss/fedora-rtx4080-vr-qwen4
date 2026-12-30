#!/usr/bin/env bash
# ==============================================================================
#  05_napraw.sh  —  AUTOMATYCZNA NAPRAWA PO "DZIAŁALNOŚCI" INNYCH AGENTÓW
#
#  Przywraca system do stanu, w którym konfiguracja z tego repozytorium działa:
#   1. Sprząta pozostałości po niedomkniętej VM (HugePages, vfio-pci, dmsetup,
#      blokada modułu nvidia) — dzięki temu RTX 4080 i 64 GB RAM wracają do Fedory.
#   2. Odtwarza hook /etc/libvirt/hooks/qemu oraz /usr/local/bin/win11-vr
#      BEZPOŚREDNIO z tego repozytorium (scripts/02_instaluj_win11_vr.sh) —
#      to jedyne źródło prawdy; jeśli ktoś je nadpisał, zostaną przywrócone.
#   3. Odtwarza pliki hosta: modprobe, udev, tmpfiles, sysctl mostka, SELinux,
#      pamięć /dev/shm/looking-glass, KWIN na iGPU, client.ini Looking Glass.
#   4. Naprawia definicję XML maszyny: adres PCI karty (gdy karta zmieniła slot),
#      <rom bar='off'/>, maxphysaddr=39, okno MMIO 64 GB dla ReBAR, urządzenia
#      evdev (klawiatura/mysz po zmianie portu USB!), dyski, mostek, HugePages.
#   5. Odtwarza mostek br0 (z automatycznym rollbackiem, jeśli nie ma internetu).
#   6. Opcjonalnie: wyłącza autosuspend USB i resetuje kontrolery xHCI
#      (gdy podejrzewasz uszkodzony hub / zmieniony port USB).
#
#  Użycie:
#    sudo ./scripts/05_napraw.sh --dry-run      # POKAŻ PLAN, nic nie zmieniaj
#    sudo ./scripts/05_napraw.sh                # wykonaj naprawę (pyta o zgodę)
#    sudo ./scripts/05_napraw.sh --tak          # wykonaj bez pytań
#    sudo ./scripts/05_napraw.sh --usb          # + wyłącz autosuspend USB
#    sudo ./scripts/05_napraw.sh --reset-usb    # + reset kontrolerów xHCI (2 s bez klawiatury!)
#    sudo ./scripts/05_napraw.sh --bez-sieci    # pomiń naprawę mostka br0
#    sudo ./scripts/05_napraw.sh --jadro        # dopisz intel_iommu=on iommu=pt do jądra (wymaga reboot)
#    sudo ./scripts/05_napraw.sh --pomoc
#
#  Każda zmiana jest najpierw kopiowana do /var/backups/win11-vr-naprawa-<data>/
#  Skrypt jest idempotentny — można go uruchamiać wielokrotnie.
# ==============================================================================

set -uo pipefail
export LC_ALL=C.UTF-8 2>/dev/null || export LC_ALL=C

DRY=0; AUTO=0; BEZ_SIECI=0; USB=0; RESET_USB=0; JADRO=0
for arg in "$@"; do
    case "$arg" in
        --dry-run|--plan) DRY=1 ;;
        --tak|-y|--yes)   AUTO=1 ;;
        --bez-sieci)      BEZ_SIECI=1 ;;
        --usb)            USB=1 ;;
        --reset-usb)      RESET_USB=1; USB=1 ;;
        --jadro|--kernel) JADRO=1 ;;
        -h|--help|--pomoc)
            sed -n '2,40p' "$0" | sed 's/^# \{0,1\}//'
            exit 0 ;;
        *) echo "Nieznany parametr: $arg (użyj --pomoc)"; exit 2 ;;
    esac
done

if [ "$(id -u)" -ne 0 ]; then
    echo "[BŁĄD] Naprawa wymaga uprawnień administratora."
    echo "       sudo ./scripts/05_napraw.sh $*"
    exit 1
fi

# ------------------------------------------------------------------------------
# Kontekst
# ------------------------------------------------------------------------------
REAL_USER="${SUDO_USER:-}"
if [ -z "$REAL_USER" ] || [ "$REAL_USER" = "root" ]; then
    REAL_USER=$(getent group libvirt 2>/dev/null | cut -d: -f4 | cut -d, -f1)
    [ -n "$REAL_USER" ] || REAL_USER=$(loginctl list-users --no-legend 2>/dev/null | awk '$2!="root" {print $2; exit}')
    [ -n "$REAL_USER" ] || REAL_USER=root
fi
REAL_HOME=$(getent passwd "$REAL_USER" 2>/dev/null | cut -d: -f6); [ -n "$REAL_HOME" ] || REAL_HOME=/root
REAL_GID=$(id -g "$REAL_USER" 2>/dev/null || echo 0)

VM_NAME="win11-vr"
HOOK="/etc/libvirt/hooks/qemu"
CLI="/usr/local/bin/win11-vr"
GPT_WRAP_DIR="/var/lib/libvirt/gpt-wrappers"
SHM="/dev/shm/looking-glass"
HUGEPAGES_2M_COUNT=20480
HOOK_LOG="/var/log/libvirt/win11-vr-hook.log"
BRIDGE_IFACE="br0"
S02=""
for kandydat in "$(cd "$(dirname "$0")/.." 2>/dev/null && pwd)/scripts/02_instaluj_win11_vr.sh" \
                "$(dirname "$0")/02_instaluj_win11_vr.sh" \
                "/home/${REAL_USER}/fedora-rtx4080-vr-qwen4/scripts/02_instaluj_win11_vr.sh"; do
    [ -f "$kandydat" ] && S02="$kandydat" && break
done
[ -n "$S02" ] || {
    echo "[BŁĄD] Nie znalazłem scripts/02_instaluj_win11_vr.sh (źródła wzorcowej konfiguracji)."
    echo "       Uruchom skrypt z katalogu repozytorium: sudo ./scripts/05_napraw.sh"
    exit 1
}

STAMP=$(date +%F_%H%M%S)
BACKUP="/var/backups/win11-vr-naprawa-${STAMP}"
LOGDIR="/var/log/win11-vr"
LOG="${LOGDIR}/naprawa-${STAMP}.log"
mkdir -p "$BACKUP" "$LOGDIR" /var/log/libvirt
mkdir -p /etc/libvirt/hooks /etc/modprobe.d /etc/udev/rules.d /etc/tmpfiles.d /etc/sysctl.d /var/lib/libvirt/gpt-wrappers 2>/dev/null || true
chmod 0750 "$BACKUP"
exec > >(tee "$LOG") 2>&1

C_BOLD="\033[1m"; C_GREEN="\033[1;32m"; C_YELLOW="\033[1;33m"
C_CYAN="\033[1;36m"; C_RED="\033[1;31m"; C_GREY="\033[0;37m"; C_RESET="\033[0m"
info() { echo -e "${C_CYAN}[INFO]${C_RESET} $*"; }
ok()   { echo -e "${C_GREEN}[ OK ]${C_RESET} $*"; }
warn() { echo -e "${C_YELLOW}[UWAGA]${C_RESET} $*"; }
err()  { echo -e "${C_RED}[BŁĄD]${C_RESET} $*"; }
det()  { echo -e "${C_GREY}       $*${C_RESET}"; }
baner() {
    echo ""
    echo -e "${C_BOLD}======================================================================${C_RESET}"
    echo -e "${C_BOLD} $1${C_RESET}"
    echo -e "${C_BOLD}======================================================================${C_RESET}"
}
krok() { echo ""; echo -e "${C_BOLD}--- KROK $* ---${C_RESET}"; }

ZMIANY=0; BLEDY=0; POMINIETE=0
zmiana()  { ZMIANY=$((ZMIANY+1)); ok "$*"; }
blad()    { BLEDY=$((BLEDY+1)); err "$*"; }
pomin()   { POMINIETE=$((POMINIETE+1)); warn "$*"; }

# Wykonanie akcji z poszanowaniem --dry-run
rob() {   # rob "opis" polecenie [argumenty...]
    local opis="$1"; shift
    if [ "$DRY" -eq 1 ]; then
        det "[dry-run] $opis"
        det "          polecenie: $*"
        return 0
    fi
    if "$@" >>"$LOG" 2>&1; then
        zmiana "$opis"
        return 0
    fi
    blad "$opis  (nie powiodło się — szczegóły: $LOG)"
    return 1
}

# Kopia zapasowa pliku (raz na plik w tej sesji)
declare -A ZBACKUPOWANE=()
backup_plik() {
    local p="$1"
    [ -e "$p" ] || return 0
    [ -n "${ZBACKUPOWANE[$p]:-}" ] && return 0
    ZBACKUPOWANE[$p]=1
    local cel="${BACKUP}/$(echo "$p" | sed 's#/#_#g')"
    cp -a "$p" "$cel" 2>/dev/null && det "kopia: $p -> $cel"
}

pytaj() {   # pytaj "pytanie" -> 0/1
    [ "$AUTO" -eq 1 ] && return 0
    [ "$DRY" -eq 1 ] && return 0
    local odp
    read -r -p "$(echo -e "${C_YELLOW}>>> $1 [T/n]: ${C_RESET}")" odp
    odp="${odp:-T}"
    case "$odp" in [TtYy]*) return 0 ;; *) return 1 ;; esac
}

VIRSH=""
wykryj_virsh() {
    if command -v virsh >/dev/null 2>&1 && virsh -c qemu:///system version >/dev/null 2>&1; then
        VIRSH="virsh -c qemu:///system"
    fi
}
vsh() { $VIRSH "$@"; }

# ------------------------------------------------------------------------------
# Wykrywanie sprzętu
# ------------------------------------------------------------------------------
GPU_VGA=""; GPU_AUD=""; IGPU=""
if command -v lspci >/dev/null 2>&1; then
    GPU_VGA=$(lspci -Dn 2>/dev/null | awk '$2 ~ /^030[02]:/ && $3 ~ /^10de:/ {print $1; exit}')
    IGPU=$(lspci -Dn 2>/dev/null | awk '$2 ~ /^030[02]:/ && $3 ~ /^8086:/ {print $1; exit}')
    if [ -n "$GPU_VGA" ]; then
        GPU_AUD=$(lspci -Dn 2>/dev/null | awk -v vga="$GPU_VGA" '{split(vga,a,"[.:]"); split($1,b,"[.:]"); if (a[1]==b[1] && a[2]==b[2] && a[3]==b[3] && $1!=vga && $2 ~ /^040[13]:/) {print $1; exit}}')
    fi
fi

NVME_DEV=""; WIN_SYS_PART=""; WIN_DATA_PART=""
_root_src=$(findmnt -no SOURCE / 2>/dev/null || true)
if [ -n "$_root_src" ]; then
    _root_src=$(readlink -f "$_root_src" 2>/dev/null || echo "$_root_src")
    _pk=$(lsblk -no PKNAME "$_root_src" 2>/dev/null | head -n1 || true)
    [ -n "$_pk" ] && NVME_DEV="/dev/${_pk}"
fi
[ -n "$NVME_DEV" ] || NVME_DEV="/dev/nvme0n1"
WIN_SYS_PART="${NVME_DEV}p1"
WIN_DATA_PART="${NVME_DEV}p5"
HOST_CPUS=$(nproc 2>/dev/null || echo 8)

wykryj_virsh

DOMSTATE="brak-dostepu"
if [ -n "$VIRSH" ]; then
    if vsh dominfo "$VM_NAME" >/dev/null 2>&1; then
        DOMSTATE=$(vsh domstate "$VM_NAME" 2>/dev/null | tr -d '\r' | sed 's/[[:space:]]*$//')
    else
        DOMSTATE="niezdefiniowana"
    fi
fi
VM_ZNAMY=0; VM_DZIALA=1
if [ -n "$VIRSH" ] && [ "$DOMSTATE" != "brak-dostepu" ]; then
    VM_ZNAMY=1
    case "$DOMSTATE" in shut*|"wyłączone"|"wyłączona"|niezdefiniowana|"") VM_DZIALA=0 ;; esac
fi

# ==============================================================================
baner "NAPRAWA: Windows 11 VR / RTX 4080 / Qwen4   $([ "$DRY" -eq 1 ] && echo '[TRYB PRZEGLĄDU — nic nie zostanie zmienione]')"
echo "Użytkownik      : $REAL_USER ($REAL_HOME)"
echo "Maszyna VM      : $VM_NAME -> ${DOMSTATE}"
echo "Karta NVIDIA    : ${GPU_VGA:-NIE WYKRYTA}  (audio: ${GPU_AUD:-brak})"
echo "Karta Intel     : ${IGPU:-brak}"
echo "Dysk NVMe       : $NVME_DEV  (C: $WIN_SYS_PART, D: $WIN_DATA_PART)"
echo "Wątki CPU       : $HOST_CPUS"
echo "Wzorzec z repo  : $S02"
echo "Kopia zapasowa  : $BACKUP"
echo "Log             : $LOG"
if [ "$VM_ZNAMY" -eq 0 ]; then
    warn "Brak dostępu do libvirt — nie ruszam GPU, HugePages ani XML (żeby nie zepsuć ewentualnie działającej VM)."
elif [ "$VM_DZIALA" -eq 1 ]; then
    warn "VM jest URUCHOMIONA — naprawię tylko pliki hosta i hook. Definicję XML naprawisz po zamknięciu Windowsa."
fi

# ==============================================================================
krok "0/7: kopia zapasowa obecnego stanu"
# ==============================================================================
{
    echo "=== stan na $(date -Iseconds) ==="
    echo "--- /proc/cmdline"; cat /proc/cmdline
    echo "--- lspci -nnk (GPU)"; lspci -nnk 2>/dev/null
    echo "--- lsusb"; lsusb 2>/dev/null
    echo "--- lsblk"; lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINTS
    echo "--- df -h"; df -h
} > "${BACKUP}/stan-systemu.txt" 2>&1
if [ -d /sys/kernel/mm/hugepages/hugepages-2048kB ]; then
    cat /sys/kernel/mm/hugepages/hugepages-2048kB/nr_hugepages > "${BACKUP}/hugepages.txt" 2>/dev/null
fi
if [ -n "$VIRSH" ]; then
    vsh dumpxml --inactive "$VM_NAME" > "${BACKUP}/win11-vr.xml" 2>/dev/null
    vsh dumpxml "$VM_NAME" > "${BACKUP}/win11-vr-live.xml" 2>/dev/null || true
fi
for f in "$HOOK" "$CLI" "/etc/libvirt/qemu/${VM_NAME}.xml" \
         /etc/modprobe.d/vfio-nvidia-llm.conf /etc/udev/rules.d/99-win11-vr-disks.rules \
         /etc/tmpfiles.d/10-looking-glass.conf /etc/sysctl.d/99-vfio-bridge.conf; do
    backup_plik "$f"
done
backup_plik "${REAL_HOME}/.config/plasma-workspace/env/10-kwin-igpu-only.sh"
backup_plik "${REAL_HOME}/.config/looking-glass/client.ini"
command -v nmcli >/dev/null 2>&1 && nmcli -t connection show > "${BACKUP}/nmcli-connections.txt" 2>/dev/null || true
ok "Kopia zapasowa w $BACKUP"

# ==============================================================================
krok "1/7: sprzątanie pozostałości po niedomkniętej maszynie wirtualnej"
# ==============================================================================
if [ "$VM_ZNAMY" -eq 0 ]; then
    pomin "Brak dostępu do libvirt — pomijam sprzątanie zasobów GPU/RAM (bezpieczeństwo działającej VM)"
elif [ "$VM_DZIALA" -eq 1 ]; then
    pomin "VM działa — pomijam sprzątanie (zrobię to po: sudo win11-vr stop)"
else
    # 1a. blokada modułu nvidia
    if [ -e /run/modprobe.d/win11-vr-block-nvidia.conf ]; then
        rob "Usunięcie pozostałej blokady modułu nvidia (/run/modprobe.d)" rm -f /run/modprobe.d/win11-vr-block-nvidia.conf
    else
        det "Brak blokady modułu nvidia — OK"
    fi

    # 1b. HugePages wrócić do zera
    NR_HP=$(cat /proc/sys/vm/nr_hugepages 2>/dev/null || echo 0)
    if [ "${NR_HP:-0}" -gt 0 ]; then
        rob "Zwolnienie $NR_HP stron HugePages (całe 64 GB RAM wraca do Fedory)" sysctl -w vm.nr_hugepages=0
    else
        det "HugePages już 0 — OK"
    fi

    # 1c. pozostałości dmsetup/losetup dysku D:
    if [ -e /dev/mapper/win11_p5_disk ]; then
        rob "Usunięcie pozostałego urządzenia /dev/mapper/win11_p5_disk" dmsetup remove --retry win11_p5_disk
    fi
    for lp in $(losetup -j "${GPT_WRAP_DIR}/p5_head.img" 2>/dev/null | cut -d: -f1) \
              $(losetup -j "${GPT_WRAP_DIR}/p5_tail.img" 2>/dev/null | cut -d: -f1); do
        [ -n "$lp" ] && rob "Zwolnienie urządzenia loop $lp (wrapper GPT)" losetup -d "$lp"
    done

    # 1d. profil zasilania CPU i halt_poll_ns
    if [ -w /sys/module/kvm/parameters/halt_poll_ns ]; then
        CUR=$(cat /sys/module/kvm/parameters/halt_poll_ns 2>/dev/null || echo "")
        [ "$CUR" != "200000" ] && rob "Przywrócenie kvm.halt_poll_ns=200000" \
            sh -c 'echo 200000 > /sys/module/kvm/parameters/halt_poll_ns'
    fi
    if [ -w /sys/module/kvm/parameters/ignore_msrs ]; then
        CUR=$(cat /sys/module/kvm/parameters/ignore_msrs 2>/dev/null || echo "")
        if [ "$CUR" != "Y" ] && [ "$CUR" != "1" ]; then
            rob "Włączenie kvm.ignore_msrs=1 (wymóg sterownika NVIDIA w Windows)" \
                sh -c 'echo 1 > /sys/module/kvm/parameters/ignore_msrs'
        fi
    fi
    for cpu in $(seq 0 $(( (HOST_CPUS<16 ? HOST_CPUS : 16) - 1 ))); do
        g="/sys/devices/system/cpu/cpu${cpu}/cpufreq/scaling_governor"
        e="/sys/devices/system/cpu/cpu${cpu}/cpufreq/energy_performance_preference"
        if [ -w "$g" ] && [ "$(cat "$g" 2>/dev/null)" != "powersave" ]; then
            rob "CPU$cpu: governor -> powersave" sh -c "echo powersave > '$g'"
        fi
        if [ -w "$e" ] && [ "$(cat "$e" 2>/dev/null)" != "balance_performance" ]; then
            rob "CPU$cpu: energy_performance_preference -> balance_performance" sh -c "echo balance_performance > '$e'"
        fi
    done

    # 1e. karta NVIDIA z powrotem na sterownik nvidia (jeśli została na vfio-pci)
    if [ -n "$GPU_VGA" ]; then
        for dev in "$GPU_VGA" "$GPU_AUD"; do
            [ -n "$dev" ] || continue
            sysd="/sys/bus/pci/devices/${dev}"
            [ -d "$sysd" ] || continue
            drv=""
            [ -L "${sysd}/driver" ] && drv=$(basename "$(readlink -f "${sysd}/driver")")
            if [ "$drv" = "vfio-pci" ] || [ -z "$drv" ] || [ -n "$(cat "${sysd}/driver_override" 2>/dev/null)" ]; then
                if [ "$DRY" -eq 1 ]; then
                    det "[dry-run] Przywrócenie $dev do sterownika nvidia (obecnie: ${drv:-brak})"
                else
                    if [ -e "${sysd}/driver/unbind" ]; then echo "$dev" > "${sysd}/driver/unbind" 2>/dev/null || true; fi
                    [ -w "${sysd}/driver_override" ] && echo "" > "${sysd}/driver_override" 2>/dev/null || true
                    for mod in nvidia nvidia_modeset nvidia_drm nvidia_uvm snd_hda_intel; do
                        modprobe "$mod" >/dev/null 2>&1 || true
                    done
                    echo "$dev" > /sys/bus/pci/drivers_probe 2>/dev/null || true
                    sleep 1
                    drv2=""; [ -L "${sysd}/driver" ] && drv2=$(basename "$(readlink -f "${sysd}/driver")")
                    if [ "$drv2" = "nvidia" ] || [ "$drv2" = "snd_hda_intel" ]; then
                        zmiana "$dev wróciło na sterownik $drv2"
                    else
                        blad "$dev nadal na '${drv2:-brak}' — sprawdź: dmesg | grep -iE 'nvidia|vfio|Xid'"
                        det "Błąd Xid w dmesg = AWARIA SPRZĘTOWA karty (uszkodzona pamięć VRAM / zasilanie)"
                    fi
                fi
            else
                det "$dev już na sterowniku $drv — OK"
            fi
        done
        if ! command -v nvidia-smi >/dev/null 2>&1; then
            pomin "Brak nvidia-smi — zainstaluj: sudo dnf install -y akmod-nvidia xorg-x11-drv-nvidia-cuda"
        elif [ "$DRY" -eq 0 ] && ! nvidia-smi -L >/dev/null 2>&1; then
            blad "nvidia-smi nie odpowiada — CUDA/Qwen4 nie zadziała"
            det "Sprawdź: dmesg | grep -iE 'nvidia|Xid'   (Xid 79/48/31 = problem sprzętowy)"
        fi
    fi
fi

# ==============================================================================
krok "2/7: przywrócenie hooka libvirt i narzędzia win11-vr z repozytorium"
# ==============================================================================
# Wyciąga z instalatora 02 blok `cat > ŚCIEŻKA <<EOF ... EOF` i generuje plik.
generuj_z_repo() {   # $1 = marker, $2 = plik docelowy
    local marker="$1" dst="$2" blok
    blok=$(awk -v m="$marker" 'index($0,m)>0 {f=1} f {print} f && $0=="EOF" {exit}' "$S02")
    [ -n "$blok" ] || return 1
    ( eval "${blok/$marker/cat > $dst <<EOF}" ) >/dev/null 2>&1 || return 1
    [ -s "$dst" ]
}

napraw_z_repo() {   # $1 = marker, $2 = plik docelowy, $3 = tryb
    local marker="$1" dst="$2" mode="$3" nowy
    nowy="${BACKUP}/$(basename "$dst").nowy"
    if ! generuj_z_repo "$marker" "$nowy"; then
        blad "Nie udało się wygenerować wzorca dla $dst z $S02"
        return 1
    fi
    if ! bash -n "$nowy" 2>/dev/null; then
        blad "Wygenerowany plik $dst ma błąd składni — NIE instaluję (repo uszkodzone?)"
        return 1
    fi
    if [ -f "$dst" ] && diff -q "$dst" "$nowy" >/dev/null 2>&1; then
        det "$dst jest już identyczny ze wzorcem z repozytorium — OK"
        [ "$DRY" -eq 0 ] && chmod "$mode" "$dst" 2>/dev/null
        return 0
    fi
    if [ "$DRY" -eq 1 ]; then
        det "[dry-run] Nadpisałbym $dst wzorcem z repozytorium. Różnice:"
        [ -f "$dst" ] && diff -u "$dst" "$nowy" 2>/dev/null | head -n 20 | sed 's/^/         /'
        det "[dry-run] chmod $mode $dst"
        return 0
    fi
    backup_plik "$dst"
    install -m "$mode" -o root -g root "$nowy" "$dst" || { blad "Nie mogę zapisać $dst"; return 1; }
    restorecon "$dst" >/dev/null 2>&1 || true
    zmiana "Przywrócono $dst ze wzorca repozytorium"
}

# Zmienne wymagane przez generowane pliki
HOOK_LOG="$HOOK_LOG"
if napraw_z_repo "cat > /etc/libvirt/hooks/qemu <<EOF" "$HOOK" 0755; then
    [ "$DRY" -eq 0 ] && ok "Hook $HOOK gotowy (bash -n: OK)"
fi
if napraw_z_repo "cat > /usr/local/bin/win11-vr <<EOF" "$CLI" 0755; then
    [ "$DRY" -eq 0 ] && ok "Narzędzie $CLI gotowe"
fi

# ==============================================================================
krok "3/7: pliki konfiguracyjne hosta (modprobe, udev, tmpfiles, SELinux, KDE, LG)"
# ==============================================================================

# 3a. modprobe: blacklist nouveau + modeset=0 + ignore_msrs
MODCONF=/etc/modprobe.d/vfio-nvidia-llm.conf
if [ ! -f "$MODCONF" ]; then
    if [ "$DRY" -eq 1 ]; then
        det "[dry-run] Utworzyłbym $MODCONF (blacklist nouveau, nvidia-drm modeset=0, kvm ignore_msrs)"
    else
        cat > "$MODCONF" <<'EOF'
# Blokada otwartych sterowników na karcie NVIDIA
blacklist nouveau
blacklist nova_core

# Wyłączenie DRM modeset na NVIDIA (pulpit na Intel iGPU, CUDA/LLM w 100%)
options nvidia-drm modeset=0 fbdev=0

# Stabilność Windows 11 i gier VR na KVM
options kvm ignore_msrs=1 report_ignored_msrs=0
EOF
        restorecon "$MODCONF" >/dev/null 2>&1 || true
        if [ -s "$MODCONF" ]; then zmiana "Utworzono $MODCONF"; else blad "Nie mogę zapisać $MODCONF"; fi
    fi
else
    det "$MODCONF istnieje — sprawdzam kluczowe wpisy"
    for wzor in "blacklist nouveau" "modeset=0" "ignore_msrs=1"; do
        if ! grep -q "$wzor" "$MODCONF" 2>/dev/null; then
            if [ "$DRY" -eq 1 ]; then
                det "[dry-run] Dopisałbym brakujący wpis: $wzor"
            else
                backup_plik "$MODCONF"
                printf '%s\n' "$wzor" >> "$MODCONF"
                zmiana "Dopisano brakujący wpis '$wzor' do $MODCONF"
            fi
        fi
    done
fi

# 3b. obce pliki blokujące moduł nvidia (typowa "pamiątka" po innych agentach)
for f in /etc/modprobe.d/*.conf; do
    [ -f "$f" ] || continue
    [ "$f" = "$MODCONF" ] && continue
    if grep -qE '^[[:space:]]*blacklist[[:space:]]+nvidia([[:space:]]|$)' "$f" 2>/dev/null; then
        if [ "$DRY" -eq 1 ]; then
            det "[dry-run] Zakomentowałbym 'blacklist nvidia' w $f"
        else
            backup_plik "$f"
            sed -i 's/^\([[:space:]]*blacklist[[:space:]]\+nvidia\)/# [win11-vr naprawa] \1/' "$f"
            zmiana "Zakomentowano 'blacklist nvidia' w $f (blokowało CUDA/Qwen4)"
        fi
    fi
done

# 3c. reguła udev chroniąca dyski VM przed automontowaniem
UDEV=/etc/udev/rules.d/99-win11-vr-disks.rules
if [ ! -f "$UDEV" ]; then
    if [ "$DRY" -eq 1 ]; then
        det "[dry-run] Utworzyłbym $UDEV (UDISKS_IGNORE dla p1, brak auto-mountu p5)"
    else
        cat > "$UDEV" <<EOF
# Ukrycie surowego dysku systemowego VM przed automonterem pulpitu
KERNEL=="$(basename "$WIN_SYS_PART")", ENV{UDISKS_IGNORE}="1"
# Wyłączenie cichego automontowania partycji 1.2 TB (można zamontować ręcznie)
KERNEL=="$(basename "$WIN_DATA_PART")", ENV{UDISKS_AUTO}="0"
EOF
        udevadm control --reload-rules >/dev/null 2>&1 || true
        udevadm trigger --subsystem-match=block >/dev/null 2>&1 || true
        restorecon "$UDEV" >/dev/null 2>&1 || true
        if [ -s "$UDEV" ]; then zmiana "Utworzono $UDEV"; else blad "Nie mogę zapisać $UDEV"; fi
    fi
else
    det "$UDEV istnieje — OK"
fi

# 3d. tmpfiles + pamięć współdzielona Looking Glass
TMPF=/etc/tmpfiles.d/10-looking-glass.conf
if [ ! -f "$TMPF" ]; then
    if [ "$DRY" -eq 1 ]; then
        det "[dry-run] Utworzyłbym $TMPF (f /dev/shm/looking-glass 0660 qemu qemu)"
    else
        printf 'f %s 0660 qemu qemu -\n' "$SHM" > "$TMPF"
        systemd-tmpfiles --create "$TMPF" >/dev/null 2>&1 || true
        zmiana "Utworzono $TMPF"
    fi
fi
if [ "$DRY" -eq 0 ]; then
    [ -e "$SHM" ] || : > "$SHM" 2>/dev/null || true
    if [ -e "$SHM" ]; then
        chown qemu:qemu "$SHM" 2>/dev/null || true
        chmod 0660 "$SHM" 2>/dev/null || true
        setfacl -m "u:${REAL_USER}:rw" "$SHM" 2>/dev/null || true
        command -v getenforce >/dev/null 2>&1 && [ "$(getenforce 2>/dev/null)" != "Disabled" ] && \
            chcon system_u:object_r:svirt_image_t:s0 "$SHM" 2>/dev/null || true
        CURRENT=$(stat -c '%U:%G %a' "$SHM" 2>/dev/null)
        if [ "${CURRENT%% *}" = "qemu:qemu" ]; then
            det "$SHM -> $CURRENT (ACL dla $REAL_USER ustawione) — poprawnie"
        else
            warn "$SHM -> $CURRENT (oczekiwane qemu:qemu 660) — sprawdź czy istnieje konto 'qemu' (pakiet qemu-kvm)"
        fi
    fi
else
    det "[dry-run] Ustawiłbym właściciela qemu:qemu, 0660, ACL dla $REAL_USER i kontekst svirt_image_t na $SHM"
fi

# 3e. sysctl mostka (czysty switch L2 dla Quest 3)
SYSCTL_F=/etc/sysctl.d/99-vfio-bridge.conf
if [ ! -f "$SYSCTL_F" ]; then
    if [ "$DRY" -eq 1 ]; then
        det "[dry-run] Utworzyłbym $SYSCTL_F (bridge-nf-call = 0)"
    else
        cat > "$SYSCTL_F" <<'EOF'
net.bridge.bridge-nf-call-iptables = 0
net.bridge.bridge-nf-call-ip6tables = 0
net.bridge.bridge-nf-call-arptables = 0
EOF
        sysctl -p "$SYSCTL_F" >/dev/null 2>&1 || true
        zmiana "Utworzono $SYSCTL_F"
    fi
fi
if [ "$DRY" -eq 0 ]; then
    for k in net.bridge.bridge-nf-call-iptables net.bridge.bridge-nf-call-ip6tables; do
        cur=$(sysctl -n "$k" 2>/dev/null || echo "")
        [ "$cur" = "1" ] && sysctl -w "$k=0" >/dev/null 2>&1 && zmiana "Ustawiono $k=0"
    done
fi

# 3f. SELinux: boolean dla QEMU
if command -v getenforce >/dev/null 2>&1 && [ "$(getenforce 2>/dev/null)" != "Disabled" ]; then
    if [ "$(getsebool domain_can_mmap_files 2>/dev/null | awk '{print $3}')" != "on" ]; then
        rob "Włączenie SELinux boolean domain_can_mmap_files" setsebool -P domain_can_mmap_files 1
    else
        det "SELinux: domain_can_mmap_files = on — OK"
    fi
fi

# 3g. KDE Wayland wyłącznie na Intel iGPU
KWIN_ENV="${REAL_HOME}/.config/plasma-workspace/env/10-kwin-igpu-only.sh"
if [ -n "$IGPU" ]; then
    case "$IGPU" in
        0000:*) IGPU_BY_PATH="/dev/dri/by-path/pci-${IGPU}-card" ;;
        *)      IGPU_BY_PATH="/dev/dri/by-path/pci-0000:${IGPU}-card" ;;
    esac
else
    IGPU_BY_PATH="/dev/dri/by-path/pci-0000:00:02.0-card"
fi
if [ ! -f "$KWIN_ENV" ] || ! grep -q KWIN_DRM_DEVICES "$KWIN_ENV" 2>/dev/null; then
    if [ "$DRY" -eq 1 ]; then
        det "[dry-run] Utworzyłbym $KWIN_ENV (KWIN_DRM_DEVICES=$IGPU_BY_PATH)"
    else
        mkdir -p "$(dirname "$KWIN_ENV")"
        cat > "$KWIN_ENV" <<EOF
#!/bin/sh
# Wymusza na kompozytorze KWin używanie wyłącznie karty Intel,
# dzięki czemu RTX 4080 zostaje wolna dla CUDA/LLM oraz dynamicznego VFIO.
if [ -e "${IGPU_BY_PATH}" ]; then
    export KWIN_DRM_DEVICES="${IGPU_BY_PATH}"
fi
EOF
        chmod 0755 "$KWIN_ENV"
        chown -R "${REAL_USER}:${REAL_GID}" "$(dirname "$KWIN_ENV")" 2>/dev/null || true
        restorecon "$KWIN_ENV" >/dev/null 2>&1 || true
        zmiana "Utworzono $KWIN_ENV (pulpit KDE nie zajmie RTX 4080)"
    fi
fi

# 3h. Looking Glass client.ini (klawisz F12 + brak duplikacji schowka)
LG_INI="${REAL_HOME}/.config/looking-glass/client.ini"
if [ ! -f "$LG_INI" ]; then
    if [ "$DRY" -eq 1 ]; then
        det "[dry-run] Utworzyłbym $LG_INI ([input] escapeKey=KEY_F12, [spice] clipboard=no)"
    else
        mkdir -p "$(dirname "$LG_INI")"
        cat > "$LG_INI" <<'EOF'
[input]
escapeKey=KEY_F12

[spice]
clipboard=no
EOF
        chown -R "${REAL_USER}:${REAL_GID}" "$(dirname "$LG_INI")" 2>/dev/null || true
        zmiana "Utworzono $LG_INI (F12 zamiast Scroll Lock)"
    fi
else
    if ! grep -qi 'escapeKey' "$LG_INI" 2>/dev/null; then
        if [ "$DRY" -eq 1 ]; then
            det "[dry-run] Dopisałbym escapeKey=KEY_F12 do $LG_INI"
        else
            backup_plik "$LG_INI"
            printf '\n[input]\nescapeKey=KEY_F12\n' >> "$LG_INI"
            zmiana "Dopisano escapeKey=KEY_F12 do $LG_INI"
        fi
    fi
fi

# 3i. firewalld: KDE Connect (schowek i pliki Fedora <-> Windows)
if command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
    if firewall-cmd --list-services 2>/dev/null | grep -qw kdeconnect; then
        det "firewalld: kdeconnect już otwarte — OK"
    else
        rob "Otwarcie usługi kdeconnect w firewalld" sh -c 'firewall-cmd --add-service=kdeconnect --permanent >/dev/null && firewall-cmd --reload >/dev/null'
    fi
fi

# 3j. parametr jądra dla IOMMU (tylko z --jadro, bo wymaga restartu)
if command -v grubby >/dev/null 2>&1; then
    if ! grep -qE 'intel_iommu=on|amd_iommu=on' /proc/cmdline 2>/dev/null; then
        if [ "$JADRO" -eq 1 ]; then
            rob "Dopisanie intel_iommu=on iommu=pt do parametrów jądra (wymaga RESTARTU)" \
                grubby --update-kernel=ALL --args="intel_iommu=on iommu=pt"
            warn "Po restarcie Fedory VFIO będzie w pełni aktywne."
        else
            pomin "Brak parametrów IOMMU w jądrze — dodaj je poleceniem: sudo $0 --jadro   (potem restart)"
        fi
    else
        det "Parametry IOMMU w jądrze obecne — OK"
    fi
fi

# ==============================================================================
krok "4/7: naprawa definicji maszyny wirtualnej (XML)"
# ==============================================================================
if [ -z "$VIRSH" ]; then
    blad "Brak dostępu do libvirt (virsh) — nie mogę naprawić XML maszyny"
    det "Sprawdź: sudo systemctl enable --now virtqemud.socket"
elif [ "$DOMSTATE" = "niezdefiniowana" ]; then
    pomin "Maszyna '$VM_NAME' nie istnieje — utwórz ją: sudo ./scripts/02_instaluj_win11_vr.sh (Etap 7)"
elif [ "$VM_DZIALA" -eq 1 ]; then
    pomin "VM działa — XML naprawię po zamknięciu Windowsa (sudo win11-vr stop), teraz pomijam"
else
    XML_WE="${BACKUP}/win11-vr-wejsciowy.xml"
    XML_WY="${BACKUP}/win11-vr-naprawiony.xml"
    if vsh dumpxml --inactive "$VM_NAME" > "$XML_WE" 2>/dev/null; then
        EVDEV="${BACKUP}/evdev.txt"
        : > "$EVDEV"
        for kbd in /dev/input/by-id/*-event-kbd; do
            [ -e "$kbd" ] && echo "K|$kbd" >> "$EVDEV"
        done
        for mse in /dev/input/by-id/*-event-mouse; do
            [ -e "$mse" ] && echo "M|$mse" >> "$EVDEV"
        done
        det "Wykryte urządzenia wejściowe do przełącznika L_Ctrl+R_Ctrl:"
        sed 's/^/         /' "$EVDEV" | sed 's/^\(         \)\([KM]\)|/\1[\2] /'
        [ -s "$EVDEV" ] || warn "Nie wykryto klawiatury/myszy evdev — pomijam tę część (podłącz sprzęt i uruchom ponownie)"

        ZMIANY_XML="${BACKUP}/xml-zmiany.txt"
        XML_BLEDY="${BACKUP}/xml-bledy.txt"
        P1_OK=0; [ -b "$WIN_SYS_PART" ] && P1_OK=1
        BR_OK=0; [ -d "/sys/class/net/${BRIDGE_IFACE}" ] && BR_OK=1
        DFLAG=0; [ -f "${GPT_WRAP_DIR}/enable_p5_in_vm" ] && DFLAG=1

        if [ "$DRY" -eq 1 ]; then
            det "[dry-run] Wygenerowałbym poprawiony XML (adresy PCI, rom bar, maxphysaddr, MMIO 64 GB,"
            det "          evdev, dyski, mostek, HugePages, vCPU) i wykonał: virsh define"
        fi
        python3 - "$XML_WE" "$XML_WY" "${GPU_VGA:-0000:01:00.0}" "${GPU_AUD:-0000:01:00.1}" \
                  "$WIN_SYS_PART" "$P1_OK" "$BRIDGE_IFACE" "$BR_OK" "$DFLAG" \
                  "$HOST_CPUS" "$EVDEV" > "$ZMIANY_XML" 2>"$XML_BLEDY" <<'PYEOF'
import sys, os, xml.etree.ElementTree as ET

(qsrc, qdst, gpu_vga, gpu_aud, p1, p1_ok, bridge, br_ok, dflag,
 hostcpus, evdev_file) = sys.argv[1:12]
p1_ok = (p1_ok == "1"); br_ok = (br_ok == "1"); dflag = (dflag == "1")
hostcpus = int(hostcpus)

NS_Q = "http://libvirt.org/schemas/domain/qemu/1.0"
NS_L = "http://libosinfo.org/xmlns/libvirt/domain/1.0"
ET.register_namespace("qemu", NS_Q)
ET.register_namespace("libosinfo", NS_L)

zmiany = []
def zmiana(m): zmiany.append(m)

root = ET.parse(qsrc).getroot()
devs = root.find("devices")
if devs is None:
    print("BLAD|XML nie ma sekcji <devices>")
    sys.exit(1)

def H(x): return int(x, 16)
def bdf_parts(s):
    dom, rest = s.split(":", 1)
    bus, rest2 = rest.split(":", 1)
    slot, fn = rest2.split(".")
    return (H(dom), H(bus), H(slot), H(fn))

def set_memory(gib=40):
    for tag in ("memory", "currentMemory"):
        el = root.find(tag)
        if el is None:
            el = ET.SubElement(root, tag)
        cur = (el.text or "").strip()
        unit = el.get("unit", "KiB")
        okv = False
        try:
            okv = (float(cur) == gib and unit in ("GiB", "Gi"))
        except Exception:
            okv = False
        if not okv:
            el.text = str(gib); el.set("unit", "GiB")
            zmiana("Pamiec maszyny ustawiona na %d GiB" % gib)

set_memory(40)

# --- memoryBacking: hugepages + locked + nosharepages
mb = root.find("memoryBacking")
if mb is None:
    mb = ET.Element("memoryBacking")
    idx = list(root).index(root.find("currentMemory")) + 1 if root.find("currentMemory") is not None else 1
    root.insert(idx, mb)
for tag in ("hugepages", "locked", "nosharepages"):
    if mb.find(tag) is None:
        ET.SubElement(mb, tag)
        zmiana("memoryBacking: dodano <%s/> (HugePages pod 40 GiB)" % tag)

# --- vCPU + topologia
vc = root.find("vcpu")
obecne_vc = 0
try:
    obecne_vc = int((vc.text or "0").strip())
except Exception:
    obecne_vc = 0
# nie zmniejszamy VM poniżej tego, co już działa (o ile miesci sie w watkach hosta)
if 1 <= obecne_vc <= hostcpus:
    target_vc = obecne_vc
else:
    target_vc = 16 if hostcpus >= 16 else hostcpus
if vc is not None:
    cur = obecne_vc
    if cur != target_vc:
        vc.text = str(target_vc)
        zmiana("vCPU: %d -> %d (dopasowanie do %d watkow hosta)" % (cur, target_vc, hostcpus))
topo = root.find("cpu/topology")
if topo is not None and target_vc % 2 == 0 and hostcpus >= 16:
    if topo.get("cores") != str(target_vc // 2) or topo.get("threads") != "2":
        topo.set("sockets", "1"); topo.set("dies", "1"); topo.set("clusters", "1")
        topo.set("cores", str(target_vc // 2)); topo.set("threads", "2")
        zmiana("Topologia CPU: %d rdzenie x 2 watki" % (target_vc // 2))

# --- maxphysaddr limit=39 (ReBAR + IOMMU MGAW)
cpu = root.find("cpu")
if cpu is not None:
    mpa = cpu.find("maxphysaddr")
    if mpa is None:
        mpa = ET.Element("maxphysaddr")
        cpu.insert(0, mpa)
    if mpa.get("mode") != "passthrough" or mpa.get("limit") != "39":
        mpa.set("mode", "passthrough"); mpa.set("limit", "39")
        zmiana("cpu/maxphysaddr: mode=passthrough limit=39 (naprawa bledow vfio_container_region_add)")

# --- cputune: przypiecie vCPU i watkow QEMU (tylko gdy trzeba)
def sygn(el):
    return (el.tag, tuple(sorted(el.attrib.items())))

def zakres(lst):
    return "%d-%d" % (lst[0], lst[-1]) if len(lst) > 1 else str(lst[0])

tune = root.find("cputune")
istniejace = [sygn(x) for x in tune] if tune is not None else []
pozadane = [("vcpupin", (("cpuset", str(i)), ("vcpu", str(i)))) for i in range(target_vc)]
wolne = list(range(target_vc, hostcpus))
if wolne:
    pol = max(1, len(wolne) // 3)
    pozadane.append(("emulatorpin", (("cpuset", zakres(wolne[:pol])),)))
    reszta = wolne[pol:]
    if reszta:
        pozadane.append(("iothreadpin", tuple(sorted({"iothread": "1",
                         "cpuset": zakres(reszta[:max(1, len(reszta)//2)])}.items()))))
        if reszta[max(1, len(reszta)//2):]:
            pozadane.append(("iothreadpin", tuple(sorted({"iothread": "2",
                             "cpuset": zakres(reszta[max(1, len(reszta)//2):])}.items()))))
if istniejace != pozadane:
    if tune is None:
        tune = ET.SubElement(root, "cputune")
    for el in list(tune):
        tune.remove(el)
    for tag, attrs in pozadane:
        ET.SubElement(tune, tag, dict(attrs))
    zmiana("cputune: przypieto vCPU 0-%d do rdzeni hosta + watki QEMU/iothread na pozostalych" % (target_vc - 1))

# --- hostdev PCI: adresy karty + rom bar=off
hd = [d for d in devs.findall("hostdev") if d.get("type") == "pci"]
oczek = [gpu_vga, gpu_aud]
if len(hd) < 2:
    zmiana("UWAGA: w XML jest %d urzadzen hostdev PCI (oczekiwane 2) — dodaje brakujace" % len(hd))
    while len(hd) < 2:
        nowy = ET.Element("hostdev", {"mode": "subsystem", "type": "pci", "managed": "no"})
        idx = list(devs).index(devs.find("memballoon")) if devs.find("memballoon") is not None else len(list(devs))
        devs.insert(idx, nowy)
        hd = [d for d in devs.findall("hostdev") if d.get("type") == "pci"]

def stan_hostdev(d):
    sa = d.find("source/address")
    adres = None
    if sa is not None:
        try:
            adres = "%04x:%02x:%02x.%x" % (H(sa.get("domain", "0x0")), H(sa.get("bus", "0x0")),
                                           H(sa.get("slot", "0x0")), H(sa.get("function", "0x0")))
        except Exception:
            adres = None
    rom = d.find("rom")
    ga = d.find("address")
    return (adres, rom is not None and rom.get("bar") == "off",
            tuple(sorted((ga.attrib if ga is not None else {}).items())),
            tuple(c.tag for c in d))

for i, d in enumerate(hd[:2]):
    docel = oczek[i]
    przed = stan_hostdev(d)
    ga = d.find("address")
    guest = dict(ga.attrib) if ga is not None else {"type": "pci", "domain": "0x0000",
                                                    "bus": "0x01", "slot": "0x00",
                                                    "function": "0x%x" % i}
    if i == 0:
        guest.setdefault("multifunction", "on")
    # przebudowa w poprawnej kolejnosci: driver, source, rom, address
    for el in list(d):
        d.remove(el)
    ET.SubElement(d, "driver", {"name": "vfio"})
    src = ET.SubElement(d, "source")
    dom, bus, slot, fn = bdf_parts(docel)
    ET.SubElement(src, "address", {"domain": "0x%04x" % dom, "bus": "0x%02x" % bus,
                                   "slot": "0x%02x" % slot, "function": "0x%x" % fn})
    ET.SubElement(d, "rom", {"bar": "off"})
    ET.SubElement(d, "address", guest)
    po = stan_hostdev(d)
    if przed[0] != po[0]:
        zmiana("hostdev#%d: adres karty %s -> %s (karta zmienila slot/adres PCI!)" % (i, przed[0], po[0]))
    elif przed[1] != po[1]:
        zmiana("hostdev#%d: dodano <rom bar='off'/> (zabezpieczenie przed czarnym ekranem OVMF)" % i)
    elif przed[2] != po[2]:
        zmiana("hostdev#%d: uporzadkowano adres w gosciu (%s)" % (i, po[2]))
    elif przed[3] != po[3]:
        zmiana("hostdev#%d: uporzadkowano kolejnosc elementow (libvirt: driver, source, rom, address)" % i)

# --- 64 GB okno MMIO (ReBAR 16 GB)
qargs = []
for cl in root.findall("{%s}commandline" % NS_Q):
    for a in cl.findall("{%s}arg" % NS_Q):
        v = a.get("value") or ""
        if "X-PciMmio64Mb" in v:
            qargs.append(v)
if not qargs:
    cl = root.find("{%s}commandline" % NS_Q)
    if cl is None:
        cl = ET.SubElement(root, "{%s}commandline" % NS_Q)
    ET.SubElement(cl, "{%s}arg" % NS_Q, {"value": "-fw_cfg"})
    ET.SubElement(cl, "{%s}arg" % NS_Q, {"value": "name=opt/ovmf/X-PciMmio64Mb,string=65536"})
    zmiana("Dodano okno MMIO 64 GB (X-PciMmio64Mb) — ReBAR 16 GB zmiesci sie w pamieci VM")

# --- dyski
for d in devs.findall("disk"):
    tgt = d.find("target"); dev = tgt.get("dev") if tgt is not None else ""
    src = d.find("source"); typ = d.get("device")
    if typ == "disk" and dev == "vda" and p1_ok:
        if src is None:
            src = ET.SubElement(d, "source"); d.remove(src); d.insert(1, src)
        if src.get("dev") != p1:
            zmiana("Dysk C: (vda) -> %s (naprawiony wskaznik partycji)" % p1)
            src.set("dev", p1)
    if typ == "cdrom" and src is not None:
        plik = src.get("file")
        if plik and not os.path.exists(plik):
            d.remove(src)
            zmiana("Odepnieto naped %s (brak pliku %s) — bez tego VM nie wystartuje" % (dev, plik))

# --- dysk D: (p5 przez wrapper GPT)
ma_vdb = [d for d in devs.findall("disk")
          if d.find("target") is not None and d.find("target").get("dev") == "vdb"]
if dflag and not ma_vdb:
    disk = ET.SubElement(devs, "disk", {"type": "block", "device": "disk"})
    ET.SubElement(disk, "driver", {"name": "qemu", "type": "raw", "cache": "none", "io": "io_uring",
                                   "discard": "unmap", "iothread": "2", "queues": "4"})
    ET.SubElement(disk, "source", {"dev": "/dev/mapper/win11_p5_disk"})
    ET.SubElement(disk, "target", {"dev": "vdb", "bus": "virtio"})
    zmiana("Podpieto dysk D: (1.2 TB, /dev/mapper/win11_p5_disk) jako vdb")
elif not dflag and ma_vdb:
    for d in ma_vdb:
        devs.remove(d)
    zmiana("Odepnieto dysk D: (flaga enable_p5_in_vm wylaczona) — wlaczysz: sudo win11-vr finalizuj-vr")

# --- sieć (mostek)
for i in devs.findall("interface"):
    if i.get("type") != "bridge":
        continue
    s = i.find("source")
    if s is None:
        s = ET.SubElement(i, "source")
    if br_ok and s.get("bridge") != bridge:
        zmiana("Interfejs VM: mostek %s -> %s" % (s.get("bridge"), bridge))
        s.set("bridge", bridge)
    drv = i.find("driver")
    if drv is None:
        ET.SubElement(i, "driver", {"name": "vhost", "queues": "8"})
        zmiana("Interfejs VM: dodano vhost (8 kolejek)")

# --- evdev (klawiatura/mysz) — tylko gdy lista sie rozni
pozadane_ev = []
if os.path.exists(evdev_file):
    for line in open(evdev_file, encoding="utf-8"):
        line = line.strip()
        if not line or "|" not in line:
            continue
        rodzaj, sciezka = line.split("|", 1)
        if os.path.exists(sciezka):
            pozadane_ev.append((rodzaj, sciezka))
obecne_ev = []
for x in [y for y in devs.findall("input") if y.get("type") == "evdev"]:
    srcdev = x.find("source")
    sciezka = srcdev.get("dev") if srcdev is not None else None
    rodzaj = "K" if (srcdev is not None and srcdev.get("grabToggle")) else "M"
    obecne_ev.append((rodzaj, sciezka))
if not pozadane_ev:
    # klawiatura/mysz nie są teraz podłączone — nie zabieraj passthrough,
    # usuwaj wyłącznie wpisy wskazujące na nieistniejące urządzenia (psułyby start VM)
    usun = [y for y in devs.findall("input") if y.get("type") == "evdev"
            and ((y.find("source") is None) or (not os.path.exists(y.find("source").get("dev") or "")))]
    for x in usun:
        devs.remove(x)
    if usun:
        zmiana("evdev: usunieto %d wpis(ow) na nieistniejace urzadzenia (podepnij klawiature i uruchom naprawe ponownie)" % len(usun))
elif pozadane_ev != obecne_ev:
    for x in [y for y in devs.findall("input") if y.get("type") == "evdev"]:
        devs.remove(x)
    opis = []
    for rodzaj, sciezka in pozadane_ev:
        inp = ET.Element("input", {"type": "evdev"})
        if rodzaj == "K":
            ET.SubElement(inp, "source", {"dev": sciezka, "grab": "all", "repeat": "on",
                                          "grabToggle": "ctrl-ctrl"})
        else:
            ET.SubElement(inp, "source", {"dev": sciezka})
        devs.append(inp)
        opis.append("%s (%s)" % (sciezka, "klawiatura L_Ctrl+R_Ctrl" if rodzaj == "K" else "mysz"))
    if opis:
        zmiana("evdev: podpieto AKTUALNE urzadzenia: " + "; ".join(opis))
    else:
        zmiana("evdev: usunieto wpisy wskazujace na nieistniejace urzadzenia (VM nie wystartuje bez tego)")

# --- TPM, kontroler USB, memballoon, shmem, on_crash
if devs.find("tpm") is None:
    tpm = ET.SubElement(devs, "tpm", {"model": "tpm-crb"})
    ET.SubElement(tpm, "backend", {"type": "emulator", "version": "2.0"})
    zmiana("Dodano TPM 2.0 (wymagany przez Windows 11)")
if devs.find("controller[@type='usb']") is None:
    ET.SubElement(devs, "controller", {"type": "usb", "index": "0", "model": "qemu-xhci", "ports": "15"})
    zmiana("Dodano kontroler USB (pad Xbox: win11-vr pad)")
mb2 = devs.find("memballoon")
if mb2 is not None and mb2.get("model") != "none":
    mb2.set("model", "none")
    zmiana("memballoon -> none (balon pamieci psul HugePages)")
shm = devs.find("shmem")
if shm is not None:
    size = shm.find("size")
    if size is None:
        size = ET.SubElement(shm, "size")
    if (size.text or "").strip() != "128" or size.get("unit") != "M":
        size.text = "128"; size.set("unit", "M")
        zmiana("Pamiec wspoldzielona Looking Glass = 128 MB (4K)")
if root.find("on_crash") is None:
    ET.SubElement(root, "on_crash").text = "destroy"
    zmiana("on_crash=destroy (po awarii karta nie zostanie uwieziona w VM)")

zmiany = zmiany or ["Brak zmian — XML byl juz poprawny"]

tree = ET.ElementTree(root)
tree.write(qdst, encoding="utf-8", xml_declaration=True)
for m in zmiany:
    print("ZMIANA|%s" % m)
PYEOF
        RC=$?
        if [ "$RC" -ne 0 ] || [ ! -s "$XML_WY" ]; then
            blad "Nie udało się wygenerować poprawionego XML (kod $RC)"
            sed 's/^/       /' "$XML_BLEDY" 2>/dev/null | tail -5
        else
            echo ""
            info "Wykryte / naprawione elementy definicji maszyny:"
            sed 's/^ZMIANA|/       • /' "$ZMIANY_XML" 2>/dev/null
            if [ "$DRY" -eq 1 ]; then
                det "[dry-run] Nie wykonuję virsh define. Poprawiony XML: $XML_WY"
                det "[dry-run] Różnica względem obecnego XML:"
                diff -u "$XML_WE" "$XML_WY" 2>/dev/null | sed -n '3,60p' | sed 's/^/         /'
            else
                if vsh define --validate "$XML_WY" >/dev/null 2>&1; then
                    backup_plik "/etc/libvirt/qemu/${VM_NAME}.xml"
                    if vsh define "$XML_WY" >/dev/null 2>&1; then
                        zmiana "Zdefiniowano poprawioną maszynę '$VM_NAME' (virsh define)"
                    else
                        blad "virsh define nie powiodło się — przywracam poprzedni XML"
                        vsh define "${BACKUP}/win11-vr.xml" >/dev/null 2>&1 || \
                            vsh define "/etc/libvirt/qemu/${VM_NAME}.xml" >/dev/null 2>&1 || true
                    fi
                else
                    blad "Poprawiony XML nie przechodzi walidacji libvirt — NIE zmieniam maszyny"
                    vsh define --validate "$XML_WY" 2>&1 | tail -5 | sed 's/^/       /'
                fi
            fi
        fi
    else
        blad "virsh dumpxml nie zwrócił definicji maszyny"
    fi
fi

# ==============================================================================
krok "5/7: mostek sieciowy br0 (Quest 3 / Virtual Desktop)"
# ==============================================================================
if [ "$BEZ_SIECI" -eq 1 ]; then
    pomin "Pominięto naprawę sieci (--bez-sieci)"
elif ! command -v nmcli >/dev/null 2>&1; then
    pomin "Brak NetworkManager (nmcli) — pomijam mostek"
else
    BR_JEST=0; [ -d "/sys/class/net/${BRIDGE_IFACE}" ] && BR_JEST=1
    PORTY=""
    [ "$BR_JEST" -eq 1 ] && PORTY=$(ls "/sys/class/net/${BRIDGE_IFACE}/brif" 2>/dev/null | tr '\n' ' ')

    ETH=""
    # wybierz fizyczny interfejs Ethernet: najpierw ten z domyślną trasą, potem enp3s0, potem dowolny
    for cand in $(ip route show default 2>/dev/null | awk '{print $5}' | sort -u) enp3s0; do
        [ -n "$cand" ] || continue
        [ -d "/sys/class/net/$cand/device" ] || continue
        case "$cand" in lo|"$BRIDGE_IFACE") continue ;; esac
        ETH="$cand"; break
    done
    if [ -z "$ETH" ]; then
        for cand in /sys/class/net/*; do
            n=$(basename "$cand")
            case "$n" in lo|"$BRIDGE_IFACE") continue ;; esac
            [ -L "$cand/device" ] || continue
            [ -d "$cand/wireless" ] && continue
            [ -d "$cand/bridge" ] && continue
            ETH="$n"; break
        done
    fi

    if [ "$BR_JEST" -eq 1 ] && [ -n "${PORTY// /}" ]; then
        det "Mostek $BRIDGE_IFACE istnieje i ma porty: $PORTY — OK"
    elif [ -z "$ETH" ]; then
        pomin "Nie znalazłem karty Ethernet do podpięcia mostka (Wi-Fi nie nadaje się do mostka VR)"
    else
        ETH_MAC=$(cat "/sys/class/net/${ETH}/address" 2>/dev/null)
        GW=$(ip route show default 2>/dev/null | awk '{print $3; exit}')
        if pytaj "Odtworzyć mostek $BRIDGE_IFACE na karcie $ETH (MAC $ETH_MAC)?"; then
            if [ "$DRY" -eq 1 ]; then
                det "[dry-run] nmcli: mostek $BRIDGE_IFACE (stp no, MAC $ETH_MAC, autoconnect yes)"
                det "[dry-run] nmcli: port ${BRIDGE_IFACE}-port-${ETH}, wyłączenie starego połączenia, test ping do bramy"
            else
                OLD_CONN=$(nmcli -g GENERAL.CONNECTION device show "$ETH" 2>/dev/null || true)
                nmcli connection delete "${BRIDGE_IFACE}-port-${ETH}" >/dev/null 2>&1 || true
                nmcli connection delete "$BRIDGE_IFACE" >/dev/null 2>&1 || true
                nmcli connection add type bridge con-name "$BRIDGE_IFACE" ifname "$BRIDGE_IFACE" \
                      bridge.stp no 802-3-ethernet.cloned-mac-address "$ETH_MAC" connection.autoconnect yes >/dev/null 2>&1
                nmcli connection modify "$BRIDGE_IFACE" ipv4.method auto ipv6.method auto >/dev/null 2>&1
                nmcli connection add type ethernet slave-type bridge \
                      con-name "${BRIDGE_IFACE}-port-${ETH}" ifname "$ETH" master "$BRIDGE_IFACE" \
                      connection.autoconnect yes >/dev/null 2>&1
                if [ -n "$OLD_CONN" ] && [ "$OLD_CONN" != "--" ]; then
                    nmcli connection modify "$OLD_CONN" connection.autoconnect no >/dev/null 2>&1 || true
                    nmcli connection down "$OLD_CONN" >/dev/null 2>&1 || true
                fi
                nmcli connection up "$BRIDGE_IFACE" >/dev/null 2>&1 || true
                nmcli connection up "${BRIDGE_IFACE}-port-${ETH}" >/dev/null 2>&1 || true

                SUKCES=0
                for _ in $(seq 1 20); do
                    NGW=$(ip route show default 2>/dev/null | awk '{print $3; exit}')
                    if [ -n "$NGW" ] && ping -c1 -W2 "$NGW" >/dev/null 2>&1; then SUKCES=1; break; fi
                    sleep 1
                done
                if [ "$SUKCES" -eq 1 ]; then
                    zmiana "Mostek $BRIDGE_IFACE utworzony i działa ($(ip -4 -o addr show dev "$BRIDGE_IFACE" | awk '{print $4}' | head -1))"
                else
                    err "Mostek nie uzyskał połączenia z bramą — wycofuję zmiany (przywracam $OLD_CONN)"
                    nmcli connection delete "${BRIDGE_IFACE}-port-${ETH}" >/dev/null 2>&1 || true
                    nmcli connection delete "$BRIDGE_IFACE" >/dev/null 2>&1 || true
                    if [ -n "${OLD_CONN:-}" ] && [ "$OLD_CONN" != "--" ]; then
                        nmcli connection modify "$OLD_CONN" connection.autoconnect yes >/dev/null 2>&1 || true
                        nmcli connection up "$OLD_CONN" >/dev/null 2>&1 || true
                    fi
                    blad "Sieć przywrócona do stanu sprzed naprawy. Sprawdź kabel/port Ethernet."
                fi
            fi
        fi
    fi

    # sieć libvirt br0-lan
    if [ -n "$VIRSH" ] && [ -d "/sys/class/net/${BRIDGE_IFACE}" ]; then
        if ! vsh net-info br0-lan >/dev/null 2>&1; then
            if [ "$DRY" -eq 1 ]; then
                det "[dry-run] virsh net-define br0-lan (forward mode=bridge, bridge=$BRIDGE_IFACE)"
            else
                NETXML="${BACKUP}/br0-lan.xml"
                cat > "$NETXML" <<EOF
<network>
  <name>br0-lan</name>
  <forward mode='bridge'/>
  <bridge name='${BRIDGE_IFACE}'/>
</network>
EOF
                if vsh net-define "$NETXML" >/dev/null 2>&1; then
                    zmiana "Zdefiniowano sieć libvirt 'br0-lan'"
                fi
            fi
        fi
        [ "$DRY" -eq 0 ] && { vsh net-autostart br0-lan >/dev/null 2>&1 || true; vsh net-start br0-lan >/dev/null 2>&1 || true; }
    fi
fi

# ==============================================================================
krok "6/7: stabilność USB (opcjonalnie: --usb / --reset-usb)"
# ==============================================================================
if [ "$USB" -eq 1 ]; then
    UDEV_USB=/etc/udev/rules.d/99-win11-vr-usb-power.rules
    if [ "$DRY" -eq 1 ]; then
        det "[dry-run] Utworzyłbym $UDEV_USB (power/control=on — pada i gogle nie będą 'zasypiać')"
    else
        cat > "$UDEV_USB" <<'EOF'
# VR: wyłączenie automatycznego usypiania urządzeń USB (pad / gogle / klawiatura)
# Zapobiega "gubieniu" urządzeń i mikro-przerwom podczas gry.
ACTION=="add|change", SUBSYSTEM=="usb", TEST=="power/control", ATTR{power/control}="on"
EOF
        udevadm control --reload-rules >/dev/null 2>&1 || true
        udevadm trigger --subsystem-match=usb >/dev/null 2>&1 || true
        for p in /sys/bus/usb/devices/*/power/control; do
            [ -w "$p" ] && echo on > "$p" 2>/dev/null || true
        done
        zmiana "Wyłączono autosuspend USB (reguła udev + natychmiastowe zastosowanie)"
    fi
else
    det "Pominięto (dodaj --usb, jeśli Windows gubi pad/gogle albo USB 'znika')"
fi

if [ "$RESET_USB" -eq 1 ]; then
    if [ "$VM_DZIALA" -eq 1 ]; then
        pomin "Nie resetuję USB podczas działania VM (przerwałoby to pracę Windows)"
    elif [ "$DRY" -eq 1 ]; then
        det "[dry-run] Zresetowałbym kontrolery xHCI (unbind/bind) — klawiatura/mysz znikną na ~2 s"
    else
        warn "Reset kontrolerów USB: klawiatura i mysz znikną na ~2 sekundy!"
        for c in /sys/bus/pci/devices/*/; do
            [ -f "${c}class" ] || continue
            case "$(cat "${c}class")" in 0x0c0330|0x0c03*) : ;; *) continue ;; esac
            bdf=$(basename "$c")
            drv=""
            [ -L "${c}driver" ] && drv=$(basename "$(readlink -f "${c}driver")")
            [ -n "$drv" ] || continue
            if [ -e "/sys/bus/pci/drivers/${drv}/unbind" ]; then
                echo "$bdf" > "/sys/bus/pci/drivers/${drv}/unbind" 2>/dev/null || true
                sleep 1
                echo "$bdf" > "/sys/bus/pci/drivers/${drv}/bind" 2>/dev/null || true
                zmiana "Zresetowano kontroler USB $bdf ($drv)"
            fi
        done
        sleep 2
        udevadm settle >/dev/null 2>&1 || true
    fi
fi

# ==============================================================================
krok "7/7: przeładowanie usług i weryfikacja"
# ==============================================================================
if [ "$DRY" -eq 0 ]; then
    if systemctl list-unit-files virtqemud.socket >/dev/null 2>&1; then
        systemctl enable --now virtqemud.socket virtnetworkd.socket virtnodedevd.socket virtstoraged.socket >/dev/null 2>&1 || true
        systemctl try-restart virtqemud.service virtnetworkd.service >/dev/null 2>&1 || true
        ok "Odświeżono usługi libvirt (virtqemud/virtnetworkd)"
    elif systemctl list-unit-files libvirtd.service >/dev/null 2>&1; then
        systemctl enable --now libvirtd.service >/dev/null 2>&1 || true
        systemctl try-restart libvirtd.service >/dev/null 2>&1 || true
        ok "Odświeżono usługę libvirtd"
    fi
    mkdir -p /var/log/libvirt
    touch "$HOOK_LOG" 2>/dev/null && chmod 0640 "$HOOK_LOG" 2>/dev/null || true
fi

# --- weryfikacja końcowa
echo ""
info "Weryfikacja po naprawie:"
if [ "$DRY" -eq 0 ]; then
    if [ -f "$HOOK" ]; then
        bash -n "$HOOK" 2>/dev/null && ok "Hook: składnia poprawna" || blad "Hook: BŁĄD SKŁADNI"
        [ -x "$HOOK" ] && ok "Hook: wykonywalny" || blad "Hook: brak bitu wykonywalności"
    fi
    [ -x "$CLI" ] && ok "Narzędzie win11-vr: obecne" || blad "Narzędzie win11-vr: BRAK"
else
    det "(w trybie przeglądu nie sprawdzam plików, które dopiero powstałyby w naprawie)"
fi
if [ -n "$GPU_VGA" ] && [ "$VM_DZIALA" -eq 0 ] && [ "$DRY" -eq 0 ]; then
    drv="brak"; [ -L "/sys/bus/pci/devices/${GPU_VGA}/driver" ] && drv=$(basename "$(readlink -f "/sys/bus/pci/devices/${GPU_VGA}/driver")")
    if [ "$drv" = "nvidia" ]; then ok "RTX 4080: sterownik nvidia (GPU wróciła do Fedory)"
    else blad "RTX 4080: sterownik ${drv} (oczekiwane nvidia)"; fi
fi
if [ -d "/sys/class/net/${BRIDGE_IFACE}" ]; then ok "Mostek ${BRIDGE_IFACE}: obecny"; else pomin "Mostek ${BRIDGE_IFACE}: brak"; fi
if [ -n "$VIRSH" ] && [ "$DOMSTATE" != "niezdefiniowana" ]; then
    vsh dominfo "$VM_NAME" >/dev/null 2>&1 && ok "Maszyna '$VM_NAME': zdefiniowana i spójna" || blad "Maszyna '$VM_NAME': problem z definicją"
    if [ "$DRY" -eq 0 ] && [ -f "${BACKUP}/win11-vr-naprawiony.xml" ]; then
        vsh dumpxml --inactive "$VM_NAME" >/dev/null 2>&1 && ok "XML maszyny: odczytywany poprawnie po naprawie"
    fi
fi

echo ""
echo -e "${C_BOLD}======================================================================${C_RESET}"
echo -e "${C_BOLD} PODSUMOWANIE: zmiany=$ZMIANY  błędy=$BLEDY  pominięte=$POMINIETE$([ "$DRY" -eq 1 ] && echo '   [TRYB PRZEGLĄDU]')${C_RESET}"
echo -e "${C_BOLD}======================================================================${C_RESET}"
echo "Kopia zapasowa : $BACKUP"
echo "Log            : $LOG"
echo ""
if [ "$DRY" -eq 1 ]; then
    echo "To był tylko PRZEGLĄD. Aby wykonać naprawę:"
    echo -e "  ${C_BOLD}sudo ./scripts/05_napraw.sh${C_RESET}"
else
    echo "Co dalej:"
    echo "  1) Sprawdź stan ponownie:   sudo ./scripts/04_diagnostyka.sh"
    echo "  2) Uruchom Windowsa VR:     win11-vr start"
    echo "  3) Jeśli coś nadal nie gra, wyślij mi świeży raport diagnostyki (zawiera pełną listę różnic)."
    if [ "$BLEDY" -gt 0 ]; then
        echo ""
        echo -e "${C_RED}Uwaga: $BLEDY operacji nie powiodło się — zobacz log: $LOG${C_RESET}"
    fi
fi
exit 0
