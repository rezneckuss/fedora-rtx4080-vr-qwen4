#!/usr/bin/env bash
# ==============================================================================
# instaluj_qwen4.sh — Lokalny Qwen4-35B-A3B (CUDA SM89 + MoE + MTP + OpenCode)
# Przygotowany specjalnie dla:
#   - Fedora 45 KDE Wayland (Kernel 7.3.x, sterownik NVIDIA 620.x / CUDA 13.5)
#   - Intel Core i9-13900K (AVX-VNNI + 64 GB DDR5 RAM)
#   - NVIDIA GeForce RTX 4080 16 GB VRAM (współdzielona dynamicznie z win11-vr!)
# ==============================================================================

set -euo pipefail

C_RESET='\033[0m'
C_BOLD='\033[1m'
C_GREEN='\033[1;32m'
C_YELLOW='\033[1;33m'
C_RED='\033[1;31m'
C_CYAN='\033[1;36m'

info()  { echo -e "${C_CYAN}[INFO]${C_RESET} $*"; }
ok()    { echo -e "${C_GREEN}[OK]${C_RESET} $*"; }
warn()  { echo -e "${C_YELLOW}[UWAGA]${C_RESET} $*"; }
err()   { echo -e "${C_RED}[BŁĄD]${C_RESET} $*" >&2; }

baner() {
    echo ""
    echo -e "${C_BOLD}${C_CYAN}==========================================================================${C_RESET}"
    echo -e "${C_BOLD} $*${C_RESET}"
    echo -e "${C_BOLD}${C_CYAN}==========================================================================${C_RESET}"
}

pytaj_krok() {
    local prompt="$1"
    local odp=""
    echo ""
    read -r -p "$(echo -e "${C_YELLOW}>>> ${prompt} [T/n]: ${C_RESET}")" odp
    odp="${odp:-T}"
    case "$odp" in
        [TtYy]* ) return 0 ;;
        * ) warn "Pominięto ten etap na życzenie użytkownika."; return 1 ;;
    esac
}

if [ "$(id -u)" -ne 0 ]; then
    err "Uruchom ten skrypt z uprawnieniami root: sudo bash $0"
    exit 1
fi

REAL_USER="${SUDO_USER:-admin}"
REAL_UID="$(id -u "$REAL_USER")"
REAL_GID="$(id -g "$REAL_USER")"
REAL_HOME="$(getent passwd "$REAL_USER" | cut -d: -f6)"

IMAGE_NAME="localhost/qwen4-llama-cuda:sm89"
CONTAINER_NAME="qwen4-server"
AI_DIR="${REAL_HOME}/Modele_AI"
HF_CACHE_DIR="${AI_DIR}/hf-cache"
SRC_DIR="${AI_DIR}/llama.cpp-src"
CONF_DIR="${REAL_HOME}/.config/qwen4"
CONF_FILE="${CONF_DIR}/qwen4.env"

run_as_user() {
    runuser -u "$REAL_USER" -- env HOME="$REAL_HOME" XDG_RUNTIME_DIR="/run/user/${REAL_UID}" "$@"
}

baner "WSTĘPNA KONTROLA KARTY RTX 4080 W FEDORZE"

VM_STATE="$(LC_ALL=C virsh domstate win11-vr 2>/dev/null | tr -d '\r' || echo 'shut off')"
if [ "$VM_STATE" = "running" ]; then
    err "Maszyna 'win11-vr' jest obecnie uruchomiona i trzyma kartę RTX 4080."
    err "Zamknij najpierw Windows 11 (win11-vr stop), a następnie uruchom ten skrypt ponownie."
    exit 1
fi

if ! nvidia-smi >/dev/null 2>&1; then
    err "Polecenie 'nvidia-smi' nie widzi karty RTX 4080! Sprawdź: sudo win11-vr napraw-gpu"
    exit 1
fi

GPU_INFO="$(nvidia-smi --query-gpu=name,memory.total,driver_version --format=csv,noheader | head -n1)"
FREE_DISK_GB="$(df -BG "$REAL_HOME" | awk 'NR==2 {gsub("G","",$4); print $4}')"
ok "Wykryto GPU na hoście: ${GPU_INFO}"
ok "Użytkownik docelowy: ${REAL_USER} (${REAL_HOME}), wolne miejsce na dysku: ${FREE_DISK_GB} GiB"

if [ "${FREE_DISK_GB:-0}" -lt 45 ]; then
    warn "Masz mniej niż 45 GiB wolnego miejsca (${FREE_DISK_GB} GiB). Wagi 4-bit + obraz kontenera potrzebują ok. 38–42 GiB."
fi

# ==============================================================================
# ETAP 1: NVIDIA CONTAINER TOOLKIT (CDI DLA PODMANA — BEZ RUSZANIA STEROWNIKA!)
# ==============================================================================
baner "ETAP 1/5: Konfiguracja dostępu GPU dla Podmana (NVIDIA Container Toolkit CDI)"
info "Ten etap instaluje wyłącznie mostek CDI dla Podmana (nie modyfikuje sterownika akmod-nvidia 620.x)."

