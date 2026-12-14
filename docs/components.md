# Componentes Customizados e Wrappers

Documentação técnica dos scripts e daemons mantidos em `profiles/default/bin/` e `profiles/default/es-de-config/`. Leia a seção correspondente antes de alterar qualquer componente.

---

## 1. Isolamento de Inputs (`profiles/default/bin/dolphin-standalone/99-isolate-inputs.sh`)

- **Escopo real:** apesar de estar na pasta `dolphin-standalone/`, este script é montado em `/etc/cont-init.d/99-isolate-inputs.sh:ro` nos containers **Steam, EmulationStation e Heroic** (executado via `source` pelo `/entrypoint.sh` como `root`, com `set -e` ativo). Qualquer alteração nele impacta todos esses apps.
- **O que faz:**
  1. Aplica isolamento imediato no boot do container e sobe um **daemon único** (`--isolate-inputs-daemon`, protegido por PID file `/run/isolate-inputs.pid`) usando uma engine **Python stdlib orientada a eventos `NETLINK_KOBJECT_UEVENT`** (zero forks de subprocessos, com fallback em Bash puro caso `python3` esteja ausente). Em idle consome ~0% de CPU e entra em janela rápida de reconciliação (`0,25s` por `2,5s`) ao receber uevents de `input`, além de checar mudanças em `/dev/input` e reconciliar a cada 10s.
  2. **Gamepads virtuais do Wolf:** aplica `chmod 0666` e gera metadados udev completos em `/run/udev/data/c<major>:<minor>` lendo `major:minor` **em decimal** direto de `/sys/class/input/<dev>/dev` (perfil Xbox One `045e:02ea` para pads Xbox, sobrescrevendo stubs mínimos do `fake-udev` em reconexões; metadados genéricos de joystick para PS5/Nintendo). Dispositivos `*[Ww]olf*` **nunca** são pré-criados via `mknod` pelo daemon (evitando corrida `File exists` que abortava o `fake-udev` do Wolf), e dispositivos não-gamepad (`mouse`, `keyboard`, `touch`, `trackpad`, `keypad`, `motion sensors`) são preservados intactos.
  3. **Controles virtuais do Steam Input (`/sys/devices/virtual/*`, não-Wolf):** como containers Docker não executam `udevd`, o daemon varre `/sys/class/input/{js*,event*}`, cria automaticamente via `mknod` (com `0666`) qualquer nó `/dev/input/*` ausente para gamepads virtuais não-Wolf criados por `/dev/uinput`, grava os metadados udev (perfil Valve `28de:11ff` para Steam Virtual Gamepad ou genérico) e remove nós virtuais órfãos (`0:0:666`) + seus arquivos `/run/udev/data/c<major>:<minor>` assim que o dispositivo sai do sysfs (ex.: desconexão/descanso de tela do Moonlight).
  4. **Joysticks/gamepads físicos do host (fora de `/sys/devices/virtual/*`):** bloqueados dentro do container com `chmod 000` para evitar roubo de slot ou inputs cruzados (sem afetar teclados/mouses/trackpads).

---

## 2. Dolphin Standalone (`profiles/default/bin/dolphin-standalone/`)

- **Motivação:** o core `dolphin_libretro.so` não suporta códigos Gecko/ActionReplay (`codehandler.bin`) necessários para hacks widescreen 16:9 no GameCube, exigindo o Dolphin standalone.
- **Inicialização (`s6-overlay` no container ES-DE):**
  - `init-dolphin.sh` (`/etc/cont-init.d/89-dolphin.sh:ro`): instala `dolphin-emu`, `xwayland`, `xdotool`, `python3-evdev`, `evtest`, `wmctrl`, `openbox` e dependências Qt/Wayland.
  - `init-dolphin-sys.sh` (`/etc/cont-init.d/90-dolphin-sys.sh:ro`): aguarda `/usr/games/dolphin-emu-nogui` existir e sobrescreve a pasta `sys/` com arquivos atualizados (ex.: `GameSettings`) caso `/tmp/dolphin-sys-v2606` esteja montado.
