#!/usr/bin/env bash
# ==============================================================================
# Naprawa USB/evdev/libvirt dla win11-vr — z kopią zapasową i dry-run.
#
# Przywraca tylko znane-dobre zasady z 02_instaluj_win11_vr.sh:
#   * kontroler qemu-xhci index=0, ports=15,
#   * brak statycznego pada Xbox 045e:028e w XML POST/UEFI,
#   * evdev wskazujące na istniejące /dev/input/by-id,
#   * wirtualną klawiaturę i mysz virtio.
#
# Opcjonalnie (--restore-tools) przywraca też hook i CLI z instalatora.
# Nie uruchamia VM, nie restartuje Fedory i nie wykonuje virsh destroy.
# ==============================================================================

set -u
export LC_ALL=C.UTF-8 2>/dev/null || export LC_ALL=C

VM_NAME="${VM_NAME:-win11-vr}"
SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
REFERENCE_INSTALLER="${REFERENCE_INSTALLER:-$SCRIPT_DIR/02_instaluj_win11_vr.sh}"
APPLY=0
RESTORE_TOOLS=0
REAL_USER_OVERRIDE=""

usage() {
    cat <<'EOF'
Użycie:
  sudo ./scripts/05_naprawa_usb_win11.sh --dry-run
  sudo ./scripts/05_naprawa_usb_win11.sh --apply
  sudo ./scripts/05_naprawa_usb_win11.sh --apply --restore-tools

Opcje:
  --dry-run          Tylko pokaż plan i diff; nic nie zapisuje w systemie.
  --apply            Zastosuj zmiany po wpisaniu NAPRAW.
  --restore-tools    Także przywróć /etc/libvirt/hooks/qemu i
                     /usr/local/bin/win11-vr z referencyjnego instalatora.
  --real-user USER   Użytkownik KDE zapisany w przywracanym hooku (domyślnie SUDO_USER).
  --reference FILE   Wskaż inny znany-dobry 02_instaluj_win11_vr.sh.
  -h, --help         Ta pomoc.

Bezpieczeństwo:
  VM win11-vr MUSI być wyłączona. Skrypt nie wymusza wyłączenia i nie restartuje
  libvirta. Kopia zapasowa jest tworzona przed --apply. Jeśli hub jest uszkodzony,
  naprawa konfiguracji nie zastąpi wymiany huba/portu/zasilania.
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --dry-run)
            APPLY=0
            shift
            ;;
        --apply)
            APPLY=1
            shift
            ;;
        --restore-tools)
            RESTORE_TOOLS=1
            shift
            ;;
        --real-user)
            [ "$#" -ge 2 ] || { echo "[BLAD] Brak użytkownika po --real-user" >&2; exit 2; }
            REAL_USER_OVERRIDE=$2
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

if [ "$(id -u)" -ne 0 ]; then
    echo "[BLAD] Uruchom przez sudo, nawet w trybie --dry-run, aby odczytać qemu:///system." >&2
    exit 1
fi
for command_name in virsh python3; do
    if ! command -v "$command_name" >/dev/null 2>&1; then
        echo "[BLAD] Brakuje polecenia: $command_name" >&2
        exit 1
    fi
done

VIRSH=(virsh -c qemu:///system)
STATE=$(LC_ALL=C "${VIRSH[@]}" domstate "$VM_NAME" 2>/dev/null || true)
case "$STATE" in
    *"shut off"*|*"wyłączone"*)
        ;;
    *)
        echo "[BLAD] Maszyna $VM_NAME nie jest wyłączona (stan: ${STATE:-nieznany})." >&2
        echo "Najpierw bezpiecznie: win11-vr stop. Skrypt celowo nie używa virsh destroy." >&2
        exit 1
        ;;
esac

if [ -z "$REAL_USER_OVERRIDE" ]; then
    REAL_USER_OVERRIDE="${SUDO_USER:-${USER:-$(id -un)}}"
fi
if [ "$RESTORE_TOOLS" -eq 1 ] && ! id "$REAL_USER_OVERRIDE" >/dev/null 2>&1; then
    echo "[BLAD] Użytkownik $REAL_USER_OVERRIDE nie istnieje; użyj --real-user USER." >&2
    exit 1
fi

WORK=$(mktemp -d "${TMPDIR:-/tmp}/win11-vr-naprawa.XXXXXX") || exit 1
BEFORE_XML="$WORK/before.xml"
AFTER_XML="$WORK/after.xml"
CHANGES_FILE="$WORK/xml-changes.txt"
REF_DIR="$WORK/reference"
mkdir -p "$REF_DIR"

