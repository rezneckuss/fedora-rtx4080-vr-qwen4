# Ściągawka Codzienna — Windows 11 VR & Qwen4 (Fedora 45 + RTX 4080)

---

## 1. Lokalny AI: Qwen4-35B-A3B + OpenCode (gdy Windows jest wyłączony)

```bash
qwen4 start          # Pełne rozumowanie (reasoning_effort=high) — najlepsze do kodu i architektury
qwen4 low            # Krótkie myślenie (reasoning_effort=low) — szybsza odpowiedź
qwen4 fast           # Tryb natychmiastowy bez bloku myślenia (reasoning_effort=off)
qwen4 status         # Sprawdź stan serwera i zajętość VRAM na RTX 4080
qwen4 logs           # Podgląd na żywo prędkości generowania (tokeny/s) i dopalacza MTP
qwen4 restart        # Przeładowanie serwera po edycji ~/.config/qwen4/qwen4.env
qwen4 stop           # Zatrzymanie serwera i natychmiastowe zwolnienie 16 GB VRAM
```

- **Praca w OpenCode:** wejdź do katalogu projektu i wpisz `opencode` *(wybór modelu w środku: `/models` → `llamacpp/qwen4-35b-a3b`)*.
- **Czat WWW (z obsługą wklejania obrazów):** `http://127.0.0.1:8080`
- **Plik strojenia modelu:** `~/.config/qwen4/qwen4.env` *(domyślnie `N_CPU_MOE="25"`, `CTX_SIZE="131072"`)*.

---

## 2. Granie i PCVR: Windows 11 + Meta Quest 3

```bash
win11-vr start       # Automatycznie wyłącza Qwen4, rezerwuje 40 GB HugePages, odpina RTX 4080 i odpala Windowsa
win11-vr lg          # Otwiera okno 4K (DirectX 12) Windowsa na pulpicie KDE Wayland
win11-vr pad         # Podpina pada Xbox 360 (045e:028e) na żywo do działającego Windowsa
win11-vr status      # Pokazuje stan VM, aktywny sterownik RTX 4080 (nvidia vs vfio-pci) i HugePages
win11-vr stop        # Wysyła bezpieczny sygnał zamknięcia do Windowsa (po zamknięciu RTX 4080 i 64 GB RAM wracają do Fedory)
```

---

## 3. Skróty klawiszowe i sterowanie

| Gdzie jesteś | Skrót klawiszowy | Co robi |
|---|---|---|
| Bezpośredni kabel **HDMI 4K** | **`Lewy Ctrl + Prawy Ctrl`** | Przełącza fizyczną klawiaturę i mysz (`evdev`) między Fedorą a Windowsem |
| Okno **Looking Glass (`win11-vr lg`)** | **`F12`** | Przechwytuje / uwalnia kursor i klawiaturę w oknie Looking Glass |
| Okno **Looking Glass (`win11-vr lg`)** | **`F12 + F`** | Przełącza pełny ekran okna Looking Glass |
| Okno **Looking Glass (`win11-vr lg`)** | **`F12 + O`** | Otwiera nakładkę ustawień (licznik FPS, filtry ostrości CAS/FSR) |
| Okno **Looking Glass (`win11-vr lg`)** | **`F12 + Q`** | Zamyka okno Looking Glass (Windows działa dalej w tle) |
| **Gogle Meta Quest 3** | **Płaski przycisk Menu (lewy pad)** | Otwiera menu Virtual Desktop (`Launch SteamVR` / zakładka `Games`) |

- **Wspólny schowek i przesyłanie plików Fedora ↔ Windows:** realizowane przez **KDE Connect** po lokalnym mostku `br0` *(schowek SPICE w Looking Glass jest celowo wyłączony w `~/.config/looking-glass/client.ini`, żeby nic się nie duplikowało)*.

---

## 4. Najważniejsze ścieżki w systemie (na wypadek edycji lub backupu)

