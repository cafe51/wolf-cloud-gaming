#!/usr/bin/env bash
# Script de inicialização do gerenciador de janelas e foco para o Steam no Wolf
set -e

echo "[SteamWindowManager] Inicializando configurações de foco e tela cheia..."

# Sincroniza /etc/localtime e /etc/timezone com TZ (pressure-vessel/steamwebhelper leem esses arquivos)
if [ -n "${TZ:-}" ] && [ -f "/usr/share/zoneinfo/${TZ}" ]; then
  ln -snf "/usr/share/zoneinfo/${TZ}" /etc/localtime
  printf '%s\n' "${TZ}" > /etc/timezone
fi

# Garante propriedade do diretório-pai .cache caso o bind mount do Mesa cache seja novo
mkdir -p /home/retro/.cache 2>/dev/null || true
chown retro:retro /home/retro/.cache 2>/dev/null || true

# Garante permissões de execução
chmod +x /usr/local/bin/steam-window-manager.py 2>/dev/null || true

# Inicia o daemon em segundo plano como usuário retro
nohup su - retro -c '
export XDG_RUNTIME_DIR=/run/user/wolf
export SWAYSOCK=/run/user/wolf/sway.socket
python3 /usr/local/bin/steam-window-manager.py
' > /tmp/steam-window-manager.log 2>&1 &
disown

echo "[SteamWindowManager] Daemon iniciado em segundo plano com sucesso."
