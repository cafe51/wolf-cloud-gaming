# Runbooks Operacionais — Wolf Cloud Gaming

Procedimentos práticos para operar o servidor, adicionar componentes e manter o repositório Git sincronizado e sanitizado.

---

## 1. Operação e Diagnóstico do Servidor

> **Atenção:** reiniciar o `wolf` derruba qualquer sessão Moonlight ativa. Sempre confirme com o usuário antes de reiniciar em produção.

```bash
# Status do serviço, containers e processos internos do Wolf (supervisord)
sudo systemctl status wolf
docker compose ps
docker exec wolf supervisorctl status

# Logs do Wolf e verificação de encoder VAAPI / controle virtual
docker logs -f wolf
docker logs wolf 2>&1 | grep -E "Using.*encoder|Creating Xbox"

# Auditar prefixos Steam/Heroic órfãos no SSD (somente leitura por padrão; --clean remove órfãos sem saves)
./profiles/default/bin/audit-orphan-prefixes.sh
./profiles/default/bin/audit-orphan-prefixes.sh --clean

# Validar sintaxe do compose após alterações
docker compose config

# Reiniciar (somente com confirmação em produção)
sudo systemctl restart wolf
```

Logs úteis dentro dos containers / host:
- Heroic: `logs/heroic.log` (montado em `/logs/heroic.log`).
- Dolphin Standalone: `/tmp/dolphin.log` (dentro do container ES-DE).
- Steam Window Manager: `/tmp/steam-window-manager.log` (dentro do container Steam).
- Steam Tools SSD Sync: `/tmp/steam-tools-ssd.log` (dentro do container Steam).

**Nota sobre `wolf.service`:** o arquivo ativo no sistema fica em `/etc/systemd/system/wolf.service` (cópia independente do arquivo no repo). Ao alterar o unit em produção, copie para `/etc/systemd/system/wolf.service` e execute `sudo systemctl daemon-reload`.

---

## 2. Alterar `config.toml` e Sincronizar `config.example.toml`

1. Edite a configuração ativa em `/etc/wolf/cfg/config.toml` (acessível por `./config.toml`).
2. Para **EmulationStation**, verifique se a alteração se aplica tanto à variante **720p** quanto à **1080p** (**Steam** e **Heroic** são apps únicos com resolução dinâmica controlada pelo Moonlight).
3. Se a mudança fizer parte da stack replicável, replique-a em `config.example.toml` substituindo caminhos locais pelos placeholders esperados por `setup.sh`:
   - `${WOLF_BASE_DIR}` -> `/opt/wolf-data`
   - `${ROMS_DIR}` -> `/home/user/roms-gdrive`
   - `${STEAM_LIBRARY_DIR}` -> `/mnt/storage/games/steam`
   - `${HEROIC_GAMES_DIR}` -> `/mnt/storage/games/heroic`
4. Nunca copie blocos `[[paired_clients]]`, `uuid` real ou caminhos pessoais para `config.example.toml`.
5. Para aplicar mudanças no `config.toml`, o Wolf precisa ser reiniciado (com confirmação do usuário).

---

## 3. Adicionar Novo Emulador, Wrapper ou App

1. Adicione o script/wrapper em `profiles/default/bin/` e aplique `chmod +x`.
2. Valide a sintaxe antes de testar no container:
   - Shell: `bash -n <script>`
   - Python: `python3 -m py_compile <script.py>`
3. Se depender de `.AppImage`, extraia com `--appimage-extract` para uma pasta ignorada pelo `.gitignore` e monte como `:ro` no container.
4. Adicione os bind-mounts necessários no app correspondente em `/etc/wolf/cfg/config.toml` (em ambas as variantes se for ES-DE, ou no app único para Steam/Heroic) e espelhe de forma sanitizada em `config.example.toml`.
5. Se for integrado ao EmulationStation, ajuste `profiles/default/es-de-config/custom_systems/`.
6. Documente o novo componente em `docs/components.md` (e só adicione ao `GEMINI.md` se criar um novo invariante global sempre-ativo).

---

## 4. Checklist Pré-Commit e Push (GitHub)

O ambiente local é sempre a fonte de verdade; o GitHub serve como backup e vitrine pública. Antes de commitar ou enviar (`git push`):

1. Execute `git status` e `git diff` (ou `git diff --cached`) para revisar tudo que vai entrar no commit.
2. Confirme que **nenhum** arquivo sensível ou pesado foi incluído:
   - `config.toml`, `config-edited.toml`, `.env`, `state/`, `backups/`, `logs/`, `*.local.md`, ROMs, saves, `.deb`, `.iso` ou pastas extraídas (`squashfs-root/`).
3. Verifique que arquivos públicos (`GEMINI.md`, `docs/*.md`, `config.example.toml`, `.env.example`) não contêm segredos, certificados, IPs privados ou caminhos/usuários locais não intencionais.
   - *Atenção especial ao `wolf.service`:* o arquivo versionado no repositório deve permanecer sempre como template sanitizado (`User=YOUR_USERNAME`, `WorkingDirectory=/opt/wolf-data`); a versão real com usuário/mounts locais fica apenas em `/etc/systemd/system/wolf.service` e documentada em `docs/host.local.md`.
4. Valide `docker compose config` caso `docker-compose.yml` tenha sido alterado, além de `bash -n` nos scripts shell e `python3 -m py_compile` nos scripts Python.

---

## 5. Atualização Segura de Imagens Docker

Antes de atualizar `wolf:stable`, `steam:edge` ou `xfce:edge`:

1. Confirme que não há sessão Moonlight ativa (`docker ps`) e verifique o espaço livre no SSD raiz (`df -h /`).
2. Crie tags de rollback (0 bytes extras) antes do `pull`:
   ```bash
   docker tag ghcr.io/games-on-whales/wolf:stable ghcr.io/games-on-whales/wolf:rollback
   docker tag ghcr.io/games-on-whales/steam:edge ghcr.io/games-on-whales/steam:rollback
   docker tag ghcr.io/games-on-whales/xfce:edge ghcr.io/games-on-whales/xfce:rollback
   ```
3. Baixe as novas imagens (`docker compose pull && docker pull ghcr.io/games-on-whales/steam:edge && docker pull ghcr.io/games-on-whales/xfce:edge`).
4. **Checagem `xfce:edge` (Heroic i386):** valide se a versão de `mesa-libgallium` na nova imagem ainda casa com os `.deb` em `~/.config/heroic/apt-cache/` (o `10-gamepad-udev.sh` pula o `dpkg -i` com aviso em caso de mismatch, sem corromper o container).
5. Reinicie o serviço com confirmação (`sudo systemctl restart wolf`) e valide logs (`VAAPI`, `wolf.sock`) e sessões Steam/Heroic. Somente após aprovar, remova as tags `:rollback` (`docker image prune -f`).
