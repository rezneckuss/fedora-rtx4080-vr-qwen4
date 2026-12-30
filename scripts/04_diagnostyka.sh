#!/usr/bin/env bash
# ==============================================================================
#  04_diagnostyka.sh  —  AUDYT STANU (W 100% TYLKO ODCZYT, NIC NIE ZMIENIA)
#
#  Odpowiada na dwa pytania:
#    1) CO JEST NIE TAK  — pełna lista kontroli stanu systemu (OK / UWAGA / BŁĄD),
#    2) CO SIĘ ZMIENIŁO  — porównanie z zapisanym wzorcem (snapshot) oraz diff
#       plików systemowych względem wzorca z tego repozytorium (scripts/02...).
#
#  Kontrolowane obszary:
#    - jądro, IOMMU/VT-d, KVM, HugePages, swap/zram
#    - RTX 4080: sterownik (nvidia vs vfio-pci), Resizable BAR, CUDA, śmieci po VM
#    - definicja XML maszyny win11-vr (rom bar, maxphysaddr, evdev, dyski, sieć...)
#    - hook /etc/libvirt/hooks/qemu + narzędzie /usr/local/bin/win11-vr (diff z repo)
#    - dyski NVMe (p1 = C:, p5 = D:), wrapper GPT, pozostałości dmsetup/losetup
#    - mostek br0 (Quest 3 / Virtual Desktop), firewalld, KDE Connect
#    - USB: drzewo portów, HUB-y, błędy w dmesg, autosuspend, pad Xbox, evdev
#    - Looking Glass (/dev/shm/looking-glass, ACL, SELinux, client.ini)
#    - usługi, SELinux, grupy, pakiety, ostatnie zmiany w systemie (dnf/rpm/mtime)
#
#  Użycie:
#    ./scripts/04_diagnostyka.sh                  # audyt + porównanie z wzorcem
#    sudo ./scripts/04_diagnostyka.sh             # pełny audyt (SMART, dmesg, XML)
#    sudo ./scripts/04_diagnostyka.sh --zapisz    # zapisz OBECNY stan jako wzorzec
#    ./scripts/04_diagnostyka.sh --pomoc
#
#  Kod wyjścia: 0 = brak błędów krytycznych, 1 = są błędy (uruchom 05_napraw.sh)
# ==============================================================================

set -uo pipefail
export LC_ALL=C.UTF-8 2>/dev/null || export LC_ALL=C

# ------------------------------------------------------------------------------
# Parametry i kontekst
# ------------------------------------------------------------------------------
ZAPISZ=0
BEZ_DIFF=0
for arg in "$@"; do
    case "$arg" in
        --zapisz)  ZAPISZ=1 ;;
        --bez-diff) BEZ_DIFF=1 ;;
        -h|--help|--pomoc)
            sed -n '2,40p' "$0" | sed 's/^# \{0,1\}//'
            exit 0 ;;
        *)
            echo "Nieznany parametr: $arg (użyj --pomoc)"
            exit 2 ;;
    esac
done

if [ "$(id -u)" -eq 0 ]; then IS_ROOT=1; else IS_ROOT=0; fi
REAL_USER="${SUDO_USER:-${USER:-$(id -un)}}"
REAL_HOME=$(getent passwd "$REAL_USER" 2>/dev/null | cut -d: -f6)
[ -n "${REAL_HOME:-}" ] || REAL_HOME="${HOME:-/root}"

VM_NAME="win11-vr"
STAMP=$(date +%F_%H%M%S)
CFG_DIR="${REAL_HOME}/.config/win11-vr"
WZORZEC="${CFG_DIR}/wzorzec-stanu.txt"
REPORT="${REAL_HOME}/win11-vr-diagnostyka-${STAMP}.txt"
REPO_DIR=$(cd "$(dirname "$0")/.." 2>/dev/null && pwd || echo "")
S02="${REPO_DIR}/scripts/02_instaluj_win11_vr.sh"
HOOK="/etc/libvirt/hooks/qemu"
CLI="/usr/local/bin/win11-vr"
GPT_WRAP_DIR="/var/lib/libvirt/gpt-wrappers"
HOOK_LOG="/var/log/libvirt/win11-vr-hook.log"
HUGEPAGES_2M_COUNT=20480
SHM="/dev/shm/looking-glass"
BRIDGE_OCZEKIWANY="br0"
MEM_OCZEKIWANA_GIB=40
VCPU_OCZEKIWANE=16
HUGEPAGES_OCZEKIWANE=20480
FIZ_LIMIT_OCZEKIWANY=39

TMPD=$(mktemp -d /tmp/win11-diag.XXXXXX)
trap 'rm -rf "$TMPD"' EXIT
FACTS="${TMPD}/fakty.txt"
: > "$FACTS"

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
sep() { echo ""; echo -e "${C_BOLD}--- $* ---${C_RESET}"; }

N_OK=0; N_WARN=0; N_FAIL=0
declare -a LISTA_FAIL=()
declare -a LISTA_WARN=()

# chk STATUS "komunikat" ["podpowiedź naprawy"]
chk() {
    local st="$1" msg="$2" hint="${3:-}"
    case "$st" in
        OK)   ok   "$msg";   N_OK=$((N_OK+1)) ;;
        WARN) warn "$msg";   N_WARN=$((N_WARN+1)); LISTA_WARN+=("${msg}${hint:+   >>> ${hint}}") ;;
        FAIL) err  "$msg";   N_FAIL=$((N_FAIL+1)); LISTA_FAIL+=("${msg}${hint:+   >>> ${hint}}") ;;
        INFO) info "$msg" ;;
    esac
}

# fakt KLUCZ "WARTOŚĆ"  — zapis do snapshotu (porównywanie "co się zmieniło")
fakt() { printf '%s = %s\n' "$1" "${2:-}" >> "$FACTS"; }

# ------------------------------------------------------------------------------
# Wykrywanie sprzętu (na podstawie rzeczywistości, nie na sztywno z README)
# ------------------------------------------------------------------------------
ISTNIEJE() { command -v "$1" >/dev/null 2>&1; }

dmesg_dostepne() {
    if dmesg >/dev/null 2>&1; then echo "dmesg"; return 0; fi
    if journalctl -k -b -q -n 1 >/dev/null 2>&1; then echo "journalctl"; return 0; fi
    echo "brak"
}

LOG_JADRA=$(dmesg_dostepne)
log_jadra() {
    case "$LOG_JADRA" in
        dmesg)      dmesg 2>/dev/null ;;
        journalctl) journalctl -k -b -q --no-pager 2>/dev/null ;;
        *)          : ;;
    esac
}

GPU_VGA=""; GPU_AUD=""; IGPU=""; GPU_MODEL=""
wykryj_gpu() {
    ISTNIEJE lspci || return 0
    GPU_VGA=$(lspci -Dn 2>/dev/null | awk '$2 ~ /^030[02]:/ && $3 ~ /^10de:/ {print $1; exit}')
    IGPU=$(lspci -Dn 2>/dev/null | awk '$2 ~ /^030[02]:/ && $3 ~ /^8086:/ {print $1; exit}')
    if [ -n "$GPU_VGA" ]; then
        GPU_AUD=$(lspci -Dn 2>/dev/null | awk -v vga="$GPU_VGA" '
            { split(vga, a, "[.:]"); split($1, b, "[.:]");
              if (a[1]==b[1] && a[2]==b[2] && a[3]==b[3] && $1 != vga && $2 ~ /^0403:/) { print $1; exit } }')
        GPU_MODEL=$(lspci -s "$GPU_VGA" 2>/dev/null | sed 's/^[^:]*: //')
    fi
}

NVME_DEV=""; WIN_SYS_PART=""; WIN_DATA_PART=""
wykryj_dyski() {
    local root_src pk
    root_src=$(findmnt -no SOURCE / 2>/dev/null || true)
    if [ -n "$root_src" ]; then
        root_src=$(readlink -f "$root_src" 2>/dev/null || echo "$root_src")
        pk=$(lsblk -no PKNAME "$root_src" 2>/dev/null | head -n1 || true)
        [ -n "$pk" ] && NVME_DEV="/dev/${pk}"
    fi
    [ -n "$NVME_DEV" ] || NVME_DEV="/dev/nvme0n1"
    WIN_SYS_PART="${NVME_DEV}p1"
    WIN_DATA_PART="${NVME_DEV}p5"
}

VIRSH_OK=0; VIRSH_SUDO=0
vsh() {
    if [ "$VIRSH_SUDO" = 1 ]; then sudo -n virsh -c qemu:///system "$@"
    else virsh -c qemu:///system "$@"; fi
}
wykryj_virsh() {
    ISTNIEJE virsh || return 0
    if virsh -c qemu:///system version >/dev/null 2>&1; then
        VIRSH_OK=1
    elif [ "$IS_ROOT" -eq 0 ] && sudo -n virsh -c qemu:///system version >/dev/null 2>&1; then
        VIRSH_OK=1; VIRSH_SUDO=1
    fi
}

DOMSTATE=""
stan_vm() {
    [ "$VIRSH_OK" -eq 1 ] || { DOMSTATE="brak-dostepu"; return; }
    if ! vsh dominfo "$VM_NAME" >/dev/null 2>&1; then
        DOMSTATE="niezdefiniowana"; return
    fi
    DOMSTATE=$(vsh domstate "$VM_NAME" 2>/dev/null | tr -d '\r' | sed 's/[[:space:]]*$//')
    [ -n "$DOMSTATE" ] || DOMSTATE="?"
}
vm_dziala() { case "$DOMSTATE" in shut*|"wyłączone"|"wyłączona"|niezdefiniowana|brak-dostepu|"") return 1 ;; *) return 0 ;; esac; }

wykryj_gpu
wykryj_dyski
wykryj_virsh
stan_vm

# Cały przebieg trafia jednocześnie na ekran i do pliku raportu (bez sekwencji ANSI).
# Realizacja: jednorazowe "re-exec" samego siebie przez potok sed | tee.
if [ -z "${WIN11_DIAG_PLIK:-}" ]; then
    export WIN11_DIAG_PLIK="$REPORT"
    "$0" "$@" 2>&1 | sed -u 's/\x1b\[[0-9;]*m//g' | tee "$REPORT"
    RC=${PIPESTATUS[0]}
    ln -sfn "$(basename "$REPORT")" "${REAL_HOME}/win11-vr-diagnostyka-ostatnia.txt" 2>/dev/null || true
    if [ "$IS_ROOT" -eq 1 ]; then
        chown "$REAL_USER" "$REPORT" 2>/dev/null || true
        chown -h "$REAL_USER" "${REAL_HOME}/win11-vr-diagnostyka-ostatnia.txt" 2>/dev/null || true
    fi
    echo ""
    echo "Pełny raport zapisano: $REPORT"
    if command -v wl-copy >/dev/null 2>&1; then
        echo "Skopiuj raport do schowka:  wl-copy < \"$REPORT\""
    elif command -v xclip >/dev/null 2>&1; then
        echo "Skopiuj raport do schowka:  xclip -selection clipboard < \"$REPORT\""
    fi
    exit "$RC"
fi

# ==============================================================================
#  SEKCJA 0: kontekst
# ==============================================================================
baner "DIAGNOSTYKA: Windows 11 VR / RTX 4080 / Qwen4  (tylko odczyt)"
echo "Data        : $(date '+%F %T')"
echo "Host        : $(hostname)   jądro: $(uname -r)"
echo "Uruchomił   : $REAL_USER (katalog: $REAL_HOME), root: $([ "$IS_ROOT" -eq 1 ] && echo tak || echo NIE)"
echo "Maszyna VM  : $VM_NAME -> ${DOMSTATE:-?}"
echo "GPU NVIDIA  : ${GPU_VGA:-NIE WYKRYTA}   (audio: ${GPU_AUD:-brak})"
echo "GPU Intel   : ${IGPU:-brak}"
echo "Dysk NVMe   : ${NVME_DEV:-?}  (C: ${WIN_SYS_PART:-?} | D: ${WIN_DATA_PART:-?})"
[ "$VIRSH_OK" -eq 1 ] || warn "Brak dostępu do libvirt (qemu:///system) — część kontroli będzie pominięta. Uruchom: sudo ./scripts/04_diagnostyka.sh"
[ -n "$REPO_DIR" ] || warn "Nie znaleziono katalogu repozytorium — diff względem wzorca z repo będzie pominięty."

fakt "system.host" "$(hostname)"
fakt "system.kernel" "$(uname -r)"
fakt "system.vm_state" "${DOMSTATE:-?}"
fakt "gpu.nvidia.bdf" "${GPU_VGA:-brak}"
fakt "gpu.nvidia.audio" "${GPU_AUD:-brak}"
fakt "gpu.intel.bdf" "${IGPU:-brak}"
fakt "dysk.nvme" "${NVME_DEV:-brak}"

# ==============================================================================
#  SEKCJA 1: JĄDRO, IOMMU, KVM, PAMIĘĆ
# ==============================================================================
sep "1. Jądro, IOMMU/VT-d, KVM i pamięć"

