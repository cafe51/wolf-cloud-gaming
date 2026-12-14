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
  MANAGED_REGISTRY="${SSD_COMMON}/.wolf-managed-tools"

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

  find_tool_appid() {
    local name="$1"
    local acf appid
    for acf in "$STEAMAPPS_DIR"/appmanifest_*.acf; do
      appid="$(awk -F'"' -v target="$name" '
        $2 == "appid" { id = $4 }
        $2 == "installdir" && $4 == target { matched = 1 }
        END { if (matched && id != "") print id }
      ' "$acf" 2>/dev/null || true)"
      if [ -n "$appid" ]; then
        printf '%s\n' "$appid"
        return 0
      fi
    done
    return 0
  }

  has_any_manifest_for_tool() {
    local name="$1"
    local ssd_steamapps acf matched
    local search_dirs=("$STEAMAPPS_DIR")
    ssd_steamapps="$(dirname "$SSD_COMMON")"
    if [ -d "$ssd_steamapps" ] && [ "$ssd_steamapps" != "$STEAMAPPS_DIR" ]; then
      search_dirs+=("$ssd_steamapps")
    fi
    for dir in "${search_dirs[@]}"; do
      for acf in "$dir"/appmanifest_*.acf; do
        matched="$(awk -F'"' -v target="$name" '
          $2 == "installdir" && $4 == target { print "1"; exit }
        ' "$acf" 2>/dev/null || true)"
        if [ "$matched" = "1" ]; then
          return 0
        fi
      done
    done
    return 1
  }

  is_referenced_by_heroic() {
    local dst_dir="$1"
    local name="$2"
    local dst_real hdir entry entry_real gcfg
    local -a heroic_dirs=()
    dst_real="$(readlink -f "$dst_dir" 2>/dev/null || printf '%s' "$dst_dir")"

    if [ -n "${WOLF_HEROIC_CONFIG_DIRS:-}" ]; then
      local old_ifs="$IFS"
      IFS=':'
      read -ra heroic_dirs <<< "$WOLF_HEROIC_CONFIG_DIRS"
      IFS="$old_ifs"
    else
      heroic_dirs=(/home/retro/.config/heroic /home/*/.config/heroic)
    fi

    for hdir in "${heroic_dirs[@]}"; do
      [ -d "$hdir" ] || continue
      for entry in "$hdir"/tools/proton/*; do
        [ -e "$entry" ] || [ -L "$entry" ] || continue
        entry_real="$(readlink -f "$entry" 2>/dev/null || true)"
        if [ -n "$entry_real" ] && [ "$entry_real" = "$dst_real" ]; then
          return 0
        fi
      done
      for gcfg in "$hdir"/config.json "$hdir"/GamesConfig/*.json; do
        [ -f "$gcfg" ] || continue
        if grep -Fq "$dst_dir" "$gcfg" 2>/dev/null \
          || grep -Fq "$dst_real" "$gcfg" 2>/dev/null \
          || grep -Fq "/${name}/" "$gcfg" 2>/dev/null; then
          return 0
        fi
      done
    done
    return 1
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

  declare -A managed_map=()
  if [ -f "$MANAGED_REGISTRY" ]; then
    while IFS='|' read -r m_name m_appid || [ -n "${m_name:-}" ]; do
      [ -n "${m_name:-}" ] || continue
      managed_map["$m_name"]="${m_appid:-}"
    done < "$MANAGED_REGISTRY"
  fi

  # Registra ferramentas ativas vinculadas no SSD
  for link in "$NTFS_COMMON"/Proton\ * "$NTFS_COMMON"/SteamLinuxRuntime*; do
    [ -L "$link" ] || continue
    name="$(basename "$link")"
    link_real="$(readlink -f "$link" 2>/dev/null || true)"
    ssd_real="$(readlink -f "${SSD_COMMON}/${name}" 2>/dev/null || true)"
    if [ -n "$link_real" ] && [ "$link_real" = "$ssd_real" ] && [ -d "${SSD_COMMON}/${name}" ]; then
      cur_appid="$(find_tool_appid "$name")"
      if [ -n "$cur_appid" ]; then
        managed_map["$name"]="$cur_appid"
      elif [ -z "${managed_map[$name]+x}" ]; then
        managed_map["$name"]=""
      fi
    fi
  done

  if [ "$(basename "$(dirname "$SSD_COMMON")")" != "steamapps" ]; then
    for ssd_dir in "$SSD_COMMON"/Proton\ * "$SSD_COMMON"/SteamLinuxRuntime*; do
      [ -d "$ssd_dir" ] && [ ! -L "$ssd_dir" ] || continue
      name="$(basename "$ssd_dir")"
      if has_valve_tool_marker "$ssd_dir" && [ -z "${managed_map[$name]+x}" ]; then
        managed_map["$name"]="$(find_tool_appid "$name")"
      fi
    done
  fi

  # Garbage collection reverso de ferramentas Valve desinstaladas na Steam
  pruned=0
  for name in "${!managed_map[@]}"; do
    appid="${managed_map[$name]:-}"
    ntfs_entry="${NTFS_COMMON}/${name}"
    ssd_entry="${SSD_COMMON}/${name}"

    if [ ! -d "$ssd_entry" ] || [ -L "$ssd_entry" ]; then
      unset 'managed_map[$name]'
      continue
    fi

    if [ -e "$ntfs_entry" ] || [ -L "$ntfs_entry" ]; then
      continue
    fi

    if has_any_manifest_for_tool "$name"; then
      if ! is_tool_busy "$name" && [ ! -e "$ntfs_entry" ] && [ ! -L "$ntfs_entry" ]; then
        ln -s "$ssd_entry" "$ntfs_entry"
        chown -h "$OWNER_SPEC" "$ntfs_entry" 2>/dev/null || true
        log "RESTORED MISSING LINK: ${name}"
      fi
      continue
    fi

    if is_referenced_by_heroic "$ssd_entry" "$name"; then
      log "KEEP (${name}): ausente na Steam, mas ainda referenciado pelo Heroic."
      continue
    fi

    if ! has_valve_tool_marker "$ssd_entry"; then
      log "SKIP-GC (${name}): sem marcador Valve."
      continue
    fi

    rm -rf "$ssd_entry"
    if [[ "$appid" =~ ^[1-9][0-9]*$ ]] \
      && [ -d "${STEAMAPPS_DIR}/compatdata/${appid}" ] \
      && [ ! -L "${STEAMAPPS_DIR}/compatdata/${appid}" ]; then
      rm -rf "${STEAMAPPS_DIR}/compatdata/${appid}"
      log "PRUNED ORPHAN TOOL + COMPATDATA: ${name} (AppID=${appid})"
    else
      log "PRUNED ORPHAN TOOL: ${name}"
    fi
    unset 'managed_map[$name]'
    pruned=$((pruned + 1))
  done

  reg_tmp="${MANAGED_REGISTRY}.tmp.$$"
  : > "$reg_tmp"
  if [ "${#managed_map[@]}" -gt 0 ]; then
    while IFS= read -r key; do
      [ -n "$key" ] || continue
      printf '%s|%s\n' "$key" "${managed_map[$key]:-}" >> "$reg_tmp"
    done < <(printf '%s\n' "${!managed_map[@]}" | LC_ALL=C sort)
  fi
  chown "$OWNER_SPEC" "$reg_tmp" 2>/dev/null || true
  mv -f "$reg_tmp" "$MANAGED_REGISTRY"

  log "Resumo: migradas/deduplicadas=${migrated}, puladas=${skipped}, removidas_orfas=${pruned} (SSD=${SSD_COMMON})."
) || echo "[SteamToolsSSD] WARN: erro nao-fatal durante sincronizacao; continuando boot."
