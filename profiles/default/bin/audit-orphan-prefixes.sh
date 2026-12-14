#!/usr/bin/env bash
# ==============================================================================
# Wolf Cloud Gaming — Auditoria e Limpeza Segura de Prefixos Órfãos (Steam/Heroic)
# ==============================================================================
# Modo padrão (sem flags): somente leitura (dry-run), lista prefixos órfãos,
# tamanho em MB, indícios de saves locais e atalhos heroic:// obsoletos.
#
# Uso:
#   ./profiles/default/bin/audit-orphan-prefixes.sh
#   ./profiles/default/bin/audit-orphan-prefixes.sh --clean
#   ./profiles/default/bin/audit-orphan-prefixes.sh --clean --include-saves
# ==============================================================================

set -euo pipefail

CLEAN=false
INCLUDE_SAVES=false

for arg in "$@"; do
  case "$arg" in
    --clean)
      CLEAN=true
      ;;
    --include-saves)
      INCLUDE_SAVES=true
      ;;
    --help|-h)
      cat <<'EOF'
Uso: audit-orphan-prefixes.sh [--clean] [--include-saves]

Opções:
  (sem flags)      Modo somente leitura (dry-run): lista prefixos órfãos e atalhos obsoletos.
  --clean          Remove apenas prefixos órfãos SEM indícios de saves locais.
  --include-saves  Usado com --clean: remove também prefixos órfãos com pastas de saves.
  --help, -h       Exibe esta ajuda.
EOF
      exit 0
      ;;
    *)
      echo "Argumento desconhecido: $arg (use --help)" >&2
      exit 1
      ;;
  esac
done

if [ "$INCLUDE_SAVES" = true ] && [ "$CLEAN" != true ]; then
  echo "Erro: --include-saves deve ser usado em conjunto com --clean." >&2
  exit 1
fi

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
if [ -f "${REPO_DIR}/.env" ]; then
  set -a
  # shellcheck disable=SC1091
  source "${REPO_DIR}/.env"
  set +a
fi

export WOLF_AUDIT_CLEAN="$CLEAN"
export WOLF_AUDIT_INCLUDE_SAVES="$INCLUDE_SAVES"

python3 - <<'PYEOF'
import glob
import json
import os
import re
import shutil

CLEAN = os.environ.get("WOLF_AUDIT_CLEAN", "false") == "true"
INCLUDE_SAVES = os.environ.get("WOLF_AUDIT_INCLUDE_SAVES", "false") == "true"

IGNORE_SAVE_NAMES = {
    "Microsoft",
    "Temp",
    "ConnectedDevicesPlatform",
    "D3DSCache",
    "Publishers",
    "My Music",
    "My Pictures",
    "My Videos",
    "Downloads",
    "Pictures",
    "Music",
    "Videos",
    "Templates",
    "Start Menu",
    "Application Data",
    "fontconfig",
    "wine",
    "openvr",
    "wine_gecko",
    "dxvk",
    "EasyAntiCheat",
}

SAVE_SUBPATHS = (
    "Documents",
    "Saved Games",
    os.path.join("AppData", "Roaming"),
    os.path.join("AppData", "Local"),
    os.path.join("AppData", "LocalLow"),
)


def dir_size_mb(path: str) -> int:
    total = 0
    for root, _dirs, files in os.walk(path, followlinks=False):
        for fn in files:
            fp = os.path.join(root, fn)
            try:
                if not os.path.islink(fp):
                    total += os.path.getsize(fp)
            except OSError:
                pass
    return (total + (1024 * 1024 - 1)) // (1024 * 1024)


def has_regular_file(path: str) -> bool:
    for _root, _dirs, files in os.walk(path, followlinks=False):
        if files:
            return True
    return False


