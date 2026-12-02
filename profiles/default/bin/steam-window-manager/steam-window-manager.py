#!/usr/bin/env python3
"""Gerenciador de foco e tela cheia para Steam (e atalhos Heroic/Proton) no Sway/Wolf.

Regras principais:
- Classifica apenas janelas reais de jogo (Proton/Wine/Gamescope e nativos Linux via
  SteamAppId/SteamGameId em /proc/<pid>/environ), ignorando diálogos, splashes e janelas pequenas.
- Rebaixa janelas de splash que recebam fullscreen pela regra base do Sway, e restaura
  tela cheia (com trava anti-loop) se um jogo focado sair de fullscreen após um splash.
- Respeita o foco do usuário no Steam Big Picture/Overlay e remove gameoverlayui duplicados
  anexados a helpers CEF/QtWebEngine de launchers.
"""
import json
import os
import re
import select
import signal
import subprocess
import time

LOG_PREFIX = "[SteamWindowManager]"

MIN_GAME_WIDTH = 640
MIN_GAME_HEIGHT = 360
FULLSCREEN_RECOVERY_COOLDOWN_S = 2.0
UNFOCUSED_RECOVERY_COOLDOWN_S = 1.0
SPLASH_DEMOTE_COOLDOWN_S = 2.0
ACTIVE_POLL_INTERVAL_S = 1.5
IDLE_POLL_INTERVAL_S = 5.0

OVERLAY_HELPER_BLOCKLIST = (
    "socialclubhelper.exe",
    "crgpumain",
    "epicwebhelper.exe",
    "eabackgroundservice.exe",
    "eacefsubprocess.exe",
    "qtwebengineprocess.exe",
)

EXCLUDED_CLASSES = {
    "steam",
    "steamwebhelper",
    "heroic",
    "waybar",
    "sway",
    "foot",
    "kitty",
    "dmenu",
    "wmenu",
    "zenity",
    "yad",
    "winetricks",
    "xdg-desktop-portal-gtk",
    "polkit-gnome-authentication-agent-1",
    "eadesktop",
    "eadesktop.exe",
    "ealauncher.exe",
    "link2ea.exe",
    "eabackgroundservice.exe",
    "eacefsubprocess.exe",
    "socialclubhelper.exe",
    "epicwebhelper.exe",
    "qtwebengineprocess.exe",
    "epicgameslauncher.exe",
}

NON_GAME_WINDOW_TYPES = {
    "dialog",
    "utility",
    "popup_menu",
    "dropdown_menu",
    "tooltip",
    "notification",
    "splash",
    "menu",
}

GAME_EXACT_CLASSES = {
    "gamescope",
    "wine",
    "wine64",
    "proton",
    "steam_proton",
}

STEAM_APP_RE = re.compile(r"^steam_app_\d+", re.IGNORECASE)


def log(msg: str) -> None:
    print(f"{LOG_PREFIX} {time.strftime('%Y-%m-%d %H:%M:%S')} - {msg}", flush=True)


def get_tree():
    try:
        p = subprocess.run(
            ["swaymsg", "-t", "get_tree"],
            capture_output=True,
            text=True,
            timeout=2,
        )
        if p.returncode == 0 and p.stdout:
            return json.loads(p.stdout)
    except Exception as e:
        log(f"Erro ao obter árvore do Sway: {e}")
    return None


def run_sway_cmd(cmd: str) -> None:
    try:
        subprocess.run(["swaymsg", cmd], capture_output=True, text=True, timeout=2)
    except Exception as e:
        log(f"Erro ao executar comando Sway '{cmd}': {e}")


def rect_area(node: dict) -> int:
    rect = node.get("rect") or {}
    return (rect.get("width", 0) or 0) * (rect.get("height", 0) or 0)


def is_splash_window(node: dict) -> bool:
    wp = node.get("window_properties") or {}
    wtype = (wp.get("window_type") or "").strip().lower()
    title = (node.get("name") or wp.get("title") or "").lower()
    wclass = (wp.get("class") or "").lower()
    winstance = (wp.get("instance") or "").lower()
    return wtype == "splash" or "splash" in title or "splash" in wclass or "splash" in winstance


