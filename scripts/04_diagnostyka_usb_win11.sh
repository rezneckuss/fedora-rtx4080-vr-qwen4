#!/usr/bin/env bash
# ==============================================================================
# Diagnostyka USB / evdev / libvirt dla win11-vr — TYLKO DO ODCZYTU
#
# Uruchom na Fedorze, najlepiej:
#   sudo ./scripts/04_diagnostyka_usb_win11.sh
#
# Skrypt nie zmienia XML-a VM, hooków, udev, sysctl ani usług. Tworzy wyłącznie
# katalog raportu w /tmp z XML-ami, diffami i wyciągami z dzienników.
# ==============================================================================

set -u
export LC_ALL=C.UTF-8 2>/dev/null || export LC_ALL=C

VM_NAME="${VM_NAME:-win11-vr}"
SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
REFERENCE_INSTALLER="${REFERENCE_INSTALLER:-$SCRIPT_DIR/02_instaluj_win11_vr.sh}"
OUT_DIR=""

usage() {
    cat <<'EOF'
Użycie:
  sudo ./scripts/04_diagnostyka_usb_win11.sh [--output KATALOG]

Opcje:
  --output KATALOG       Zapisz raport w podanym katalogu (domyślnie /tmp/...)
  --reference INSTALATOR Wskaż inny, znany-dobry 02_instaluj_win11_vr.sh
  -h, --help             Ta pomoc

Raport jest tylko do odczytu dla systemu. Nie uruchamia VM i nie resetuje USB.
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --output)
            [ "$#" -ge 2 ] || { echo "[BLAD] Brak katalogu po --output" >&2; exit 2; }
            OUT_DIR=$2
            shift 2
            ;;
        --reference)
            [ "$#" -ge 2 ] || { echo "[BLAD] Brak ścieżki po --reference" >&2; exit 2; }
            REFERENCE_INSTALLER=$2
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "[BLAD] Nieznana opcja: $1" >&2
            usage >&2
            exit 2
            ;;
    esac
done

if ! command -v python3 >/dev/null 2>&1; then
    echo "[BLAD] Potrzebny jest python3 do bezpiecznego odczytu XML." >&2
    exit 1
fi

if [ -z "$OUT_DIR" ]; then
    OUT_DIR=$(mktemp -d "${TMPDIR:-/tmp}/win11-vr-diag.XXXXXX") || exit 1
else
    mkdir -p "$OUT_DIR" || exit 1
fi
REPORT="$OUT_DIR/raport.txt"
exec > >(tee "$REPORT") 2>&1

section() {
    printf '\n======================================================================\n %s\n======================================================================\n' "$1"
}
ok()   { printf '[OK] %s\n' "$*"; }
info() { printf '[INFO] %s\n' "$*"; }
warn() { printf '[SPRAWDŹ] %s\n' "$*"; }
bad()  { printf '[BŁĄD/ZMIANA] %s\n' "$*"; }

show_head() {
    # Nie wypisuj całych dużych plików; wystarczy kontekst do identyfikacji.
    [ -f "$1" ] || return 0
    sed -n '1,100p' "$1"
}

section "0. Środowisko i sposób uruchomienia"
printf 'Data: %s\n' "$(date -Iseconds)"
printf 'System: '; . /etc/os-release 2>/dev/null && printf '%s\n' "${PRETTY_NAME:-nieznany}" || echo 'nieznany'
printf 'Kernel: %s\n' "$(uname -a)"
printf 'Użytkownik wywołujący: %s (uid=%s)\n' "${SUDO_USER:-${USER:-$(id -un)}}" "$(id -u)"
printf 'Referencyjny instalator: %s\n' "$REFERENCE_INSTALLER"
printf 'Katalog raportu: %s\n' "$OUT_DIR"

