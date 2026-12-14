#!/usr/bin/env bash
# ==============================================================================
# Wolf Supervisord Fatal Guard (/etc/cont-init.d/99-wolf-fatal-guard.sh)
# ==============================================================================
# Executado via `source` pelo /entrypoint.sh (como root, sob `set -e`).
# Na imagem wolf:stable, o supervisord (PID 1) gerencia `pulseaudio` e `wolf`.
# Se `wolf` esgotar `startretries` e entrar em estado `FATAL`, o `pulseaudio`
# continua vivo e o container nunca encerra, impedindo o `Restart=on-failure`
# do systemd. Este hook instala um eventlistener zero-polling no supervisord que
# encerra o container com código != 0 caso `wolf` entre em `PROCESS_STATE_FATAL`.
# ==============================================================================

(
  set -euo pipefail

  SUPERVISOR_CFG="/etc/supervisord.conf"
  LISTENER_BIN="/usr/local/bin/wolf-fatal-listener.py"

  if [ ! -f "$SUPERVISOR_CFG" ]; then
    exit 0
  fi

  cat > "$LISTENER_BIN" <<'PYEOF'
#!/usr/bin/env python3
"""Eventlistener do supervisord: encerra o container (!= 0) se o processo 'wolf' entrar em FATAL."""
import os
import signal
import subprocess
import sys
import time


def main() -> None:
    while True:
        sys.stdout.write("READY\n")
        sys.stdout.flush()

        line = sys.stdin.readline()
        if not line:
            break

        headers = dict(item.split(":", 1) for item in line.strip().split() if ":" in item)
        length = int(headers.get("len", "0"))
        payload = sys.stdin.read(length) if length > 0 else ""
        pheaders = dict(item.split(":", 1) for item in payload.strip().split() if ":" in item)

        event_name = headers.get("eventname", "")
        proc_name = pheaders.get("processname", "")

        sys.stdout.write("RESULT 2\nOK")
        sys.stdout.flush()

        if event_name == "PROCESS_STATE_FATAL" and proc_name == "wolf":
            sys.stderr.write(
                "[WolfFatalGuard] CRIT: processo 'wolf' entrou em estado FATAL; "
                "encerrando container com erro para acionar auto-restart do systemd.\n"
            )
            sys.stderr.flush()
            subprocess.run(["pkill", "-TERM", "pulseaudio"], check=False)
            time.sleep(0.4)
            os.kill(1, signal.SIGKILL)


if __name__ == "__main__":
    main()
PYEOF
  chmod 0755 "$LISTENER_BIN"

  # Amplia tolerância a falhas transitórias rápidas de boot (3 -> 5 tentativas)
  sed -i 's/^startretries=3$/startretries=5/' "$SUPERVISOR_CFG"

  if ! grep -q '^\[eventlistener:wolf_fatal_guard\]' "$SUPERVISOR_CFG"; then
    cat >> "$SUPERVISOR_CFG" <<'EOF'

[eventlistener:wolf_fatal_guard]
command=/usr/local/bin/wolf-fatal-listener.py
events=PROCESS_STATE_FATAL
autostart=true
autorestart=true
stderr_logfile=/dev/fd/2
stderr_logfile_maxbytes=0
EOF
  fi

  echo "[WolfFatalGuard] Eventlistener PROCESS_STATE_FATAL registrado no supervisord."
)