def has_steam_game_env(pid, pid_env_cache: dict) -> bool:
    """Identifica processos de jogos nativos Linux lançados pela Steam via /proc/<pid>/environ."""
    if not isinstance(pid, int) or pid <= 0:
        return False
    if pid in pid_env_cache:
        return pid_env_cache[pid]

    try:
        with open(f"/proc/{pid}/environ", "rb") as f:
            raw = f.read()
    except Exception:
        return False

    is_game = False
    for entry in raw.split(b"\0"):
        if entry.startswith(b"SteamAppId=") or entry.startswith(b"SteamGameId="):
            _, _, val_b = entry.partition(b"=")
            val = val_b.decode("utf-8", errors="ignore").strip()
            if val.isdigit() and int(val) > 0:
                is_game = True
                break

    pid_env_cache[pid] = is_game
    return is_game


def is_game_window(node: dict, pid_env_cache: dict | None = None) -> bool:
    if node.get("type") == "floating_con":
        return False

    wp = node.get("window_properties") or {}
    wclass = (wp.get("class") or "").strip()
    winstance = (wp.get("instance") or "").strip()
    wtype = (wp.get("window_type") or "").strip().lower()
    appid = (node.get("app_id") or "").strip()

    # Nunca capturar diálogos, popups, splashes ou sub-janelas transientes
    if wtype in NON_GAME_WINDOW_TYPES or wp.get("transient_for") or is_splash_window(node):
        return False

    wclass_l = wclass.lower()
    winstance_l = winstance.lower()
    appid_l = appid.lower()

    if wclass_l in EXCLUDED_CLASSES or winstance_l in EXCLUDED_CLASSES or appid_l in EXCLUDED_CLASSES:
        return False

    rect = node.get("rect") or {}
    if (rect.get("width", 0) or 0) < MIN_GAME_WIDTH or (rect.get("height", 0) or 0) < MIN_GAME_HEIGHT:
        return False

    # Jogos Steam, Proton e UMU/Heroic (steam_app_<id> / steam_app_0)
    if STEAM_APP_RE.match(wclass) or "steam_app_" in wclass_l or "steam_app_" in appid_l:
        return True

    # Gamescope ou wrappers Wine/Proton explícitos
    if wclass_l in GAME_EXACT_CLASSES or appid_l in GAME_EXACT_CLASSES:
        return True

    # Executáveis Windows via Proton/Wine/Heroic (--no-gui)
    if wclass_l.endswith(".exe") or winstance_l.endswith(".exe") or appid_l.endswith(".exe"):
        return True

    # Jogos Linux nativos lançados pelo cliente Steam (identificados pelo ambiente do processo)
    cache = pid_env_cache if pid_env_cache is not None else {}
    if has_steam_game_env(node.get("pid"), cache):
        return True

    return False


def is_steam_bp(node: dict) -> bool:
    wp = node.get("window_properties") or {}
    wclass_l = (wp.get("class") or "").strip().lower()
    wtype = (wp.get("window_type") or "").strip().lower()
    if wtype in NON_GAME_WINDOW_TYPES:
        return False
    return wclass_l in ("steam", "steamwebhelper")


def find_windows(node: dict) -> list:
    res = []
    if "id" in node and (node.get("window_properties") or node.get("app_id")):
        res.append(node)
    for child in node.get("nodes", []) + node.get("floating_nodes", []):
        res.extend(find_windows(child))
    return res