- **Hook dynamicznego przełączania GPU/RAM/Dysku D:** `/etc/libvirt/hooks/qemu`
- **Narzędzia sterujące CLI:** `/usr/local/bin/win11-vr` oraz `/usr/local/bin/qwen4`
- **Definicja XML maszyny wirtualnej:** `sudo virsh dumpxml win11-vr` *(edycja: `sudo virsh edit win11-vr`)*
- **Konfiguracja Qwen4:** `~/.config/qwen4/qwen4.env`
- **Pobrane wagi modeli Hugging Face:** `~/Modele_AI/hf-cache/`
- **Konfiguracja OpenCode:** `~/.config/opencode/opencode.json`
- **Konfiguracja Looking Glass (klawisz `KEY_F12`):** `~/.config/looking-glass/client.ini`
- **Izolacja KDE Wayland na Intel iGPU (0 MB VRAM na NVIDII):** `~/.config/plasma-workspace/env/10-kwin-igpu-only.sh`

---

## 5. Komendy ratunkowe (gdyby coś kiedyś utknęło)

- **Audyt „co się zmieniło / co jest nie tak" (tylko odczyt, nic nie psuje):**
  ```bash
  sudo ./scripts/04_diagnostyka.sh
  ```
  Werdykt `OK / UWAGA / BŁĄD` dla jądra, IOMMU, RTX 4080 (ReBAR!), XML maszyny, hooka, dysków,
  mostka `br0`, **USB (huby, błędy, zmienione porty)**, Looking Glass i pakietów.
  Raport: `~/win11-vr-diagnostyka-ostatnia.txt`. Sekcja 12 pokazuje **różnice** względem wzorca.
- **Zapisanie działającego stanu jako wzorca (zrób raz, gdy wszystko gra):**
  ```bash
  sudo ./scripts/04_diagnostyka.sh --zapisz
  ```
- **Naprawa po aktualizacjach / po pracy innych narzędzi (z kopią zapasową):**
  ```bash
  sudo ./scripts/05_napraw.sh --dry-run     # najpierw zobacz PLAN
  sudo ./scripts/05_napraw.sh               # potem wykonaj (pyta o zgodę)
  sudo ./scripts/05_napraw.sh --usb         # dodatkowo: wyłącz autosuspend USB (pada/gogle „giną”)
  sudo ./scripts/05_napraw.sh --reset-usb   # dodatkowo: reset kontrolerów xHCI (2 s bez klawiatury)
  ```
  Przywraca hook `/etc/libvirt/hooks/qemu`, komendę `win11-vr`, pliki `modprobe.d`/udev/tmpfiles/SELinux,
  KWIN na iGPU, `client.ini` Looking Glass, mostek `br0` oraz XML maszyny (adres PCI karty, `rom bar`,
  `maxphysaddr`, MMIO 64 GB, evdev, dyski). Kopia: `/var/backups/win11-vr-naprawa-<data>/`.
- **Wymuszone wyłączenie zawieszonego Windowsa i natychmiastowy zwrot RTX 4080 + 64 GB RAM do Fedory:**
  ```bash
  sudo virsh destroy win11-vr
  sudo win11-vr napraw-gpu
  ```
  *(lub całość jednym strzałem: `sudo ./scripts/05_napraw.sh`)*
- **Gdy po aktualizacji sterowników NVIDII w Fedorze Podman zgłosi błąd biblioteki CDI:**
  ```bash
  sudo nvidia-ctk cdi generate --output=/etc/cdi/nvidia.yaml
  sudo chmod 0644 /etc/cdi/nvidia.yaml
  ```
- **Aktualizacja silnika `llama.cpp` do nowszego wydania w przyszłości:**
  Uruchom ponownie `./scripts/03_instaluj_qwen4.sh` i zatwierdź wyłącznie **Etap 2** (wagi w `~/Modele_AI/hf-cache` zostaną nietknięte!).
