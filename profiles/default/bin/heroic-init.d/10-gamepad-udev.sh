#!/usr/bin/env bash
# ==============================================================================
# Init Auxiliar do Container Heroic (/etc/cont-init.d/10-gamepad-udev.sh)
# ==============================================================================
# Executado via `source` pelo /entrypoint.sh (como root, com `set -e` ativo).
# Nota: o isolamento e metadados udev dos controles são responsabilidade
# exclusiva de /etc/cont-init.d/99-isolate-inputs.sh.
# ==============================================================================

# 0. Garantir fuso horário (/etc/localtime e /etc/timezone) e permissão de /home/retro/.config
if [ -n "${TZ:-}" ] && [ -f "/usr/share/zoneinfo/${TZ}" ]; then
  ln -snf "/usr/share/zoneinfo/${TZ}" /etc/localtime
  printf '%s\n' "${TZ}" > /etc/timezone
fi

# (o Docker cria diretórios-pai intermediários como root:root ao montar subpastas como .config/heroic e .cache/mesa_shader_cache_db)
mkdir -p /home/retro/.config/sway /home/retro/.cache
chown "${PUID:-1000}:${PGID:-1000}" /home/retro/.config /home/retro/.config/sway /home/retro/.cache 2>/dev/null || true

# 0.1 Garantir D-Bus de sistema (evita erros de /run/dbus/system_bus_socket no Electron/portal)
if [ ! -S /run/dbus/system_bus_socket ] && command -v service >/dev/null 2>&1; then
  service dbus start >/dev/null 2>&1 || true
fi

# 0.2 Garantir symlink .steam/steam -> .steam/debian-installation para integração Steam/Heroic
# (inclui /home/retro/.steam/steam para STEAM_COMPAT_CLIENT_INSTALL_PATH exportado pelo Heroic/UMU)
for _steam_root in /home/*/.steam/debian-installation; do
  [ -d "$_steam_root" ] || continue
  _steam_parent="${_steam_root%/debian-installation}"
  chown "${PUID:-1000}:${PGID:-1000}" "$_steam_parent" "$_steam_root" "${_steam_root}/steamapps" 2>/dev/null || true
  if [ ! -e "${_steam_parent}/steam" ] || [ -L "${_steam_parent}/steam" ]; then
    ln -sfn "${_steam_root}" "${_steam_parent}/steam" 2>/dev/null || true
    chown -h "${PUID:-1000}:${PGID:-1000}" "${_steam_parent}/steam" 2>/dev/null || true
  fi
  if [ -d /home/retro ] && [ "$_steam_parent" != "/home/retro/.steam" ]; then
    mkdir -p /home/retro/.steam
    chown "${PUID:-1000}:${PGID:-1000}" /home/retro/.steam 2>/dev/null || true
    if [ ! -e /home/retro/.steam/steam ] || [ -L /home/retro/.steam/steam ]; then
      ln -sfn "${_steam_root}" /home/retro/.steam/steam 2>/dev/null || true
      chown -h "${PUID:-1000}:${PGID:-1000}" /home/retro/.steam/steam 2>/dev/null || true
    fi
  fi
done
unset _steam_root _steam_parent

# 1. Instalar bibliotecas 32-bit (i386) do cache persistente somente se compatíveis
if [ -d "/home/retro/.config/heroic/apt-cache" ] && compgen -G "/home/retro/.config/heroic/apt-cache/*.deb" >/dev/null 2>&1; then
  _heroic_mesa_ver=$(dpkg-query -W -f='${Version}' mesa-libgallium 2>/dev/null || true)
  _heroic_os_ver=$(. /etc/os-release 2>/dev/null && printf '%s' "${VERSION_ID:-unknown}" || printf 'unknown')
  _heroic_mesa_deb="/home/retro/.config/heroic/apt-cache/mesa-libgallium_${_heroic_mesa_ver}_i386.deb"

  if [ -n "${_heroic_mesa_ver}" ] && [ -f "${_heroic_mesa_deb}" ]; then
    dpkg --add-architecture i386 2>/dev/null || true
    if dpkg -i /home/retro/.config/heroic/apt-cache/*.deb >/dev/null 2>&1; then
      echo "[Heroic-Init] 32-bit libraries (Mesa ${_heroic_mesa_ver}, Ubuntu ${_heroic_os_ver}) setup complete"
    else
      echo "[Heroic-Init] AVISO: dpkg -i retornou alertas ao instalar cache i386 (Mesa ${_heroic_mesa_ver}); verifique dependências."
    fi
  else
    echo "[Heroic-Init] AVISO: apt-cache i386 incompatível com Mesa '${_heroic_mesa_ver:-desconhecida}' (Ubuntu ${_heroic_os_ver}) — pulando dpkg -i para evitar corrupção. Atualize os .deb em apt-cache."
  fi
  unset _heroic_mesa_ver _heroic_os_ver _heroic_mesa_deb
fi

# 2. Neutralizar dummy steam.exe em prefixo Proton clássico (evita crash lsteamclient)
# Busca variável explícita ou qualquer prefixo montado em /home/*/Games/Heroic/Prefixes/default/
_HEROIC_FALLOUT_CANDIDATES=()
if [ -n "${HEROIC_FALLOUT_PREFIX:-}" ]; then
  _HEROIC_FALLOUT_CANDIDATES+=("${HEROIC_FALLOUT_PREFIX}")
else
  for _candidate in /home/*/Games/Heroic/Prefixes/default/"Fallout 2 A Post Nuclear Role Playing Game"; do
    if [ -d "$_candidate" ]; then
      _HEROIC_FALLOUT_CANDIDATES+=("$_candidate")
    fi
  done
fi

for _prefix_dir in "${_HEROIC_FALLOUT_CANDIDATES[@]}"; do
  [ -d "$_prefix_dir" ] || continue
  for _sysdir in "${_prefix_dir}/drive_c/windows/system32" "${_prefix_dir}/drive_c/windows/syswow64"; do
    if [ -f "${_sysdir}/attrib.exe" ]; then
      cp -f "${_sysdir}/attrib.exe" "${_sysdir}/steam.exe" 2>/dev/null || true
      chmod 0555 "${_sysdir}/steam.exe" 2>/dev/null || true
    fi
  done
done

unset _HEROIC_FALLOUT_CANDIDATES _candidate _prefix_dir _sysdir