if pytaj_krok "Zainstalować nvidia-container-toolkit i wygenerować profil CDI dla RTX 4080?"; then
    if ! command -v nvidia-ctk >/dev/null 2>&1; then
        curl -fsSL https://nvidia.github.io/libnvidia-container/stable/rpm/nvidia-container-toolkit.repo \
            -o /etc/yum.repos.d/nvidia-container-toolkit.repo
        dnf install -y nvidia-container-toolkit podman git curl jq
    else
        ok "nvidia-ctk jest już zainstalowany ($(nvidia-ctk --version | head -n1))."
    fi

    # Uprawnienia SELinux dla kontenerów korzystających z urządzeń /dev/nvidia*
    setsebool -P container_use_devices true || true
    usermod -aG video,render "$REAL_USER" || true

    mkdir -p /etc/cdi
    nvidia-ctk cdi generate --output=/etc/cdi/nvidia.yaml
    chmod 0644 /etc/cdi/nvidia.yaml
    systemctl enable --now nvidia-cdi-refresh.path nvidia-cdi-refresh.service 2>/dev/null || true

    info "Weryfikacja widoczności RTX 4080 wewnątrz bezrootowego Podmana użytkownika ${REAL_USER}..."
    run_as_user podman run --rm --device nvidia.com/gpu=all --security-opt=label=disable \
        registry.fedoraproject.org/fedora-minimal:latest nvidia-smi -L
    ok "Podman bezbłędnie widzi kartę RTX 4080 przez CDI!"
fi

# ==============================================================================
# ETAP 2: KOMPILACJA NAJNOWSZEGO LLAMA.CPP POD RTX 4080 (SM 89) + i9-13900K
# ==============================================================================
baner "ETAP 2/5: Kompilacja najnowszego llama.cpp (CUDA SM89 + i9-13900K AVX-VNNI + WebUI)"
info "Budujemy lokalny obraz '${IMAGE_NAME}' z najnowszego kodu ggml-org/llama.cpp:"
info "  - Pełna obsługa architektury Qwen4 MoE, n-gram Engram, obrazów (Vision) i MTP"
info "  - Kompilacja wyłącznie pod architekturę Ada Lovelace (SM 89 = RTX 4080) -> szybki build (~2 min)"
info "  - Natywne instrukcje i9-13900K (-DGGML_NATIVE=ON) przyśpieszające ekspertów MoE w DDR5"
info "  - Izolacja w kontenerze omija konflikt GCC 16 w Fedorze 45 i nie zaśmieca systemu"

if pytaj_krok "Pobrać najnowsze źródła llama.cpp i skompilować obraz CUDA pod RTX 4080?"; then
    install -d -m 0755 -o "$REAL_USER" -g "$REAL_GID" "$AI_DIR" "$HF_CACHE_DIR" "$CONF_DIR"

    if [ -d "${SRC_DIR}/.git" ]; then
        info "Aktualizacja istniejącego repozytorium ${SRC_DIR}..."
        run_as_user git -C "$SRC_DIR" fetch --depth 1 origin master
        run_as_user git -C "$SRC_DIR" reset --hard FETCH_HEAD
    else
        rm -rf "$SRC_DIR"
        info "Klonowanie najnowszego ggml-org/llama.cpp..."
        run_as_user git clone --depth 1 https://github.com/ggml-org/llama.cpp.git "$SRC_DIR"
    fi

    COMMIT_REV="$(run_as_user git -C "$SRC_DIR" rev-parse --short HEAD)"
    info "Wersja źródeł llama.cpp: commit ${COMMIT_REV}"

    cat > "${SRC_DIR}/Containerfile.qwen4" <<'CFEOF'