def find_save_hints(prefix_dir: str) -> list[str]:
    hints: list[str] = []
    seen: set[str] = set()
    roots = [prefix_dir, os.path.join(prefix_dir, "pfx")]
    for base in roots:
        users_dir = os.path.join(base, "drive_c", "users")
        if not os.path.isdir(users_dir):
            continue
        try:
            user_entries = sorted(os.listdir(users_dir))
        except OSError:
            continue
        for u in user_entries:
            if u.lower() in ("public", "default"):
                continue
            udir = os.path.join(users_dir, u)
            if not os.path.isdir(udir):
                continue
            for rel in SAVE_SUBPATHS:
                sp = os.path.join(udir, rel)
                if not os.path.isdir(sp):
                    continue
                try:
                    items = sorted(os.listdir(sp))
                except OSError:
                    continue
                for item in items:
                    if item in IGNORE_SAVE_NAMES or item in seen:
                        continue
                    item_path = os.path.join(sp, item)
                    if os.path.isdir(item_path) and has_regular_file(item_path):
                        seen.add(item)
                        hints.append(item)
    return hints


def discover_steam_roots() -> tuple[list[str], list[str]]:
    home = os.path.expanduser("~")
    candidates: list[str] = []
    steam_lib = os.environ.get("STEAM_LIBRARY_DIR", "").strip()
    if steam_lib:
        candidates.append(os.path.join(steam_lib, "steamapps"))
    candidates.extend([
        os.path.join(home, ".steam", "steam", "steamapps"),
        os.path.join(home, ".steam", "debian-installation", "steamapps"),
        "/etc/wolf/shared/steam-data/steam/steamapps",
    ])

    steamapps_dirs: list[str] = []
    seen_sa: set[str] = set()

    def add_sa(p: str) -> None:
        if not p or not os.path.isdir(p):
            return
        rp = os.path.realpath(p)
        if rp not in seen_sa:
            seen_sa.add(rp)
            steamapps_dirs.append(rp)

    for c in candidates:
        add_sa(c)

    # Expandir via libraryfolders.vdf
    idx = 0
    while idx < len(steamapps_dirs):
        sa = steamapps_dirs[idx]
        idx += 1
        for vdf in (
            os.path.join(sa, "libraryfolders.vdf"),
            os.path.join(os.path.dirname(sa), "config", "libraryfolders.vdf"),
        ):
            if not os.path.isfile(vdf):
                continue
            try:
                txt = open(vdf, "r", encoding="utf-8", errors="ignore").read()
            except OSError:
                continue
            for m in re.finditer(r'"path"\s+"([^"]+)"', txt):
                lib_path = m.group(1).replace("\\\\", "\\")
                add_sa(os.path.join(lib_path, "steamapps"))

    compat_dirs: list[str] = []
    seen_compat: set[str] = set()
    for sa in steamapps_dirs:
        cd = os.path.join(sa, "compatdata")
        if os.path.isdir(cd):
            rcd = os.path.realpath(cd)
            if rcd not in seen_compat:
                seen_compat.add(rcd)
                compat_dirs.append(rcd)

    return steamapps_dirs, compat_dirs


def collect_installed_steam_apps(steamapps_dirs: list[str]) -> dict[str, str]:
    installed: dict[str, str] = {}
    for sa in steamapps_dirs:
        for acf in glob.glob(os.path.join(sa, "appmanifest_*.acf")):
            try:
                txt = open(acf, "r", encoding="utf-8", errors="ignore").read()
            except OSError:
                continue
            aid = re.search(r'"appid"\s+"(\d+)"', txt)
            nm = re.search(r'"name"\s+"([^"]+)"', txt)
            if aid:
                installed[aid.group(1)] = nm.group(1) if nm else "Unknown"
    return installed


def discover_heroic_configs() -> list[str]:
    home = os.path.expanduser("~")
    cands = []
    env_hc = os.environ.get("HEROIC_CONFIG_DIR", "").strip()
    if env_hc:
        cands.append(env_hc)
    cands.extend([
        os.path.join(home, ".config", "heroic"),
        "/etc/wolf/shared/heroic-config",
    ])
    res: list[str] = []
    seen: set[str] = set()
    for c in cands:
        if os.path.isdir(c):
            rc = os.path.realpath(c)
            if rc not in seen:
                seen.add(rc)
                res.append(rc)
    return res


