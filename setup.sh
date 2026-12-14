#!/usr/bin/env bash
# ==============================================================================
# Wolf Cloud Gaming - Setup Helper Script
# ==============================================================================
# Automatiza a preparação do host (módulos kernel, udev seat9, FUSE, pastas) e
# gera /etc/wolf/cfg/config.toml a partir de config.example.toml + .env local.
#
# Uso:
#   ./setup.sh           # seguro: não sobrescreve /etc/wolf/cfg/config.toml existente
#   ./setup.sh --force   # cria backup timestamped antes de regenerar config.toml
# ==============================================================================

set -euo pipefail

FORCE=false
for arg in "$@"; do
    case "$arg" in
        --force|-f)
            FORCE=true
            ;;
        --help|-h)
            echo "Uso: $0 [--force]"
            echo "  --force, -f  Sobrescreve /etc/wolf/cfg/config.toml, regra udev e sysctl criando backup antes."
            exit 0
            ;;
        *)
            echo "Argumento desconhecido: $arg (use --help)" >&2
            exit 1
            ;;
    esac
done

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="${REPO_DIR}/.env"

echo "=== Wolf Cloud Gaming: Configuração do Ambiente ==="

# 1. Carregar variáveis do .env ou usar fallbacks
if [ -f "$ENV_FILE" ]; then
    echo "-> Carregando variáveis de ${ENV_FILE}..."
    # shellcheck disable=SC1090
    source "$ENV_FILE"
else
    echo "-> Arquivo .env não encontrado. Copiando de .env.example..."
    cp "${REPO_DIR}/.env.example" "$ENV_FILE"
    # shellcheck disable=SC1090
    source "$ENV_FILE"
fi

WOLF_BASE_DIR="${WOLF_BASE_DIR:-$REPO_DIR}"
ROMS_DIR="${ROMS_DIR:-$HOME/roms-gdrive}"
STEAM_LIBRARY_DIR="${STEAM_LIBRARY_DIR:-/mnt/storage/games/steam}"
HEROIC_GAMES_DIR="${HEROIC_GAMES_DIR:-/mnt/storage/games/heroic}"

echo "-> Diretório base (WOLF_BASE_DIR): $WOLF_BASE_DIR"
echo "-> Diretório de ROMs (ROMS_DIR): $ROMS_DIR"
echo "-> Biblioteca Steam (STEAM_LIBRARY_DIR): $STEAM_LIBRARY_DIR"
echo "-> Jogos Heroic (HEROIC_GAMES_DIR): $HEROIC_GAMES_DIR"

# 2. Criar diretórios de perfil, logs e runtime do Wolf antes do Docker subir
echo "-> Garantindo diretórios de perfis, logs e runtime..."
mkdir -p "${WOLF_BASE_DIR}/profiles/default"/{retroarch-cores,retroarch-config,pcsx2-config,es-de-config,waybar-config,icons}
mkdir -p "${WOLF_BASE_DIR}/logs"
sudo mkdir -p /etc/wolf/cfg /etc/wolf/sockets /etc/wolf/shared/umu /etc/wolf/shared/steam-data /etc/wolf/shared/steam-tools /etc/wolf/shared/mesa-cache /etc/wolf/shared/heroic-config /etc/wolf/shared/heroic-prefixes
sudo chown -R "$(id -u):$(id -g)" /etc/wolf/shared 2>/dev/null || true

# 3. Carregar módulos do kernel para gamepad virtual
echo "-> Verificando módulos de kernel uhid e uinput..."
sudo modprobe uhid uinput 2>/dev/null || true
if [ ! -f /etc/modules-load.d/uhid.conf ]; then
    printf 'uhid\nuinput\n' | sudo tee /etc/modules-load.d/uhid.conf >/dev/null || true
fi

# 4. Instalar regra udev persistente para uinput/uhid + isolamento seat9
UDEV_SRC="${REPO_DIR}/85-wolf-virtual-inputs.rules"
UDEV_TARGET="/etc/udev/rules.d/85-wolf-virtual-inputs.rules"
echo "-> Verificando regra udev (${UDEV_TARGET})..."
if [ -f "$UDEV_SRC" ]; then
    if [ ! -f "$UDEV_TARGET" ] || [ "$FORCE" = true ]; then
        if [ -f "$UDEV_TARGET" ]; then
            sudo cp -a "$UDEV_TARGET" "${UDEV_TARGET}.bak.$(date +%Y%m%d-%H%M%S)"
        fi
        sudo cp "$UDEV_SRC" "$UDEV_TARGET"
        sudo udevadm control --reload-rules 2>/dev/null || true
        sudo udevadm trigger 2>/dev/null || true
        echo "-> Regra udev instalada em ${UDEV_TARGET}."
    else
        echo "-> Regra udev já existe em ${UDEV_TARGET} (mantida; use --force para sobrescrever)."
    fi