FROM docker.io/node:24 AS web
WORKDIR /src
COPY ui /src/ui
RUN mkdir -p /webui_dist && \
    if [ -f /src/ui/apps/chat/package.json ]; then \
        cd /src/ui/apps/chat && npm ci && npm run build && cp -r dist/* /webui_dist/ ; \
    fi

FROM docker.io/nvidia/cuda:12.8.1-devel-ubuntu24.04 AS build
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && \
    apt-get install -y --no-install-recommends \
        gcc-14 g++-14 build-essential cmake ninja-build pkg-config \
        python3 git libssl-dev libcurl4-openssl-dev libgomp1 ca-certificates && \
    rm -rf /var/lib/apt/lists/*

ENV CC=gcc-14 CXX=g++-14 CUDAHOSTCXX=g++-14

WORKDIR /app
COPY . /app
COPY --from=web /webui_dist /webui_dist
RUN if [ -n "$(ls -A /webui_dist 2>/dev/null)" ]; then \
        mkdir -p /app/ui/apps/chat/dist && cp -r /webui_dist/* /app/ui/apps/chat/dist/ ; \
    fi

RUN cmake -B build -G Ninja \
        -DCMAKE_BUILD_TYPE=Release \
        -DGGML_CUDA=ON \
        -DCMAKE_CUDA_ARCHITECTURES=89 \
        -DGGML_NATIVE=ON \
        -DGGML_CUDA_FA_ALL_QUANTS=ON \
        -DLLAMA_BUILD_TESTS=OFF \
        -DLLAMA_BUILD_EXAMPLES=OFF \
        -DCMAKE_EXE_LINKER_FLAGS="-Wl,--allow-shlib-undefined" && \
    cmake --build build --config Release --target llama-server llama-cli -j"$(nproc)" && \
    mkdir -p /out && \
    find build -name "*.so*" -exec cp -P {} /out/ \; && \
    cp build/bin/llama-server build/bin/llama-cli /out/

FROM docker.io/nvidia/cuda:12.8.1-runtime-ubuntu24.04
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && \
    apt-get install -y --no-install-recommends \
        libgomp1 libssl3t64 libcurl4t64 ca-certificates curl ffmpeg && \
    rm -rf /var/lib/apt/lists/*

ENV LD_LIBRARY_PATH=/app:/usr/local/nvidia/lib64:/usr/local/nvidia/lib:${LD_LIBRARY_PATH}
WORKDIR /app
COPY --from=build /out/ /app/

HEALTHCHECK --interval=30s --timeout=5s CMD curl -fsS http://127.0.0.1:8080/health || exit 1
ENTRYPOINT ["/app/llama-server"]
CFEOF
    chown "${REAL_USER}:${REAL_GID}" "${SRC_DIR}/Containerfile.qwen4"

    info "Rozpoczynanie kompilacji w Podmanie (wykorzysta wszystkie rdzenie i9-13900K)..."
    run_as_user podman build \
        --format docker \
        --layers=true \
        -t "$IMAGE_NAME" \
        -f "${SRC_DIR}/Containerfile.qwen4" \
        "$SRC_DIR"

    ok "Obraz '${IMAGE_NAME}' został pomyślnie zbudowany!"
fi

# ==============================================================================
# ETAP 3: WYBÓR I POBRANIE 4-BITOWYCH WAG QWEN4-35B-A3B
# ==============================================================================
baner "ETAP 3/5: Wybór wariantu 4-bit Qwen4-35B-A3B i pobranie wag z Hugging Face"
cat <<'MODEOF'
Dostępne sprawdzone wydania 4-bitowe pod Twój zestaw (RTX 4080 16 GB VRAM + 64 GB DDR5):

  [1] unsloth/Qwen4-35B-A3B-GGUF:UD-IQ4_XS  (~32 GB na dysku) — SUGEROWANE NA 16 GB VRAM
      Dynamiczna kwantyzacja 4-bit Unsloth v3.1 z wbudowaną głowicą MTP (przyśpieszenie ~1.4x)
      i projektorem wizji. Zajmuje ~2 GB mniej w pamięci od Q4_K_M, dzięki czemu więcej warstw
      ekspertów MoE mieści się bezpośrednio w szybkim VRAM karty RTX 4080 (--n-cpu-moe 20).

  [2] abacusai/Qwen4-35B-A3B-GGUF:Q4_K_M    (~36 GB na dysku) — MAKSYMALNA PRECYZJA 4-BIT
      Pełny wariant Q4_K_M zachowujący bramki Gated DeltaNet (hc_*, ssm_*) w pełnym BF16
      oraz dedykowana głowica MTP (przetestowane 20/20 wywołań narzędzi pod agentów kodu;
      wymaga trzymania ok. 24 warstw ekspertów w DDR5: --n-cpu-moe 24).
MODEOF

echo ""
read -r -p "Wybierz wariant modelu [1/2, domyślnie 1]: " MODEL_CHOICE
MODEL_CHOICE="${MODEL_CHOICE:-1}"

if [ "$MODEL_CHOICE" = "2" ]; then
    HF_SPEC="abacusai/Qwen4-35B-A3B-GGUF:Q4_K_M"
    DEFAULT_CPU_MOE="29"
else
    HF_SPEC="unsloth/Qwen4-35B-A3B-GGUF:UD-IQ4_XS"
    DEFAULT_CPU_MOE="25"
fi

cat > "$CONF_FILE" <<EOF
# Konfiguracja lokalnego serwera Qwen4-35B-A3B (RTX 4080 16 GB + 64 GB DDR5)
# Możesz edytować ten plik w dowolnym momencie, a następnie wpisać: qwen4 restart

HF_MODEL="${HF_SPEC}"
MODEL_ALIAS="qwen4-35b-a3b"
PORT="8080"
BIND_HOST="127.0.0.1"

# Ile z 40 warstw ekspertów MoE trzymać w pamięci DDR5 RAM (reszta + cała uwaga idzie do 16 GB VRAM RTX 4080).
# Wskazówka:
#   - Jeśli po starcie 'qwen4 status' pokazuje >2.2 GB wolnego VRAM na RTX 4080, zmniejsz o 2 (będzie jeszcze szybciej!).
#   - Jeśli brakuje pamięci CUDA (OOM), zwiększ o 2.
N_CPU_MOE="${DEFAULT_CPU_MOE}"

# Okno kontekstu (dzięki architekturze Gated DeltaNet w Qwen4 aż 131072 tokenów = 128k zajmuje tylko ~1.6 GB VRAM!)
CTX_SIZE="131072"

# Wątki CPU dla ekspertów MoE w pamięci DDR5 (16 fizycznych rdzeni bez narzutu Hyper-Threadingu)
THREADS="16"
THREADS_BATCH="24"

# Dopalacz Multi-Token Prediction (1 = włączony, do ~1.4-1.6x więcej tokenów/s; 0 = wyłączony, oszczędza ~1 GB VRAM)
ENABLE_MTP="1"
MTP_DRAFT_MAX="2"

# Obsługa obrazów / zrzutów ekranu w OpenCode i WebUI (1 = włączona, ~0.9 GB VRAM; 0 = tylko tekst, szybszy o ~2 warstwy GPU)
ENABLE_VISION="1"

# Domyślny tryb myślenia: "high" (głęboka analiza pod kod), "low" (krótkie myślenie), "off" (błyskawiczny bez myślenia)
REASONING_EFFORT="high"
EOF
chown "${REAL_USER}:${REAL_GID}" "$CONF_FILE"
ok "Zapisano konfigurację w ${CONF_FILE} (wybrano: ${HF_SPEC}, N_CPU_MOE=${DEFAULT_CPU_MOE})."

if pytaj_krok "Pobrać teraz wagi modelu ${HF_SPEC} (~32–36 GB, z widocznym paskiem postępu) i przetestować na RTX 4080?"; then
    info "Pobieranie wag do ${HF_CACHE_DIR} oraz testowe uruchomienie na RTX 4080..."
    run_as_user podman rm -f qwen4-prefetch >/dev/null 2>&1 || true

    MTP_PREFETCH_ARGS=()
    if [ "$MODEL_CHOICE" = "2" ]; then
        MTP_PREFETCH_ARGS=(--spec-type draft-mtp --spec-draft-n-max 2)
    fi

    # Uruchomienie w tle + podgląd logów na żywo, aby był widoczny dokładny pasek pobierania % i MB/s
    run_as_user podman run -d --name qwen4-prefetch \
        --device nvidia.com/gpu=all \
        --security-opt=label=disable \
        --ipc=host \
        --ulimit memlock=-1:-1 \
        -p "127.0.0.1:18080:8080" \
        -e LLAMA_CACHE="/models" \
        -v "${HF_CACHE_DIR}:/models:Z" \
        "$IMAGE_NAME" \
        -hf "$HF_SPEC" \
        --alias "qwen4-test" \
        --host 0.0.0.0 --port 8080 \
        -ngl 99 --n-cpu-moe "$DEFAULT_CPU_MOE" \
        --load-mode mmap --lazy-mode on -ot "per_layer_token_embd=CPU" \
        -fa on -ctk q8_0 -ctv q8_0 -c 16384 \
        --parallel 1 --jinja \
        "${MTP_PREFETCH_ARGS[@]}" >/dev/null

    # Strumieniowanie logów pobierania i ładowania CUDA aż serwer zgłosi gotowość (/health = 200)
    run_as_user podman logs -f qwen4-prefetch &
    LOG_PID=$!

    PREFETCH_OK=0
    while run_as_user podman ps --format '{{.Names}}' | grep -qx "qwen4-prefetch"; do
        if curl -fsS "http://127.0.0.1:18080/health" >/dev/null 2>&1; then
            PREFETCH_OK=1
            break
        fi
        sleep 2
    done

    kill "$LOG_PID" >/dev/null 2>&1 || true
    wait "$LOG_PID" 2>/dev/null || true

    if [ "$PREFETCH_OK" -eq 1 ]; then
        echo ""
        ok "Model załadowany na RTX 4080! Wysyłanie krótkiego zapytania testowego..."
        RESP="$(curl -fsS http://127.0.0.1:18080/v1/chat/completions \
            -H "Content-Type: application/json" \
            -d '{"model":"qwen4-test","messages":[{"role":"user","content":"Odpowiedz jednym krótkim zdaniem po polsku: potwierdź, że działasz lokalnie."}],"max_tokens":128,"chat_template_kwargs":{"enable_thinking":false,"reasoning_effort":"off"}}' \
            | jq -r '.choices[0].message.content // empty' 2>/dev/null || true)"
        [ -n "$RESP" ] && echo -e "${C_GREEN}Odpowiedź Qwen4:${C_RESET} ${RESP}"
        info "Zajętość VRAM podczas testu: $(nvidia-smi --query-gpu=memory.used,memory.total --format=csv,noheader)"
        run_as_user podman stop -t 5 qwen4-prefetch >/dev/null 2>&1 || true
        run_as_user podman rm -f qwen4-prefetch >/dev/null 2>&1 || true
        ok "Wagi zapisane na stałe w ${HF_CACHE_DIR} — kolejne uruchomienia zajmą tylko kilka sekund!"
    else
        err "Kontener testowy zakończył się przedwcześnie. Sprawdź logi powyżej (np. brak miejsca lub zbyt małe N_CPU_MOE)."
        run_as_user podman rm -f qwen4-prefetch >/dev/null 2>&1 || true
        exit 1
    fi
fi

# ==============================================================================
# ETAP 4: KOMENDA 'qwen4' ORAZ AUTOMATYCZNA INTEGRACJA Z HOOKIEM 'win11-vr'
# ==============================================================================
baner "ETAP 4/5: Narzędzie sterujące 'qwen4' i bezkolizyjne przełączanie z 'win11-vr'"

if pytaj_krok "Zainstalować komendę '/usr/local/bin/qwen4' i spiąć ją z hookiem maszyny VR?"; then
    cat > /usr/local/bin/qwen4 <<'QEOF'
#!/usr/bin/env bash
set -euo pipefail

IMAGE_NAME="localhost/qwen4-llama-cuda:sm89"
CONTAINER_NAME="qwen4-server"
CONF_FILE="${HOME}/.config/qwen4/qwen4.env"
HF_CACHE_DIR="${HOME}/Modele_AI/hf-cache"

if [ "$(id -u)" -eq 0 ]; then
    echo "[UWAGA] Uruchamiaj polecenie 'qwen4' jako zwykły użytkownik (bez sudo)!" >&2
    exit 1
fi

if [ ! -f "$CONF_FILE" ]; then
    echo "[BŁĄD] Brak pliku konfiguracyjnego: $CONF_FILE" >&2
    exit 1
fi

# shellcheck disable=SC1090
source "$CONF_FILE"

start_server() {
    local mode="${1:-$REASONING_EFFORT}"

    local vm_state
    vm_state="$(LC_ALL=C virsh -c qemu:///system domstate win11-vr 2>/dev/null | tr -d '\r' || echo 'shut off')"
    if [ "$vm_state" = "running" ]; then
        echo "[BŁĄD] Maszyna Windows 11 VR jest obecnie włączona i używa karty RTX 4080!"
        echo "       Zamknij najpierw Windowsa ('win11-vr stop'), a potem wpisz 'qwen4 start'."
        exit 1
    fi

    if ! nvidia-smi >/dev/null 2>&1; then
        echo "[BŁĄD] Karta RTX 4080 nie jest jeszcze podpięta pod sterownik nvidia."
        echo "       Wykonaj: sudo win11-vr napraw-gpu"
        exit 1
    fi

    podman rm -f "$CONTAINER_NAME" >/dev/null 2>&1 || true
    mkdir -p "$HF_CACHE_DIR"

    local EXTRA_ARGS=()
    if [ "${ENABLE_MTP:-1}" = "1" ]; then
        EXTRA_ARGS+=(--spec-type draft-mtp --spec-draft-n-max "${MTP_DRAFT_MAX:-2}")
    fi
    if [ "${ENABLE_VISION:-1}" = "0" ]; then
        EXTRA_ARGS+=(--no-mmproj)
    fi

    if [ "$mode" = "off" ]; then
        EXTRA_ARGS+=(
            --temp 0.7 --top-p 0.80 --top-k 20 --min-p 0.0 --presence-penalty 1.5
            --reasoning-budget 0
            --chat-template-kwargs '{"enable_thinking":false,"reasoning_effort":"off"}'
        )
        echo "Uruchamianie Qwen4-35B-A3B w trybie SZYBKIM (bez bloku myślenia)..."
    elif [ "$mode" = "low" ]; then
        EXTRA_ARGS+=(
            --temp 1.0 --top-p 0.95 --top-k 20 --min-p 0.0
            --chat-template-kwargs '{"reasoning_effort":"low"}'
        )
        echo "Uruchamianie Qwen4-35B-A3B w trybie LEKKIEGO MYŚLENIA (reasoning_effort=low)..."
    else
        EXTRA_ARGS+=(
            --temp 1.0 --top-p 0.95 --top-k 20 --min-p 0.0
            --chat-template-kwargs "{\"reasoning_effort\":\"${mode}\"}"
        )
        echo "Uruchamianie Qwen4-35B-A3B w trybie GŁĘBOKIEGO ROZUMOWANIA (reasoning_effort=${mode})..."
    fi

    podman run -d \
        --name "$CONTAINER_NAME" \
        --device nvidia.com/gpu=all \
        --security-opt=label=disable \
        --ipc=host \
        --ulimit memlock=-1:-1 \
        -p "${BIND_HOST}:${PORT}:8080" \
        -e LLAMA_CACHE="/models" \
        -v "${HF_CACHE_DIR}:/models:Z" \
        "$IMAGE_NAME" \
        -hf "$HF_MODEL" \
        --alias "$MODEL_ALIAS" \
        --host 0.0.0.0 \
        --port 8080 \
        -ngl 99 \
        --n-cpu-moe "$N_CPU_MOE" \
        --load-mode mmap \
        --lazy-mode on \
        -ot "per_layer_token_embd=CPU" \
        -fa on \
        -ctk q8_0 -ctv q8_0 \
        -c "$CTX_SIZE" \
        --parallel 1 \
        -b 2048 -ub 2048 \
        -t "$THREADS" -tb "$THREADS_BATCH" \
        --jinja \
        "${EXTRA_ARGS[@]}" >/dev/null

    printf "Ładowanie modelu do 16 GB VRAM RTX 4080 + DDR5 RAM "
    for _ in $(seq 1 180); do
        if ! podman ps --format '{{.Names}}' | grep -qx "$CONTAINER_NAME"; then
            echo ""
            echo "[BŁĄD] Kontener zakończył pracę podczas startu! Sprawdź przyczynę poniżej:"
            podman logs --tail 35 "$CONTAINER_NAME" || true
            echo ""
            echo "Wskazówka: jeśli widzisz błąd 'out of memory', zwiększ N_CPU_MOE o 2 w pliku $CONF_FILE"
            exit 1
        fi
        if curl -fsS "http://${BIND_HOST}:${PORT}/health" >/dev/null 2>&1; then
            echo " [GOTOWE!]"
            echo ""
            echo "  - Czat WWW w przeglądarce : http://${BIND_HOST}:${PORT}"
            echo "  - Endpoint dla OpenCode   : http://${BIND_HOST}:${PORT}/v1  (model: llamacpp/${MODEL_ALIAS})"
            echo "  - Użycie VRAM RTX 4080    : $(nvidia-smi --query-gpu=memory.used,memory.total --format=csv,noheader)"
            return 0
        fi
        printf "."
        sleep 1
    done
    echo ""
    echo "[UWAGA] Serwer nadal się ładuje lub pobiera brakujące pliki — podejrzyj postęp przez: qwen4 logs"
}

cmd="${1:-help}"
case "$cmd" in
    start|think)
        start_server "${2:-$REASONING_EFFORT}"
        ;;
    fast)
        start_server "off"
        ;;
    low)
        start_server "low"
        ;;
    stop)
        echo "Zatrzymywanie Qwen4 i zwalnianie 16 GB VRAM karty RTX 4080..."
        podman stop -t 5 "$CONTAINER_NAME" >/dev/null 2>&1 || true
        podman rm -f "$CONTAINER_NAME" >/dev/null 2>&1 || true
        echo "[OK] Zatrzymano. Aktualny VRAM: $(nvidia-smi --query-gpu=memory.used,memory.total --format=csv,noheader 2>/dev/null || echo 'brak')"
        ;;
    restart)
        "$0" stop
        start_server "${2:-$REASONING_EFFORT}"
        ;;
    status)
        echo "=== STATUS SERWERA QWEN4 ==="
        if podman ps --format '{{.Names}} ({{.Status}})' | grep -q "^${CONTAINER_NAME} "; then
            podman ps --filter "name=^${CONTAINER_NAME}$" --format "Kontener : {{.Names}} — {{.Status}}"
            curl -fsS "http://${BIND_HOST}:${PORT}/health" && echo "" || echo "Health   : ładowanie..."
        else
            echo "Kontener : wyłączony"
        fi
        echo "Konfig   : ${CONF_FILE} (model: ${HF_MODEL}, N_CPU_MOE=${N_CPU_MOE}, CTX=${CTX_SIZE})"
        echo "RTX 4080 : $(nvidia-smi --query-gpu=name,temperature.gpu,memory.used,memory.total --format=csv,noheader 2>/dev/null || echo 'przypięta do Windows VR (vfio-pci)')"
        ;;
    logs)
        exec podman logs -f "$CONTAINER_NAME"
        ;;
    *)
        echo "Użycie polecenia qwen4:"
        echo "  qwen4 start      - Uruchom Qwen4-35B-A3B w trybie pełnego rozumowania (pod OpenCode i Czat WWW)"
        echo "  qwen4 low        - Uruchom z krótkim myśleniem (reasoning_effort=low — szybsza odpowiedź)"
        echo "  qwen4 fast       - Uruchom w trybie natychmiastowym bez myślenia (reasoning_effort=off)"
        echo "  qwen4 stop       - Zatrzymaj serwer i zwolnij cały VRAM/RAM"
        echo "  qwen4 restart    - Przeładuj serwer po zmianie pliku ~/.config/qwen4/qwen4.env"
        echo "  qwen4 status     - Sprawdź stan serwera i zajętość pamięci VRAM na RTX 4080"
        echo "  qwen4 logs       - Pokaż na żywo logi silnika i prędkość tokenów/s"
        ;;
esac
QEOF
    chmod 0755 /usr/local/bin/qwen4
    ok "Zainstalowano komendę '/usr/local/bin/qwen4'."

    # Integracja z /etc/libvirt/hooks/qemu: automatyczne zatrzymanie qwen4-server przy starcie Windows VR!
    if [ -f /etc/libvirt/hooks/qemu ]; then
        python3 - /etc/libvirt/hooks/qemu "$REAL_USER" "$REAL_UID" <<'PYHOOK'
import sys

hook_path, real_user, real_uid = sys.argv[1], sys.argv[2], sys.argv[3]
s = open(hook_path, "r", encoding="utf-8").read()

stop_snippet = f"""    # Automatyczne zamknięcie kontenera Qwen4 (Podman) przed przekazaniem RTX 4080 do Windows VR
    runuser -u {real_user} -- env XDG_RUNTIME_DIR=/run/user/{real_uid} podman stop -t 5 qwen4-server >/dev/null 2>&1 || true
    runuser -u {real_user} -- env XDG_RUNTIME_DIR=/run/user/{real_uid} podman rm -f qwen4-server >/dev/null 2>&1 || true
"""

if "qwen4-server" not in s:
    anchor = '    rm -f "$PAUSED_SVC_FILE"'
    if anchor in s:
        s = s.replace(anchor, stop_snippet + anchor, 1)

cdi_snippet = "\n    command -v nvidia-ctk >/dev/null 2>&1 && nvidia-ctk cdi generate --output=/etc/cdi/nvidia.yaml >/dev/null 2>&1 && chmod 0644 /etc/cdi/nvidia.yaml || true"
if "nvidia-ctk cdi generate" not in s:
    anchor2 = '    echo "Karta RTX 4080 i pełne 64 GB RAM zwrócone do Fedory (gotowe pod Qwen4 / CUDA)!"'
    if anchor2 in s:
        s = s.replace(anchor2, cdi_snippet + "\n" + anchor2, 1)

open(hook_path, "w", encoding="utf-8").write(s)
PYHOOK
        ok "Zintegrowano /etc/libvirt/hooks/qemu: 'win11-vr start' automatycznie zamknie Qwen4 przed przejęciem RTX 4080!"
    fi
fi

# ==============================================================================
# ETAP 5: BEZPIECZNE PODPIĘCIE POD OPENCODE (Z KOPIIĄ ZAPASOWĄ ISTNIEJĄCEGO PLIKU!)
# ==============================================================================
baner "ETAP 5/5: Integracja Qwen4-35B-A3B z Twoim środowiskiem OpenCode"

OC_DIR="${REAL_HOME}/.config/opencode"
OC_FILE=""
if [ -f "${OC_DIR}/opencode.json" ]; then
    OC_FILE="${OC_DIR}/opencode.json"
elif [ -f "${OC_DIR}/opencode.jsonc" ]; then
    OC_FILE="${OC_DIR}/opencode.jsonc"
else
    OC_FILE="${OC_DIR}/opencode.json"
fi

OC_VER="$(run_as_user opencode --version 2>/dev/null | head -n1 || echo 'nieznana')"
info "Wykryta wersja OpenCode: ${OC_VER}"
if [ -f "$OC_FILE" ]; then
    info "Znaleziono Twoją obecną konfigurację OpenCode: ${OC_FILE}"
else
    info "Nie znaleziono jeszcze pliku ${OC_FILE} — zostanie utworzony nowy."
fi

if pytaj_krok "Dodać lokalnego dostawcę 'llamacpp/qwen4-35b-a3b' do ${OC_FILE} (z zachowaniem wszystkich Twoich wczorajszych ustawień i kopią .bak)?"; then
    SET_DEFAULT="no"
    echo ""
    read -r -p "Czy ustawić 'llamacpp/qwen4-35b-a3b' od razu jako domyślny model startowy w OpenCode? (Jeśli wybierzesz 'n', Twój obecny domyślny model zostanie bez zmian, a Qwen4 wybierzesz w każdej chwili komendą /models) [T/n]: " DEF_ANS
    DEF_ANS="${DEF_ANS:-T}"
    case "$DEF_ANS" in
        [TtYy]* ) SET_DEFAULT="yes" ;;
    esac

    install -d -m 0755 -o "$REAL_USER" -g "$REAL_GID" "$OC_DIR"
    if [ -f "$OC_FILE" ]; then
        BAK_FILE="${OC_FILE}.bak-$(date +%Y%m%d-%H%M%S)"
        cp -a "$OC_FILE" "$BAK_FILE"
        ok "Utworzono kopię zapasową Twojej wczorajszej konfiguracji: ${BAK_FILE}"
    fi

    python3 - "$OC_FILE" "$OC_VER" "$SET_DEFAULT" <<'PYOC'
import json, os, re, sys

oc_path, oc_ver, set_default = sys.argv[1], sys.argv[2], sys.argv[3]

def strip_jsonc(text: str) -> str:
    # Bezpieczne usunięcie komentarzy // oraz /* */ poza łańcuchami cudzysłowów
    pattern = re.compile(
        r'"(?:\\.|[^"\\])*"|(\/\/[^\n]*|\/\*[\s\S]*?\*\/)',
        re.MULTILINE
    )
    def repl(m):
        return "" if m.group(1) else m.group(0)
    cleaned = pattern.sub(repl, text)
    # Usunięcie wiszących przecinków przed } lub ]
    cleaned = re.sub(r',\s*([}\]])', r'\1', cleaned)
    return cleaned

