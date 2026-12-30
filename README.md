# Fedora 45 KDE + RTX 4080: Dynamiczny Windows 11 PCVR (Quest 3) & Lokalny Qwen4-35B-A3B (OpenCode)

Kompletny, przetestowany w boju zestaw skryptów i dokumentacji do przekształcenia stacji roboczej z **Fedora 45 KDE Wayland** w hybrydową maszynę o zerowych kompromisach:

1. **Tryb PCVR / Gaming (`win11-vr start`)** — maszyna wirtualna **Windows 11 26H2** przejmująca dynamicznie fizyczną kartę **NVIDIA GeForce RTX 4080 (16 GB VRAM, pełny Resizable BAR)**, **8 rdzeni P (16 wątków)** oraz **40 GB pamięci HugePages**, spięta mostkiem LAN `br0` bezpośrednio z goglami **Meta Quest 3 (Virtual Desktop AV1 10-bit / VDXR)**, z wyjściem **4K HDMI** oraz oknem podglądu **Looking Glass B7 (DirectX 12 4K)** na pulpicie KDE.
2. **Tryb AI / Programowanie (`qwen4 start` + `opencode`)** — gdy Windows 11 jest wyłączony, karta **RTX 4080 (`0 MiB / 16376 MiB` w spoczynku!)** oraz pełne **64 GB DDR5 RAM** wracają automatycznie do Fedory pod lokalny serwer **`llama.cpp` (CUDA SM 89 + AVX-VNNI)** z modelem **`Qwen4-35B-A3B` (56B łącznie, okno 128k, Vision, Multi-Token Prediction ~60+ tok/s)** podpiętym pod **OpenCode** i czat WWW (`http://127.0.0.1:8080`).

---