def collect_heroic_state(heroic_dirs: list[str]) -> tuple[dict[str, str], set[str], set[str]]:
    installed_prefixes: dict[str, str] = {}
    installed_ids: set[str] = set()
    prefix_roots: set[str] = set()

    for hc in heroic_dirs:
        games_cfg_prefixes: dict[str, str] = {}
        for gcf in glob.glob(os.path.join(hc, "GamesConfig", "*.json")):
            try:
                d = json.load(open(gcf, "r", encoding="utf-8"))
            except Exception:
                continue
            for k, v in d.items():
                if isinstance(v, dict) and v.get("winePrefix"):
                    games_cfg_prefixes[str(k)] = os.path.realpath(v["winePrefix"])

        cfg_path = os.path.join(hc, "config.json")
        if os.path.isfile(cfg_path):
            try:
                cfg = json.load(open(cfg_path, "r", encoding="utf-8"))
                ds = cfg.get("defaultSettings", {})
                for key in ("defaultWinePrefix", "winePrefix"):
                    val = ds.get(key)
                    if isinstance(val, str) and val.strip():
                        cand = os.path.realpath(val.strip())
                        if os.path.isdir(cand):
                            prefix_roots.add(cand)
            except Exception:
                pass

        epic_p = os.path.join(hc, "legendaryConfig", "legendary", "installed.json")
        if os.path.isfile(epic_p):
            try:
                for aid, info in json.load(open(epic_p, "r", encoding="utf-8")).items():
                    installed_ids.add(str(aid))
                    if not info.get("is_dlc") and str(aid) in games_cfg_prefixes:
                        installed_prefixes[games_cfg_prefixes[str(aid)]] = f"[Epic] {info.get('title', aid)}"
            except Exception:
                pass

        gog_p = os.path.join(hc, "gog_store", "installed.json")
        if os.path.isfile(gog_p):
            try:
                gd = json.load(open(gog_p, "r", encoding="utf-8"))
                items = gd.get("installed", []) if isinstance(gd, dict) else gd
                for item in items:
                    aid = str(item.get("appName", ""))
                    if aid:
                        installed_ids.add(aid)
                        if aid in games_cfg_prefixes:
                            installed_prefixes[games_cfg_prefixes[aid]] = f"[GOG] {item.get('title', aid)}"
            except Exception:
                pass

        nile_p = os.path.join(hc, "nile_config", "installed.json")
        if os.path.isfile(nile_p):
            try:
                nd = json.load(open(nile_p, "r", encoding="utf-8"))
                for item in (nd if isinstance(nd, list) else []):
                    aid = str(item.get("id", ""))
                    if aid:
                        installed_ids.add(aid)
                        if aid in games_cfg_prefixes:
                            installed_prefixes[games_cfg_prefixes[aid]] = f"[Amazon] {aid}"
            except Exception:
                pass

        side_p = os.path.join(hc, "sideload_apps", "library.json")
        if os.path.isfile(side_p):
            try:
                sd = json.load(open(side_p, "r", encoding="utf-8"))
                for item in sd.get("games", []):
                    if item.get("is_installed"):
                        aid = str(item.get("app_name", ""))
                        if aid:
                            installed_ids.add(aid)
                            if aid in games_cfg_prefixes:
                                installed_prefixes[games_cfg_prefixes[aid]] = f"[Sideload] {item.get('title', aid)}"
            except Exception:
                pass

    home = os.path.expanduser("~")
    for fallback in (
        os.path.join(home, "Games", "Heroic", "Prefixes", "default"),
        "/etc/wolf/shared/heroic-prefixes/Prefixes/default",
    ):
        if os.path.isdir(fallback):
            prefix_roots.add(os.path.realpath(fallback))

    return installed_prefixes, installed_ids, prefix_roots


def find_stale_steam_shortcuts(steamapps_dirs: list[str], installed_heroic_ids: set[str]) -> list[tuple[str, str, str, str]]:
    stale: list[tuple[str, str, str, str]] = []
    seen_files: set[str] = set()
    for sa in steamapps_dirs:
        steam_root = os.path.dirname(sa)
        for sp in glob.glob(os.path.join(steam_root, "userdata", "*", "config", "shortcuts.vdf")):
            rsp = os.path.realpath(sp)
            if rsp in seen_files:
                continue
            seen_files.add(rsp)
            try:
                raw = open(rsp, "rb").read().decode("utf-8", errors="ignore")
            except OSError:
                continue
            for m in re.finditer(
                r"AppName\x00([^\x00]+)\x00.*?heroic://launch\?appName=([^&\"\x00]+)&runner=([^\"\x00]+)",
                raw,
                re.S,
            ):
                title, aid, runner = m.group(1), m.group(2), m.group(3)
                if aid not in installed_heroic_ids:
                    stale.append((title, runner, aid, rsp))
    return stale