def prune_helper_overlays() -> None:
    """Encerra instâncias de gameoverlayui anexadas a processos auxiliares (ex.: SocialClubHelper.exe).

    Quando um launcher Chromium/CEF ou QtWebEngine recebe seu próprio gameoverlayui
    para o mesmo AppID do jogo, o Steam cria árvores de foco duplicadas
    ('Duplicate focus nav tree GamepadUI_Overlay_<appid>_Root') e envia o fechamento do
    overlay pelo botão Xbox para o processo errado, travando os controles do jogo.
    """
    try:
        entries = os.listdir("/proc")
    except Exception:
        return

    for name in entries:
        if not name.isdigit():
            continue
        pid = int(name)
        try:
            with open(f"/proc/{pid}/cmdline", "rb") as f:
                raw = f.read()
        except Exception:
            continue
        if b"gameoverlayui" not in raw:
            continue

        parts = [p.decode("utf-8", errors="ignore") for p in raw.split(b"\0") if p]
        if not parts or os.path.basename(parts[0]) != "gameoverlayui":
            continue

        target_pid = None
        for i, arg in enumerate(parts):
            if arg == "-pid" and i + 1 < len(parts) and parts[i + 1].isdigit():
                target_pid = int(parts[i + 1])
                break
        if target_pid is None:
            continue

        target_cmd = ""
        target_comm = ""
        try:
            with open(f"/proc/{target_pid}/cmdline", "rb") as f:
                target_cmd = f.read().replace(b"\0", b" ").decode("utf-8", errors="ignore").lower()
            with open(f"/proc/{target_pid}/comm", "r", encoding="utf-8", errors="ignore") as f:
                target_comm = f.read().strip().lower()
        except Exception:
            continue

        if any(tok in target_cmd or tok == target_comm for tok in OVERLAY_HELPER_BLOCKLIST):
            try:
                os.kill(pid, signal.SIGKILL)
                log(
                    f"Removido gameoverlayui duplicado (PID={pid}) anexado ao helper "
                    f"PID={target_pid} ({target_comm or 'helper'}) para evitar roubo de foco do Overlay."
                )
            except ProcessLookupError:
                pass
            except Exception as e:
                log(f"Falha ao encerrar gameoverlayui auxiliar PID={pid}: {e}")


def enforce_window_rules(state: dict, reason: str = "poll") -> bool:
    prune_helper_overlays()

    tree = get_tree()
    if not tree:
        return False

    windows = find_windows(tree)
    present_ids = {w["id"] for w in windows}
    present_pids = {w.get("pid") for w in windows if isinstance(w.get("pid"), int)}

    seen_game_ids = state.setdefault("seen_game_ids", set())
    last_fs_action = state.setdefault("last_fs_action", {})
    last_splash_action = state.setdefault("last_splash_action", {})
    pid_env_cache = state.setdefault("pid_env_cache", {})

    seen_game_ids.intersection_update(present_ids)
    for d in (last_fs_action, last_splash_action):
        for cid in list(d):
            if cid not in present_ids:
                del d[cid]
    for pid in list(pid_env_cache):
        if pid not in present_pids:
            del pid_env_cache[pid]

    now = time.monotonic()

    # Neutraliza regra base do Sway caso um splash steam_app_* entre em fullscreen
    for w in windows:
        if is_splash_window(w) and w.get("fullscreen_mode") == 1:
            wid = w["id"]
            if now - last_splash_action.get(wid, 0.0) >= SPLASH_DEMOTE_COOLDOWN_S:
                log(f"Rebaixando splash em fullscreen ({reason}): ID={wid}, Title='{w.get('name')}'")
                run_sway_cmd(f"[con_id={wid}] fullscreen disable, floating enable")
                last_splash_action[wid] = now

    game_windows = [w for w in windows if is_game_window(w, pid_env_cache)]
    any_focused = any(w.get("focused", False) for w in windows)

    if game_windows:
        new_games = [g for g in game_windows if g["id"] not in seen_game_ids]
        for g in game_windows:
            seen_game_ids.add(g["id"])

        focused_game = next((g for g in game_windows if g.get("focused", False)), None)

        if new_games:
            target = max(new_games, key=rect_area)
            cid = target["id"]
            is_fs = target.get("fullscreen_mode") == 1
            is_foc = target.get("focused", False)
            if not is_fs or not is_foc:
                wp = target.get("window_properties") or {}
                log(
                    f"Priorizando novo jogo ({reason}): ID={cid}, "
                    f"Title='{target.get('name')}', Class='{wp.get('class')}' "
                    f"(fullscreen={is_fs}, focused={is_foc})"
                )
                run_sway_cmd(f"[con_id={cid}] focus; [con_id={cid}] fullscreen enable")
                last_fs_action[cid] = now
        elif focused_game is not None and focused_game.get("fullscreen_mode") != 1:
            cid = focused_game["id"]
            if now - last_fs_action.get(cid, 0.0) >= FULLSCREEN_RECOVERY_COOLDOWN_S:
                wp = focused_game.get("window_properties") or {}
                log(
                    f"Restaurando fullscreen do jogo focado ({reason}): ID={cid}, "
                    f"Title='{focused_game.get('name')}', Class='{wp.get('class')}'"
                )
                run_sway_cmd(f"[con_id={cid}] fullscreen enable")
                last_fs_action[cid] = now
        elif not any_focused:
            target = max(game_windows, key=rect_area)
            cid = target["id"]
            if now - last_fs_action.get(cid, 0.0) >= UNFOCUSED_RECOVERY_COOLDOWN_S:
                wp = target.get("window_properties") or {}
                log(
                    f"Devolvendo foco e fullscreen ao jogo ({reason}): ID={cid}, "
                    f"Title='{target.get('name')}', Class='{wp.get('class')}'"
                )
                run_sway_cmd(f"[con_id={cid}] focus; [con_id={cid}] fullscreen enable")
                last_fs_action[cid] = now

        return True

    # Sem jogos abertos: garante que o Steam Big Picture não fique perdido sem foco
    steam_wins = [w for w in windows if is_steam_bp(w)]
    if steam_wins:
        bp_win = steam_wins[0]
        if bp_win.get("type") == "floating_con":
            run_sway_cmd(f"[con_id={bp_win['id']}] floating disable")
        if not any_focused:
            run_sway_cmd(f"[con_id={bp_win['id']}] focus")

    return False