printf 'Katalog roboczy (przed/diff/po): %s\n' "$WORK"
printf 'Zakres XML: USB/evdev/virtio; dyski, sieć, CPU, GPU i pamięć pozostają nietknięte.\n'
if ! "${VIRSH[@]}" dumpxml --inactive "$VM_NAME" >"$BEFORE_XML" 2>"$WORK/dumpxml.err"; then
    echo "[BLAD] Nie można odczytać XML nieaktywnego:" >&2
    cat "$WORK/dumpxml.err" >&2
    exit 1
fi
if [ ! -s "$BEFORE_XML" ]; then
    echo "[BLAD] XML nieaktywny jest pusty." >&2
    exit 1
fi

# ------------------------------------------------------------------------------
# Budowa kandydata XML. Nie zapisuje jeszcze niczego w libvircie.
# ------------------------------------------------------------------------------
python3 - "$BEFORE_XML" "$AFTER_XML" "$CHANGES_FILE" <<'PY'
import glob
import os
import sys
import xml.etree.ElementTree as ET
from pathlib import Path

before_path, after_path, changes_path = sys.argv[1:4]
ET.register_namespace("qemu", "http://libvirt.org/schemas/domain/qemu/1.0")
ET.register_namespace("libosinfo", "http://libosinfo.org/xmlns/libvirt/domain/1.0")

try:
    # insert_comments jest dostępne w nowych Pythonach; fallback zapewnia
    # zgodność ze starszymi wersjami, które też obsługują domain XML.
    try:
        parser = ET.XMLParser(target=ET.TreeBuilder(insert_comments=True))
        tree = ET.parse(before_path, parser=parser)
    except TypeError:
        tree = ET.parse(before_path)
except (ET.ParseError, OSError) as exc:
    print(f"[BLAD] Nie można sparsować XML: {exc}", file=sys.stderr)
    raise SystemExit(2)

root = tree.getroot()
devices = root.find("devices")
if devices is None:
    print("[BLAD] W XML nie ma <devices>.", file=sys.stderr)
    raise SystemExit(2)

changes = []


def norm_id(value):
    value = (value or "").lower().strip()
    if not value:
        return "????"
    if value.startswith("0x"):
        value = value[2:]
    return value.zfill(4)


def is_xbox_360(hostdev):
    if hostdev.get("type") != "usb":
        return False
    source = hostdev.find("source")
    if source is None:
        return False
    vendor = source.find("vendor")
    product = source.find("product")
    return (
        vendor is not None and product is not None
        and norm_id(vendor.get("id")) == "045e"
        and norm_id(product.get("id")) == "028e"
    )


# 1) Jeden poprawny kontroler USB index=0.
usb_zero = [
    c for c in devices.findall("controller")
    if c.get("type") == "usb" and c.get("index") in (None, "0")
]
if not usb_zero:
    controller = ET.Element("controller", {
        "type": "usb", "index": "0", "model": "qemu-xhci", "ports": "15",
    })
    devices.insert(0, controller)
    changes.append("Dodano kontroler USB qemu-xhci index=0 ports=15.")
else:
    controller = usb_zero[0]
    if controller.get("index") != "0":
        controller.set("index", "0")
        changes.append("Dodano jawny index=0 dla kontrolera USB.")
    for extra in usb_zero[1:]:
        devices.remove(extra)
        changes.append("Usunięto duplikat kontrolera USB index=0.")
    if controller.get("model") != "qemu-xhci":
        controller.set("model", "qemu-xhci")
        changes.append("Przywrócono model kontrolera USB: qemu-xhci.")
    if controller.get("ports") != "15":
        controller.set("ports", "15")
        changes.append("Przywrócono ports=15 dla kontrolera USB.")

# 2) Pad nie może być statyczny w POST/UEFI. Hotplug pozostaje w CLI.
for hostdev in list(devices.findall("hostdev")):
    if is_xbox_360(hostdev):
        devices.remove(hostdev)
        changes.append("Usunięto statyczny pad Xbox 045e:028e z XML POST/UEFI (ma być hotplug po starcie Windows).")

# 3) Uzupełnij brakujące wirtualne wejścia, jeśli ktoś je usunął.
def has_virtio_input(kind):
    return any(
        i.get("type") == kind and i.get("bus") == "virtio"
        for i in devices.findall("input")
    )

for kind in ("keyboard", "mouse"):
    if not has_virtio_input(kind):
        matching_inputs = [i for i in devices.findall("input") if i.get("type") == kind]
        if matching_inputs:
            matching_inputs[0].set("bus", "virtio")
            changes.append(f"Przywrócono bus=virtio dla istniejącego wejścia {kind}.")
        else:
            new_input = ET.Element("input", {"type": kind, "bus": "virtio"})
            input_positions = [n for n, element in enumerate(devices) if element.tag == "input"]
            position = max(input_positions) + 1 if input_positions else 0
            devices.insert(position, new_input)
            changes.append(f"Dodano wirtualne wejście {kind} (virtio).")

