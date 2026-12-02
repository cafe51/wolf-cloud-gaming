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
    "popup_menu",
    "dropdown_menu",
    "tooltip",
    "notification",
    "splash",
    "menu",
}


def find_xwayland_games(node: dict) -> list:
    games = []
    if "id" in node and (node.get("shell") or "").lower() == "xwayland":
        if node.get("type") != "floating_con":
            wp = node.get("window_properties") or {}
            wtype = (wp.get("window_type") or "").lower()
            wclass = (wp.get("class") or "").lower()
            winst = (wp.get("instance") or "").lower()
            appid = (node.get("app_id") or "").lower()
            title = (node.get("name") or wp.get("title") or "").lower()
            rect = node.get("rect") or {}
            w = rect.get("width", 0)
            h = rect.get("height", 0)
            if (
                wtype not in NON_GAME_TYPES
                and not wp.get("transient_for")
                and "heroic" not in (wclass, winst, appid)
                and "splash" not in title
                and w >= 640
                and h >= 360
            ):
                games.append(node)
    for child in node.get("nodes", []) + node.get("floating_nodes", []):
        games.extend(find_xwayland_games(child))
    return games


def get_tree():
    try:
        p = subprocess.run(["swaymsg", "-t", "get_tree"], capture_output=True, text=True, timeout=2)
        if p.returncode == 0 and p.stdout:
            return json.loads(p.stdout)
    except Exception:
        pass
    return None


def reconcile(last_action: dict, last_global: float) -> float:
    now = time.monotonic()
    if now - last_global < 0.4:
        return last_global

    tree = get_tree()
    if not tree:
        return last_global

    games = find_xwayland_games(tree)
    present = {g["id"] for g in games}
    for cid in list(last_action):
        if cid not in present:
            del last_action[cid]

    if not games:
        return last_global

    # Invariante anti-loop: se qualquer jogo válido já está em fullscreen, não faz nada
    if any(g.get("fullscreen_mode") == 1 for g in games):
        return last_global

    target = max(
        games,
        key=lambda g: (g.get("rect") or {}).get("width", 0) * (g.get("rect") or {}).get("height", 0),
    )
    cid = target["id"]
    if now - last_action.get(cid, 0.0) < 2.0:
        return last_global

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
        return last_global


def main() -> None:
    last_action = {}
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
                if ev.get("change") in ("new", "close", "fullscreen_mode"):
                    last_global = reconcile(last_action, last_global)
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

# Jogos Proton/Wine/Gamescope/Xwayland em tela cheia com foco automático (oculta barra de abas)
for_window [shell="xwayland"] fullscreen enable, focus
for_window [class="^steam_app_.*"] fullscreen enable, focus
for_window [class="(?i)^(wine|wine64|proton|steam_proton|gamescope).*"] fullscreen enable, focus
for_window [class="(?i).*\\.exe$"] fullscreen enable, focus

# Janela principal do Heroic ocupando 100% em aba
for_window [app_id="heroic"] layout tabbed
for_window [class="(?i)^heroic$"] fullscreen disable, layout tabbed

# Diálogos, popups de login, splashes e utilitários flutuantes (sobrescrevem xwayland)
for_window [window_type="dialog"] floating enable, fullscreen disable
for_window [window_type="utility"] floating enable, fullscreen disable
for_window [window_type="popup_menu"] floating enable, fullscreen disable
for_window [window_type="splash"] floating enable, fullscreen disable
for_window [title="(?i).*splash.*"] floating enable, fullscreen disable

# Watcher leve (orientado a eventos IPC) para restaurar fullscreen em jogos DX9/UE3 (ex.: Styx)
exec python3 "${GUARD_PY}"

# Inicia Heroic em Wayland nativo (com Xwayland disponível via Sway para jogos)
# e encerra o Sway automaticamente ao fechar o Heroic.
workspace main; exec sh -c '${HEROIC_DIR}/heroic --no-sandbox --ozone-platform=wayland --enable-features=UseOzonePlatform,WaylandWindowDecorations; swaymsg exit || killall sway'
EOF

gow_log "[Heroic] Subindo Sway + dbus-run-session (config: ${SWAY_CFG})..."
exec dbus-run-session -- sway --unsupported-gpu -c "$SWAY_CFG"