def wait_for_sway_socket(sway_sock: str, timeout_s: float = 30.0) -> bool:
    deadline = time.monotonic() + timeout_s
    while time.monotonic() < deadline:
        if os.path.exists(sway_sock):
            return True
        time.sleep(0.5)
    return os.path.exists(sway_sock)


def main() -> None:
    log("Iniciando daemon de gerenciamento de janelas para Steam...")

    sway_sock = os.environ.get("SWAYSOCK", "/run/user/wolf/sway.socket")
    if not wait_for_sway_socket(sway_sock, timeout_s=30.0):
        log("Aviso: Socket do Sway não encontrado nos primeiros 30s; aguardando com backoff...")

    state = {
        "seen_game_ids": set(),
        "last_fs_action": {},
        "last_splash_action": {},
        "pid_env_cache": {},
    }
    has_active_games = enforce_window_rules(state, reason="startup")

    while True:
        if not os.path.exists(sway_sock):
            time.sleep(1.5)
            continue

        proc = None
        try:
            proc = subprocess.Popen(
                ["swaymsg", "-t", "subscribe", "-m", '["window", "workspace"]'],
                stdout=subprocess.PIPE,
                stderr=subprocess.DEVNULL,
                text=True,
            )

            last_enforce = time.monotonic()
            while True:
                poll_interval = ACTIVE_POLL_INTERVAL_S if has_active_games else IDLE_POLL_INTERVAL_S
                rlist, _, _ = select.select([proc.stdout], [], [], poll_interval)
                if rlist:
                    line = proc.stdout.readline()
                    if not line:
                        break
                    try:
                        ev = json.loads(line)
                        change = ev.get("change", "")
                    except Exception:
                        change = ""
                    if change in ("new", "close", "focus", "move", "fullscreen_mode", "title", ""):
                        has_active_games = enforce_window_rules(state, reason=f"event:{change or 'raw'}")
                        last_enforce = time.monotonic()
                elif time.monotonic() - last_enforce >= poll_interval:
                    has_active_games = enforce_window_rules(state, reason="fallback-poll")
                    last_enforce = time.monotonic()
        except Exception as e:
            log(f"Exceção no loop de eventos: {e}")
        finally:
            if proc is not None:
                try:
                    proc.terminate()
                    proc.wait(timeout=2)
                except Exception:
                    try:
                        proc.kill()
                        proc.wait(timeout=2)
                    except Exception:
                        pass
            time.sleep(1.5)


if __name__ == "__main__":
    main()