- **Wrapper de execução (`run-dolphin.sh`):**
  - Montado em `/home/retro/dolphin-standalone/run-dolphin.sh:ro` e invocado pelo sistema `gc` em `profiles/default/es-de-config/custom_systems/es_systems.xml`.
  - **Prevenção de double-input:** como o Dolphin lê `/dev/input/event*` diretamente em paralelo ao frontend, o wrapper congela o ES-DE com `kill -STOP $(pidof es-de)` antes de abrir o jogo e descongela com `kill -CONT` no `trap EXIT`.
  - Sobe um **Xwayland dedicado (`:5 -fullscreen`)**, configura áudio no socket do Wolf (`PULSE_SERVER="unix:/run/user/wolf/pulse-socket"`, `PULSE_LATENCY_MSEC=30`, `CUBEB_BACKEND=pulse`) e executa `/usr/games/dolphin-emu-nogui -p x11 -a HLE -C Display.Fullscreen=True -e "$2"`.
  - Log dentro do container: `/tmp/dolphin.log`.
- **Watchdog de hotkeys (`dolphin-hotkeys.py`):**
  - `dolphin-emu-nogui` ignora `Hotkeys.ini`, mas o backend X11 aceita teclas nativas (`PlatformX11.cpp`).
  - O daemon lê o evdev cujo nome contém `Wolf X-Box One` e injeta teclas no display `:5` via `xdotool`:
    - `Guide (BTN_MODE) + Start` -> `Escape` (sair do jogo e voltar ao ES-DE)
    - `Guide + X (BTN_WEST)` -> `F9` (screenshot)
    - `Guide + Y (BTN_NORTH)` -> `F10` (pausar/retomar)
    - `Guide + LB (BTN_TL)` -> `F1` (load state slot 1)
    - `Guide + RB (BTN_TR)` -> `Shift+F1` (save state slot 1)

---

## 3. Steam Window Manager (`profiles/default/bin/steam-window-manager/`)

- **Motivação:** no Sway, jogos rodando via Proton/Wine/Gamescope ou lançados por atalhos do Heroic (`--no-gui`) frequentemente perdiam foco, abriam em split screen ou ficavam atrás do Steam Big Picture.
- **Arquivos montados no container consolidado `Steam` (`WolfSteam`, resolução dinâmica controlada pelo Moonlight):**
  - `sway-steam.conf` (`/etc/sway/config.d/98-steam-window-manager.conf:ro`): força `workspace_layout tabbed`, aplica `fullscreen enable, focus` a jogos X11/Xwayland restritos a `window_type="normal"` (`steam_app_*`, `wine*`, `proton*`, `gamescope*`, `*.exe`) e a jogos/wrappers Wayland nativos via `app_id`, mantendo `dialog`, `utility`, `toolbar`, `menu`, `dropdown_menu`, `popup_menu`, `tooltip`, `notification`, `combo`, `splash` e títulos `*splash*` em `floating enable, fullscreen disable`.
  - `97-sync-steam-tools-ssd.sh` (`/etc/cont-init.d/97-sync-steam-tools-ssd.sh:ro`): executado no boot do `WolfSteam` dentro de uma subshell compatível com `source` + `set -e` do `/entrypoint.sh` (usando apenas utilitários nativos da imagem, sem `rsync`). Varre `Proton *` e `SteamLinuxRuntime*` na biblioteca compartilhada (`steamapps/common`), valida marcadores de ferramenta Valve (protegendo jogos), ignora downloads/atualizações ativos (`downloading/` ou `StateFlags & 0x1F00`), exige folga mínima de `5 GiB` no SSD montado em `:rw` (`WOLF_STEAM_TOOLS_SSD_DIR`, pré-configurado como `/etc/wolf/shared/steam-tools` no template, ou auto-descoberta de `/home/*/.steam/debian-installation/steamapps/common`), remove bits `go-w` após a cópia do NTFS (`find "$tmp" ! -type l -exec chmod go-w {} +`) preservando executáveis e tolerando eventuais symlinks quebrados, migra ou deduplica para cópia única no SSD e cria symlinks transparentes na biblioteca de jogos. Também mantém o registro `.wolf-managed-tools` para executar **garbage collection reverso automático** quando uma ferramenta Valve é desinstalada na Steam (removendo a cópia no SSD e o `compatdata/<appid>` exclusivo da ferramenta, exceto se ainda referenciada pelo Heroic). Para auditoria/limpeza sob demanda de prefixos Wine/Proton órfãos de **jogos** (com proteção contra remoção acidental de saves locais), use `profiles/default/bin/audit-orphan-prefixes.sh`.
  - `init-steam-window-manager.sh` (`/etc/cont-init.d/98-steam-window-manager.sh:ro`): sincroniza `/etc/localtime` e `/etc/timezone` a partir de `TZ` (necessário para o sandbox `pressure-vessel`/`steamwebhelper` exibir o horário local correto), garante propriedade `retro:retro` no diretório-pai `/home/retro/.cache` (quando o mount do cache Mesa é novo) e inicia o daemon como usuário `retro` usando `SWAYSOCK=/run/user/wolf/sway.socket` (log em `/tmp/steam-window-manager.log`).
  - `steam-window-manager.py` (`/usr/local/bin/steam-window-manager.py:ro`): assina eventos IPC do Sway (`window`, `workspace`) com polling adaptativo (`1,5s` com jogo ativo / `5s` em idle) e `wait()` + backoff de 1,5s na reconexão. Classifica jogos Proton/Wine/Gamescope (`steam_app_*`, `*.exe`) e **jogos Linux nativos** lançados pela Steam (lendo `SteamAppId`/`SteamGameId` em `/proc/<pid>/environ`), filtrando `floating_con`, diálogos/transientes, janelas `< 640x360`, launchers (`eadesktop.exe`, helpers) e splashes. Rebaixa splashes `steam_app_*` que entrem em fullscreen pela regra base do Sway, restaura tela cheia com trava anti-loop (`cooldown` de `2s`) se um jogo focado sair de fullscreen após o splash (ex.: *Styx* na Steam), respeita o foco do usuário no Steam Big Picture/Overlay e encerra instâncias duplicadas de `gameoverlayui` anexadas a helpers (`SocialClubHelper.exe`, `CrGpuMain`, `epicwebhelper.exe`, `eabackgroundservice.exe`, `eacefsubprocess.exe`, `qtwebengineprocess.exe`).
