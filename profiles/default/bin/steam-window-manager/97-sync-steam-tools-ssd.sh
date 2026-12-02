#!/usr/bin/env bash
# Garante em toda inicializacao do WolfSteam que Protons e SteamLinuxRuntimes
# baixados na biblioteca compartilhada (HD/storage) sejam migrados para o SSD
# em copia unica (host + Wolf) e substituidos por symlink sem quebrar o Steam.
#
# Compatibilidade obrigatoria: executado via `source` sob `set -e` no entrypoint.sh.

(
  set -euo pipefail
  shopt -s nullglob

  STEAMAPPS_DIR="${WOLF_STEAMAPPS_DIR:-/home/retro/.steam/steam/steamapps}"
  NTFS_COMMON="${STEAMAPPS_DIR}/common"
  SSD_COMMON="${WOLF_STEAM_TOOLS_SSD_DIR:-}"
  MIN_FREE_KB="${WOLF_STEAM_TOOLS_MIN_FREE_KB:-5242880}"
  LOG_FILE="${WOLF_STEAM_TOOLS_LOG:-/tmp/steam-tools-ssd.log}"

  log() {
    local msg="[SteamToolsSSD] $*"
    printf '%s\n' "$msg"
    printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$msg" >> "$LOG_FILE" 2>/dev/null || true
  }

  : > "$LOG_FILE" 2>/dev/null || true

  if [ ! -d "$NTFS_COMMON" ]; then
    log "INFO: common dir absent (${NTFS_COMMON}); skipping."
    exit 0
  fi

  if [ -z "$SSD_COMMON" ]; then
    for cand in /home/*/.steam/debian-installation/steamapps/common; do
      case "$cand" in
        /home/retro/*) continue ;;
      esac
      if [ -d "$cand" ]; then
        SSD_COMMON="$cand"
        break
      fi
    done
  fi

  if [ -z "$SSD_COMMON" ] || [ ! -d "$SSD_COMMON" ]; then
    log "WARN: SSD common dir not found; skipping."
    exit 0
  fi

  # Em container rodando como root, `[ -w ]` pode retornar true mesmo em :ro; testar escrita real.
  probe="${SSD_COMMON}/.wolf-rw-probe.$$"
  if ! ( : > "$probe" && rm -f "$probe" ) 2>/dev/null; then
    log "WARN: SSD common dir is not writable (${SSD_COMMON}); skipping."
    exit 0
  fi

  OWNER_SPEC="$(stat -c '%u:%g' "$SSD_COMMON" 2>/dev/null || echo '1000:1000')"

  # Remove sobras temporarias de eventual interrupcao anterior.
  for leftover in "$SSD_COMMON"/.wolf-sync-tmp.* "$SSD_COMMON"/.wolf-old.*; do
    rm -rf "$leftover"
  done

  has_valve_tool_marker() {
    local dir="$1"
    local base
    base="$(basename "$dir")"
    if [ "$base" = "Proton EasyAntiCheat Runtime" ] || [ "$base" = "Proton BattlEye Runtime" ]; then
      [ -n "$(ls -A "$dir" 2>/dev/null || true)" ]
      return $?
    fi
    local marker
    for marker in toolmanifest.vdf proton _v2-entry-point pressure-vessel VERSIONS.txt; do
      if [ -e "${dir}/${marker}" ]; then
        return 0
      fi
    done
    return 1
  }

  is_tool_busy() {
    local name="$1"
    local acf meta appid sf
    for acf in "$STEAMAPPS_DIR"/appmanifest_*.acf; do
      meta="$(awk -F'"' -v target="$name" '
        $2 == "appid" { id = $4 }
        $2 == "installdir" && $4 == target { matched = 1 }
        $2 == "StateFlags" { sf = $4 }
        END {
          if (matched) {
            if (sf == "") sf = "0"
            printf "%s %s\n", id, sf
          }
        }
      ' "$acf" 2>/dev/null || true)"
      [ -n "$meta" ] || continue
      read -r appid sf <<< "$meta"
      if [ -n "$appid" ] && [ -d "${STEAMAPPS_DIR}/downloading/${appid}" ]; then
        return 0
      fi
      if [[ "$sf" =~ ^[0-9]+$ ]] && (( (sf & 0x1F00) != 0 )); then
        return 0
      fi
      return 1
    done
    return 1
  }

  tool_latest_mtime() {
    local dir="$1"
    local best=0 ts candidate
    for candidate in "$dir" "${dir}/version" "${dir}/VERSIONS.txt" "${dir}/toolmanifest.vdf"; do
      if [ -e "$candidate" ]; then
        ts="$(stat -c '%Y' "$candidate" 2>/dev/null || echo 0)"
        if [ "$ts" -gt "$best" ]; then
          best="$ts"
        fi
      fi
    done
    printf '%s\n' "$best"
  }

  migrated=0
  skipped=0

  for src in "$NTFS_COMMON"/Proton\ * "$NTFS_COMMON"/SteamLinuxRuntime*; do
    name="$(basename "$src")"

    if [ -L "$src" ]; then
      continue
    fi
    if [ ! -d "$src" ]; then
      continue
    fi
    if ! has_valve_tool_marker "$src"; then
      log "SKIP (${name}): sem marcador Valve (protecao contra jogos)."
      skipped=$((skipped + 1))
      continue
    fi
    if is_tool_busy "$name"; then
      log "SKIP (${name}): download/atualizacao em andamento."
      skipped=$((skipped + 1))
      continue
    fi

    dst="${SSD_COMMON}/${name}"
    avail_kb="$(df -Pk "$SSD_COMMON" | awk 'NR==2 {print $4}')"
    src_kb="$(du -sk "$src" | awk '{print $1}')"

    if [ -d "$dst" ]; then
      src_mtime="$(tool_latest_mtime "$src")"
      dst_mtime="$(tool_latest_mtime "$dst")"
      if [ "$src_mtime" -gt "$dst_mtime" ]; then
        if (( avail_kb - src_kb < MIN_FREE_KB )); then
          log "WARN: espaco insuficiente no SSD para atualizar '${name}' (avail=${avail_kb}KB, need=${src_kb}KB + ${MIN_FREE_KB}KB)."
          skipped=$((skipped + 1))
          continue
        fi
        tmp="${SSD_COMMON}/.wolf-sync-tmp.${$}.${RANDOM}"
        old="${SSD_COMMON}/.wolf-old.${$}.${RANDOM}"
        cp -a "$src" "$tmp"
        find "$tmp" ! -type l -exec chmod go-w {} +
        chown -R "$OWNER_SPEC" "$tmp"
        mv "$dst" "$old"
        mv "$tmp" "$dst"
        rm -rf "$old"
        log "UPDATED SSD + LINK: ${name} (${src_kb}KB)"
      else
        log "DEDUP LINK (SSD ja atualizado): ${name}"
      fi
      test -d "$dst"
      rm -rf "$src"
      ln -s "$dst" "$src"
      chown -h "$OWNER_SPEC" "$src" 2>/dev/null || true
      migrated=$((migrated + 1))
      continue
    fi

    if (( avail_kb - src_kb < MIN_FREE_KB )); then
      log "WARN: espaco insuficiente no SSD para migrar '${name}' (avail=${avail_kb}KB, src=${src_kb}KB, min_free=${MIN_FREE_KB}KB)."
      skipped=$((skipped + 1))
      continue
    fi

    tmp="${SSD_COMMON}/.wolf-sync-tmp.${$}.${RANDOM}"
    cp -a "$src" "$tmp"
    find "$tmp" ! -type l -exec chmod go-w {} +
    chown -R "$OWNER_SPEC" "$tmp"
    mv "$tmp" "$dst"
    test -d "$dst"
    rm -rf "$src"
    ln -s "$dst" "$src"
    chown -h "$OWNER_SPEC" "$src" 2>/dev/null || true
    log "MIGRATED SSD + LINK: ${name} (${src_kb}KB)"
    migrated=$((migrated + 1))
  done

  log "Resumo: migradas/deduplicadas=${migrated}, puladas=${skipped} (SSD=${SSD_COMMON})."
) || echo "[SteamToolsSSD] WARN: erro nao-fatal durante sincronizacao; continuando boot."