def main() -> None:
    mode = "LIMPEZA (--clean --include-saves)" if (CLEAN and INCLUDE_SAVES) else (
        "LIMPEZA SEGURA (--clean, preserva saves)" if CLEAN else "SOMENTE LEITURA (dry-run)"
    )
    print(f"=== Auditoria de Prefixos Órfãos — Modo: {mode} ===\n")

    steamapps_dirs, compat_dirs = discover_steam_roots()
    installed_steam = collect_installed_steam_apps(steamapps_dirs)

    steam_orphans = []
    for cd in compat_dirs:
        try:
            entries = sorted(os.listdir(cd))
        except OSError:
            continue
        for entry in entries:
            if entry == "0":
                continue
            full = os.path.join(cd, entry)
            if not os.path.isdir(full) or os.path.islink(full):
                continue
            if entry not in installed_steam:
                mb = dir_size_mb(full)
                hints = find_save_hints(full)
                steam_orphans.append((entry, full, mb, hints))

    print(f"[Steam] Manifestos instalados: {len(installed_steam)} | Prefixos órfãos: {len(steam_orphans)}")
    reclaimed_mb = 0
    preserved_saves = 0
    for aid, path, mb, hints in steam_orphans:
        save_tag = f"AVISO: possíveis saves {hints[:5]}" if hints else "sem indícios de saves"
        print(f"  - AppID {aid:10s} | {mb:5d} MB | {save_tag} | {path}")
        if CLEAN:
            if hints and not INCLUDE_SAVES:
                preserved_saves += 1
                print("    -> PRESERVADO (use --clean --include-saves após revisar se desejar remover).")
            else:
                shutil.rmtree(path)
                reclaimed_mb += mb
                print("    -> REMOVIDO.")

    heroic_dirs = discover_heroic_configs()
    installed_heroic_prefixes, installed_heroic_ids, prefix_roots = collect_heroic_state(heroic_dirs)

    heroic_orphans = []
    for root in sorted(prefix_roots):
        try:
            entries = sorted(os.listdir(root))
        except OSError:
            continue
        for entry in entries:
            full = os.path.realpath(os.path.join(root, entry))
            if not os.path.isdir(full) or os.path.islink(full):
                continue
            if full not in installed_heroic_prefixes:
                mb = dir_size_mb(full)
                hints = find_save_hints(full)
                heroic_orphans.append((entry, full, mb, hints))

    print(f"\n[Heroic] Prefixos ativos: {len(installed_heroic_prefixes)} | Prefixos órfãos: {len(heroic_orphans)}")
    for name, path, mb, hints in heroic_orphans:
        save_tag = f"AVISO: possíveis saves {hints[:5]}" if hints else "sem indícios de saves"
        print(f"  - {name:40s} | {mb:5d} MB | {save_tag} | {path}")
        if CLEAN:
            if hints and not INCLUDE_SAVES:
                preserved_saves += 1
                print("    -> PRESERVADO (use --clean --include-saves após revisar se desejar remover).")
            else:
                shutil.rmtree(path)
                reclaimed_mb += mb
                print("    -> REMOVIDO.")

    stale_shortcuts = find_stale_steam_shortcuts(steamapps_dirs, installed_heroic_ids) if heroic_dirs else []
    print(f"\n[Steam Shortcuts] Atalhos heroic:// obsoletos (informativo): {len(stale_shortcuts)}")
    for title, runner, aid, vdf_path in stale_shortcuts:
        print(f"  - {title} (runner={runner}, appName={aid}) em {vdf_path}")

    print("\n=== Resumo ===")
    if CLEAN:
        print(f"Espaço liberado: ~{reclaimed_mb} MB | Órfãos preservados por indício de saves: {preserved_saves}")
    else:
        total_mb = sum(x[2] for x in steam_orphans) + sum(x[2] for x in heroic_orphans)
        print(f"Total órfão detectado: ~{total_mb} MB (nenhum arquivo alterado; passe --clean para limpar).")


if __name__ == "__main__":
    main()
PYEOF
