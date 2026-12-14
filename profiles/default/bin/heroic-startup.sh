#!/usr/bin/env bash
# ==============================================================================
# Heroic Games Launcher Startup (Sway + Xwayland + dbus-run-session)
# ==============================================================================
# Executado como usuário `retro` em /opt/gow/startup.sh dentro de xfce:edge.
# - Trunca /logs/heroic.log a cada sessão (sem crescimento infinito / set -x).
# - Roda sobre Sway com `xwayland enable` na resolução dinâmica do Moonlight
#   (suporte a xdg_activation_v1 + fallback X11 para Protons/jogos antigos).
# - Encerra o Sway (e o container) assim que o Heroic fecha (sem sleep infinity).
# - Isolamento e metadados udev de controles são tratados como root pelo
#   /etc/cont-init.d/99-isolate-inputs.sh.
# ==============================================================================
set -e

mkdir -p /logs 2>/dev/null || true
exec > >(tee /logs/heroic.log) 2>&1

source /opt/gow/bash-lib/utils.sh

gow_log "[Heroic] Iniciando sessão (resolução alvo: ${GAMESCOPE_WIDTH:-1920}x${GAMESCOPE_HEIGHT:-1080})"

# Diagnóstico imediato sem bloquear o boot (o Wolf cria pads virtuais sob demanda)
if compgen -G "/dev/input/js*" >/dev/null 2>&1; then
  gow_log "[Heroic] Gamepad(s) já presente(s): $(ls /dev/input/js* 2>/dev/null | tr '\n' ' ')"
else
  gow_log "[Heroic] Nenhum /dev/input/js* no boot (será detectado dinamicamente quando o cliente conectar)."
fi

export GAMESCOPE_WIDTH="${GAMESCOPE_WIDTH:-1920}"
export GAMESCOPE_HEIGHT="${GAMESCOPE_HEIGHT:-1080}"
export XDG_CURRENT_DESKTOP="sway"
export XDG_SESSION_DESKTOP="sway"
export XDG_SESSION_TYPE="wayland"
export GDK_BACKEND="wayland,x11"
export QT_QPA_PLATFORM="wayland;xcb"
export SDL_VIDEO_MINIMIZE_ON_FOCUS_LOSS="0"
HEROIC_DIR="/opt/Heroic"
[ -x "${HEROIC_DIR}/heroic" ] || HEROIC_DIR="/opt/heroic"
export APPDIR="${HEROIC_DIR}"

SWAY_CFG="${XDG_RUNTIME_DIR:-/tmp}/sway-heroic.conf"
GUARD_PY="${XDG_RUNTIME_DIR:-/tmp}/heroic-fullscreen-guard.py"
mkdir -p "$(dirname "$SWAY_CFG")"

cat > "$GUARD_PY" <<'PYEOF'
#!/usr/bin/env python3
import json
import subprocess
import time

NON_GAME_TYPES = {
    "dialog",
    "utility",
    "toolbar",
    "popup_menu",
    "dropdown_menu",
    "tooltip",
    "notification",
    "combo",
    "dnd",
    "splash",
    "menu",
}

EXCLUDED_NAMES = {
    "heroic",
    "winecfg.exe",
    "regedit.exe",
    "msiexec.exe",
    "notepad.exe",
    "explorer.exe",
    "winetricks",
    "zenity",
    "yad",
    "epicwebhelper.exe",
    "epicgameslauncher.exe",
    "socialclubhelper.exe",
    "eadesktop.exe",
    "ealauncher.exe",
    "eacefsubprocess.exe",
    "eabackgroundservice.exe",
    "qtwebengineprocess.exe",
    "xdg-desktop-portal-gtk",
    "xdg-desktop-portal",
}