data = {}
if os.path.exists(oc_path) and os.path.getsize(oc_path) > 0:
    raw = open(oc_path, "r", encoding="utf-8").read()
    data = json.loads(strip_jsonc(raw))

if "$schema" not in data:
    data["$schema"] = "https://opencode.ai/config.json"

# Wykrycie czy plik używa schematu V2 ("providers") czy V1 ("provider" — działa w V1 oraz V2!)
use_v2 = "providers" in data and "provider" not in data

if use_v2:
    providers = data.setdefault("providers", {})
    # Sprawdź jakiego pakietu używają istniejący dostawcy openai-compatible (jeśli są)
    compat_pkg = "@opencode-ai/ai/providers/openai-compatible"
    for pv in providers.values():
        if isinstance(pv, dict) and isinstance(pv.get("package"), str) and "openai-compatible" in pv["package"]:
            compat_pkg = pv["package"]
            break
    providers["llamacpp"] = {
        "name": "Qwen4 Lokalny (RTX 4080 llama.cpp)",
        "package": compat_pkg,
        "settings": {
            "baseURL": "http://127.0.0.1:8080/v1",
            "apiKey": "local"
        },
        "models": {
            "qwen4-35b-a3b": {
                "name": "Qwen4-35B-A3B (Lokalny RTX 4080 + MTP)",
                "capabilities": {
                    "tools": True,
                    "reasoning": True,
                    "input": ["text", "image"],
                    "output": ["text"]
                },
                "limit": {
                    "context": 131072,
                    "output": 32768
                }
            }
        }
    }
