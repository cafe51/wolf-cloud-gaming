# Arquitetura Técnica — Wolf Cloud Gaming

Referência arquitetural para agentes e manutenção do stack. Para valores concretos do host atual (caminhos, GPU, partições), consulte `.env` e `docs/host.local.md` (locais, ignorados pelo Git).

---

## 1. Modelo de Operação e Fonte de Verdade

- **Multi-seat virtual sob demanda:** em vez de espelhar o desktop físico do host, o Wolf sobe containers Docker efêmeros com compositor **Wayland/Sway** e servidor **PulseAudio** dedicados por sessão Moonlight.
- **Host local como fonte de verdade:** o ambiente rodando na máquina local é a referência funcional. O repositório Git atua como backup de código/documentação e vitrine pública com templates sanitizados.
- **Ciclo de vida:**
  - `docker-compose.yml` define o serviço principal `wolf` (`network_mode: host`, acesso a `/var/run/docker.sock`, `/etc/wolf`, `/etc/wolf/sockets:/run/user/wolf`, `/dev/dri`, `/dev/uinput`, `/dev/uhid`, cgroup `c 13:* rmw`, rotação de logs `json-file` `20m` × `3`, `healthcheck` validando `wolf.sock` + processo `wolf` + porta HTTPS `47984`/`0xBB70` em `LISTEN` e hook `profiles/default/bin/wolf-fatal-guard.sh:/etc/cont-init.d/99-wolf-fatal-guard.sh:ro`).
  - Como a imagem `wolf:stable` executa `supervisord` como PID 1 gerenciando `pulseaudio` e `wolf`, uma falha de inicialização do `wolf` (`PROCESS_STATE_FATAL`) manteria o container vivo apenas com o `pulseaudio`, neutralizando o `Restart=on-failure` do `systemd`. O `wolf-fatal-guard.sh` registra um `eventlistener` zero-polling no `supervisord` (e amplia `startretries=5`) que encerra o container com código `!= 0` caso `wolf` entre em `FATAL`, garantindo auto-recuperação pelo `wolf.service`.
  - O bind mount `/etc/wolf/sockets:/run/user/wolf` evita a criação de volumes Docker anônimos a cada reinício e expõe um caminho previsível para o socket da API (`wolf.sock`, montado em `/var/run/wolf` no container `Wolf-UI`). O estado dos apps fica em `/etc/wolf` (via `HOST_APPS_STATE_FOLDER`), dispensando `state/` / `WOLF_DATA_DIR`.
  - Em produção com `systemd` (`wolf.service`), mantém-se `restart: "no"` no compose para o `dockerd` nunca subir o Wolf antes da montagem de discos secundários (`RequiresMountsFor`), combinado com `Type=simple` no `systemd` (`docker compose up --force-recreate --remove-orphans --abort-on-container-exit --exit-code-from wolf` + `Restart=on-failure`), garantindo ordenação segura no boot **e** recuperação automática em caso de crash.

---

## 2. Configuração Ativa vs. Templates Públicos

| Arquivo | Papel | No Git? |
|---|---|---|
| `/etc/wolf/cfg/config.toml` (symlink `./config.toml`) | Configuração ativa lida pelo Wolf (inclui `[[paired_clients]]` e caminhos reais do host) | Não |
| `config.example.toml` | Template público sanitizado (v7) usado por `setup.sh` | Sim |
| `.env` | Variáveis locais (`WOLF_BASE_DIR`, `ROMS_DIR`, `STEAM_LIBRARY_DIR`, `HEROIC_GAMES_DIR`, `WOLF_RENDER_NODE`, etc.) | Não |
| `.env.example` | Template público de variáveis de ambiente | Sim |
| `docs/host.local.md` | Notas opcionais de hardware, mounts e storage do host local | Não (`*.local.md`) |

Placeholders substituídos automaticamente pelo `setup.sh` ao gerar `/etc/wolf/cfg/config.toml` a partir de `config.example.toml`:
- `/opt/wolf-data` -> `${WOLF_BASE_DIR}`
- `/home/user/roms-gdrive` -> `${ROMS_DIR}`
- `/mnt/storage/games/steam` -> `${STEAM_LIBRARY_DIR}`
- `/mnt/storage/games/heroic` -> `${HEROIC_GAMES_DIR}`

---

## 3. Pipeline de Streaming e Encoders (GStreamer)