def is_splash_or_helper(node: dict) -> bool:
    wp = node.get("window_properties") or {}
    wtype = (wp.get("window_type") or "").strip().lower()
    wclass = (wp.get("class") or "").strip().lower()
    winst = (wp.get("instance") or "").strip().lower()
    appid = (node.get("app_id") or "").strip().lower()
    title = (node.get("name") or wp.get("title") or "").strip().lower()
    if wtype in NON_GAME_TYPES or wp.get("transient_for"):
        return True
    if wclass in EXCLUDED_NAMES or winst in EXCLUDED_NAMES or appid in EXCLUDED_NAMES:
        return True
    if appid.startswith("xdg-desktop-portal"):
        return True
    return "splash" in title or "splash" in wclass or "splash" in winst


def collect_windows(node: dict) -> list:
    wins = []
    if "id" in node and (node.get("shell") or node.get("window_properties") or node.get("app_id")):
        wins.append(node)
    for child in node.get("nodes", []) + node.get("floating_nodes", []):
        wins.extend(collect_windows(child))
    return wins


def find_game_windows(windows: list) -> list:
    games = []
    for node in windows:
        if node.get("type") == "floating_con":
            continue
        shell = (node.get("shell") or "").lower()
        if shell not in ("xwayland", "xdg_shell"):
            continue
        if is_splash_or_helper(node):
            continue
        rect = node.get("rect") or {}
        if (rect.get("width", 0) or 0) >= 640 and (rect.get("height", 0) or 0) >= 360:
            games.append(node)
    return games


def get_tree():
    try:
        p = subprocess.run(["swaymsg", "-t", "get_tree"], capture_output=True, text=True, timeout=2)
        if p.returncode == 0 and p.stdout:
            return json.loads(p.stdout)
    except Exception:
        pass
    return None


def reconcile(last_action: dict, last_demote: dict, last_global: float) -> float:
    now = time.monotonic()
    if now - last_global < 0.4:
        return last_global

    tree = get_tree()
    if not tree:
        return last_global

    windows = collect_windows(tree)
    present_all = {w["id"] for w in windows}
    for d in (last_action, last_demote):
        for cid in list(d):
            if cid not in present_all:
                del d[cid]

    # Rebaixa splashes/helpers Xwayland que tenham entrado em fullscreen pela regra inicial
    acted_time = last_global
    for w in windows:
        cid = w["id"]
        wp = w.get("window_properties") or {}
        wclass = (wp.get("class") or "").strip().lower()
        appid = (w.get("app_id") or "").strip().lower()
        if "heroic" in (wclass, appid):
            continue
        if w.get("fullscreen_mode") == 1 and is_splash_or_helper(w):
            if now - last_demote.get(cid, 0.0) >= 2.0:
                try:
                    subprocess.run(
                        ["swaymsg", f"[con_id={cid}] fullscreen disable, floating enable"],
                        stdout=subprocess.DEVNULL,
                        stderr=subprocess.DEVNULL,
                        timeout=2,
                    )
                    last_demote[cid] = now
                    acted_time = now
                except Exception:
                    pass

    games = find_game_windows(windows)
    if not games:
        return acted_time

    # Invariante anti-loop: se qualquer jogo válido já está em fullscreen, não faz nada
    if any(g.get("fullscreen_mode") == 1 for g in games):
        return acted_time

    target = max(
        games,
        key=lambda g: (g.get("rect") or {}).get("width", 0) * (g.get("rect") or {}).get("height", 0),
    )
    cid = target["id"]
    if now - last_action.get(cid, 0.0) < 2.0:
        return acted_time

    try:
        subprocess.run(
            ["swaymsg", f"[con_id={cid}] fullscreen enable, focus"],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=2,
        )
        last_action[cid] = now
        return now
    except Exception:
        return acted_time


def main() -> None:
    last_action = {}
    last_demote = {}
    last_global = 0.0
    while True:
        proc = subprocess.Popen(
            ["swaymsg", "-t", "subscribe", "-m", '["window"]'],
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            text=True,
        )
        eof = False
        try:
            assert proc.stdout is not None
            for line in proc.stdout:
                line = line.strip()
                if not line:
                    continue
                try:
                    ev = json.loads(line)
                except Exception:
                    continue
                if ev.get("change") in ("new", "close", "fullscreen_mode", "title"):
                    last_global = reconcile(last_action, last_demote, last_global)
            eof = True
        finally:
            try:
                proc.terminate()
                proc.wait(timeout=2)
            except Exception:
                pass
        if eof and proc.returncode == 0:
            break
        time.sleep(0.5)