# ------------------------------------------------------------------------------
# 1. Porównanie zainstalowanych plików z payloadami z działającego instalatora.
# ------------------------------------------------------------------------------
section "1. Hook i CLI: czy inne agenty zmieniły działający skrypt?"
REAL_USER_FOR_REFERENCE="${SUDO_USER:-${USER:-$(id -un)}}"
printf '\n--- Grupy użytkownika referencyjnego (%s) ---\n' "$REAL_USER_FOR_REFERENCE"
id "$REAL_USER_FOR_REFERENCE" 2>/dev/null || true
for group_name in libvirt kvm qemu input; do
    getent group "$group_name" 2>/dev/null || printf 'Brak grupy: %s\n' "$group_name"
done
mkdir -p "$OUT_DIR/reference"
if [ -f "$REFERENCE_INSTALLER" ] && [ -f "$SCRIPT_DIR/win11_vr_reference.py" ]; then
    if python3 "$SCRIPT_DIR/win11_vr_reference.py" \
        "$REFERENCE_INSTALLER" "$OUT_DIR/reference" --real-user "$REAL_USER_FOR_REFERENCE" \
        >"$OUT_DIR/reference-extract.log" 2>&1; then
        ok "Wyciągnięto referencyjny hook i CLI bez uruchamiania instalatora."
        for item in \
            "/etc/libvirt/hooks/qemu:qemu-hook" \
            "/usr/local/bin/win11-vr:win11-vr"; do
            current=${item%%:*}
            reference_name=${item##*:}
            reference="$OUT_DIR/reference/$reference_name"
            diff_file="$OUT_DIR/${reference_name}.diff"
            if [ ! -f "$current" ]; then
                bad "Brak pliku $current (referencja: $reference)."
                continue
            fi
            printf '\n--- %s ---\n' "$current"
            stat -c 'właściciel=%U:%G tryb=%a rozmiar=%s' "$current" 2>/dev/null || true
            sha256sum "$current" "$reference" 2>/dev/null || true
            if cmp -s "$current" "$reference"; then
                ok "Plik jest identyczny z referencją (poza ewentualnym REAL_USER)."
            else
                bad "Plik różni się od działającego instalatora. Pełny diff: $diff_file"
                diff -u "$reference" "$current" >"$diff_file" 2>&1 || true
                sed -n '1,180p' "$diff_file"
            fi
        done
    else
        warn "Nie udało się wyciągnąć referencji; zobacz $OUT_DIR/reference-extract.log"
        show_head "$OUT_DIR/reference-extract.log"
    fi
else
    info "Brak instalatora lub helpera referencji — pominięto diff plików, kontrole XML nadal działają."
fi

# ------------------------------------------------------------------------------
# 2. Stan i XML libvirt.
# ------------------------------------------------------------------------------
section "2. Maszyna win11-vr: stan, XML nieaktywny i XML aktywny"
VIRSH_BIN=$(command -v virsh 2>/dev/null || true)
VIRSH=(virsh -c qemu:///system)
if [ -n "$VIRSH_BIN" ] && [ "$(id -u)" -ne 0 ] && command -v sudo >/dev/null 2>&1 && sudo -n true >/dev/null 2>&1; then
    # Absolute path działa również wtedy, gdy sudo ma własny secure_path.
    VIRSH=(sudo -n "$VIRSH_BIN" -c qemu:///system)
    info "Używam sudo -n dla odczytu qemu:///system."
else
    info "Jeśli virsh nie ma dostępu, uruchom raport ponownie przez sudo."
fi
if [ -z "$VIRSH_BIN" ]; then
    bad "Nie ma polecenia virsh — nie można porównać konfiguracji VM."
else
    if "${VIRSH[@]}" dominfo "$VM_NAME" >"$OUT_DIR/dominfo.txt" 2>&1; then
        ok "Maszyna $VM_NAME istnieje."
        show_head "$OUT_DIR/dominfo.txt"
    else
        bad "Nie można odczytać $VM_NAME: $(show_head "$OUT_DIR/dominfo.txt")"
    fi
    if "${VIRSH[@]}" domstate "$VM_NAME" >"$OUT_DIR/domstate.txt" 2>&1; then
        info "Stan VM: $(tr '\n' ' ' <"$OUT_DIR/domstate.txt")"
    fi
    if "${VIRSH[@]}" dumpxml --inactive "$VM_NAME" >"$OUT_DIR/inactive.xml" 2>"$OUT_DIR/inactive.err"; then
        if [ -s "$OUT_DIR/inactive.xml" ]; then
            ok "Zapisano XML nieaktywny: $OUT_DIR/inactive.xml"
        else
            bad "virsh zwrócił pusty XML nieaktywny."
        fi
    else
        bad "Nie udało się odczytać XML nieaktywnego: $(show_head "$OUT_DIR/inactive.err")"
    fi
    if "${VIRSH[@]}" dumpxml "$VM_NAME" >"$OUT_DIR/live.xml" 2>"$OUT_DIR/live.err"; then
        if [ -s "$OUT_DIR/live.xml" ]; then
            ok "Zapisano XML aktywny: $OUT_DIR/live.xml"
        fi
    else
        info "Nie ma osobnego XML aktywnego (VM najpewniej wyłączona)."
    fi
    "${VIRSH[@]}" list --all >"$OUT_DIR/domains.txt" 2>&1 || true
    show_head "$OUT_DIR/domains.txt"
fi

# Porównaj plik libvirta z XML-em zwróconym przez virsh, jeśli istnieje.
if [ -f "/etc/libvirt/qemu/$VM_NAME.xml" ] && [ -s "$OUT_DIR/inactive.xml" ]; then
    cp "/etc/libvirt/qemu/$VM_NAME.xml" "$OUT_DIR/domain-on-disk.xml" 2>/dev/null || true
    if ! cmp -s "/etc/libvirt/qemu/$VM_NAME.xml" "$OUT_DIR/inactive.xml"; then
        info "Plik na dysku i XML zwrócony przez virsh różnią się formatowaniem lub treścią; diff:"
        diff -u "$OUT_DIR/inactive.xml" "/etc/libvirt/qemu/$VM_NAME.xml" >"$OUT_DIR/domain-on-disk.diff" 2>&1 || true
        sed -n '1,140p' "$OUT_DIR/domain-on-disk.diff"
    else
        ok "Plik /etc/libvirt/qemu/$VM_NAME.xml jest identyczny z XML-em virsh."
    fi
fi

# ------------------------------------------------------------------------------
# 3. Kontrole semantyczne XML: USB, evdev, GPU i HugePages.
# ------------------------------------------------------------------------------
section "3. Kontrole zgodne z działającym instalatorem"
python3 - "$OUT_DIR" <<'PY'
import glob
import os
import sys
import xml.etree.ElementTree as ET

out = sys.argv[1]
ET.register_namespace("qemu", "http://libvirt.org/schemas/domain/qemu/1.0")
ET.register_namespace("libosinfo", "http://libosinfo.org/xmlns/libvirt/domain/1.0")


def status(kind, message):
    print(f"[{kind}] {message}")


def load_xml(name):
    path = os.path.join(out, name)
    if not os.path.isfile(path) or os.path.getsize(path) == 0:
        return None
    try:
        return ET.parse(path).getroot()
    except (ET.ParseError, OSError) as exc:
        status("BŁĄD", f"Nie można sparsować {path}: {exc}")
        return None


def norm_id(value):
    value = (value or "").lower().strip()
    if not value:
        return "????"
    if value.startswith("0x"):
        value = value[2:]
    return value.zfill(4)


def bdf(address):
    if address is None:
        return "?"
    try:
        return (
            f"{int(address.get('domain', '0x0000'), 0):04x}:"
            f"{int(address.get('bus', '0x00'), 0):02x}:"
            f"{int(address.get('slot', '0x00'), 0):02x}."
            f"{int(address.get('function', '0x0'), 0):x}"
        )
    except (TypeError, ValueError):
        return "?"


def usb_identity(hostdev):
    source = hostdev.find("source")
    if source is None:
        return "?", "?"
    vendor = source.find("vendor")
    product = source.find("product")
    return (
        norm_id(vendor.get("id") if vendor is not None else None),
        norm_id(product.get("id") if product is not None else None),
    )


def current_evdev():
    result = {}
    for pattern in ("*-event-kbd", "*-event-mouse"):
        for path in sorted(glob.glob("/dev/input/by-id/" + pattern)):
            if os.path.exists(path):
                result[os.path.realpath(path)] = path
    return result


current = current_evdev()
print("Aktualne urządzenia /dev/input/by-id (stabilne nazwy dla evdev):")
if not current:
    print("  BRAK — podłącz klawiaturę/mysz i sprawdź hub/port.")
else:
    for real, link in sorted(current.items(), key=lambda item: item[1]):
        print(f"  {link} -> {real}")

for label, filename in (("NIEAKTYWNY", "inactive.xml"), ("AKTYWNY", "live.xml")):
    root = load_xml(filename)
    if root is None:
        continue
    devices = root.find("devices")
    if devices is None:
        status("BŁĄD", f"XML {label}: brak <devices>.")
        continue
    print(f"\n--- Kontrole XML {label} ---")

    controllers = [
        c for c in devices.findall("controller")
        if c.get("type") == "usb" and c.get("index", "0") == "0"
    ]
    if not controllers:
        status("BŁĄD", f"{label}: brak kontrolera USB index=0 (oczekiwano qemu-xhci ports=15).")
    for controller in controllers:
        model = controller.get("model", "?")
        ports = controller.get("ports", "?")
        print(f"  kontroler USB index={controller.get('index', '0')} model={model} ports={ports}")
        if controller.get("index") != "0" or model != "qemu-xhci" or ports != "15":
            status("ZMIANA", f"{label}: kontroler USB różni się od jawnego index=0, qemu-xhci/15.")

    evdevs = [i for i in devices.findall("input") if i.get("type") == "evdev"]
    if not evdevs and label == "NIEAKTYWNY":
        status("ZMIANA", f"{label}: nie ma żadnego wejścia evdev; fizyczna klawiatura/mysz może nie działać.")
    for inp in evdevs:
        source = inp.find("source")
        dev = source.get("dev", "?") if source is not None else "?"
        exists = os.path.exists(dev) if dev != "?" else False
        attrs = ", ".join(f"{k}={v}" for k, v in sorted(source.attrib.items())) if source is not None else "?"
        print(f"  evdev: {dev} | {attrs} | istnieje={exists}")
        if not exists:
            status("ZMIANA", f"{label}: nieistniejąca ścieżka evdev {dev} — możliwa zmiana portu USB lub odłączone urządzenie.")
        if dev.startswith("/dev/input/event"):
            status("ZMIANA", f"{label}: użyto numeru {dev}; referencja używa stabilnego /dev/input/by-id.")
    if label == "NIEAKTYWNY" and current:
        actual_real = {
            os.path.realpath(i.find("source").get("dev", ""))
            for i in evdevs
            if i.find("source") is not None and os.path.exists(i.find("source").get("dev", ""))
        }
        missing = [link for real, link in current.items() if real not in actual_real]
        if missing:
            status("ZMIANA", f"{label}: brakuje evdev dla obecnych urządzeń: {', '.join(missing)}")

    virtio_inputs = {
        (i.get("type"), i.get("bus"))
        for i in devices.findall("input")
        if i.get("bus") == "virtio"
    }
    for required in (("keyboard", "virtio"), ("mouse", "virtio")):
        if required not in virtio_inputs:
            status("ZMIANA", f"{label}: brak wirtualnego {required[0]} (virtio).")

    print("  Hostdev USB:")
    usb_hostdevs = [h for h in devices.findall("hostdev") if h.get("type") == "usb"]
    if not usb_hostdevs:
        print("    (brak — zgodnie z referencją pad nie jest statyczny)")
    for hostdev in usb_hostdevs:
        vendor, product = usb_identity(hostdev)
        managed = hostdev.get("managed", "?")
        startup = None
        source = hostdev.find("source")
        if source is not None:
            startup = source.get("startupPolicy", "?")
        print(f"    vendor=0x{vendor} product=0x{product} managed={managed} startupPolicy={startup}")
        if label == "NIEAKTYWNY" and vendor == "045e" and product == "028e":
            status("BŁĄD", f"{label}: pad Xbox 045e:028e jest statyczny w POST/UEFI; referencja wymaga hotplug po starcie Windows.")
        elif label == "AKTYWNY" and vendor == "045e" and product == "028e":
            status("INFO", "AKTYWNY: pad jest podpięty na żywo (to może być poprawny hotplug).")

    expected_gpu = {"0000:01:00.0", "0000:01:00.1"}
    found_gpu = set()
    for hostdev in devices.findall("hostdev"):
        if hostdev.get("type") != "pci":
            continue
        source = hostdev.find("source")
        address = source.find("address") if source is not None else None
        address_text = bdf(address)
        if address_text in expected_gpu:
            found_gpu.add(address_text)
            rom = hostdev.find("rom")
            print(f"  GPU hostdev {address_text}: rom={rom.get('bar') if rom is not None else 'BRAK'}")
            if rom is None or rom.get("bar") != "off":
                status("ZMIANA", f"{label}: dla {address_text} brakuje <rom bar='off'/>; znany problem z zawieszaniem OVMF.")
    for address in sorted(expected_gpu - found_gpu):
        status("SPRAWDŹ", f"{label}: nie znaleziono oczekiwanego hostdev GPU {address}; sprawdź, czy adres PCIe się zmienił.")

    memory = root.find("memory")
    hugepages = root.find("memoryBacking/hugepages")
    print(f"  Pamięć: {memory.text.strip() if memory is not None and memory.text else '?'} {memory.get('unit') if memory is not None else '?'}; hugepages={'TAK' if hugepages is not None else 'NIE'}")
    if hugepages is None and label == "NIEAKTYWNY":
        status("ZMIANA", f"{label}: brak memoryBacking/hugepages — referencja wymaga 40 GiB HugePages.")

# Porównaj hotplug USB między XML aktywnym a nieaktywnym.
inactive_root = load_xml("inactive.xml")
live_root = load_xml("live.xml")
if inactive_root is not None and live_root is not None:
    def usb_set(root):
        result = set()
        devices = root.find("devices")
        if devices is None:
            return result
        for hostdev in devices.findall("hostdev"):
            if hostdev.get("type") == "usb":
                result.add(tuple(sorted(hostdev.attrib.items())) + (usb_identity(hostdev),))
        return result
    print("\n--- Różnice USB między XML aktywnym a nieaktywnym ---")
    if usb_set(inactive_root) == usb_set(live_root):
        print("  Brak różnic w hostdev USB.")
    else:
        print("  Są różnice — sprawdź, czy dodatkowy wpis to zamierzony hotplug pada, czy nieznana zmiana.")
PY

# ------------------------------------------------------------------------------
# 4. Fizyczna topologia USB i wejścia.
# ------------------------------------------------------------------------------
section "4. Fizyczny hub, porty USB, prędkości i sterowniki (lsusb -t)"
if command -v lsusb >/dev/null 2>&1; then
    lsusb -t 2>&1 || true
    printf '\n--- lsusb (ID) ---\n'
    lsusb 2>&1 || true
else
    warn "Brak lsusb; zainstaluj pakiet usbutils."
fi

printf '\n--- Urządzenia USB w sysfs ---\n'
for dev in /sys/bus/usb/devices/*; do
    [ -r "$dev/idVendor" ] || continue
    name=${dev##*/}
    case "$name" in usb*) continue ;; esac
    printf '\n%s\n' "$name"
    for attr in busnum devnum devpath speed maxchild bMaxPower authorized manufacturer product serial; do
        if [ -r "$dev/$attr" ]; then
            printf '  %-12s = %s\n' "$attr" "$(cat "$dev/$attr" 2>/dev/null)"
        fi
    done
    if [ -L "$dev/driver" ]; then
        printf '  driver       = %s\n' "$(basename "$(readlink -f "$dev/driver")")"
    else
        printf '  driver       = BRAK\n'
    fi
    if [ -r "$dev/power/control" ]; then
        printf '  power/control= %s\n' "$(cat "$dev/power/control" 2>/dev/null)"
    fi
    if [ "$(cat "$dev/authorized" 2>/dev/null || echo 1)" = "0" ]; then
        warn "$name jest nieautoryzowane (authorized=0)."
    fi
    if [ "$(cat "$dev/speed" 2>/dev/null || echo 1)" = "0" ]; then
        warn "$name zgłasza speed=0 — możliwy problem zasilania, huba lub połączenia."
    fi
done

printf '\n--- Symlinki /dev/input/by-id ---\n'
if [ -d /dev/input/by-id ]; then
    ls -l /dev/input/by-id 2>/dev/null || true
else
    warn "Brak /dev/input/by-id."
fi

# ------------------------------------------------------------------------------
# 5. Reguły, które mogły zmienić zachowanie USB/evdev.
# ------------------------------------------------------------------------------
section "5. Reguły udev, modprobe, sysctl i qemu.conf"
for dir in /etc/udev/rules.d /etc/modprobe.d /etc/sysctl.d; do
    [ -d "$dir" ] || continue
    printf '\n--- %s ---\n' "$dir"
    find "$dir" -maxdepth 1 -type f -print 2>/dev/null | sort | while IFS= read -r file; do
        if grep -qiE 'win11|045e|028e|evdev|xhci|usbcore|usb|vfio|nvidia' "$file" 2>/dev/null; then
            printf '\n### %s ###\n' "$file"
            grep -vE '^[[:space:]]*(#|$)' "$file" 2>/dev/null | sed -n '1,100p' || true
        fi
    done
done
if [ -f /etc/libvirt/qemu.conf ]; then
    printf '\n--- /etc/libvirt/qemu.conf (istotne wpisy) ---\n'
    grep -nE '^[[:space:]]*(user|group|dynamic_ownership|security_driver|namespaces|clear_emulator_capabilities|remember_owner|set_user|set_group)[[:space:]]*=' /etc/libvirt/qemu.conf 2>/dev/null || true
fi

# ------------------------------------------------------------------------------
# 6. Logi: szukamy resetów, rozłączeń i zawieszeń, nie tylko samych błędów.
# ------------------------------------------------------------------------------
section "6. Logi jądra, libvirt i hook (ostatnie wpisy)"
if command -v journalctl >/dev/null 2>&1; then
    printf '\n--- kernel: USB/input/libvirt/QEMU ---\n'
    journalctl -k -b --no-pager -n 700 2>/dev/null | grep -Ei 'usb|xhci|hub|evdev|input|libvirt|qemu|vfio|oom|hung|reset|disconnect|error|fail' | tail -n 260 || true
    printf '\n--- libvirt/virtqemud ---\n'
    journalctl -u libvirtd -u virtqemud -b --no-pager -n 180 2>/dev/null | tail -n 180 || true
fi
for log in "/var/log/libvirt/qemu/$VM_NAME.log" /var/log/libvirt/win11-vr-hook.log; do
    if [ -f "$log" ]; then
        printf '\n--- %s (ostatnie 100 linii) ---\n' "$log"
        tail -n 100 "$log" 2>/dev/null || true
    else
        info "Brak logu: $log"
    fi
done

section "7. Podsumowanie i następny krok"
info "Raport główny: $REPORT"
info "XML nieaktywny: $OUT_DIR/inactive.xml"
info "Diff hook/CLI (jeśli istnieje): $OUT_DIR/*.diff"
info "Nie zgaduję sprzętu na podstawie samego raportu. Jeśli lsusb -t pokazuje rozłączenia, speed=0 albo znikający hub, problem może być fizyczny: inny port, zasilanie huba albo uszkodzony hub."
info "Po analizie uruchom naprawę w trybie dry-run: sudo ./scripts/05_naprawa_usb_win11.sh --dry-run"
printf '\nKoniec raportu. Nie wykonano żadnych zmian systemowych.\n'