- **Biblioteca única, estado/cache no SSD e limites:** o estado do cliente Steam do Wolf é montado a partir do SSD em `/etc/wolf/shared/steam-data:/home/retro/.steam:rw`, o cache de shaders Mesa é compartilhado com o Heroic via `/etc/wolf/shared/mesa-cache:/home/retro/.cache/mesa_shader_cache_db:rw`, e `/mnt/storage/games/steam/steamapps` é montado diretamente em `/home/retro/.steam/steam/steamapps:rw` (eliminando escolha duplicada de pasta na instalação), com `nofile=524288` para Esync/Proton, `MANGOHUD=0` (desativa injeção implícita da imagem `steam:edge` no modo Sway) e `PROTON_LOG` desativado globalmente (ativar por jogo apenas quando depurar).
- **Pitfall Unreal Engine / Proton (swapchain travado em fullscreen exclusivo):** usar Gamescope nas opções de lançamento do jogo na Steam: `gamescope -w 1280 -h 720 -r 60 -f -- %command%`.

---

## 4. Heroic Games Launcher (`profiles/default/bin/heroic-startup.sh` e `heroic-init.d/`)

- **Container base:** `ghcr.io/games-on-whales/xfce:edge` (app consolidado **`Heroic`** / `WolfHeroic`, resolução dinâmica controlada pelo Moonlight e `nofile=524288`).
- **Execução sem FUSE:** o AppImage do Heroic deve estar extraído em `profiles/default/bin/squashfs-root` (ignorado pelo Git) e montado em `/opt/Heroic:ro` (padronizado entre `WolfHeroic`, `WolfSteam` e host para que atalhos `--no-gui` e criados pelo Heroic funcionem nos três ambientes).
- **`heroic-startup.sh` (`/opt/gow/startup.sh:rw`):**
  - Trunca `/logs/heroic.log` a cada sessão (evitando crescimento infinito) e faz apenas checagem imediata de `/dev/input/js*` sem espera bloqueante no boot.
  - Gera `${XDG_RUNTIME_DIR:-/tmp}/sway-heroic.conf` com `xwayland enable`, `workspace_layout tabbed`, resolução dinâmica `${GAMESCOPE_WIDTH}x${GAMESCOPE_HEIGHT}`, regras `fullscreen enable, focus` para jogos Xwayland e Wayland nativos (`app_id`), exceções flutuantes completas (`dialog`, `utility`, `toolbar`, `menu`, `dropdown_menu`, `popup_menu`, `tooltip`, `notification`, `combo`, `splash`, `winecfg.exe` e helpers CEF/launchers) e um watcher leve via IPC do Sway (`heroic-fullscreen-guard.py`) que rebaixa splashes/helpers em tela cheia e restaura fullscreen em jogos `xwayland` ou `xdg_shell`.
  - Executa `dbus-run-session -- sway --unsupported-gpu -c "$SWAY_CFG"`, abrindo `/opt/Heroic/heroic --no-sandbox --ozone-platform=wayland --enable-features=UseOzonePlatform,WaylandWindowDecorations` (sem porta de debug `9222`) e encerrando o Sway automaticamente (`; swaymsg exit || killall sway`) ao fechar o Heroic.
  - Benefícios: suporte a foco `xdg_activation_v1`, fallback Xwayland automático para jogos/Protons antigos (ex.: `GE-Proton8-32`, `Proton 9`) e encerramento limpo da sessão Moonlight.