if __name__ == "__main__":
    main()
PYEOF
chmod +x "$GUARD_PY"

cat > "$SWAY_CFG" <<EOF
# Configuração Sway dedicada para Heroic Games Launcher no Wolf
xwayland enable
workspace_layout tabbed
default_border none
default_floating_border pixel 2

output * resolution ${GAMESCOPE_WIDTH}x${GAMESCOPE_HEIGHT} position 0,0

# Atalhos de emergência por teclado
bindsym Mod1+F4 kill
bindsym Mod1+Shift+q kill

# Jogos Proton/Wine/Gamescope (Xwayland e Wayland nativo via app_id) em tela cheia com foco
for_window [shell="xwayland"] fullscreen enable, focus
for_window [class="^steam_app_.*"] fullscreen enable, focus
for_window [class="(?i)^(wine|wine64|proton|steam_proton|gamescope).*"] fullscreen enable, focus
for_window [class="(?i).*\\.exe$"] fullscreen enable, focus
for_window [app_id="^steam_app_.*"] fullscreen enable, focus
for_window [app_id="(?i)^(wine|wine64|proton|steam_proton|gamescope).*"] fullscreen enable, focus
for_window [app_id="(?i).*\\.exe$"] fullscreen enable, focus

# Janela principal do Heroic ocupando 100% em aba
for_window [app_id="heroic"] fullscreen disable, layout tabbed
for_window [class="(?i)^heroic$"] fullscreen disable, layout tabbed

# Diálogos, menus, dropdowns, tooltips, notificações, splashes e helpers flutuantes (sobrescrevem fullscreen)
for_window [window_type="dialog"] floating enable, fullscreen disable
for_window [window_type="utility"] floating enable, fullscreen disable
for_window [window_type="toolbar"] floating enable, fullscreen disable
for_window [window_type="menu"] floating enable, fullscreen disable
for_window [window_type="dropdown_menu"] floating enable, fullscreen disable
for_window [window_type="popup_menu"] floating enable, fullscreen disable
for_window [window_type="tooltip"] floating enable, fullscreen disable
for_window [window_type="notification"] floating enable, fullscreen disable
for_window [window_type="combo"] floating enable, fullscreen disable
for_window [window_type="splash"] floating enable, fullscreen disable
for_window [title="(?i).*splash.*"] floating enable, fullscreen disable
for_window [class="(?i)^(winecfg\\.exe|regedit\\.exe|msiexec\\.exe|notepad\\.exe|winetricks|zenity|yad|epicwebhelper\\.exe|epicgameslauncher\\.exe|socialclubhelper\\.exe|eadesktop\\.exe|ealauncher\\.exe|eacefsubprocess\\.exe|eabackgroundservice\\.exe|qtwebengineprocess\\.exe)$"] floating enable, fullscreen disable
for_window [app_id="(?i)^(zenity|yad|winetricks|xdg-desktop-portal.*)$"] floating enable, fullscreen disable

# Watcher leve (orientado a eventos IPC) para restaurar fullscreen em jogos DX9/UE3 (ex.: Styx)
exec python3 "${GUARD_PY}"

# Inicia Heroic em Wayland nativo (com Xwayland disponível via Sway para jogos)
# e encerra o Sway automaticamente ao fechar o Heroic.
workspace main; exec sh -c '${HEROIC_DIR}/heroic --no-sandbox --ozone-platform=wayland --enable-features=UseOzonePlatform,WaylandWindowDecorations; swaymsg exit || killall sway'
EOF

gow_log "[Heroic] Subindo Sway + dbus-run-session (config: ${SWAY_CFG})..."
exec dbus-run-session -- sway --unsupported-gpu -c "$SWAY_CFG"
