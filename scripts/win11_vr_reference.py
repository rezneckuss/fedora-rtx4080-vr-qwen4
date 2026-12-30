#!/usr/bin/env python3
"""Wyciaga znane-dobre pliki z instalatora bez jego uruchamiania.

Instalator 02_instaluj_win11_vr.sh zawiera dwa hermetyczne bloki:
/etc/libvirt/hooks/qemu oraz /usr/local/bin/win11-vr. Ten pomocniczy
skrypt tylko czyta instalator i podstawia jego stałe wartości. Nie wykonuje
żadnych poleceń z instalatora.
"""

from __future__ import annotations

import argparse
import re
import shlex
import sys
from pathlib import Path


DEFAULTS = {
    "VM_NAME": "win11-vr",
    "GPU_VGA": "0000:01:00.0",
    "GPU_AUD": "0000:01:00.1",
    "WIN_DATA_PART": "/dev/nvme0n1p5",
    "GPT_WRAP_DIR": "/var/lib/libvirt/gpt-wrappers",
    "HOOK_LOG": "/var/log/libvirt/win11-vr-hook.log",
    "HUGEPAGES_2M_COUNT": "20480",
}

CLI_START = "cat > /usr/local/bin/win11-vr <<EOF\n"
CLI_END = "\nEOF\nchmod 0755 /usr/local/bin/win11-vr"
HOOK_START = "    cat > /etc/libvirt/hooks/qemu <<EOF\n"
HOOK_END = "\nEOF\n\n    chmod 0755 /etc/libvirt/hooks/qemu"


def read_values(installer: str) -> dict[str, str]:
    """Odczytaj proste przypisania zmiennych z nagłówka instalatora."""
    values = dict(DEFAULTS)
    wanted = set(values)
    for line in installer.splitlines():
        match = re.match(r"^([A-Z][A-Z0-9_]*)=(.*)$", line)
        if not match or match.group(1) not in wanted:
            continue
        key, raw_value = match.groups()
        # Wewnątrz heredoców są też wiersze typu VM_NAME="${VM_NAME}".
        # Nie wolno nadpisać wartości z nagłówka instalatora takim
        # samoreferencyjnym przypisaniem.
        if "$" in raw_value:
            continue
        try:
            words = shlex.split(raw_value, comments=True, posix=True)
        except ValueError:
            continue
        if words:
            values[key] = words[0]
    return values


def extract_block(text: str, start: str, end: str, label: str) -> str:
    try:
        begin = text.index(start) + len(start)
        finish = text.index(end, begin)
    except ValueError as exc:
        raise ValueError(f"Nie znaleziono bloku {label} w instalatorze") from exc
    return text[begin:finish]


def expand_payload(payload: str, values: dict[str, str]) -> str:
    """Podmień zmienne instalatora, zachowując escaped $-zmienne runtime."""
    # Najpierw zabezpiecz \$ przed podstawieniem. W ten sposób np.
    # \${1:-help} pozostanie ${1:-help}, a nie zostanie nadpisane.
    sentinel = "\x00WIN11_VR_ESCAPED_DOLLAR\x00"
    payload = payload.replace("\\$", sentinel)
    for key, value in values.items():
        payload = re.sub(
            r"(?<!\\)\$\{" + re.escape(key) + r"\}",
            lambda _match, replacement=value: replacement,
            payload,
        )
        payload = re.sub(
            r"(?<!\\)\$" + re.escape(key) + r"\b",
            lambda _match, replacement=value: replacement,
            payload,
        )
    return payload.replace(sentinel, "$")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("installer", type=Path)
    parser.add_argument("output_dir", type=Path)
    parser.add_argument(
        "--real-user",
        default=None,
        help="Użytkownik, dla którego ma zostać zapisany REAL_USER w hooku",
    )
    args = parser.parse_args()

    try:
        installer = args.installer.read_text(encoding="utf-8")
    except OSError as exc:
        print(f"[BLAD] Nie można odczytać {args.installer}: {exc}", file=sys.stderr)
        return 1

    values = read_values(installer)
    if args.real_user is not None:
        values["REAL_USER"] = args.real_user
    else:
        values["REAL_USER"] = "admin"

    try:
        hook = extract_block(installer, HOOK_START, HOOK_END, "hook qemu")
        cli = extract_block(installer, CLI_START, CLI_END, "CLI win11-vr")
    except ValueError as exc:
        print(f"[BLAD] {exc}", file=sys.stderr)
        return 1

    hook = expand_payload(hook, values)
    cli = expand_payload(cli, values)
    if not hook.startswith("#!/usr/bin/env bash"):
        print("[BLAD] Wyciąty hook nie zaczyna się od shebang", file=sys.stderr)
        return 1
    if not cli.startswith("#!/usr/bin/env bash"):
        print("[BLAD] Wycięty CLI nie zaczyna się od shebang", file=sys.stderr)
        return 1

    try:
        args.output_dir.mkdir(parents=True, exist_ok=True)
        (args.output_dir / "qemu-hook").write_text(hook, encoding="utf-8")
        (args.output_dir / "win11-vr").write_text(cli, encoding="utf-8")
    except OSError as exc:
        print(f"[BLAD] Nie można zapisać referencji: {exc}", file=sys.stderr)
        return 1

    print(args.output_dir / "qemu-hook")
    print(args.output_dir / "win11-vr")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