else:
    provider = data.setdefault("provider", {})
    provider["llamacpp"] = {
        "npm": "@ai-sdk/openai-compatible",
        "name": "Qwen4 Lokalny (RTX 4080 llama.cpp)",
        "options": {
            "baseURL": "http://127.0.0.1:8080/v1",
            "apiKey": "local"
        },
        "models": {
            "qwen4-35b-a3b": {
                "name": "Qwen4-35B-A3B (Lokalny RTX 4080 + MTP)",
                "tool_call": True,
                "reasoning": True,
                "modalities": {
                    "input": ["text", "image"],
                    "output": ["text"]
                },
                "limit": {
                    "context": 131072,
                    "output": 32768
                }
            }
        }
    }

# Jeśli użytkownik miał ustawioną białą listę enabled_providers, dopisz llamacpp
if isinstance(data.get("enabled_providers"), list) and "llamacpp" not in data["enabled_providers"]:
    data["enabled_providers"].append("llamacpp")

if set_default == "yes" or "model" not in data:
    data["model"] = "llamacpp/qwen4-35b-a3b"

with open(oc_path, "w", encoding="utf-8") as f:
    json.dump(data, f, indent=2, ensure_ascii=False)
    f.write("\n")

print(f"[OK] Zaktualizowano plik {oc_path} (schemat: {'V2 providers' if use_v2 else 'V1/kompatybilny provider'}).")
PYOC
    chown "${REAL_USER}:${REAL_GID}" "$OC_FILE"