CMDLINE=$(cat /proc/cmdline 2>/dev/null || echo "")
fakt "system.cmdline" "$CMDLINE"
echo -e "${C_GREY}       /proc/cmdline: $CMDLINE${C_RESET}"

if echo "$CMDLINE" | grep -qE 'intel_iommu=on|amd_iommu=on|iommu=pt'; then
    chk OK "Parametry jądra dla IOMMU obecne (intel_iommu=on / iommu=pt)"
else
    chk FAIL "Brak parametrów IOMMU w jądrze (intel_iommu=on iommu=pt) — VFIO nie zadziała" \
        'sudo grubby --update-kernel=ALL --args="intel_iommu=on iommu=pt" && sudo reboot'
fi

if [ -d /sys/kernel/iommu_groups ]; then
    GRP=$(find /sys/kernel/iommu_groups -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l)
else
    GRP=0
fi
fakt "system.iommu_groups" "$GRP"
if [ "$GRP" -gt 0 ]; then
    chk OK "Grupy IOMMU aktywne: $GRP"
else
    chk FAIL "Brak grup IOMMU — w BIOS włącz Intel VT-d (i IOMMU), sprawdź czy nie zniknęło po aktualizacji jądra" \
        "Włącz VT-d / IOMMU w UEFI i uruchom ponownie"
fi

if [ -e /dev/kvm ]; then
    PERM=$(stat -c '%a %U:%G' /dev/kvm 2>/dev/null)
    if [ "$IS_ROOT" -eq 1 ] || [ -r /dev/kvm ] && [ -w /dev/kvm ]; then
        chk OK "/dev/kvm dostępne ($PERM)"
    else
        chk WARN "/dev/kvm istnieje, ale użytkownik $REAL_USER nie ma dostępu ($PERM)" \
            "sudo usermod -aG kvm $REAL_USER  (potem wyloguj się i zaloguj)"
    fi
    if lsmod 2>/dev/null | grep -q '^kvm_intel\|^kvm_amd'; then
        chk OK "Moduł KVM (akceleracja sprzętowa) załadowany"
    else
        chk WARN "Nie widać modułu kvm_intel/kvm_amd w lsmod (sprawdź VT-x w BIOS)"
    fi
else
    chk FAIL "Brak /dev/kvm — wirtualizacja sprzętowa niedostępna" "Włącz VT-x/VT-d w BIOS"
fi

IGN_MSRS=$(cat /sys/module/kvm/parameters/ignore_msrs 2>/dev/null || echo "?")
fakt "system.kvm_ignore_msrs" "$IGN_MSRS"
if [ "$IGN_MSRS" = "Y" ] || [ "$IGN_MSRS" = "1" ]; then
    chk OK "kvm.ignore_msrs aktywne (wymagane przez sterownik NVIDIA w Windows)"
else
    chk WARN "kvm.ignore_msrs = $IGN_MSRS — Windows może się wysypywać na sterowniku NVIDIA" \
        "Plik /etc/modprobe.d/vfio-nvidia-llm.conf + echo 1 > /sys/module/kvm/parameters/ignore_msrs"
fi

HALT_POLL=$(cat /sys/module/kvm/parameters/halt_poll_ns 2>/dev/null || echo "?")
fakt "system.kvm_halt_poll" "$HALT_POLL"
if vm_dziala; then OCZEK_HALT=40000; else OCZEK_HALT=200000; fi
if [ "$HALT_POLL" = "$OCZEK_HALT" ]; then
    chk OK "kvm.halt_poll_ns = $HALT_POLL (zgodne ze stanem VM)"
else
    chk WARN "kvm.halt_poll_ns = $HALT_POLL, oczekiwane $OCZEK_HALT (przy VM: 40000; bez VM: 200000)" \
        "Hook ustawia to sam przy starcie/stopie VM — naprawa: 05_napraw.sh"
fi

GOV0=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null || echo "brak")
EPP0=$(cat /sys/devices/system/cpu/cpu0/cpufreq/energy_performance_preference 2>/dev/null || echo "brak")
fakt "system.governor_cpu0" "$GOV0"
fakt "system.epp_cpu0" "$EPP0"
if [ "$GOV0" = "powersave" ] && [ "$EPP0" = "balance_performance" ]; then
    chk OK "Profil CPU: $GOV0 / $EPP0 (Intel HWP — chłodno w spoczynku, boost w VR)"
elif [ "$GOV0" = "brak" ]; then
    chk INFO "Brak sterownika cpufreq (intel_pstate) — nie mogę sprawdzić profilu zasilania CPU"
elif [ "$GOV0" = "performance" ]; then
    chk WARN "Profil CPU = performance (i9-13900K będzie gorący nawet bez VR)" \
        "05_napraw.sh przywraca powersave + balance_performance"
else
    chk WARN "Nietypowy profil CPU: $GOV0 / $EPP0" "05_napraw.sh przywraca powersave + balance_performance"
fi

WATKI=$(nproc 2>/dev/null || echo 0)
fakt "system.threads" "$WATKI"
if [ "$WATKI" -ge 32 ]; then
    chk OK "Wątki CPU: $WATKI (8 P-core 0-15 dla VM + reszta dla Fedory)"
elif [ "$WATKI" -ge 16 ]; then
    chk WARN "Wątki CPU: $WATKI — mniej niż referencyjne 32, przypisanie rdzeni VM może się nie zgadzać" \
        "05_napraw.sh dopasuje vcpupin do realnej liczby wątków"
else
    chk FAIL "Wątki CPU: $WATKI — za mało dla konfiguracji 16 vCPU VM"
fi

RUN_KERNEL=$(uname -r)
if ISTNIEJE rpm; then
    NAJ_NEWSZE=$(rpm -q kernel --qf '%{VERSION}-%{RELEASE}.%{ARCH}\n' 2>/dev/null | sort -V | tail -n1)
    fakt "system.kernel_najnowszy" "${NAJ_NEWSZE:-?}"
    if [ -n "${NAJ_NEWSZE:-}" ] && [ "$NAJ_NEWSZE" != "$RUN_KERNEL" ]; then
        chk WARN "Zainstalowane jest nowsze jądro ($NAJ_NEWSZE) niż uruchomione ($RUN_KERNEL) — po restarcie mogą wrócić problemy z NVIDIA/VFIO" \
            "Sprawdź: modinfo -k $NAJ_NEWSZE nvidia   (akmod musi zbudować moduł przed restartem)"
    fi
    if ! modinfo -k "$RUN_KERNEL" nvidia >/dev/null 2>&1; then
        chk FAIL "Brak modułu nvidia dla uruchomionego jądra $RUN_KERNEL — CUDA/Qwen4 nie ruszy" \
            "sudo akmods --force && sudo dracut -f   (potem reboot)"
    else
        chk OK "Moduł nvidia zbudowany dla uruchomionego jądra"
    fi
fi

# ==============================================================================
#  SEKCJA 2: HUGEPAGES, SWAP
# ==============================================================================
sep "2. HugePages, swap/ZRAM, overcommit"

HP_TOTAL=$(awk '/^HugePages_Total:/ {print $2}' /proc/meminfo 2>/dev/null || echo 0)
HP_FREE=$(awk '/^HugePages_Free:/ {print $2}' /proc/meminfo 2>/dev/null || echo 0)
HP_RSVD=$(awk '/^HugePages_Rsvd:/ {print $2}' /proc/meminfo 2>/dev/null || echo 0)
NR_HP=$(cat /proc/sys/vm/nr_hugepages 2>/dev/null || echo 0)
fakt "pamiec.hugepages_total" "$HP_TOTAL"
fakt "pamiec.nr_hugepages" "$NR_HP"
echo -e "${C_GREY}       HugePages: Total=$HP_TOTAL Free=$HP_FREE Rsvd=$HP_RSVD | nr_hugepages=$NR_HP${C_RESET}"

if vm_dziala; then
    if [ "$HP_TOTAL" -ge "$HUGEPAGES_OCZEKIWANE" ]; then
        chk OK "HugePages dla działającej VM: $HP_TOTAL / $HUGEPAGES_OCZEKIWANE (40 GiB zarezerwowane)"
    else
        chk FAIL "VM działa, ale HugePages = $HP_TOTAL / $HUGEPAGES_OCZEKIWANE — Windows będzie się dławić/zawieszać" \
            "Zamknij VM: sudo virsh destroy $VM_NAME && sudo win11-vr napraw-gpu, potem win11-vr start"
    fi
else
    if [ "$NR_HP" -eq 0 ]; then
        chk OK "Bez VM: 0 HugePages (całe 64 GB RAM wraca do Fedory — poprawnie)"
    else
        chk FAIL "Bez VM: $NR_HP stron HugePages wciąż zarezerwowane ($(( NR_HP * 2 / 1024 )) GiB zablokowane!) — pamięć wyciekła po crashu VM" \
            "sudo sysctl -w vm.nr_hugepages=0   (lub 05_napraw.sh)"
    fi
fi

RAM_TOTAL_MB=$(awk '/^MemTotal:/ {print int($2/1024)}' /proc/meminfo 2>/dev/null || echo 0)
fakt "pamiec.ram_total_mb" "$RAM_TOTAL_MB"
if [ "$RAM_TOTAL_MB" -lt 60000 ]; then
    chk WARN "RAM: ${RAM_TOTAL_MB} MB — mniej niż 64 GB, 40 GiB HugePages + Fedora może nie wystarczyć" \
        "Sprawdź czy kość RAM nie wypadła (dmesg | grep -i memory) — to też objaw uszkodzonego sprzętu"
else
    chk OK "RAM: ${RAM_TOTAL_MB} MB (64 GB widoczne)"
fi

SWAP_LINE=$(swapon --show=NAME,SIZE --noheadings 2>/dev/null | tr '\n' ' ')
fakt "pamiec.swap" "${SWAP_LINE:-brak}"
ZRAM=$(ls /dev/zram* 2>/dev/null | wc -l)
fakt "pamiec.zram" "$ZRAM"
if [ "$ZRAM" -gt 0 ]; then
    chk WARN "Wykryto $ZRAM urządzeń ZRAM — ZRAM potrafi rozfragmentować RAM i blokować alokację 40 GiB HugePages" \
        "Jeśli start VM zgłasza 'Za mało ciągłej wolnej pamięci', wyłącz zram-generator: sudo systemctl disable --now systemd-zram-setup@zram0.service"
else
    chk OK "Brak ZRAM (lepsza szansa na ciągłe 40 GiB pod HugePages)"
fi

# ==============================================================================
#  SEKCJA 3: RTX 4080 — sprzęt, sterownik, ReBAR, śmieci po VM
# ==============================================================================
sep "3. RTX 4080 — obecność, sterownik (nvidia/vfio-pci), Resizable BAR"

if ! ISTNIEJE lspci; then
    chk WARN "Brak narzędzia lspci (pakiet pciutils) — pomijam analizę PCI" "sudo dnf install -y pciutils"
elif [ -z "$GPU_VGA" ]; then
    chk FAIL "Karta NVIDIA NIE jest widoczna w lspci — to wygląda na problem SPRZĘTOWY" \
        "Sprawdź zasilanie PCIe (8-pin), osadzenie karty, slot PCIe x16, 'Primary Graphics' i 'Re-Size BAR' w BIOS"