# 4) Synchronizacja evdev ze stabilnymi by-id. Numer eventN jest nietrwały
#    po zmianie portu/huba, dlatego referencyjny instalator go nie używa.
def input_candidates(pattern):
    result = []
    seen_real = set()
    for path in sorted(glob.glob("/dev/input/by-id/" + pattern)):
        if not os.path.exists(path):
            continue
        real = os.path.realpath(path)
        if real in seen_real:
            continue
        seen_real.add(real)
        result.append(path)
    return result

keyboards = input_candidates("*-event-kbd")
mice = input_candidates("*-event-mouse")
# Nie dubluj tego samego event node, jeśli udev wystawił oba symlinki.
seen_real = {os.path.realpath(path) for path in keyboards}
mice = [path for path in mice if os.path.realpath(path) not in seen_real]
desired = [(path, "kbd") for path in keyboards] + [(path, "mouse") for path in mice]
old_evdev = [i for i in devices.findall("input") if i.get("type") == "evdev"]

if old_evdev and not desired:
    print("[BLAD] W XML są evdev, ale nie ma obecnych /dev/input/by-id/*-event-kbd/mouse.", file=sys.stderr)
    print("Podłącz klawiaturę/mysz albo napraw najpierw hub/port; nie usuwam ślepo wszystkich wejść.", file=sys.stderr)
    raise SystemExit(3)


def signature_old(inputs):
    result = []
    for inp in inputs:
        source = inp.find("source")
        attrs = tuple(sorted(source.attrib.items())) if source is not None else ()
        result.append((inp.get("type"), source.get("dev") if source is not None else None, attrs))
    return result


def signature_desired(items):
    result = []
    for path, kind in items:
        attrs = {"dev": path}
        if kind == "kbd":
            attrs.update({"grab": "all", "repeat": "on", "grabToggle": "ctrl-ctrl"})
        result.append(("evdev", path, tuple(sorted(attrs.items()))))
    return result


if signature_old(old_evdev) != signature_desired(desired):
    first_position = None
    if old_evdev:
        first_position = list(devices).index(old_evdev[0])
        for inp in old_evdev:
            devices.remove(inp)
    else:
        input_positions = [n for n, element in enumerate(devices) if element.tag == "input"]
        first_position = max(input_positions) + 1 if input_positions else 0
    first_position = min(first_position, len(devices))
    for offset, (path, kind) in enumerate(desired):
        inp = ET.Element("input", {"type": "evdev"})
        attrs = {"dev": path}
        if kind == "kbd":
            attrs.update({"grab": "all", "repeat": "on", "grabToggle": "ctrl-ctrl"})
        ET.SubElement(inp, "source", attrs)
        devices.insert(first_position + offset, inp)
    changes.append(
        f"Zsynchronizowano evdev z aktualnymi by-id ({len(desired)} urządzeń); "
        "stare/nieistniejące ścieżki zostały zastąpione."
    )

# Zapisz kandydata nawet przy braku zmian semantycznych, żeby łatwo było
# obejrzeć diff formatowania. Decyzja o define opiera się na changes.
try:
    ET.indent(tree, space="  ")
except AttributeError:
    pass
try:
    tree.write(after_path, encoding="utf-8", xml_declaration=True)
    with open(after_path, "a", encoding="utf-8") as output:
        output.write("\n")
except OSError as exc:
    print(f"[BLAD] Nie można zapisać kandydata XML: {exc}", file=sys.stderr)
    raise SystemExit(2)

Path(changes_path).write_text(
    "\n".join(changes) + ("\n" if changes else "Brak zmian semantycznych w XML.\n"),
    encoding="utf-8",
)
Path(after_path + ".changed").write_text("1" if changes else "0", encoding="ascii")
print("\n".join(changes) if changes else "Brak zmian semantycznych w XML.")
PY
XML_PY_RC=$?
if [ "$XML_PY_RC" -ne 0 ]; then
    echo "[BLAD] Przygotowanie naprawy XML przerwane (kod $XML_PY_RC)." >&2
    exit "$XML_PY_RC"
fi
XML_CHANGED=$(cat "$AFTER_XML.changed" 2>/dev/null || echo 0)