- **`heroic-init.d/10-gamepad-udev.sh` (`/etc/cont-init.d/10-gamepad-udev.sh:ro`):**
  - Sincroniza `/etc/localtime` e `/etc/timezone` a partir de `TZ`, garante propriedade `retro:retro` em `/home/retro/.config`, `/home/retro/.config/sway` e `/home/retro/.cache` (evitando erro `Permission denied` quando o Docker cria diretórios-pai como `root:root` por causa de bind mounts como `.config/heroic` e `.cache/mesa_shader_cache_db`, sem `chown -R` recursivo), inicia o D-Bus de sistema (`/run/dbus/system_bus_socket`) quando ausente e garante o symlink `.steam/steam -> .steam/debian-installation` tanto no home montado do host quanto em `/home/retro/.steam/steam` (`STEAM_COMPAT_CLIENT_INSTALL_PATH`). Compartilha `/etc/wolf/shared/mesa-cache:/home/retro/.cache/mesa_shader_cache_db:rw` com o `WolfSteam`.
  - Valida compatibilidade de versão (`mesa-libgallium` da imagem vs. `.deb` em `/home/retro/.config/heroic/apt-cache/`) antes de instalar libs `i386` (pulando com aviso explícito em caso de mismatch pós-`docker pull`).
  - Aplica o patch opcional de `steam.exe` dummy em prefixos Proton clássicos (`/home/*/Games/Heroic/Prefixes/default/...`). O isolamento de inputs e metadados udev dos controles fica centralizado exclusivamente em `99-isolate-inputs.sh`.
- **Nota operacional:** não abrir o Heroic no desktop do host simultaneamente à sessão do Wolf enquanto `~/.config/heroic` for compartilhado em `:rw`.

---

## 5. ES-DE, Switch (Ryujinx) e Diagnóstico

- **`profiles/default/bin/citron.AppImage` (NÃO RENOMEAR):**
  - Apesar da extensão `.AppImage`, é um script bash wrapper que exporta `LD_LIBRARY_PATH` e executa `/ryujinx/squashfs-root/AppRun "$@"`.
  - O ES-DE exige exatamente o nome `citron.AppImage` no seletor de emuladores de Nintendo Switch (`/Applications/citron.AppImage:ro`).
- **`profiles/default/bin/ryujinx-wrapper`:** remove as flags `-f` e `-g` (estilo Yuzu) antes de invocar `/ryujinx/squashfs-root/AppRun`.
- **`profiles/default/bin/controller-debug` (NÃO MOVER):** montado diretamente em `/home/retro/controller-debug:ro` no container do ES-DE.
- **`profiles/default/es-de-config/custom_systems/`:** define launchers customizados do ES-DE (ex.: `es_systems.xml` redirecionando `gc` para `run-dolphin.sh`).
