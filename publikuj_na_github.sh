#!/usr/bin/env bash
# ==============================================================================
# publikuj_na_github.sh — Jednym poleceniem tworzy nowe repozytorium na Twoim
# koncie GitHub i wypycha tam cały projekt (domyślnie jako PRYWATNE, dopóki
# nie uogólnimy skryptów pod dowolny sprzęt innych użytkowników).
# ==============================================================================

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$REPO_DIR"

if [ "$(id -u)" -eq 0 ]; then
    echo "[UWAGA] Uruchom ten skrypt jako zwykły użytkownik (BEZ sudo!):"
    echo "  bash ./publikuj_na_github.sh"
    exit 1
fi

if ! command -v git >/dev/null 2>&1; then
    echo "[INFO] Instalowanie git..."
    sudo dnf install -y git
fi

if ! command -v gh >/dev/null 2>&1; then
    echo "[INFO] Instalowanie oficjalnego GitHub CLI (gh)..."
    sudo dnf install -y gh
fi

if ! gh auth status >/dev/null 2>&1; then
    echo "======================================================================"
    echo " Logowanie do Twojego konta GitHub w przeglądarce (jednorazowo)"
    echo "======================================================================"
    gh auth login -p https -w
fi

GH_USER="$(gh api user -q .login)"
DEFAULT_NAME="fedora-rtx4080-vr-qwen4"

echo ""
read -r -p "Nazwa nowego repozytorium na GitHubie [${DEFAULT_NAME}]: " REPO_NAME
REPO_NAME="${REPO_NAME:-$DEFAULT_NAME}"

read -r -p "Widoczność repozytorium — [P]rywatne (zalecane na start) czy p[U]bliczne? [P/u]: " VIS_ANS
VIS_FLAG="--private"
case "${VIS_ANS:-P}" in
    [Uu]*) VIS_FLAG="--public" ;;
    *)     VIS_FLAG="--private" ;;
esac

if [ ! -d .git ]; then
    git init -b main
fi

if ! git config user.name >/dev/null 2>&1; then
    git config user.name "$GH_USER"
fi
if ! git config user.email >/dev/null 2>&1; then
    git config user.email "${GH_USER}@users.noreply.github.com"
fi

chmod +x ./uruchom.sh ./publikuj_na_github.sh ./scripts/*.sh 2>/dev/null || true

git add -A
if ! git diff --cached --quiet; then
    git commit -m "Kompletny zestaw Fedora 45: Win11 VR (VFIO + 40GB THP) + Qwen4-35B CUDA + OpenCode + Drugi Mozg"
fi

if git remote get-url origin >/dev/null 2>&1; then
    git push -u origin main
else
    gh repo create "${GH_USER}/${REPO_NAME}" "$VIS_FLAG" \
        --source=. \
        --remote=origin \
        --description "Fedora 45 KDE Wayland: Dynamic RTX 4080 VFIO Windows 11 PCVR (Quest 3) + Local Qwen4-35B-A3B CUDA + OpenCode + Obsidian Second Brain" \
        --push
fi

echo ""
echo "======================================================================"
echo " SUKCES! Twoje repozytorium jest już na GitHubie:"
echo "   https://github.com/${GH_USER}/${REPO_NAME}"
echo ""
echo " Aby pobrać i uruchomić je kiedyś na świeżym systemie:"
echo "   gh repo clone ${GH_USER}/${REPO_NAME}"
echo "   cd ${REPO_NAME} && ./uruchom.sh"
echo "======================================================================"