# Walidacja kandydata przed jakąkolwiek zmianą. virsh define również waliduje,
# ale virt-xml-validate daje wcześniejszy, czytelny komunikat.
if command -v virt-xml-validate >/dev/null 2>&1; then
    if ! virt-xml-validate "$AFTER_XML" domain >"$WORK/validate.log" 2>&1; then
        echo "[BLAD] Kandydat XML nie przeszedł walidacji:" >&2
        cat "$WORK/validate.log" >&2
        exit 1
    fi
    ok_message="Kandydat XML przeszedł virt-xml-validate."
    echo "$ok_message"
fi

if [ "$XML_CHANGED" = "1" ]; then
    printf '\n--- Plan zmian XML ---\n'
    cat "$CHANGES_FILE"
    diff -u "$BEFORE_XML" "$AFTER_XML" >"$WORK/xml.diff" 2>&1 || true
    echo "Pełny diff: $WORK/xml.diff"
    sed -n '1,220p' "$WORK/xml.diff"
else
    echo "XML jest już zgodny semantycznie z regułami naprawy."
fi

# ------------------------------------------------------------------------------
# Opcjonalne porównanie hook/CLI z referencją. Nie instaluje ich w dry-run.
# ------------------------------------------------------------------------------
HOOK_CHANGED=0
CLI_CHANGED=0
HOOK_SAFE=0
CLI_SAFE=0
if [ "$RESTORE_TOOLS" -eq 1 ]; then
    if [ ! -f "$REFERENCE_INSTALLER" ] || [ ! -f "$SCRIPT_DIR/win11_vr_reference.py" ]; then
        echo "[SPRAWDŹ] Brak referencyjnego instalatora/helpera; pominięto --restore-tools."
    elif python3 "$SCRIPT_DIR/win11_vr_reference.py" \
        "$REFERENCE_INSTALLER" "$REF_DIR" --real-user "$REAL_USER_OVERRIDE" \
        >"$WORK/reference-extract.log" 2>&1; then
        echo "Referencyjne pliki: $REF_DIR"
        for item in \
            "/etc/libvirt/hooks/qemu:qemu-hook:HOOK" \
            "/usr/local/bin/win11-vr:win11-vr:CLI"; do
            current=${item%%:*}
            rest=${item#*:}
            reference_name=${rest%%:*}
            label=${rest##*:}
            reference="$REF_DIR/$reference_name"
            diff_file="$WORK/$reference_name.diff"
            if [ ! -f "$current" ] || ! cmp -s "$current" "$reference"; then
                if [ "$label" = "HOOK" ]; then HOOK_CHANGED=1; else CLI_CHANGED=1; fi
                echo "[ZMIANA] $current różni się od referencji."
                diff -u "$reference" "$current" >"$diff_file" 2>&1 || true
                sed -n '1,160p' "$diff_file"
            else
                echo "[OK] $current jest identyczny z referencją."
            fi
            if [ "$label" = "HOOK" ]; then
                HOOK_SAFE=1
                if ! bash -n "$reference"; then
                    echo "[BLAD] Referencyjny hook nie przeszedł bash -n; nie zostanie zainstalowany."
                    HOOK_SAFE=0
                fi
                gpu_vga=$(sed -n 's/^GPU_VGA="\([^"]*\)"/\1/p' "$reference" | head -n 1)
                gpu_aud=$(sed -n 's/^GPU_AUD="\([^"]*\)"/\1/p' "$reference" | head -n 1)
                data_part=$(sed -n 's/^WIN_DATA_PART="\([^"]*\)"/\1/p' "$reference" | head -n 1)
                wrap_dir=$(sed -n 's/^GPT_WRAP_DIR="\([^"]*\)"/\1/p' "$reference" | head -n 1)
                if [ -z "$gpu_vga" ] || [ -z "$gpu_aud" ] || \
                   [ ! -d "/sys/bus/pci/devices/$gpu_vga" ] || \
                   [ ! -d "/sys/bus/pci/devices/$gpu_aud" ]; then
                    echo "[SPRAWDŹ] Adresy GPU w hooku ($gpu_vga/$gpu_aud) nie istnieją w sysfs; hook nie zostanie automatycznie nadpisany."
                    HOOK_SAFE=0
                fi
                if [ -z "$data_part" ] || [ ! -b "$data_part" ] || [ -z "$wrap_dir" ] || [ ! -d "$wrap_dir" ]; then
                    echo "[SPRAWDŹ] Ścieżki dysku D:/wrappera w hooku ($data_part/$wrap_dir) nie są spójne ze sprzętem; hook nie zostanie automatycznie nadpisany."
                    HOOK_SAFE=0
                fi
            else
                CLI_SAFE=1
                if ! bash -n "$reference"; then
                    echo "[BLAD] Referencyjny CLI nie przeszedł bash -n; nie zostanie zainstalowany."
                    CLI_SAFE=0
                    CLI_CHANGED=0
                fi
            fi
        done
    else
        echo "[SPRAWDŹ] Nie udało się wyciągnąć referencji:"
        cat "$WORK/reference-extract.log"
    fi
fi

TOOLS_CHANGED=0
if [ "$HOOK_CHANGED" -eq 1 ] || [ "$CLI_CHANGED" -eq 1 ]; then
    TOOLS_CHANGED=1
fi
if [ "$XML_CHANGED" -eq 0 ] && [ "$TOOLS_CHANGED" -eq 0 ]; then
    echo "Nie ma nic do naprawienia."
    exit 0
fi

if [ "$APPLY" -eq 0 ]; then
    printf '\nTRYB DRY-RUN: nie zapisano żadnych zmian.\n'
    if [ "$RESTORE_TOOLS" -eq 1 ]; then
        echo "Aby również przywrócić hook/CLI, uruchom: sudo $0 --apply --restore-tools --real-user $REAL_USER_OVERRIDE"
    else
        echo "Aby zastosować XML: sudo $0 --apply"
        echo "Aby dodatkowo przywrócić hook/CLI: sudo $0 --apply --restore-tools"
    fi
    exit 0
fi

# ------------------------------------------------------------------------------
# Apply: najpierw backup, potem define/install. Żadnego restartu usług.
# ------------------------------------------------------------------------------
printf '\nWpisanie NAPRAW spowoduje zapisanie zmian. Wpisz NAPRAW, aby kontynuować (Enter anuluje): '
read -r confirmation || confirmation=""
if [ "$confirmation" != "NAPRAW" ]; then
    echo "Anulowano — system nie został zmieniony."
    exit 0
fi

mkdir -p /var/backups || exit 1
BACKUP_DIR=$(mktemp -d /var/backups/win11-vr-naprawa.XXXXXX) || exit 1
chmod 0700 "$BACKUP_DIR"
printf 'Kopia zapasowa: %s\n' "$BACKUP_DIR"
for file in "/etc/libvirt/qemu/$VM_NAME.xml" /etc/libvirt/hooks/qemu /usr/local/bin/win11-vr; do
    if [ -f "$file" ]; then
        cp -a "$file" "$BACKUP_DIR/$(basename "$file")" || {
            echo "[BLAD] Nie udało się skopiować $file; przerwano przed zmianami." >&2
            exit 1
        }
    fi
done
cp -a "$BEFORE_XML" "$BACKUP_DIR/domain-from-virsh.xml" || exit 1

if [ "$XML_CHANGED" -eq 1 ]; then
    echo "Zapisywanie poprawionego XML przez virsh define..."
    if ! "${VIRSH[@]}" define "$AFTER_XML"; then
        echo "[BLAD] virsh define nie powiodło się. Oryginał jest w $BACKUP_DIR." >&2
        exit 1
    fi
    echo "[OK] XML zdefiniowany."
fi

if [ "$RESTORE_TOOLS" -eq 1 ]; then
    if [ "$HOOK_CHANGED" -eq 1 ] && [ "$HOOK_SAFE" -eq 1 ]; then
        echo "Przywracanie /etc/libvirt/hooks/qemu..."
        install -m 0755 "$REF_DIR/qemu-hook" /etc/libvirt/hooks/qemu || exit 1
        bash -n /etc/libvirt/hooks/qemu || exit 1
        echo "[OK] Hook przywrócony."
    elif [ "$HOOK_CHANGED" -eq 1 ]; then
        echo "[SPRAWDŹ] Hook pozostawiony nietknięty z powodu niebezpiecznych/niespójnych adresów GPU."
    fi
    if [ "$CLI_CHANGED" -eq 1 ] && [ "$CLI_SAFE" -eq 1 ]; then
        echo "Przywracanie /usr/local/bin/win11-vr..."
        install -m 0755 "$REF_DIR/win11-vr" /usr/local/bin/win11-vr || exit 1
        bash -n /usr/local/bin/win11-vr || exit 1
        echo "[OK] CLI przywrócony."
    fi
fi

printf '\n[OK] Naprawa zakończona. Kopie: %s\n' "$BACKUP_DIR"
printf 'Nie uruchamiano VM ani nie restartowano Fedory/libvirta.\n'
printf 'Następnie: win11-vr start\n'
printf 'Po pełnym starcie Windows: win11-vr pad\n'
printf 'Jeśli problem nadal występuje, prześlij raport z 04_diagnostyka_usb_win11.sh.\n'