else
    chk OK "Karta NVIDIA wykryta: $GPU_VGA — ${GPU_MODEL:-?}"
    if [ -n "$GPU_AUD" ]; then
        chk OK "Funkcja audio HDMI karty: $GPU_AUD"
    else
        chk WARN "Nie znaleziono funkcji audio (xxxx:xx:00.1) karty NVIDIA — w VM może brakować dźwięku"
    fi

    DRV_LINK="/sys/bus/pci/devices/0000:${GPU_VGA#0000:}/driver"
    DRV="brak"; [ -L "$DRV_LINK" ] && DRV=$(basename "$(readlink -f "$DRV_LINK")")
    OVR=$(cat "/sys/bus/pci/devices/0000:${GPU_VGA#0000:}/driver_override" 2>/dev/null || echo "")
    OVR=${OVR:-"(puste)"}
    fakt "gpu.driver" "$DRV"
    fakt "gpu.driver_override" "$OVR"
    if vm_dziala; then
        if [ "$DRV" = "vfio-pci" ]; then
            chk OK "VM działa: karta przypięta do vfio-pci (poprawnie)"
        else
            chk FAIL "VM działa, ale kartą zarządza '$DRV' (nie vfio-pci) — Windows nie dostanie GPU" \
                "sudo virsh destroy $VM_NAME; sudo win11-vr napraw-gpu; win11-vr start"
        fi
    else
        if [ "$DRV" = "nvidia" ]; then
            chk OK "Bez VM: karta na sterowniku nvidia (CUDA/Qwen4 dostępne)"
        elif [ "$DRV" = "vfio-pci" ]; then
            chk FAIL "Bez VM karta jest uwięziona na vfio-pci — Fedora nie ma CUDA (RTX zwrócona dopiero po restarcie)" \
                "sudo win11-vr napraw-gpu   lub   sudo ./scripts/05_napraw.sh"
        elif [ "$DRV" = "brak" ]; then
            chk FAIL "Karta NVIDIA nie ma żadnego sterownika — nie działa ani CUDA, ani VFIO" \
                "sudo modprobe nvidia; sprawdź dmesg | grep -i nvidia (błąd Xid = usterka sprzętowa!)"
        else
            chk WARN "Kartą zarządza nietypowy sterownik: $DRV (oczekiwane nvidia lub vfio-pci)"
        fi
        if [ "$OVR" != "(puste)" ] && [ -n "$OVR" ]; then
            chk WARN "driver_override karty = '$OVR' przy wyłączonej VM — pozostałość po nieudanym starcie" \
                "05_napraw.sh czyści driver_override i przywraca nvidia"
        fi
    fi

    # Resizable BAR — kluczowe dla wydajności VR i dla niestabilności Windows
    if [ "$IS_ROOT" -eq 1 ]; then
        BAR1=$(lspci -vvs "$GPU_VGA" 2>/dev/null | grep -m1 -E 'Region 1: Memory' || true)
        ROZMIAR=$(echo "$BAR1" | grep -oE '\[size=[0-9]+[GM]\]' | head -1)
        fakt "gpu.rebar_region1" "${ROZMIAR:-nieznany}"
        case "$ROZMIAR" in
            *G*) chk OK "Resizable BAR aktywne (Region 1 = $ROZMIAR) — pełne 16 GB widoczne dla VM" ;;
            "")  chk WARN "Nie udało się odczytać rozmiaru BAR1 karty" ;;
            *)   chk FAIL "Resizable BAR WYŁĄCZONE (Region 1 = $ROZMIAR zamiast 16G) — Windows/VR potrafi się wieszać" \
                        "Włącz 'Re-Size BAR Support' + 'Above 4G Decoding' w UEFI (płyta ASRock B760M)" ;;
        esac
    else
        info "Odczyt BAR1 (ReBAR) wymaga roota — uruchom z sudo, aby sprawdzić czy ReBAR nie wyłączył się w BIOS"
    fi

    # Blokada ładowania nvidia po crashu VM
    BLOK="/run/modprobe.d/win11-vr-block-nvidia.conf"
    if [ -e "$BLOK" ] && ! vm_dziala; then
        chk FAIL "Pozostała blokada modułu nvidia ($BLOK) przy wyłączonej VM — CUDA/Qwen4 nie wystartuje" \
            "sudo rm -f $BLOK && sudo modprobe nvidia && sudo ./scripts/05_napraw.sh"
    elif [ -e "$BLOK" ] && vm_dziala; then
        chk OK "Aktywna tymczasowa blokada nvidia na czas VM (poprawnie)"
    else
        chk OK "Brak blokady modułu nvidia"
    fi

    if ! vm_dziala; then
        MOD_NV=$(lsmod 2>/dev/null | awk '$1=="nvidia"{print "tak"}' | head -1)
        fakt "gpu.modul_nvidia" "${MOD_NV:-nie}"
        if [ "$MOD_NV" = "tak" ]; then
            chk OK "Moduł nvidia załadowany w Fedorze (bez VM)"
        else
            chk FAIL "Moduł nvidia NIE jest załadowany przy wyłączonej VM — CUDA/Qwen4 nie zadziała" \
                "sudo modprobe nvidia nvidia_uvm; jeśli błąd — dmesg | grep -i nvidia"
        fi
        if ISTNIEJE nvidia-smi; then
            if SMI=$(nvidia-smi --query-gpu=name,memory.used,memory.total,driver_version --format=csv,noheader 2>/dev/null); then
                chk OK "nvidia-smi działa: $SMI"
                VRAM_UZ=$(echo "$SMI" | awk -F', ' '{print $2}' | grep -oE '^[0-9]+')
                fakt "gpu.vram_uzyta" "${VRAM_UZ:-?}"
                if [ "${VRAM_UZ:-0}" -gt 1024 ] 2>/dev/null; then
                    chk WARN "Na karcie zajęte ${VRAM_UZ} MiB VRAM bez VM — coś trzyma GPU (przeglądarka? kontener?)" \
                        "Sprawdź: sudo fuser -v /dev/nvidia* ; podman ps"
                fi
            else
                chk FAIL "nvidia-smi nie odpowiada — sterownik nie działa poprawnie" \
                    "dmesg | grep -iE 'nvidia|Xid' — błąd Xid oznacza awarię SPRZĘTOWĄ karty/pamięci VRAM"
            fi
        else
            chk WARN "Brak nvidia-smi (pakiet akmod-nvidia / nvidia-driver)" "sudo dnf install -y akmod-nvidia xorg-x11-drv-nvidia-cuda"
        fi
        if [ -e /dev/nvidia0 ] && [ -e /dev/nvidiactl ] && [ -e /dev/nvidia-uvm ]; then
            chk OK "Urządzenia /dev/nvidia0, /dev/nvidiactl, /dev/nvidia-uvm obecne"
        else
            chk FAIL "Brakuje urządzeń /dev/nvidia* — CUDA/Podman/Qwen4 nie ruszy" "sudo modprobe nvidia nvidia_uvm nvidia_drm"
        fi
    fi
fi

sep "3a. Grupa IOMMU karty (musi być 'czysta')"
if [ -n "$GPU_VGA" ] && [ -e "/sys/bus/pci/devices/0000:${GPU_VGA#0000:}/iommu_group" ]; then
    GRP_ID=$(basename "$(readlink -f "/sys/bus/pci/devices/0000:${GPU_VGA#0000:}/iommu_group")")
    fakt "iommu.grupa_gpu" "$GRP_ID"
    URZ=($(ls "/sys/kernel/iommu_groups/${GRP_ID}/devices" 2>/dev/null))
    echo -e "${C_GREY}       Grupa IOMMU $GRP_ID zawiera: ${URZ[*]:-brak}${C_RESET}"
    OBCE=0
    for u in "${URZ[@]:-}"; do
        case "$u" in
            "$GPU_VGA"|"$GPU_AUD") ;;
            *) OBCE=$((OBCE+1)) ;;
        esac
    done
    if [ "$OBCE" -eq 0 ]; then
        chk OK "Grupa IOMMU $GRP_ID zawiera tylko RTX 4080 + jej audio (idealnie do passthrough)"
    else
        chk FAIL "W grupie IOMMU $GRP_ID są obce urządzenia ($OBCE) — VFIO może odmówić startu" \
            "Zmień slot PCIe karty lub dodaj pcie_acs_override=downstream do parametrów jądra"
    fi
else
    chk WARN "Nie mogę odczytać grupy IOMMU karty (brak IOMMU lub brak lspci/root)"
fi

sep "3b. Izolacja pulpitu KDE na Intel iGPU (0 MB VRAM na RTX)"
KWIN_ENV="${REAL_HOME}/.config/plasma-workspace/env/10-kwin-igpu-only.sh"
if [ -e "$KWIN_ENV" ]; then
    if grep -q "KWIN_DRM_DEVICES" "$KWIN_ENV" 2>/dev/null; then
        chk OK "Plik $KWIN_ENV istnieje i ustawia KWIN_DRM_DEVICES"
        fakt "kwin.env_plik" "ok"
    else
        chk FAIL "Plik $KWIN_ENV istnieje, ale nie ustawia KWIN_DRM_DEVICES — KDE może przejąć RTX 4080" \
            "05_napraw.sh odtworzy ten plik"
    fi
else
    chk WARN "Brak $KWIN_ENV — KDE Wayland może użyć RTX 4080 i zablokować odpięcie do VM (czarny ekran / błąd unbind)" \
        "05_napraw.sh odtworzy ten plik"