fi

baner "GOTOWE! JAK UŻYWAĆ QWEN4 + OPENCODE ORAZ PRZEŁĄCZAĆ SIĘ NA VR?"
cat <<'EOF'
1. Uruchomienie lokalnego Qwen4-35B-A3B na Fedorze (zwykły terminal, bez sudo!):
     qwen4 start          # pełne rozumowanie (najlepsze do pisania kodu i architektury w OpenCode)
     qwen4 low            # krótkie myślenie (szybszy czas reakcji)
     qwen4 fast           # tryb błyskawiczny bez myślenia

2. Praca w OpenCode:
     opencode
   Wewnątrz OpenCode model jest widoczny jako:
     llamacpp/qwen4-35b-a3b   ("Qwen4-35B-A3B (Lokalny RTX 4080 + MTP)")
   Możesz przełączać się między nim a innymi skonfigurowanymi wczoraj modelami komendą: /models
   Dodatkowo pod adresem http://127.0.0.1:8080 masz wygodny czat WWW (obsługuje też wklejanie obrazków!).

3. Strojenie pod pełne wykorzystanie 16 GB VRAM RTX 4080:
   Sprawdź po starcie:
     qwen4 status
   Jeśli widzisz więcej niż ~2.2 GB wolnego VRAM (np. 13200 MiB / 16376 MiB), możesz otworzyć:
     ~/.config/qwen4/qwen4.env
   zmniejszyć N_CPU_MOE np. z 20 na 18 i wpisać 'qwen4 restart' — jeszcze więcej ekspertów wejdzie do VRAM!

4. Bezobsługowe przełączanie na granie w VR:
   Gdy najdzie Cię ochota na VR, wpisz po prostu:
     win11-vr start
   Hook automatycznie zamknie kontener Qwen4, zwolni VRAM/RAM i przekaże RTX 4080 do Windows 11!
   A po zamknięciu Windowsa karta znów wraca do Fedory z 0 MiB zajętego VRAM — gotowa na 'qwen4 start'!
EOF