## Spis treści
1. [Architektura sprzętowa i podział zasobów](#1-architektura-sprzętowa-i-podział-zasobów)
2. [Struktura repozytorium](#2-struktura-repozytorium)
3. [Instalacja krok po kroku (od zera)](#3-instalacja-krok-po-kroku-od-zera)
4. [Konfiguracja wewnątrz Windows 11 pod VR i Quest 3](#4-konfiguracja-wewnątrz-windows-11-pod-vr-i-quest-3)
5. [Lokalny Qwen4-35B-A3B + OpenCode](#5-lokalny-qwen4-35b-a3b--opencode)
6. [Rozwiązane pułapki techniczne (Fedora 45 / Kernel 7.3 / GCC 16 / OVMF)](#6-rozwiązane-pułapki-techniczne-fedora-45--kernel-73--gcc-16--ovmf)
7. [Gdy coś przestanie działać — audyt i naprawa](#7-gdy-coś-przestanie-działać-po-aktualizacjach-lub-pracy-innych-narzędzi)

---

## 1. Architektura sprzętowa i podział zasobów

Zestaw referencyjny, pod który dostrojono skrypty:
- **Płyta główna:** ASRock B760M PG Lightning WiFi (VT-d włączone, IOMMU MGAW = 39 bitów / 512 GiB, Resizable BAR = Enabled, Primary Graphics = Onboard Intel iGPU)
- **Procesor:** Intel Core i9-13900K (24 rdzenie / 32 wątki: **8 P-cores `0–15`** dla Windows 11 VR, **16 E-cores `16–31`** dla Fedory, emulatora QEMU i wątków `iothread`)
- **Pamięć RAM:** 64 GB DDR5 (w trybie VR dynamiczna alokacja **40 GiB HugePages 2 MiB** tylko na czas działania VM; po wyłączeniu VM pełne 64 GB wraca do Fedory)
- **Karty graficzne:**
  - **Host (Fedora KDE Wayland):** Intel UHD Graphics 770 (`00:02.0`, `i915`) — wymuszona dla kompozytora KWin zmienną `KWIN_DRM_DEVICES`, dzięki czemu pulpit Linuksa zużywa **0 MB VRAM** na karcie NVIDII
  - **Passthrough / AI:** ZOTAC NVIDIA GeForce RTX 4080 16 GB (`01:00.0` + `01:00.1`, grupa IOMMU 11) — dynamicznie przełączana między sterownikiem `nvidia` (`CUDA 13.5`) a `vfio-pci`
- **Dysk NVMe (`nvme0n1`):**
  - `nvme0n1p1` (~502 GB RAW `virtio-blk` + `io_uring` + 4 kolejki) — systemowy dysk `C:` Windowsa 11 o natywnej prędkości NVMe
  - `nvme0n1p5` (1.2 TB NTFS) — zachowana partycja z danymi, opakowywana w locie przez `dmsetup linear` w wirtualną tablicę GPT (`1 MiB head + p5 + 1 MiB tail`) i automatycznie odmontowywana na Fedorze na czas pracy VM (zero ryzyka uszkodzenia NTFS!)
  - `nvme0n1p6–p8` — partycje startowe i systemowa Fedory 45

---

## 2. Struktura repozytorium

```text
.
├── README.md                        # Pełna dokumentacja techniczna i instrukcja wdrożenia
├── SCIAGAWKA.md                     # Codzienna ściągawka komend, skrótów i plików konfiguracyjnych
├── LICENSE                          # Licencja MIT
├── .gitignore                       # Ignorowanie plików ISO, wag GGUF i kopii zapasowych
└── scripts/
    ├── 01_sprawdz_vfio.sh           # Bezpieczny audyt sprzętu, grup IOMMU, dysków i mostka sieciowego (read-only)
    ├── 02_instaluj_win11_vr.sh      # 7-etapowy instalator KVM/VFIO, mostka br0, Looking Glass B7 i maszyny win11-vr
    ├── 03_instaluj_qwen4.sh         # 5-etapowy instalator llama.cpp (CUDA SM89), Qwen4-35B-A3B i integracji z OpenCode
    ├── 04_diagnostyka.sh            # AUDYT (tylko odczyt): co się zmieniło i co jest nie tak + wzorzec/diff stanu
    └── 05_napraw.sh                 # NAPRAWA po zmianach innych narzędzi (z kopią zapasową, idempotentna)
```

---

## 3. Instalacja krok po kroku (od zera)

### Krok 1: Audyt wstępny (tylko do odczytu)
Sprawdza włączenie VT-d / IOMMU w BIOS-ie, separację grup PCIe, aktywne GPU na Waylandzie, układ partycji NVMe oraz parametry jądra:
```bash
chmod +x scripts/*.sh
./scripts/01_sprawdz_vfio.sh
```

### Krok 2: Instalacja środowiska Windows 11 VR (`win11-vr`)
Przed uruchomieniem miej pobrany obraz ISO instalatora Windows 11 (np. w `~/Pobrane`). Skrypt prowadzi za rękę przez 7 potwierdzanych etapów `[T/n]`:
```bash
sudo ./scripts/02_instaluj_win11_vr.sh
```
Co wykonuje skrypt:
1. Instaluje pakiety `@virtualization`, `qemu-kvm`, `edk2-ovmf`, `swtpm` oraz kompiluje **Looking Glass B7** ze źródeł (z łatkami na Nettle 4.0 i GCC 16 w Fedorze 45).
2. Izoluje kompozytor KDE Wayland na Intel iGPU (`~/.config/plasma-workspace/env/10-kwin-igpu-only.sh`), ustawia skrót `KEY_F12` w Looking Glass oraz otwiera port **KDE Connect** w `firewalld`.
3. Tworzy mostek sieciowy **`br0`** w NetworkManagerze z automatycznym rollbackiem w razie braku pinga do bramy.
4. Przygotowuje surową partycję `nvme0n1p1` pod dysk `C:` oraz bezinwazyjny wrapper GPT dla zachowanej partycji `nvme0n1p5` (1.2 TB NTFS).
5. Instaluje dynamiczny hook `/etc/libvirt/hooks/qemu` (przełączanie `nvidia` ↔ `vfio-pci`, 40 GB HugePages, profil temperatur Intel Speed Shift HWP ~43°C w spoczynku).
6. Pobiera `virtio-win.iso` i buduje płytę `win11-vr-narzedzia.iso` zawierającą instalator `looking-glass-host-setup.exe` oraz skrypt `Optymalizacja_VR_RTX4080.ps1`.
7. Definiuje maszynę `win11-vr` i instaluje narzędzie CLI `/usr/local/bin/win11-vr`.

Po wykonaniu skryptu zrób **restart Fedory**, a następnie uruchom instalację Windowsa:
```bash
win11-vr start
virt-manager
```

---

## 4. Konfiguracja wewnątrz Windows 11 pod VR i Quest 3

1. **Widoczność dysku NVMe w instalatorze Windows 11:**  
   Kliknij *Załaduj sterownik → Przeglądaj* i wskaż na płycie `virtio-win` folder **`viostor\w11\amd64`** (oraz opcjonalnie sieć **`NetKVM\w11\amd64`**).
2. **Konto lokalne na Windows 11 26H2 (build 26300+, gdzie usunięto `bypassnro.cmd`):**  
   Na ekranie wyboru sieci naciśnij **`Shift + F10`** i wpisz:
   ```cmd
   reg add HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\OOBE /v BypassNRO /t REG_DWORD /d 1 /f
   shutdown /r /t 0
   ```
   *(Przy restarcie nie naciskaj żadnego klawisza na komunikacie `Press any key to boot from CD...`).* Następnie wybierz *„Nie mam dostępu do Internetu”*.
3. **Przełączenie klawiatury i myszy po załadowaniu obrazu na HDMI:**  
   Naciśnij jednocześnie **`Lewy Ctrl + Prawy Ctrl`** (przełącznik sprzętowy `evdev`).
4. **Sterowniki i optymalizacja VR na pulpicie Windows:**
   - Z płyty `virtio-win` zainstaluj **`virtio-win-guest-tools.exe`**.
   - Zainstaluj najnowszy sterownik **NVIDIA Game Ready** dla RTX 4080.
   - Z płyty `VR_TOOLS` zainstaluj jako Administrator **`looking-glass-host-setup.exe`**.
   - W PowerShellu (Administrator) uruchom skrypt z płyty `VR_TOOLS`:
     ```powershell
     Set-ExecutionPolicy Bypass -Scope Process -Force
     F:\Optymalizacja_VR_RTX4080.ps1
     ```
     *(Włącza przerwania MSI dla RTX 4080 + HDMI Audio, wyłącza Fast Startup/Hibernację, VBS/HVCI, Game DVR, Smart App Control i ustawia profil sieci na Prywatny).*
   - Zainstaluj biblioteki VC++, KDE Connect (wspólny schowek i pliki), **Steam + SteamVR**, a **dopiero na końcu** **Virtual Desktop Streamer** *(ważna kolejność — zapobiega błędowi SteamVR `1114`!)*:
     ```powershell
     winget install --id Microsoft.VCRedist.2015+.x64 -e --accept-source-agreements --accept-package-agreements
     winget install --id Microsoft.VCRedist.2015+.x86 -e --accept-source-agreements --accept-package-agreements
     winget install KDE.KDEConnect
     ```
   - W oknie *Virtual Desktop Streamer → Options* ustaw **`OpenXR Runtime: VDXR`** oraz kodek **AV1 10-bit**. Gry uruchamiaj z poziomu menu Virtual Desktop w goglach Quest 3.
5. **Finalizacja na Fedorze (jednorazowo po zamknięciu Windowsa):**
   ```bash
   sudo win11-vr finalizuj-vr
   ```
   Wyłącza emulowaną kartę VGA instalatora (zostaje w 100% czysty RTX 4080), odpina ISO instalacyjne i aktywuje dysk **`D:` (1.2 TB NTFS)**. Od tej pory okno Windowsa na KDE otwierasz przez **`win11-vr lg`**.

---

## 5. Lokalny Qwen4-35B-A3B + OpenCode

Gdy maszyna `win11-vr` jest wyłączona, uruchom instalator drugiej fazy:
```bash
sudo ./scripts/03_instaluj_qwen4.sh
```
Co wykonuje skrypt:
- Konfiguruje `nvidia-container-toolkit` (CDI) dla bezrootowego Podmana bez naruszania sterownika `akmod-nvidia`.
- Kompiluje najnowszy `ggml-org/llama.cpp` w kontenerze z flagami `-DGGML_CUDA=ON -DCMAKE_CUDA_ARCHITECTURES=89 -DGGML_NATIVE=ON` oraz interfejsem WebUI.
- Pobiera model **`unsloth/Qwen4-35B-A3B-GGUF:UD-IQ4_XS`** (lub `abacusai:Q4_K_M`) do `~/Modele_AI/hf-cache` i ustawia sprawdzone parametry pod 16 GB VRAM + 64 GB DDR5 (`N_CPU_MOE=25`, `CTX_SIZE=131072`, `draft-mtp`, `mmproj` Vision, tabela 20B n-gram mapowana przez `--lazy-mode on -ot per_layer_token_embd=CPU` → **~60–63 tokenów/s**!).
- Dopina automatyczne zatrzymywanie kontenera `qwen4-server` w `/etc/libvirt/hooks/qemu` w chwili wpisania `win11-vr start`.
- Tworzy kopię `.bak` pliku `~/.config/opencode/opencode.json` i bezpiecznie dopisuje lokalny model **`llamacpp/qwen4-35b-a3b`** (obsługuje zarówno schemat OpenCode V1, jak i V2).

---

## 6. Rozwiązane pułapki techniczne (Fedora 45 / Kernel 7.3 / GCC 16 / OVMF)

Dokumentacja realnych problemów napotkanych na Fedorze 45 i sposobów, w jakie zostały na stałe rozwiązane w skryptach:

| Objawy | Przyczyna źródłowa | Zastosowane rozwiązanie |
|---|---|---|
| Błąd kompilacji Looking Glass B7 (`rsa.c` / `-Werror` / `Xrandr.h`) | Fedora 45 dostarcza **Nettle 4.0** (usunięty 3. argument `sha1_digest`), **GCC 16.2** oraz brak zależności `libXrandr-devel` w `libXpresent-devel`. | Automatyczny patch `PureSpice/src/rsa.c`, zdjęcie `-Werror` i jawna instalacja `libXrandr-devel`. |
| `Permission denied` dla `/dev/shm/looking-glass` przy `virsh start` | Parametr jądra `fs.protected_regular=2` blokuje `O_CREAT` w `/dev/shm` z bitem sticky, gdy właścicielem pliku jest użytkownik zamiast `qemu`, a SELinux blokuje `tmpfs_t`. | Właściciel `qemu:qemu` (`0660`) + uprawnienie ACL `setfacl -m u:$USER:rw` + kontekst SELinux `svirt_image_t`. |
| Czarny ekran na starcie VM (1 vCPU kręci na ~3.5%) | Po wcześniejszej inicjalizacji RTX 4080 przez linuksowy moduł `nvidia` jej PCI Option ROM zawiesza OVMF. | Dodanie `<rom bar='off'/>` do obu urządzeń `<hostdev>` (`01:00.0` i `01:00.1`). |
| Crash OVMF UEFI (`CR2=0x5 NULL pointer dereference`) | Sterownik `UsbBusDxe` w OVMF wywala się, gdy pad Xbox 360 (`045e:028e`) zwraca `STALL_ERROR` na `UsbGetOneString(255)` podczas POST. | Usunięcie statycznego USB z POST UEFI i podpinanie pada na żywo po starcie Windowsa komendą **`win11-vr pad`**. |
| `Verification failed: (0x1A) Security Violation` przy starcie ISO Win11 | Zmodyfikowany bootloader obrazu 26H2 (`26300`) odrzucany przez domyślną bazę kluczy Fedory. | Ustawienie `secure-boot='yes'` + `enrolled-keys='no'` z czystym NVRAM (`--reset-nvram`). |
| Procesor `i9-13900K` grzeje się do **80°C** w spoczynku VM | Sztywny zarządca `performance` (1.4V @ 5.8 GHz) + domyślne `kvm.halt_poll_ns=200000` przy zegarze 1000 Hz Virtual Desktop. | Przejście na sprzętowy **Intel Speed Shift HWP** (`powersave` + `balance_performance`) i `halt_poll_ns=40000` → spadek do **~43°C** bez utraty FPS. |
| Spam w `dmesg` co 0.3 s o bindowaniu `nvidia` podczas pracy VM | Monitor Systemowy KDE odpytuje `/dev/nvidiactl`, wymuszając auto-ładowanie modułu `nvidia`. | Tymczasowa blokada `/run/modprobe.d/win11-vr-block-nvidia.conf` na czas działania VM, usuwana przy zamknięciu. |
| Kompilacja CUDA `nvcc` odrzuca GCC 16 na Fedorze 45 | `host_config.h` i frontend `cudafe++` w CUDA 12.8/13.x nie obsługują jeszcze składni nagłówków GCC 16. | Kompilacja `llama.cpp` w wieloetapowym kontenerze Podmana (`gcc-14` + `nvcc 12.8`) z uruchomieniem przez bezstratny mostek CDI. |
| `CUDA error: out of memory` przy 2. zapytaniu Qwen4 | Przy `N_CPU_MOE=23` zostawało tylko 560 MiB wolnego VRAM — za mało dla dynamicznej puli `ggml_cuda_pool_vmm` przy generowaniu tytułu czatu. | Ustawienie **`N_CPU_MOE=25`** (zostawia ~1.5 GiB bezpiecznego bufora roboczego CUDA przy zachowaniu ~60 tok/s i okna 128k). |

---

## 7. Gdy coś przestanie działać po aktualizacjach lub pracy innych narzędzi

Wystarczą dwie komendy — najpierw **audyt**, potem **naprawa**. Oba narzędzia nie wymagają
znajomości systemu: wypisują po polsku, co jest zepsute, dlaczego i czym to naprawić.

### Krok 1: Audyt — „co się zmieniło i co jest nie tak?" (tylko odczyt)

```bash
sudo ./scripts/04_diagnostyka.sh              # pełny audyt + porównanie z zapisanym wzorcem
sudo ./scripts/04_diagnostyka.sh --zapisz     # zapisz OBECNY (działający) stan jako wzorzec
```

Co sprawdza (kilkadziesiąt kontroli, każda z werdyktem `OK / UWAGA / BŁĄD` i podpowiedzią naprawy):

| Obszar | Przykładowe wykrywane problemy |
|---|---|
| Jądro / IOMMU / KVM | zgubione `intel_iommu=on iommu=pt`, brak grup IOMMU, brak `/dev/kvm`, nowe jądro bez modułu `nvidia` (akmod się nie zbudował) |
| RTX 4080 | karta uwięziona na `vfio-pci` po crashu VM, brak sterownika `nvidia`, **Resizable BAR wyłączone** (typowa przyczyna zwiech Windows), błąd `nvidia-smi`, Xid = usterka sprzętowa |
| Definicja VM (XML) | zmieniony adres PCI karty, brak `<rom bar='off'/>`, brak `maxphysaddr limit=39`, brak okna MMIO 64 GB, **evdev wskazujący nieistniejącą klawiaturę/mysz** (VM nie wystartuje), nieistniejące ISO, zły mostek, brak TPM |
| Hook libvirt | brak/niepoprawna składnia/nieaktualne mechanizmy + **diff względem wzorca z repozytorium** (`scripts/02_instaluj_win11_vr.sh`) |
| Dyski | C: zamontowane w Fedorze, wyciek HugePages po crashu, pozostały `/dev/mapper/win11_p5_disk`, błędy nośnika NVMe (SMART) |
| Sieć | brak mostka `br0`, brak portu w mostku, włączone STP, zamknięty `kdeconnect` |
| **USB** | **HUB-y w torze, błędy `-71/-110` i `over-current` w dmesg (uszkodzony hub/kabel/port)**, zmienione porty klawiatury/myszy, autosuspend, pad Xbox |
| Looking Glass | zły właściciel/ACL/kontekst SELinux `/dev/shm/looking-glass`, brak `F12` w `client.ini` |
| Co się zmieniło | `rpm --last`, historia DNF, daty i `sha256` plików konfiguracyjnych, **diff względem zapisanego wzorca** |

Raport trafia na ekran **i** do pliku `~/win11-vr-diagnostyka-<data>.txt`
(skrót: `~/win11-vr-diagnostyka-ostatnia.txt`).

### Krok 2: Naprawa — przywrócenie znanego, działającego stanu

```bash
sudo ./scripts/05_napraw.sh --dry-run     # PLAN: pokaż co zostałoby zmienione (nic nie rusza)
sudo ./scripts/05_napraw.sh               # wykonaj naprawę (pyta o zgodę przed każdym krokiem)
sudo ./scripts/05_napraw.sh --tak         # wykonaj bez pytań
sudo ./scripts/05_napraw.sh --usb         # + wyłącz autosuspend USB (gdy pada/gogle „giną”)
sudo ./scripts/05_napraw.sh --reset-usb   # + reset kontrolerów xHCI (klawiatura zniknie na ~2 s)
sudo ./scripts/05_napraw.sh --jadro       # + dopisz intel_iommu=on iommu=pt (wymaga restartu)
```

Co robi:

1. **Sprząta pozostałości po niedomkniętej VM** — zwalnia 40 GB HugePages, odbija `vfio-pci` → `nvidia`,
   usuwa `/dev/mapper/win11_p5_disk`, urządzenia `loop` i blokadę modułu `nvidia`
   (dzięki temu RTX 4080 i 64 GB RAM wracają do Fedory, a Qwen4 znów działa).
2. **Odtwarza hook `/etc/libvirt/hooks/qemu` i `/usr/local/bin/win11-vr` bezpośrednio z repozytorium**
   (skrypt 02 jest jedynym źródłem prawdy — jeśli ktoś je nadpisał, wracają w wersji oryginalnej).
3. **Odtwarza pliki hosta**: `modprobe.d` (nouveau/modeset/ignore_msrs), regułę udev dysków, `tmpfiles`,
   uprawnienia i kontekst SELinux `/dev/shm/looking-glass`, `sysctl` mostka, `KWIN_DRM_DEVICES` na Intel iGPU,
   `client.ini` Looking Glass (klawisz `F12`), usługę `kdeconnect` w firewalld.
   Dodatkowo **komentuje obce wpisy `blacklist nvidia`**, które blokują CUDA.
4. **Naprawia XML maszyny**: adresy PCI karty (gdy karta zmieniła slot), `<rom bar='off'/>`,
   `maxphysaddr=39`, okno MMIO 64 GB pod ReBAR, **evdev z aktualnie podłączonej klawiatury/myszy**,
   dyski (C:, D:, odpięcie nieistniejących ISO), mostek, HugePages, przypięcie vCPU do rdzeni.
   Przed zapisem robi `virsh define --validate` i kopię poprzedniego XML.
5. **Odtwarza mostek `br0`** (z automatycznym rollbackiem, jeśli po zmianie nie ma internetu).
6. Opcjonalnie **stabilizuje USB** (`--usb`, `--reset-usb`).

Każda zmiana jest kopiowana do `/var/backups/win11-vr-naprawa-<data>/`, a cały przebieg logowany do
`/var/log/win11-vr/naprawa-<data>.log`. Skrypt jest **idempotentny** — można go uruchamiać wielokrotnie,
a gdy VM działa, automatycznie pomija kroki, które wymagają wyłączonego Windowsa.

### Krok 3: Potwierdzenie

```bash
sudo ./scripts/04_diagnostyka.sh     # sekcja 12 pokaże, co jeszcze różni się od wzorca
win11-vr start
```