fi
if [ -n "$IGPU" ]; then
    if [ -e "/sys/bus/pci/devices/0000:${IGPU#0000:}/driver" ]; then
        IDRV=$(basename "$(readlink -f "/sys/bus/pci/devices/0000:${IGPU#0000:}/driver")")
        fakt "gpu.intel.driver" "$IDRV"
        chk OK "Intel iGPU ($IGPU) na sterowniku $IDRV"
    else
        chk WARN "Intel iGPU ($IGPU) bez sterownika — KDE nie ma się na czym wyrenderować" "sudo modprobe i915"
    fi
else
    chk WARN "Nie wykryto iGPU Intel — jeśli jest wyłączone w BIOS, KDE użyje RTX i VFIO będzie problematyczne"
fi

sep "3c. Konfiguracja modprobe (blacklisty, modeset, ignore_msrs)"
MODCONF="/etc/modprobe.d/vfio-nvidia-llm.conf"
if [ -e "$MODCONF" ]; then
    chk OK "Istnieje $MODCONF"
    grep -q 'nouveau' "$MODCONF" 2>/dev/null && ok "  - nouveau zablokowany" || chk WARN "  - brak blacklist nouveau (może walczyć o kartę)"
    grep -q 'modeset=0' "$MODCONF" 2>/dev/null && ok "  - nvidia-drm modeset=0 (pulpit nie zajmuje RTX)" || chk WARN "  - brak 'options nvidia-drm modeset=0'"
else
    chk FAIL "Brak $MODCONF — brak blacklisty nouveau i ustawień nvidia-drm" "05_napraw.sh odtworzy ten plik"
fi
OBCE_BL=$(grep -l -E '^\s*blacklist\s+nvidia' /etc/modprobe.d/*.conf 2>/dev/null | grep -v 'vfio-nvidia-llm' || true)
if [ -n "$OBCE_BL" ]; then
    chk FAIL "Obcy plik modprobe blokuje moduł nvidia: $OBCE_BL (skutek działań innego agenta/narzędzia!)" \
        "Usuń linię 'blacklist nvidia' z tego pliku (05_napraw.sh wskaże plik)"
else
    chk OK "Żaden inny plik /etc/modprobe.d nie blokuje modułu nvidia"
fi

# ==============================================================================
#  SEKCJA 4: DEFINICJA MASZYNY (XML) — serce problemów z zawieszaniem Windows
# ==============================================================================
sep "4. Definicja maszyny $VM_NAME (XML) — to tu najczęściej 'grzebią' agenci"

XML="${TMPD}/domain.xml"
if [ "$VIRSH_OK" -eq 1 ] && vsh dumpxml --inactive "$VM_NAME" > "$XML" 2>"${TMPD}/xmlerr"; then
    fakt "xml.sha256" "$(sha256sum "$XML" | cut -d' ' -f1)"
    info "Zapisano kopię XML do: ${REAL_HOME}/win11-vr-dumpxml-${STAMP}.xml"
    cp -f "$XML" "${REAL_HOME}/win11-vr-dumpxml-${STAMP}.xml" 2>/dev/null && \
        { [ "$IS_ROOT" -eq 1 ] && chown "$REAL_USER" "${REAL_HOME}/win11-vr-dumpxml-${STAMP}.xml" 2>/dev/null; } || true

    DF=0; [ -f "${GPT_WRAP_DIR}/enable_p5_in_vm" ] && DF=1
    while IFS='|' read -r st a b; do
        case "$st" in
            FAKT) fakt "$a" "$b" ;;
            OK|WARN|FAIL|INFO) chk "$st" "$a" ;;
        esac
    done < <(python3 - "$XML" "${GPU_VGA:-0000:01:00.0}" "${GPU_AUD:-0000:01:00.1}" \
                      "${WIN_SYS_PART:-/dev/nvme0n1p1}" "$BRIDGE_OCZEKIWANY" \
                      "$MEM_OCZEKIWANA_GIB" "$VCPU_OCZEKIWANE" "$DF" <<'PYEOF'
import sys, os, xml.etree.ElementTree as ET

(xml_path, gpu_vga, gpu_aud, exp_p1, exp_bridge,
 exp_mem, exp_vcpu, dflag) = sys.argv[1:9]
exp_mem = int(exp_mem); exp_vcpu = int(exp_vcpu); dflag = (dflag == "1")

def out(st, msg): print("%s|%s" % (st, msg))
def fakt(k, v): print("FAKT|%s|%s" % (k, v))

try:
    root = ET.parse(xml_path).getroot()
except Exception as e:
    out("FAIL", "Nie moge sparsowac XML maszyny: %s" % e)
    sys.exit(0)

devs = root.find("devices")
if devs is None:
    out("FAIL", "Brak sekcji <devices> w XML maszyny")
    sys.exit(0)

def mem_gib(el):
    if el is None or not (el.text or "").strip():
        return None
    try:
        v = float(el.text)
    except ValueError:
        return None
    u = el.get("unit", "KiB")
    return v * {"KiB": 1/1048576, "MiB": 1/1024, "GiB": 1.0, "TiB": 1024.0}.get(u, 1/1048576)

def bdf(addr):
    if addr is None:
        return None
    try:
        return "%04x:%02x:%02x.%x" % (int(addr.get("domain", "0x0000"), 16),
                                      int(addr.get("bus", "0x00"), 16),
                                      int(addr.get("slot", "0x00"), 16),
                                      int(addr.get("function", "0x0"), 16))
    except Exception:
        return None

# --- pamięć / HugePages
m = mem_gib(root.find("memory"))
fakt("xml.memory_gib", "%g" % m if m is not None else "brak")
if m is not None and abs(m - exp_mem) < 0.5:
    out("OK", "Pamiec maszyny: %g GiB (zgodnie z zalozeniem)" % m)
else:
    out("WARN", "Pamiec maszyny: %s GiB, oczekiwane %d GiB" % (("?" if m is None else "%g" % m), exp_mem))

mb = root.find("memoryBacking")
reszta = []
if mb is None:
    out("FAIL", "Brak <memoryBacking> — HugePages nie beda uzyte (Windows bedzie wolniejszy i mniej stabilny)")
else:
    for tag, opis in (("hugepages", "hugepages"), ("locked", "locked"), ("nosharepages", "nosharepages")):
        if mb.find(tag) is None:
            reszta.append(opis)
    if reszta:
        out("WARN", "memoryBacking nie zawiera: %s" % ", ".join(reszta))
    else:
        out("OK", "memoryBacking: hugepages + locked + nosharepages (poprawnie)")

# --- vCPU i przypisanie rdzeni
v = root.find("vcpu")
try:
    vc = int((v.text or "0").strip())
except Exception:
    vc = 0
fakt("xml.vcpu", str(vc))
if vc == exp_vcpu:
    out("OK", "vCPU: %d" % vc)
else:
    out("WARN", "vCPU: %d, oczekiwane %d" % (vc, exp_vcpu))
topo = root.find("cpu/topology")
if topo is not None:
    fakt("xml.topologia", "sockets=%s cores=%s threads=%s" % (topo.get("sockets"), topo.get("cores"), topo.get("threads")))
cp = root.find("cpu/maxphysaddr")
lim = cp.get("limit") if cp is not None else None
fakt("xml.maxphysaddr", str(lim))
if lim == "39":
    out("OK", "maxphysaddr limit=39 (zapobiega bledowi vfio_container_region_add przy ReBAR 16 GB)")
elif lim is None:
    out("FAIL", "Brak <maxphysaddr limit='39'> — przy ReBAR 16 GB QEMU moze odmowic startu")
else:
    out("WARN", "maxphysaddr limit=%s (referencyjnie 39) — moze powodowac bledy vfio/BAR" % lim)

tune = root.find("cputune")
if tune is None:
    out("WARN", "Brak <cputune> — brak przypiecia vCPU do rdzeni P (gorsze FPS i wiekszy jitter w VR)")
else:
    piny = tune.findall("vcpupin")
    fakt("xml.vcpupin_liczba", str(len(piny)))
    if len(piny) >= vc and vc > 0:
        out("OK", "cputune: %d przypiec vcpupin + emulatorpin/iothreadpin" % len(piny))
    else:
        out("WARN", "cputune: tylko %d przypiec vcpupin na %d vCPU" % (len(piny), vc))
    if tune.find("emulatorpin") is None:
        out("WARN", "Brak emulatorpin — watki QEMU beda skakac po rdzeniach P")

# --- funkcje (hyperv/hidden/smm)
hyp = root.find("features/hyperv")
if hyp is None:
    out("WARN", "Brak sekcji <hyperv> — Windows bedzie wolniejszy, VR moze miec stutter")
else:
    ven = hyp.find("vendor_id")
    fakt("xml.hyperv_vendor", (ven.get("value") if ven is not None else "brak"))
    if ven is not None and ven.get("state") == "on":
        out("OK", "Hyper-V enlightenment + vendor_id=%s" % ven.get("value"))
    else:
        out("WARN", "Brak <vendor_id state='on'> w hyperv (niektore sterowniki NVIDIA/anti-cheat tego wymagaja)")
if root.find("features/kvm/hidden") is None:
    out("WARN", "Brak <kvm><hidden state='on'/></kvm>")

# --- firmware
osel = root.find("os")
if osel is not None:
    sb = osel.find("firmware/feature[@name='secure-boot']")
    ek = osel.find("firmware/feature[@name='enrolled-keys']")
    fakt("xml.secure_boot", (sb.get("enabled") if sb is not None else "brak"))
    fakt("xml.enrolled_keys", (ek.get("enabled") if ek is not None else "brak"))
    typ = osel.find("type")
    if typ is not None:
        fakt("xml.machine", typ.get("machine") or "")
        if (typ.get("machine") or "") != "q35":
            out("WARN", "Maszyna QEMU: %s (oczekiwane q35)" % (typ.get("machine") or "?"))
        else:
            out("OK", "Maszyna QEMU: q35, firmware EFI")
    if sb is None:
        out("WARN", "Brak informacji o Secure Boot w <os firmware> (Win11 wymaga TPM+SB)")

# --- GPU: hostdev PCI
hd = [d for d in devs.findall("hostdev") if d.get("type") == "pci"]
fakt("xml.hostdev_pci_liczba", str(len(hd)))
if len(hd) == 2:
    out("OK", "Dwa urzadzenia <hostdev type='pci'> (obraz + audio karty)")
else:
    out("FAIL", "Oczekiwano 2 hostdev PCI (RTX obraz + audio), jest %d" % len(hd))
oczek = [gpu_vga, gpu_aud]
for i, d in enumerate(hd):
    src = d.find("source/address")
    adr = bdf(src)
    fakt("xml.hostdev%d.bdf" % i, str(adr))
    exp = oczek[i] if i < len(oczek) else None
    if exp and adr and adr.lower() == exp.lower():
        out("OK", "hostdev#%d -> %s (adres PCI zgodny z realna karta)" % (i, adr))
    else:
        out("FAIL", "hostdev#%d -> %s, ale karta jest pod %s (karta zmienila slot/adres!)" % (i, adr, exp))
    rom = d.find("rom")
    if rom is not None and rom.get("bar") == "off":
        out("OK", "hostdev#%d: <rom bar='off'/> (brak czarnego ekranu na starcie)" % i)
    else:
        out("FAIL", "hostdev#%d: brak <rom bar='off'/> — OVMF potrafi sie zawiesic przy starcie VM" % i)
    drv = d.find("driver")
    if drv is not None and drv.get("name") == "vfio":
        pass
    else:
        out("WARN", "hostdev#%d: brak <driver name='vfio'/>" % i)

# --- karta video (po finalizuj-vr powinno byc 'none')
vids = devs.findall("video")
if not vids:
    out("WARN", "Brak urzadzenia <video> w ogole")
else:
    for vid in vids:
        mod = vid.find("model")
        t = mod.get("type") if mod is not None else "?"
        fakt("xml.video", t)
        if t == "none":
            out("OK", "Emulowana karta VGA wylaczona (model='none') — pelny passthrough RTX 4080")
        else:
            out("INFO", "Emulowana karta VGA: model='%s' (jesli Windows jest juz zainstalowany, uruchom: sudo win11-vr finalizuj-vr)" % t)

# --- dyski
for d in devs.findall("disk"):
    tgt = d.find("target")
    dev = tgt.get("dev") if tgt is not None else "?"
    src = d.find("source")
    sciezka = None
    if src is not None:
        sciezka = src.get("dev") or src.get("file")
    typ = d.get("device")
    if typ == "disk" and dev in ("vda", "sda"):
        fakt("xml.dysk.%s" % dev, str(sciezka))
        if sciezka == exp_p1:
            out("OK", "Dysk %s -> %s (surowa partycja Windows C:)" % (dev, sciezka))
        else:
            out("FAIL", "Dysk %s wskazuje %s, a partycja Windows to %s" % (dev, sciezka, exp_p1))
        dr = d.find("driver")
        if dr is not None:
            fakt("xml.dysk.%s.driver" % dev, "io=%s cache=%s queues=%s" % (dr.get("io"), dr.get("cache"), dr.get("queues")))
            if dr.get("io") != "io_uring":
                out("WARN", "Dysk %s: io=%s zamiast io_uring (wolniejszy Windows, gorszy VR)" % (dev, dr.get("io")))
    if typ == "disk" and dev == "vdb":
        fakt("xml.dysk.vdb", str(sciezka))
        if dflag and sciezka != "/dev/mapper/win11_p5_disk":
            out("WARN", "Dysk D: (%s) nie wskazuje /dev/mapper/win11_p5_disk" % sciezka)
        elif dflag:
            out("OK", "Dysk D: (1.2 TB NTFS) podpiety jako vdb")
    if typ == "cdrom":
        fakt("xml.cdrom.%s" % dev, str(sciezka))
        if sciezka and not os.path.exists(sciezka):
            out("FAIL", "Napęd %s wskazuje nieistniejacy plik %s — VM NIE WYSTARTUJE (typowo po sprzataniu ISO)" % (dev, sciezka))
if dflag:
    if not any((d.find("target") is not None and d.find("target").get("dev") == "vdb") for d in devs.findall("disk")):
        out("WARN", "Flaga dysku D: jest aktywna, ale w XML nie ma vdb (partycja 1.2 TB nie bedzie widoczna)")

# --- sieć (Quest 3 potrzebuje mostka)
ifs = devs.findall("interface")
fakt("xml.interfejsow", str(len(ifs)))
if not ifs:
    out("FAIL", "Brak interfejsu sieciowego w XML — Quest 3 / Virtual Desktop nie polaczy sie")
for i in ifs:
    src = i.find("source")
    br = src.get("bridge") if src is not None else None
    fakt("xml.siec%d" % ifs.index(i), "%s %s" % (i.get("type"), br))
    if i.get("type") == "bridge" and br == exp_bridge:
        out("OK", "Sieć: mostek %s (Windows w Twojej podsieci LAN — idealne dla Virtual Desktop)" % br)
    elif i.get("type") == "bridge":
        out("WARN", "Sieć: mostek '%s' zamiast '%s' (sprawdz czy istnieje w systemie)" % (br, exp_bridge))
    else:
        out("WARN", "Sieć typu '%s' (NAT) — Quest 3 bedzie mial problemy z Virtual Desktop" % i.get("type"))
    dr = i.find("driver")
    if dr is not None and dr.get("name") == "vhost":
        fakt("xml.siec_queues", str(dr.get("queues")))

# --- evdev (klawiatura/mysz na L_Ctrl+R_Ctrl)
evs = [x for x in devs.findall("input") if x.get("type") == "evdev"]
fakt("xml.evdev_liczba", str(len(evs)))
if not evs:
    out("WARN", "Brak urzadzen <input type='evdev'> — nie bedzie przelaczania klawiatury L_Ctrl+R_Ctrl")
brak_ev = 0
for x in evs:
    s = x.find("source")
    p = s.get("dev") if s is not None else None
    if p and os.path.exists(p):
        out("OK", "evdev: %s" % p)
    else:
        brak_ev += 1
        out("FAIL", "evdev wskazuje nieistniejace urzadzenie: %s (VM NIE WYSTARTUJE!)" % p)
    g = s.get("grab") if s is not None else None
    gt = s.get("grabToggle") if s is not None else None
    if g == "all" and not gt:
        out("FAIL", "evdev %s: grab='all' BEZ grabToggle — urzadzenie zostanie przechwycone na stale (brak myszy/klawiatury w Fedorze)" % p)
fakt("xml.evdev_brakujacych", str(brak_ev))

if devs.find("controller[@type='usb']") is None:
    out("WARN", "Brak kontrolera USB w XML — nie podepniesz pada/urzadzen USB do Windows")
if devs.find("tpm") is None:
    out("FAIL", "Brak TPM 2.0 w XML — Windows 11 (i niektore gry) nie bedzie dzialac")
else:
    out("OK", "TPM 2.0 obecny")

shm = devs.find("shmem")
if shm is None:
    out("FAIL", "Brak <shmem name='looking-glass'> — okno Looking Glass nie zadziala")
else:
    size = shm.find("size")
    fakt("xml.shmem", "%s%s" % (size.text if size is not None else "?", size.get("unit") if size is not None else ""))
    out("OK", "Pamiec wspoldzielona Looking Glass: %s%s" % (size.text if size is not None else "?", size.get("unit") if size is not None else ""))

gra = devs.find("graphics")
if gra is not None:
    fakt("xml.graphics", "%s listen=%s" % (gra.get("type"), gra.get("listen")))

mb_el = devs.find("memballoon")
fakt("xml.memballoon", (mb_el.get("model") if mb_el is not None else "brak"))
if mb_el is not None and mb_el.get("model") != "none":
    out("WARN", "memballoon != none — balon pamieci psuje HugePages i powoduje zwiechy w VR")

# --- 64 GB okno MMIO dla ReBAR
fw = False
for cl in root.findall("{http://libvirt.org/schemas/domain/qemu/1.0}commandline"):
    args = [a.get("value") for a in cl.findall("{http://libvirt.org/schemas/domain/qemu/1.0}arg")]
    if any("X-PciMmio64Mb" in (a or "") for a in args):
        fw = True
        wartosc = [a for a in args if "X-PciMmio64Mb" in (a or "")][0]
        fakt("xml.mmio64", wartosc.split("=")[-1])
        out("OK", "Okno MMIO 64 GB dla ReBAR: %s" % wartosc.split("=")[-1])
if not fw:
    out("FAIL", "Brak -fw_cfg name=opt/ovmf/X-PciMmio64Mb,string=65536 — ReBAR 16 GB moze sie nie zmiescic (zwiechy Windows)")

if root.find("on_crash") is not None and (root.findtext("on_crash") or "").strip() != "destroy":
    out("WARN", "on_crash=%s (referencyjnie destroy — po crashu karta zostaje uwieziona w VM)" % root.findtext("on_crash"))
PYEOF
    )
else
    chk FAIL "Nie mogę odczytać XML maszyny $VM_NAME (virsh dumpxml)" \
        "sudo ./scripts/04_diagnostyka.sh ; jeśli VM nie istnieje: sudo ./scripts/02_instaluj_win11_vr.sh"
    sed 's/^/       /' "${TMPD}/xmlerr" 2>/dev/null | head -5
fi

sep "4a. Log QEMU maszyny (ostatnie błędy)"
QLOG="/var/log/libvirt/qemu/${VM_NAME}.log"
if [ -r "$QLOG" ]; then
    ROZM=$(du -h "$QLOG" | cut -f1); MUT=$(stat -c '%y' "$QLOG" | cut -d. -f1)
    fakt "qemu.log_rozmiar" "$ROZM"
    chk OK "Log QEMU: $QLOG ($ROZM, modyfikowany $MUT)"
    if [ "$IS_ROOT" -eq 1 ]; then
        BLOODY=$(grep -inE 'error|failed|cannot|denied|refused|unable' "$QLOG" 2>/dev/null | tail -n 8)
        if [ -n "$BLOODY" ]; then
            warn "Ostatnie niepokojące wpisy w logu QEMU:"
            echo "$BLOODY" | sed 's/^/       /'
        else
            ok "Brak wpisów błędu w logu QEMU"
        fi
    fi
else
    chk WARN "Brak logu QEMU $QLOG (VM nigdy nie startowała jako root?)"
fi

# ==============================================================================
#  SEKCJA 5: HOOK LIBVIRT + NARZĘDZIE win11-vr (diff ze wzorcem z repozytorium)
# ==============================================================================
sep "5. Hook /etc/libvirt/hooks/qemu i /usr/local/bin/win11-vr"

# Funkcja: wyciągnij blok 'cat > ŚCIEŻKA <<EOF ... EOF' z instalatora 02 i wygeneruj plik.
generuj_z_repo() {   # $1=plik źródłowy 02, $2=marker, $3=plik docelowy
    local src="$1" marker="$2" dst="$3" blok
    [ -f "$src" ] || return 1
    blok=$(awk -v m="$marker" 'index($0,m)>0 {f=1} f {print} f && $0=="EOF" {exit}' "$src")
    [ -n "$blok" ] || return 1
    ( eval "${blok/$marker/cat > $dst <<EOF}" ) >"${dst}.err" 2>&1 || { return 1; }
    [ -s "$dst" ]
}

if [ -e "$HOOK" ]; then
    if [ -x "$HOOK" ]; then
        chk OK "Hook $HOOK istnieje i jest wykonywalny"
    else
        chk FAIL "Hook $HOOK istnieje, ale NIE jest wykonywalny — libvirt go zignoruje" "sudo chmod 0755 $HOOK"
    fi
    if bash -n "$HOOK" 2>"${TMPD}/hook.syntax"; then
        chk OK "Hook przechodzi kontrolę składni (bash -n)"
    else
        chk FAIL "Hook ma BŁĄD SKŁADNI — VM nie wystartuje (libvirt przerwie start)" \
            "05_napraw.sh odtworzy hook z repozytorium"
        sed 's/^/       /' "${TMPD}/hook.syntax" | head -5
    fi
    BRAK=""
    for m in vfio-pci nr_hugepages restore_host_resources win11_p5_disk GPU_VGA; do
        grep -q "$m" "$HOOK" || BRAK="$BRAK $m"
    done
    if [ -z "$BRAK" ]; then
        chk OK "Hook zawiera wszystkie kluczowe mechanizmy (vfio-pci, HugePages, dysk D:, przywracanie)"
    else
        chk FAIL "W hooku BRAKUJE mechanizmów:$BRAK — to typowy skutek nadpisania pliku przez innego agenta" \
            "05_napraw.sh odtworzy hook z repozytorium"
    fi
    if grep -q '\${VM_NAME}' "$HOOK" 2>/dev/null; then
        chk FAIL "Hook zawiera niepodmienione zmienne szablonu (\${VM_NAME}) — został skopiowany zamiast wygenerowany" \
            "05_napraw.sh wygeneruje hook poprawnie"
    fi
    if [ -n "$S02" ] && [ -n "$GPU_VGA" ]; then
        if generuj_z_repo "$S02" "cat > /etc/libvirt/hooks/qemu <<EOF" "${TMPD}/hook.wzorzec"; then
            if diff -q "$HOOK" "${TMPD}/hook.wzorzec" >/dev/null 2>&1; then
                chk OK "Hook jest IDENTYCZNY ze wzorcem z repozytorium (scripts/02_instaluj_win11_vr.sh)"
                fakt "hook.zgodny_z_repo" "tak"
            else
                ILE_ROZNIC=$(diff -u "$HOOK" "${TMPD}/hook.wzorzec" | grep -cE '^[+-][^+-]' || true)
                chk WARN "Hook RÓŻNI SIĘ od wzorca z repozytorium ($ILE_ROZNIC linii) — ktoś go zmodyfikował. Podgląd różnic:" \
                    "05_napraw.sh przywróci wersję z repozytorium"
                diff -u "$HOOK" "${TMPD}/hook.wzorzec" | sed -n '3,40p' | sed 's/^/       /'
                fakt "hook.zgodny_z_repo" "nie"
            fi
        else
            chk WARN "Nie udało się wygenerować wzorca hooka z repozytorium (zmieniony plik 02?)"
            sed 's/^/       /' "${TMPD}/hook.wzorzec.err" 2>/dev/null | head -3
        fi
    fi
    fakt "hook.sha256" "$(sha256sum "$HOOK" 2>/dev/null | cut -d' ' -f1)"
    fakt "hook.mtime" "$(stat -c '%y' "$HOOK" 2>/dev/null | cut -d. -f1)"
else
    chk FAIL "BRAK pliku $HOOK — dynamiczne przełączanie RTX/HugePages/dysku D: nie działa" \
        "05_napraw.sh odtworzy hook z repozytorium"
fi

if [ -e "$HOOK" ] && [ -x "$HOOK" ]; then
    # Bezpieczny test: hook wywołany z INNĄ nazwą maszyny musi natychmiast wyjść (exit 0).
    if "$HOOK" "__test_nie_ta_maszyna__" prepare begin >/dev/null 2>&1; then
        chk OK "Test hooka: obca maszyna -> natychmiastowe wyjście (nic nie psuje)"
    else
        chk FAIL "Hook zwraca błąd nawet dla obcej maszyny — jest uszkodzony" "05_napraw.sh odtworzy hook"
    fi
fi

if [ -e "$CLI" ]; then
    chk OK "Narzędzie $CLI istnieje"
    if grep -q 'finalizuj-vr' "$CLI" 2>/dev/null && grep -q 'napraw-gpu' "$CLI" 2>/dev/null; then
        chk OK "win11-vr ma komendy finalizuj-vr i napraw-gpu"
    else
        chk WARN "win11-vr nie zawiera wszystkich komend (finalizuj-vr / napraw-gpu) — stara lub obca wersja" \
            "05_napraw.sh odtworzy narzędzie z repozytorium"
    fi
    if [ -n "$S02" ] && generuj_z_repo "$S02" "cat > /usr/local/bin/win11-vr <<EOF" "${TMPD}/cli.wzorzec"; then
        if diff -q "$CLI" "${TMPD}/cli.wzorzec" >/dev/null 2>&1; then
            chk OK "win11-vr identyczny ze wzorcem z repozytorium"
            fakt "cli.zgodny_z_repo" "tak"
        else
            chk WARN "win11-vr RÓŻNI SIĘ od wzorca z repozytorium — podgląd zmian:" "05_napraw.sh przywróci wersję z repo"
            diff -u "$CLI" "${TMPD}/cli.wzorzec" | sed -n '3,30p' | sed 's/^/       /'
            fakt "cli.zgodny_z_repo" "nie"
        fi
    fi
    fakt "cli.sha256" "$(sha256sum "$CLI" 2>/dev/null | cut -d' ' -f1)"
else
    chk FAIL "BRAK narzędzia $CLI (win11-vr start/stop/lg/pad)" "05_napraw.sh odtworzy je z repozytorium"
fi

sep "5a. Log hooka (błędy z ostatnich startów/zamknięć VM)"
HLOG="/var/log/libvirt/win11-vr-hook.log"
if [ -r "$HLOG" ]; then
    ROZM=$(du -h "$HLOG" | cut -f1)
    chk OK "Log hooka: $HLOG ($ROZM)"
    BLEDY=$(grep -c 'BŁĄD\|ERROR' "$HLOG" 2>/dev/null || true)
    BLEDY=${BLEDY:-0}
    fakt "hook.log_bledy" "$BLEDY"
    if [ "${BLEDY:-0}" -gt 0 ]; then
        warn "W logu hooka są wpisy błędów ($BLEDY). Ostatnie 6:"
        grep 'BŁĄD\|ERROR' "$HLOG" 2>/dev/null | tail -n 6 | sed 's/^/       /'
    fi
    info "Ostatnie zdarzenia hooka:"
    tail -n 8 "$HLOG" 2>/dev/null | sed 's/^/       /'
else
    chk WARN "Brak logu hooka $HLOG — hook prawdopodobnie nigdy nie zadziałał"
fi

# ==============================================================================
#  SEKCJA 6: DYSKI (C:, D:, wrapper GPT, pozostałości)
# ==============================================================================
sep "6. Dyski: partycja Windows C:, dane D:, wrapper GPT, pozostałości urządzeń"

if [ -b "${WIN_SYS_PART:-/dev/null}" ]; then
    ROZM=$(lsblk -no SIZE "$WIN_SYS_PART" 2>/dev/null | tr -d ' ')
    FST=$(lsblk -no FSTYPE "$WIN_SYS_PART" 2>/dev/null | tr -d ' ')
    fakt "dysk.p1_rozmiar" "$ROZM"
    chk OK "Partycja Windows C: ${WIN_SYS_PART} istnieje ($ROZM, typ: ${FST:-surowa})"
    if [ -n "$FST" ]; then
        chk WARN "Partycja ${WIN_SYS_PART} ma system plików '$FST' — powinna być SUROWA (Windows zapisze własny NTFS)" \
            "To normalne tylko przed instalacją Windows. Jeśli Windows juz jest, ktos sformatowal dysk."
    fi
    if findmnt -rn -S "$WIN_SYS_PART" >/dev/null 2>&1; then
        chk FAIL "Partycja Windows jest ZAMONTOWANA w Fedorze — VM nie wystartuje (albo uszkodzi system plików!)" \
            "sudo umount $WIN_SYS_PART"
    else
        chk OK "Partycja Windows nie jest zamontowana (poprawnie)"
    fi
    if grep -qs "$(basename "$WIN_SYS_PART")" /etc/fstab; then
        chk FAIL "Partycja Windows jest w /etc/fstab — zostanie zamontowana przy starcie Fedory" \
            "Usuń/wpisz 'noauto' dla wpisu $(basename "$WIN_SYS_PART") w /etc/fstab"
    fi
else
    chk FAIL "BRAK partycji ${WIN_SYS_PART:-nvme0n1p1} — dysk Windows nie istnieje!" \
        "Sprawdź lsblk; partycje mogły zmienić numer (efekt działań innych narzędzi)"
fi

if [ -b "${WIN_DATA_PART:-/dev/null}" ]; then
    fakt "dysk.p5_rozmiar" "$(lsblk -no SIZE "$WIN_DATA_PART" 2>/dev/null | tr -d ' ')"
    chk OK "Partycja danych D: ${WIN_DATA_PART} istnieje ($(lsblk -no SIZE "$WIN_DATA_PART" 2>/dev/null | tr -d ' '))"
else
    chk WARN "Brak partycji danych ${WIN_DATA_PART:-nvme0n1p5} — dysk D: nie będzie dostępny w Windows"
fi

UD=""
grep -q nvme0n1p1 /etc/udev/rules.d/99-win11-vr-disks.rules 2>/dev/null || UD="brak reguły udev dla dysków VM"
if [ -z "$UD" ]; then
    chk OK "Reguła udev chroni przed automontowaniem dysku Windows"
    fakt "dysk.udev" "ok"
else
    chk WARN "$UD — KDE może zamontować dysk Windows i zablokować start VM" "05_napraw.sh odtworzy regułę udev"
    fakt "dysk.udev" "brak"
fi

if [ -f "${GPT_WRAP_DIR}/enable_p5_in_vm" ]; then
    chk OK "Dysk D: (p5) aktywny — wrapper GPT będzie podpinany przy starcie VM"
    fakt "dysk.flag_p5" "wlaczona"
    if [ ! -f "${GPT_WRAP_DIR}/p5_head.img" ] || [ ! -f "${GPT_WRAP_DIR}/p5_tail.img" ]; then
        chk FAIL "Brak plików wrappera GPT (p5_head.img / p5_tail.img) w $GPT_WRAP_DIR — hook nie zbuduje dysku D:" \
            "05_napraw.sh odtworzy wrapper (0 bajtów zapisu na partycji!)"
    fi
else
    chk INFO "Dysk D: (p5) wyłączony (flaga enable_p5_in_vm nie istnieje) — jeśli Windows już działa: sudo win11-vr finalizuj-vr"
    fakt "dysk.flag_p5" "wylaczona"
fi

MAPPER=$( [ -e /dev/mapper/win11_p5_disk ] && echo tak || echo nie )
LOOPY=$(losetup -j "${GPT_WRAP_DIR}/p5_head.img" 2>/dev/null | wc -l)
fakt "dysk.mapper" "$MAPPER"
fakt "dysk.loop" "$LOOPY"
if [ "$MAPPER" = "tak" ] && ! vm_dziala; then
    chk FAIL "Pozostał /dev/mapper/win11_p5_disk przy WYŁĄCZONEJ VM — śmieć po crashu (blokuje kolejny start)" \
        "sudo win11-vr napraw-gpu   lub   sudo ./scripts/05_napraw.sh"
elif [ "$MAPPER" = "tak" ]; then
    chk OK "Dysk D: zmapowany na czas działania VM"
fi
if [ "$LOOPY" -gt 0 ] && ! vm_dziala; then
    chk WARN "Pozostały urządzenia loop dla wrappera GPT ($LOOPY) — wyciek po crashu" "05_napraw.sh je zwolni"
fi

if [ -r /dev/nvme0 ] || [ -r "$NVME_DEV" ]; then
    if ISTNIEJE nvme && [ "$IS_ROOT" -eq 1 ]; then
        SMART=$(nvme smart-log "$NVME_DEV" 2>/dev/null || true)
        if [ -n "$SMART" ]; then
            USED=$(echo "$SMART" | awk -F: '/percentage_used/ {gsub(/[ %]/,"",$2); print $2}' | head -1)
            MEDIA=$(echo "$SMART" | awk -F: '/media_errors/ {gsub(/[ ,]/,"",$2); print $2}' | head -1)
            CRIT=$(echo "$SMART" | awk -F: '/critical_warning/ {gsub(/[ ]/,"",$2); print $2}' | head -1)
            fakt "dysk.smart_zuzycie" "${USED:-?}"
            fakt "dysk.smart_bledy_media" "${MEDIA:-?}"
            if [ "${CRIT:-0}" != "0" ]; then
                chk FAIL "NVMe zgłasza critical_warning=$CRIT — DYSK MOŻE BYĆ USZKODZONY (to tłumaczy zwiechy Windows!)" \
                    "Natychmiastowa kopia zapasowa! Potem wymiana dysku."
            elif [ "${MEDIA:-0}" != "0" ]; then
                chk FAIL "NVMe: media_errors=$MEDIA — błędy nośnika, typowy początek awarii dysku" "Zrób kopię zapasową i sprawdź smartctl -a $NVME_DEV"
            else
                chk OK "NVMe SMART: zużycie ${USED:-?}%, 0 błędów nośnika"
            fi
        fi
    else
        info "Odczyt SMART NVMe wymaga roota i pakietu nvme-cli (sudo dnf install -y nvme-cli)"
    fi
fi

# ==============================================================================
#  SEKCJA 7: SIEĆ (br0 / Quest 3 / Virtual Desktop)
# ==============================================================================
sep "7. Sieć: mostek br0 pod Quest 3 i Virtual Desktop"

if [ -d "/sys/class/net/${BRIDGE_OCZEKIWANY}" ]; then
    chk OK "Mostek ${BRIDGE_OCZEKIWANY} istnieje"
    OPER=$(cat "/sys/class/net/${BRIDGE_OCZEKIWANY}/operstate" 2>/dev/null)
    IP4=$(ip -4 -o addr show dev "$BRIDGE_OCZEKIWANY" 2>/dev/null | awk '{print $4}' | head -1)
    fakt "siec.br0_stan" "$OPER"
    fakt "siec.br0_ip" "${IP4:-brak}"
    SLAVE=$(ls "/sys/class/net/${BRIDGE_OCZEKIWANY}/brif" 2>/dev/null | tr '\n' ' ')
    fakt "siec.br0_slave" "${SLAVE:-brak-dzieci}"
    echo -e "${C_GREY}       stan=$OPER  ip=${IP4:-brak}  porty=${SLAVE:-brak}${C_RESET}"
    if [ -n "${SLAVE// /}" ]; then
        chk OK "Mostek ma przypisany interfejs fizyczny: $SLAVE"
    else
        chk FAIL "Mostek $BRIDGE_OCZEKIWANY nie ma interfejsu fizycznego — brak internetu w Fedorze i w Windows" \
            "05_napraw.sh podepnie kartę Ethernet do mostka"
    fi
    if [ -n "${IP4:-}" ]; then
        chk OK "Mostek ma adres IPv4: $IP4"
        GW=$(ip route show default dev "$BRIDGE_OCZEKIWANY" 2>/dev/null | awk '{print $3; exit}')
        fakt "siec.brama" "${GW:-brak}"
        if [ -n "${GW:-}" ] && ping -c1 -W2 "$GW" >/dev/null 2>&1; then
            chk OK "Ping do bramy $GW działa"
        else
            chk WARN "Brak odpowiedzi ping od bramy ${GW:-?} — sprawdź kabel / port Ethernet"
        fi
    else
        chk FAIL "Mostek nie ma adresu IPv4" "sudo nmcli connection up br0"
    fi
    STP=$(cat "/sys/class/net/${BRIDGE_OCZEKIWANY}/bridge/stp_state" 2>/dev/null || echo "?")
    fakt "siec.br0_stp" "$STP"
    if [ "$STP" = "0" ]; then
        chk OK "STP wyłączone (natychmiastowy link — mniejsza latencja VR)"
    else
        chk WARN "STP włączone (stp_state=$STP) — po restarcie mostek może 'myśleć' 30 s, VR będzie miał lagi" \
            "nmcli connection modify br0 bridge.stp no && nmcli connection up br0"
    fi
else
    chk FAIL "BRAK mostka $BRIDGE_OCZEKIWANY — Quest 3/Virtual Desktop nie dostanie adresu w Twojej podsieci, a VM może nie wystartować" \
        "05_napraw.sh odtworzy mostek (z automatycznym rollbackiem)"
    fakt "siec.br0_stan" "brak"
fi

if ISTNIEJE nmcli; then
    if nmcli -t -f NAME,TYPE connection show 2>/dev/null | grep -q "^${BRIDGE_OCZEKIWANY}:bridge$"; then
        AUTOC=$(nmcli -g connection.autoconnect connection show "$BRIDGE_OCZEKIWANY" 2>/dev/null || echo "?")
        fakt "siec.br0_autoconnect" "$AUTOC"
        if [ "$AUTOC" = "yes" ]; then
            chk OK "Profil NetworkManager '$BRIDGE_OCZEKIWANY' istnieje i włącza się automatycznie"
        else
            chk WARN "Profil '$BRIDGE_OCZEKIWANY' nie włącza się automatycznie po restarcie" \
                "sudo nmcli connection modify $BRIDGE_OCZEKIWANY connection.autoconnect yes"
        fi
    else
        chk FAIL "Brak profilu NetworkManager '$BRIDGE_OCZEKIWANY'" "05_napraw.sh odtworzy mostek"
    fi
fi

BNF=$(sysctl -n net.bridge.bridge-nf-call-iptables 2>/dev/null || echo "?")
fakt "siec.bridge_nf" "$BNF"
if [ "$BNF" = "0" ]; then
    chk OK "Filtrowanie pakietów mostka wyłączone (czysty switch L2 dla Quest 3)"
else
    chk WARN "net.bridge.bridge-nf-call-iptables=$BNF — firewalld może blokować ruch VM/Quest 3" \
        "Plik /etc/sysctl.d/99-vfio-bridge.conf + sudo sysctl --system"
fi

if [ "$VIRSH_OK" -eq 1 ]; then
    if vsh net-info br0-lan >/dev/null 2>&1; then
        AKT=$(vsh net-info br0-lan 2>/dev/null | awk -F: '/Active/ {gsub(/ /,"",$2); print $2}')
        AUT=$(vsh net-info br0-lan 2>/dev/null | awk -F: '/Autostart/ {gsub(/ /,"",$2); print $2}')
        fakt "siec.net_br0lan" "active=$AKT autostart=$AUT"
        if [ "$AKT" = "yes" ]; then
            chk OK "Sieć libvirt 'br0-lan' aktywna"
        else
            chk WARN "Sieć libvirt 'br0-lan' nieaktywna" "sudo virsh net-start br0-lan && sudo virsh net-autostart br0-lan"
        fi
    else
        chk WARN "Brak sieci libvirt 'br0-lan' (nie jest wymagana przy bezpośrednim mostku, ale ułatwia zarządzanie)"
    fi
fi

if ISTNIEJE firewall-cmd; then
    if firewall-cmd --list-services 2>/dev/null | grep -qw kdeconnect; then
        chk OK "firewalld przepuszcza usługę kdeconnect (schowek i pliki Fedora <-> Windows)"
    else
        chk WARN "firewalld nie ma otwartej usługi kdeconnect — schowek/pliki między Fedorą a Windows nie zadziałają" \
            "sudo firewall-cmd --add-service=kdeconnect --permanent && sudo firewall-cmd --reload"
    fi
fi

# ==============================================================================
#  SEKCJA 8: USB — TU NAJCZĘŚCIEJ SIEDZI "ZMIENIONY PORT / USZKODZONY HUB"
# ==============================================================================
sep "8. USB: kontrolery, HUB-y, porty klawiatury/myszy/pada, błędy jądra"

if ! ISTNIEJE lsusb; then
    chk WARN "Brak lsusb (pakiety usbutils) — analiza USB będzie ograniczona" "sudo dnf install -y usbutils"
fi

sep "8.1 Drzewo magistral USB (kontroler -> urządzenie -> prędkość)"
TAB_USB="${TMPD}/usb.txt"
{
    for d in /sys/bus/usb/devices/*; do
        [ -f "$d/idVendor" ] || continue
        BUS=$(cat "$d/busnum" 2>/dev/null)
        DEV=$(cat "$d/devnum" 2>/dev/null)
        DP=$(cat "$d/devpath" 2>/dev/null)
        SPD=$(cat "$d/speed" 2>/dev/null)
        VID=$(cat "$d/idVendor" 2>/dev/null)
        PID=$(cat "$d/idProduct" 2>/dev/null)
        PROD=$(cat "$d/product" 2>/dev/null || true)
        MAN=$(cat "$d/manufacturer" 2>/dev/null || true)
        KT=$(cat "$d/bDeviceClass" 2>/dev/null)
        DRV=""
        for intf in "$d"/*:*/driver; do
            [ -L "$intf" ] && DRV="$DRV $(basename "$(readlink -f "$intf")")"
        done
        RODZAJ="urządzenie"
        [ "$KT" = "09" ] && RODZAJ="HUB"
        [ "$VID" = "1d6b" ] && RODZAJ="root-hub"
        printf '%s:%s\tport=%-8s\t%5s Mb/s\t%s:%s\t%s\t%s\t%s%s\n' \
            "$BUS" "$DEV" "${DP:-?}" "${SPD:-?}" "$VID" "$PID" "$RODZAJ" "${MAN:-?}" "${PROD:-?}" "$DRV"
        printf '%s = %s %s:%s %s %s\n' "usb.urzadzenie.$BUS-$DP" "${PROD:-?}" "$VID" "$PID" "$RODZAJ" "port=$DP" >> "$FACTS"
    done
} | sort -V > "$TAB_USB"
sed 's/^/       /' "$TAB_USB"

if [ -s "$TAB_USB" ]; then
    HUBY=$(grep -cP '\tHUB\t' "$TAB_USB" 2>/dev/null || grep -c 'HUB' "$TAB_USB" 2>/dev/null || echo 0)
    HUBY=$(echo "$HUBY" | head -1)
    fakt "usb.huby" "${HUBY:-0}"
    if [ "${HUBY:-0}" -gt 0 ]; then
        warn "Wykryto ${HUBY} zewnętrznych HUB-ów USB — VR (Quest 3) i pad na hubie to typowa przyczyna zrywania połączenia,"
        warn "a tani/niesprawny hub potrafi 'gubić' urządzenia i zawieszać Windows. Podłącz gogle i pada do portów bezpośrednio na płycie."
    else
        chk OK "Brak zewnętrznych HUB-ów USB (wszystko wpięte bezpośrednio do płyty)"
    fi
fi

sep "8.2 Klawiatura i mysz (przełącznik L_Ctrl + R_Ctrl) — port fizyczny"
HAS_KBD=0; HAS_MSE=0
for kbd in /dev/input/by-id/*-event-kbd; do
    [ -e "$kbd" ] || continue
    HAS_KBD=1
    NODE=$(readlink -f "$kbd")
    SYSD=$(readlink -f "/sys/class/input/$(basename "$NODE")/device" 2>/dev/null || echo "")
    PORT=$(echo "$SYSD" | grep -oE 'usb[0-9]+/[0-9]+(\.[0-9]+)*(-[0-9.]+)?' | head -1)
    VID=$(cat "/sys/class/input/$(basename "$NODE")/device/id/vendor" 2>/dev/null || echo "?")
    PID=$(cat "/sys/class/input/$(basename "$NODE")/device/id/product" 2>/dev/null || echo "?")
    NAZWA=$(basename "$kbd")
    fakt "usb.klawiatura.${NAZWA}" "port=${PORT:-?} id=$VID:$PID"
    if echo "${PORT:-}" | grep -q '\.'; then
        chk WARN "Klawiatura ($VID:$PID) wisi na HUB-ie: port $PORT — po zmianie portu/awarii huba zniknie z VM" \
            "Podłącz klawiaturę bezpośrednio do portu na płycie głównej"
    else
        chk OK "Klawiatura $VID:$PID na porcie ${PORT:-?} (bezpośrednio)"
    fi
done
[ "$HAS_KBD" -eq 0 ] && chk WARN "Nie znaleziono klawiatury w /dev/input/by-id/*-event-kbd — przełącznik evdev nie zadziała"

for mse in /dev/input/by-id/*-event-mouse; do
    [ -e "$mse" ] || continue
    HAS_MSE=1
    NODE=$(readlink -f "$mse")
    SYSD=$(readlink -f "/sys/class/input/$(basename "$NODE")/device" 2>/dev/null || echo "")
    PORT=$(echo "$SYSD" | grep -oE 'usb[0-9]+/[0-9]+(\.[0-9]+)*(-[0-9.]+)?' | head -1)
    VID=$(cat "/sys/class/input/$(basename "$NODE")/device/id/vendor" 2>/dev/null || echo "?")
    PID=$(cat "/sys/class/input/$(basename "$NODE")/device/id/product" 2>/dev/null || echo "?")
    NAZWA=$(basename "$mse")
    fakt "usb.mysz.${NAZWA}" "port=${PORT:-?} id=$VID:$PID"
    if echo "${PORT:-}" | grep -q '\.'; then
        chk WARN "Mysz ($VID:$PID) wisi na HUB-ie: port $PORT" "Podłącz mysz bezpośrednio do portu na płycie"
    else
        chk OK "Mysz $VID:$PID na porcie ${PORT:-?} (bezpośrednio)"
    fi
done
[ "$HAS_MSE" -eq 0 ] && chk WARN "Nie znaleziono myszy w /dev/input/by-id/*-event-mouse"

sep "8.3 Pad Xbox (045e:028e) i urządzenia VR"
PAD=$(grep -i '045e:028e' "$TAB_USB" 2>/dev/null || true)
if [ -n "$PAD" ]; then
    chk OK "Pad Xbox 360 wykryty: $(echo "$PAD" | head -1 | cut -f2-)"
    fakt "usb.pad" "$(echo "$PAD" | head -1 | cut -f2-)"
else
    chk INFO "Pad Xbox (045e:028e) nie jest teraz podłączony (podpinaj: win11-vr pad — dopiero po starcie Windows)"
    fakt "usb.pad" "brak"
fi
if grep -qiE 'meta|oculus|quest|virtual desktop' "$TAB_USB" 2>/dev/null; then
    chk OK "Wykryto urządzenie Meta/Quest na USB (kabel Link działa)"
    fakt "usb.quest" "wykryty"
else
    chk INFO "Gogle Quest nie są teraz podłączone kablem (Virtual Desktop działa po Wi-Fi — to OK)"
    fakt "usb.quest" "brak"
fi

sep "8.4 Błędy USB w logu jądra (uszkodzony hub / kabel / port)"
if [ "$LOG_JADRA" = "brak" ]; then
    chk WARN "Brak dostępu do logów jądra (dmesg zablokowane)" "sudo ./scripts/04_diagnostyka.sh"
else
    LOGUSB="${TMPD}/usb.log"
    log_jadra | grep -iE 'usb|hub|xhci|hid' > "$LOGUSB" 2>/dev/null || true
    WZORCE='over-current|device descriptor read|error -71|error -110|not accepting address|cannot enable|unable to enumerate|reset SuperSpeed.*fail|hub.*fail|Cannot enable port|hub_port_init|device not accepting|usb .* reset'
    ILE=$(grep -icE "$WZORCE" "$LOGUSB" 2>/dev/null || true)
    ILE=${ILE:-0}
    fakt "usb.bledy_w_logu" "$ILE"
    OVERC=$(grep -ic 'over-current' "$LOGUSB" 2>/dev/null || true); OVERC=${OVERC:-0}
    RESET=$(grep -ic 'reset SuperSpeed\|reset SuperSpeed device' "$LOGUSB" 2>/dev/null || true); RESET=${RESET:-0}
    fakt "usb.over_current" "$OVERC"
    fakt "usb.resety" "$RESET"
    if [ "${OVERC:-0}" -gt 0 ]; then
        chk FAIL "USB: wykryto zjawisko OVER-CURRENT ($OVERC razy) — to FIZYCZNE uszkodzenie: hub, kabel albo port!" \
            "Odłącz wszystkie urządzenia USB poza klawiaturą/myszą, sprawdź każdy hub/kabel osobno"
        grep -i 'over-current' "$LOGUSB" | tail -n 5 | sed 's/^/       /'
    elif [ "${ILE:-0}" -gt 3 ]; then
        chk FAIL "USB: $ILE błędów w logu jądra (błędy -71/-110, restarty portów) — objaw uszkodzonego huba/kabla/portu" \
            "Zobacz listę poniżej; przetestuj bez huba, w innym porcie (najlepiej z tyłu płyty)"
        grep -iE "$WZORCE" "$LOGUSB" | tail -n 10 | sed 's/^/       /'
    elif [ "${ILE:-0}" -gt 0 ]; then
        chk WARN "USB: $ILE pojedynczych zdarzeń w logu jądra (mogą być nieszkodliwe, np. przy podłączaniu)" \
            "Jeśli Windows się wiesza, obserwuj: watch -n2 'dmesg | tail -5'"
        grep -iE "$WZORCE" "$LOGUSB" | tail -n 5 | sed 's/^/       /'
    else
        chk OK "Brak błędów USB w logu jądra (kontrolery i porty zachowują się poprawnie)"
    fi
    if grep -qiE 'hub_port_init.*failed|unable to enumerate USB device' "$LOGUSB" 2>/dev/null; then
        chk FAIL "W logu jest 'unable to enumerate USB device' — urządzenie/hub nie potrafi się zameldować. Sprawdź fizycznie." ""
    fi
fi

sep "8.5 Oszczędzanie energii USB (autosuspend) — powoduje zrywanie VR"
AUTO_ILE=0
for d in /sys/bus/usb/devices/*/power/control; do
    [ -r "$d" ] || continue
    if [ "$(cat "$d" 2>/dev/null)" = "auto" ]; then AUTO_ILE=$((AUTO_ILE+1)); fi
done
fakt "usb.autosuspend" "$AUTO_ILE"
if [ "$AUTO_ILE" -gt 0 ]; then
    chk WARN "$AUTO_ILE urządzeń USB z włączonym autosuspend (uspianie) — typowa przyczyna 'gubienia' pada i gogli" \
        "sudo ./scripts/05_napraw.sh --usb   (reguła udev: power/control=on)"
else
    chk OK "Autosuspend USB wyłączony (urządzenia nie będą 'zasypiać' w VR)"
fi

sep "8.6 Kontrolery xHCI i zgodność z XML"
for c in /sys/bus/pci/devices/*/; do
    [ -f "${c}class" ] || continue
    CLS=$(cat "${c}class")
    case "$CLS" in 0x0c0330|0x0c03*) : ;; *) continue ;; esac
    BDF=$(basename "$c")
    DRV="brak"; [ -L "${c}driver" ] && DRV=$(basename "$(readlink -f "${c}driver")")
    fakt "usb.kontroler.$BDF" "$DRV"
    echo -e "${C_GREY}       kontroler $BDF -> $DRV${C_RESET}"
done
if [ "$VIRSH_OK" -eq 1 ] && [ -f "$XML" ]; then
    if grep -q "type='usb'" "$XML" 2>/dev/null; then
        chk OK "VM ma kontroler USB (można podpinać pada: win11-vr pad)"
    else
        chk WARN "VM nie ma kontrolera USB w XML — pad/urządzenia USB nie wejdą do Windows"
    fi
fi

# ==============================================================================
#  SEKCJA 9: LOOKING GLASS
# ==============================================================================
sep "9. Looking Glass (okno Windows na pulpicie KDE)"

LG_BIN=""
for b in /usr/local/bin/looking-glass-client /usr/bin/looking-glass-client; do
    [ -x "$b" ] && LG_BIN="$b" && break
done
if [ -n "$LG_BIN" ]; then
    chk OK "Klient Looking Glass: $LG_BIN"
    fakt "lg.bin" "$LG_BIN"
else
    chk FAIL "Brak klienta looking-glass-client — nie otworzysz okna Windows na pulpicie" \
        "sudo ./scripts/02_instaluj_win11_vr.sh (Etap 1 — kompilacja LG B7)"
fi

if [ -e "$SHM" ]; then
    OWN=$(stat -c '%U:%G' "$SHM" 2>/dev/null)
    MOD=$(stat -c '%a' "$SHM" 2>/dev/null)
    SIZ=$(stat -c '%s' "$SHM" 2>/dev/null)
    fakt "lg.shm_owner" "$OWN"
    fakt "lg.shm_mode" "$MOD"
    fakt "lg.shm_size" "$SIZ"
    if [ "$OWN" = "qemu:qemu" ]; then
        chk OK "Pamięć współdzielona $SHM: właściciel $OWN (poprawnie dla fs.protected_regular=2)"
    else
        chk FAIL "Właściciel $SHM to $OWN zamiast qemu:qemu — Looking Glass pokaże czarny ekran / Permission denied" \
            "sudo chown qemu:qemu $SHM && sudo chmod 0660 $SHM"
    fi
    if [ "$MOD" = "660" ] || [ "$MOD" = "666" ]; then
        chk OK "Uprawnienia $SHM: $MOD"
    else
        chk WARN "Uprawnienia $SHM: $MOD (oczekiwane 0660)" "sudo chmod 0660 $SHM"
    fi
    if getfacl -p "$SHM" 2>/dev/null | grep -q "user:${REAL_USER}:rw"; then
        chk OK "ACL: użytkownik $REAL_USER ma dostęp do $SHM"
    else
        chk WARN "Brak ACL dla $REAL_USER na $SHM — Looking Glass odmówi dostępu" \
            "sudo setfacl -m u:$REAL_USER:rw $SHM"
    fi
    if [ "$SIZ" -ge 134217728 ] 2>/dev/null; then
        chk OK "Rozmiar pamięci współdzielonej: $(( SIZ / 1048576 )) MB (>=128 MB dla 4K)"
    else
        chk WARN "Rozmiar pamięci współdzielonej: $(( ${SIZ:-0} / 1048576 )) MB < 128 MB — 4K może nie działać"
    fi
    if ISTNIEJE getenforce && [ "$(getenforce 2>/dev/null)" != "Disabled" ]; then
        CTX=$(ls -Zd "$SHM" 2>/dev/null | awk '{print $1}')
        fakt "lg.shm_context" "$CTX"
        case "$CTX" in
            *svirt_image_t*) chk OK "Kontekst SELinux: svirt_image_t (poprawnie)" ;;
            *) chk WARN "Kontekst SELinux $SHM: ${CTX:-?} (oczekiwany svirt_image_t)" \
                      "sudo chcon system_u:object_r:svirt_image_t:s0 $SHM" ;;
        esac
    fi
else
    chk WARN "Nie istnieje $SHM — powstanie przy starcie VM (jeśli hook działa). Sprawdź po: win11-vr start"
fi

SHM_FREE=$(df -m /dev/shm 2>/dev/null | awk 'NR==2 {print $4}')
fakt "lg.shm_df_mb" "${SHM_FREE:-?}"
if [ -n "${SHM_FREE:-}" ] && [ "$SHM_FREE" -lt 200 ] 2>/dev/null; then
    chk FAIL "/dev/shm ma tylko ${SHM_FREE} MB wolne — za mało na 128 MB pamięci Looking Glass" \
        "Zamknij aplikacje (przeglądarka, Electron) albo zwiększ rozmiar /dev/shm"
else
    chk OK "/dev/shm: ${SHM_FREE:-?} MB wolne"
fi

LG_INI="${REAL_HOME}/.config/looking-glass/client.ini"
if [ -e "$LG_INI" ]; then
    if grep -qi 'escapeKey.*KEY_F12' "$LG_INI" 2>/dev/null; then
        chk OK "client.ini: klawisz uwalniania kursora ustawiony na F12"
    else
        chk WARN "client.ini: brak escapeKey=KEY_F12 (na klawiaturze 75% nie ma Scroll Lock)" \
            "05_napraw.sh dopisze [input] escapeKey=KEY_F12"
    fi
    if grep -qi 'clipboard.*no' "$LG_INI" 2>/dev/null; then
        chk OK "client.ini: schowek SPICE wyłączony (brak duplikacji z KDE Connect)"
    fi
else
    chk WARN "Brak $LG_INI — Looking Glass użyje domyślnych ustawień (Scroll Lock)" "05_napraw.sh utworzy plik"
fi

# ==============================================================================
#  SEKCJA 10: USŁUGI, SELINUX, UPRAWNIENIA
# ==============================================================================
sep "10. Usługi libvirt, SELinux, uprawnienia użytkownika"

if ISTNIEJE systemctl; then
    if systemctl list-unit-files virtqemud.socket >/dev/null 2>&1; then
        for svc in virtqemud.socket virtqemud.service virtnetworkd.socket virtnodedevd.socket virtstoraged.socket; do
            EN=$(systemctl is-enabled "$svc" 2>/dev/null || echo "brak")
            AC=$(systemctl is-active "$svc" 2>/dev/null || echo "nieaktywna")
            fakt "usluga.$svc" "$EN/$AC"
            if [ "$AC" = "active" ]; then
                chk OK "$svc: aktywna (enabled=$EN)"
            else
                chk FAIL "$svc: $AC (enabled=$EN) — libvirt nie działa poprawnie" \
                    "sudo systemctl enable --now $svc"
            fi
        done
    else
        EN=$(systemctl is-enabled libvirtd 2>/dev/null || echo "brak")
        AC=$(systemctl is-active libvirtd 2>/dev/null || echo "nieaktywna")
        fakt "usluga.libvirtd" "$EN/$AC"
        if [ "$AC" = "active" ]; then
            chk OK "libvirtd: aktywna"
        else
            chk FAIL "libvirtd: $AC (enabled=$EN)" "sudo systemctl enable --now libvirtd"
        fi
    fi
fi

GRUPY=$(id -nG "$REAL_USER" 2>/dev/null || echo "")
fakt "user.grupy" "$GRUPY"
for g in libvirt kvm input; do
    if echo " $GRUPY " | grep -q " $g "; then
        chk OK "Użytkownik $REAL_USER jest w grupie '$g'"
    else
        chk FAIL "Użytkownik $REAL_USER NIE jest w grupie '$g' — brak dostępu do VM/urządzeń wejściowych" \
            "sudo usermod -aG $g $REAL_USER  (potem wyloguj/zaloguj)"
    fi
done

if ISTNIEJE getenforce; then
    SE=$(getenforce 2>/dev/null)
    fakt "system.selinux" "$SE"
    chk OK "SELinux: $SE"
    if ISTNIEJE ausearch; then
        AVC=$(ausearch -m avc -ts today 2>/dev/null | grep -c 'denied' || true)
        AVC=${AVC:-0}
        fakt "system.selinux_avc_dzis" "$AVC"
        if [ "${AVC:-0}" -gt 0 ]; then
            chk WARN "SELinux: $AVC odmów (AVC) dzisiaj — mogą blokować QEMU/pliki VM" \
                "sudo ausearch -m avc -ts today | tail -30 ; zgłoś mi treść"
        else
            chk OK "SELinux: brak odmów AVC dzisiaj"
        fi
    fi
    if [ "$(getsebool domain_can_mmap_files 2>/dev/null | awk '{print $3}')" = "on" ]; then
        chk OK "SELinux: domain_can_mmap_files = on"
    else
        chk WARN "SELinux: domain_can_mmap_files = off — QEMU może nie zmapować pamięci Looking Glass" \
            "sudo setsebool -P domain_can_mmap_files 1"
    fi
fi

if [ -e /etc/tmpfiles.d/10-looking-glass.conf ]; then
    chk OK "Reguła tmpfiles dla /dev/shm/looking-glass istnieje"
else
    chk WARN "Brak /etc/tmpfiles.d/10-looking-glass.conf — po restarcie plik nie zostanie odtworzony" "05_napraw.sh odtworzy"
fi

if ISTNIEJE mokutil; then
    SB=$(mokutil --sb-state 2>/dev/null || true)
    if [ -n "$SB" ]; then
        fakt "system.secureboot" "$SB"
        case "$SB" in
            *disabled*) chk OK "Secure Boot: wyłączony (ułatwia VFIO i moduły NVIDIA)" ;;
            *) chk INFO "Secure Boot: $SB — jeśli po aktualizacji jądra NVIDIA zniknęła, sprawdź podpisy MOK" ;;
        esac
    fi
fi

sep "10a. Konkurenci o GPU (kontenery/usługi LLM w tle)"
if ISTNIEJE podman; then
    KONT=$(podman ps --format '{{.Names}} {{.Status}}' 2>/dev/null || true)
    fakt "llm.kontenery" "$(echo "${KONT:-brak}" | tr '\n' ' ')"
    if [ -n "$KONT" ]; then
        chk INFO "Uruchomione kontenery: $(echo "$KONT" | tr '\n' ' ')"
        if vm_dziala; then
            chk WARN "VM działa, ale kontener (np. qwen4-server) nadal działa i może trzymać /dev/nvidia*" \
                "Hook zatrzymuje tylko znane usługi systemd; zatrzymaj ręcznie: qwen4 stop"
        fi
    fi
fi
USLUGI_GPU=$(systemctl list-units --type=service --state=running --no-legend 2>/dev/null | grep -iE 'ollama|llama|vllm|qwen|nvidia-persistenced' || true)
if [ -n "$USLUGI_GPU" ]; then
    chk INFO "Usługi GPU działające w tle:"
    echo "$USLUGI_GPU" | awk '{print "       " $1}'
fi

# ==============================================================================
#  SEKCJA 11: CO SIĘ ZMIENIŁO (pakiety, pliki, daty)
# ==============================================================================
sep "11. Ostatnie zmiany w systemie (pakiety, pliki konfiguracyjne)"

if ISTNIEJE rpm; then
    info "Ostatnio instalowane/aktualizowane pakiety (rpm):"
    rpm -qa --last 2>/dev/null | head -n 15 | sed 's/^/       /'
    if ISTNIEJE dnf; then
        info "Ostatnie transakcje DNF:"
        dnf history list 2>/dev/null | head -n 12 | sed 's/^/       /' || true
    fi
    for p in akmod-nvidia kernmod-nvidia nvidia-driver qemu-kvm libvirt-daemon-kvm edk2-ovmf swtpm; do
        if rpm -q "$p" >/dev/null 2>&1; then
            fakt "pakiet.$p" "$(rpm -q "$p" 2>/dev/null | head -1)"
        fi
    done
fi

info "Odcisk treści (sha256, 16 znaków) + data modyfikacji najważniejszych plików:"
for p in "$HOOK" "$CLI" "/etc/libvirt/qemu/${VM_NAME}.xml" /etc/modprobe.d/vfio-nvidia-llm.conf \
         /etc/udev/rules.d/99-win11-vr-disks.rules /etc/tmpfiles.d/10-looking-glass.conf \
         /etc/sysctl.d/99-vfio-bridge.conf; do
    if [ -f "$p" ]; then
        fakt "hash.$(basename "$p")" "$(sha256sum "$p" 2>/dev/null | cut -c1-16)"
    fi
done

info "Daty modyfikacji najważniejszych plików (kto/kiedy ruszał konfigurację):"
PLIKI=(
    "$HOOK"
    "$CLI"
    "/etc/libvirt/qemu/${VM_NAME}.xml"
    "/etc/modprobe.d/vfio-nvidia-llm.conf"
    "/etc/udev/rules.d/99-win11-vr-disks.rules"
    "/etc/tmpfiles.d/10-looking-glass.conf"
    "/etc/sysctl.d/99-vfio-bridge.conf"
    "/etc/default/grub"
    "/etc/fstab"
    "${REAL_HOME}/.config/plasma-workspace/env/10-kwin-igpu-only.sh"
    "${REAL_HOME}/.config/looking-glass/client.ini"
)
for p in "${PLIKI[@]}"; do
    if [ -e "$p" ]; then
        M=$(stat -c '%y' "$p" 2>/dev/null | cut -d. -f1)
        printf '       %-7s %s\n' "$M" "$p"
        fakt "mtime.$(basename "$p")" "$M"
    else
        printf '       %-7s %s (BRAK)\n' "-" "$p"
    fi
done | sort -r

info "Pliki w kluczowych katalogach zmienione w ostatnich 14 dniach:"
for katalog in /etc/libvirt /etc/modprobe.d /etc/udev/rules.d /etc/sysctl.d /etc/systemd/system /usr/local/bin /etc/security; do
    [ -d "$katalog" ] || continue
    find "$katalog" -xdev -type f -mtime -14 2>/dev/null | head -n 12 | while read -r f; do
        printf '       %s  %s\n' "$(stat -c '%y' "$f" | cut -d. -f1)" "$f"
    done
done
echo "       (pusto = nikt nic nie ruszał w tych katalogach)"

# ==============================================================================
#  SEKCJA 12: PORÓWNANIE Z WZORCEM  ("co się zmieniło")
# ==============================================================================
sep "12. Co się ZMIENIŁO względem zapisanego wzorca"

if [ "$ZAPISZ" -eq 1 ]; then
    mkdir -p "$CFG_DIR"
    cp -f "$FACTS" "$WZORZEC"
    [ "$IS_ROOT" -eq 1 ] && chown -R "$REAL_USER" "$CFG_DIR" 2>/dev/null || true
    ILE=$(wc -l < "$FACTS")
    chk OK "Zapisano wzorzec stanu: $WZORZEC ($ILE parametrów)"
    info "Za każdym razem po uruchomieniu audytu zobaczysz tu różnice względem tego stanu."
elif [ "$BEZ_DIFF" -eq 0 ] && [ -f "$WZORZEC" ]; then
    DIFF=$(diff -u "$WZORZEC" "$FACTS" 2>/dev/null | grep -E '^[+-][^+-]' || true)
    if [ -z "$DIFF" ]; then
        chk OK "Brak jakichkolwiek zmian względem wzorca — system dokładnie jak w zapisanym stanie"
    else
        ILE=$(echo "$DIFF" | wc -l)
        warn "Wykryto $ILE zmienionych parametrów względem wzorca ($WZORZEC):"
        echo "$DIFF" | sed 's/^-/       -  /; s/^+/       +  /' | head -n 80
        echo "       (pełna lista w raporcie: $REPORT)"
    fi
else
    info "Brak zapisanego wzorca — nie mogę pokazać różnic."
    info "Zapisz stan TERAZ (gdy wszystko działa): sudo ./scripts/04_diagnostyka.sh --zapisz"
fi

# ==============================================================================
#  PODSUMOWANIE
# ==============================================================================
baner "PODSUMOWANIE AUDYTU"

echo -e "  ${C_GREEN}OK${C_RESET}      : $N_OK"
echo -e "  ${C_YELLOW}UWAGI${C_RESET}   : $N_WARN"
echo -e "  ${C_RED}BŁĘDY${C_RESET}   : $N_FAIL"
echo ""

if [ "$N_FAIL" -gt 0 ]; then
    echo -e "${C_RED}${C_BOLD}KRYTYCZNE (to naprawiaj w pierwszej kolejności):${C_RESET}"
    for i in "${!LISTA_FAIL[@]}"; do
        echo -e "  ${C_RED}$((i+1)).${C_RESET} ${LISTA_FAIL[$i]}"
    done
    echo ""
fi
if [ "$N_WARN" -gt 0 ]; then
    echo -e "${C_YELLOW}${C_BOLD}OSTRZEŻENIA (mogą powodować niestabilność):${C_RESET}"
    for i in "${!LISTA_WARN[@]}"; do
        echo -e "  ${C_YELLOW}$((i+1)).${C_RESET} ${LISTA_WARN[$i]}"
    done
    echo ""
fi

echo -e "${C_BOLD}CO DALEJ?${C_RESET}"
if [ "$N_FAIL" -gt 0 ]; then
    echo "  1) Automatyczna naprawa (bezpieczna, z kopią zapasową):"
    echo -e "     ${C_BOLD}sudo ./scripts/05_napraw.sh --dry-run${C_RESET}   # najpierw zobacz plan"
    echo -e "     ${C_BOLD}sudo ./scripts/05_napraw.sh${C_RESET}             # potem wykonaj"
    echo "  2) Uruchom ten audyt ponownie, aby potwierdzić że błędy zniknęły."
else
    echo -e "  ${C_GREEN}System wygląda dobrze.${C_RESET} Jeśli Windows nadal się wiesza — problem jest sprzętowy:"
    echo "     - sprawdź sekcję 8 (USB: hub/kable/porty) i 3 (ReBAR / Xid w dmesg),"
    echo "     - po wirowaniu w BIOS wyłącz 'Re-Size BAR' i sprawdź, czy zwiechy ustaną (test A/B)."
fi
echo ""

# Kod wyjścia
if [ "$N_FAIL" -gt 0 ]; then exit 1; else exit 0; fi