- Os pipelines de vídeo/áudio ficam nos blocos `[gstreamer.*]` do `config.toml` (v7).
- Encoders suportados na configuração:
  - **VAAPI (`va`):** `vah264enc`, `vah265enc`, `vaav1enc` + `vapostproc` (prioritário em GPUs AMD/Intel via `WOLF_RENDER_NODE`, padrão `/dev/dri/renderD128`).
  - **NVIDIA (`nvcodec`):** `nvh264enc`, `nvh265enc`, `nvav1enc`.
  - **Intel QSV (`qsv`):** `qsvh264enc`, `qsvh265enc`, `qsvav1enc`.
  - **Software fallback:** `x264enc`, `x265enc` *(o fallback `av1enc`/`aom` em software foi removido intencionalmente para impedir que clientes Moonlight negociem AV1 por CPU em GPUs sem encoder AV1 em hardware)*.
- O Wolf testa `check_elements` na subida e ignora automaticamente encoders incompatíveis com a GPU presente.

---

## 4. Padrão de Containers (`s6-overlay` + `apt-cache`)

Os containers de apps (`steam:edge`, `es-de:edge`, `xfce:edge`, `wolf-ui:main`) seguem o padrão `games-on-whales` com `s6-overlay`:
- Scripts montados em `/etc/cont-init.d/*.sh` executam em ordem lexicográfica como `root` antes do aplicativo subir.
- Dependências adicionais (como `dolphin-emu`, `xwayland`, `xdotool`, `python3-evdev` ou bibliotecas `i386` no Heroic) podem ser instaladas rapidamente usando caches persistentes de pacotes `.deb` (`apt-cache`) montados do host, evitando reconstruir imagens upstream.
- Aplicações distribuídas como `.AppImage` (ex.: Heroic, Ryujinx) são executadas **extraídas (`squashfs-root`)**, pois montagens FUSE internas falham em containers Docker convencionais.

---

## 5. Restrições de Host Linux, Storage e Dispositivos

1. **Docker `overlay2` vs. NTFS:** o `data-root` do Docker deve permanecer em filesystem POSIX nativo (ex.: `ext4`), pois `overlay2` requer chamadas como `renameat2` incompatíveis com partições NTFS/FUSE. O estado do cliente Steam do Wolf (`/etc/wolf/shared/steam-data`), a configuração e prefixos do Heroic nos templates (`/etc/wolf/shared/heroic-config`, `/etc/wolf/shared/heroic-prefixes`), o cache de shaders Mesa compartilhado entre `WolfSteam` e `WolfHeroic` (`/etc/wolf/shared/mesa-cache:/home/retro/.cache/mesa_shader_cache_db:rw`) e as ferramentas `Proton` / `SteamLinuxRuntime` (sincronizadas para o SSD via `97-sync-steam-tools-ssd.sh`, usando `/etc/wolf/shared/steam-tools` por padrão nos templates criados pelo `setup.sh`) também devem residir em cópia única no SSD `ext4` para evitar gargalo de I/O em dezenas de milhares de arquivos pequenos, mantendo apenas as instalações de jogos (`steamapps`/biblioteca Heroic) no storage secundário via bind mount.
2. **ROMs via `rclone` FUSE:** exige `user_allow_other` habilitado em `/etc/fuse.conf` (configurado pelo `setup.sh`) para que os containers enxerguem a montagem do host.
3. **Gamepads virtuais (`uhid` / `uinput`) e isolamento de seats (`seat9`):**
   - Módulos `uhid` e `uinput` devem estar carregados no boot (`/etc/modules-load.d/uhid.conf`).
   - A regra `/etc/udev/rules.d/85-wolf-virtual-inputs.rules` (versionada em `85-wolf-virtual-inputs.rules` na raiz do repo e instalada pelo `setup.sh`) configura permissões de `/dev/uinput` e `/dev/uhid` **e** atribui `ID_SEAT=seat9` aos gamepads virtuais do Wolf, mantendo-os legíveis nos containers (`0666`) sem disparar inputs no `seat0` (desktop físico do host).
4. **Reserva de portas no kernel (`net.ipv4.ip_local_reserved_ports`):**
   - As portas do Wolf (`47984`, `47989`, `47998-48010`, `48100-48110`, `48200-48210`) situam-se dentro da faixa padrão de portas efêmeras de cliente do Linux (`32768..60999`). O arquivo `/etc/sysctl.d/90-wolf-reserved-ports.conf` (versionado em `90-wolf-reserved-ports.conf` e instalado pelo `setup.sh`) reserva essas portas contra alocação automática em conexões locais de saída, impedindo falhas `EADDRINUSE` na subida do Wolf sem restringir o `bind()` explícito do servidor.