fi

# 4b. Reservar portas do Wolf no kernel (evita colisão com portas efêmeras de saída 32768..60999)
SYSCTL_SRC="${REPO_DIR}/90-wolf-reserved-ports.conf"
SYSCTL_TARGET="/etc/sysctl.d/90-wolf-reserved-ports.conf"
echo "-> Verificando reserva de portas sysctl (${SYSCTL_TARGET})..."
if [ -f "$SYSCTL_SRC" ]; then
    if [ ! -f "$SYSCTL_TARGET" ] || [ "$FORCE" = true ]; then
        if [ -f "$SYSCTL_TARGET" ]; then
            sudo cp -a "$SYSCTL_TARGET" "${SYSCTL_TARGET}.bak.$(date +%Y%m%d-%H%M%S)"
        fi
        sudo cp "$SYSCTL_SRC" "$SYSCTL_TARGET"
        sudo sysctl -p "$SYSCTL_TARGET" >/dev/null 2>&1 || true
        echo "-> Reserva de portas instalada e aplicada em ${SYSCTL_TARGET}."
    else
        echo "-> Reserva de portas já existe em ${SYSCTL_TARGET} (mantida; use --force para sobrescrever)."
    fi
fi

# 5. FUSE user_allow_other para montagens rclone/NTFS
if [ -f /etc/fuse.conf ] && ! grep -q "^user_allow_other" /etc/fuse.conf; then
    echo "-> Habilitando user_allow_other em /etc/fuse.conf..."
    echo "user_allow_other" | sudo tee -a /etc/fuse.conf >/dev/null || true
fi

# 6. Garantir permissões de execução nos scripts customizados
echo "-> Ajustando permissões de execução dos scripts..."
find "${REPO_DIR}/profiles/default/bin" -type f \( -name "*.sh" -o -name "*.py" -o -name "*.AppImage" -o -name "eden" -o -name "ryujinx*" -o -name "controller-debug" \) -exec chmod +x {} + 2>/dev/null || true

# 7. Gerar /etc/wolf/cfg/config.toml (protegendo [[paired_clients]] existentes)
CONFIG_TARGET="/etc/wolf/cfg/config.toml"
if [ -f "$CONFIG_TARGET" ] && [ "$FORCE" != true ]; then
    echo "-> AVISO: ${CONFIG_TARGET} já existe e foi preservado para proteger seus [[paired_clients]] e mounts locais."
    echo "   Se realmente quiser regenerar a partir de config.example.toml (com backup automático), execute:"
    echo "     $0 --force"
else
    if [ -f "$CONFIG_TARGET" ]; then
        BACKUP_FILE="${CONFIG_TARGET}.bak.$(date +%Y%m%d-%H%M%S)"
        echo "-> Criando backup de segurança em ${BACKUP_FILE}..."
        sudo cp -a "$CONFIG_TARGET" "$BACKUP_FILE"
    fi
    echo "-> Gerando configuração do Wolf em ${CONFIG_TARGET}..."
    sudo cp "${REPO_DIR}/config.example.toml" "$CONFIG_TARGET"
    sudo sed -i "s|/opt/wolf-data|${WOLF_BASE_DIR}|g" "$CONFIG_TARGET"
    sudo sed -i "s|/home/user/roms-gdrive|${ROMS_DIR}|g" "$CONFIG_TARGET"
    sudo sed -i "s|/mnt/storage/games/steam|${STEAM_LIBRARY_DIR}|g" "$CONFIG_TARGET"
    sudo sed -i "s|/mnt/storage/games/heroic|${HEROIC_GAMES_DIR}|g" "$CONFIG_TARGET"
    if [ -n "${BACKUP_FILE:-}" ]; then
        echo "-> LEMBRETE: copie seus blocos [[paired_clients]] do backup ${BACKUP_FILE} de volta para ${CONFIG_TARGET}."
    fi
fi

echo "=== Configuração concluída com sucesso! ==="
echo "Você já pode iniciar o servidor com:"
echo "  docker compose up -d"
echo "Ou configurar o serviço systemd (ajuste User/WorkingDirectory antes):"
echo "  sudo cp wolf.service /etc/systemd/system/ && sudo systemctl daemon-reload && sudo systemctl enable --now wolf"
