#!/usr/bin/env bash
# ==============================================================================
# Isolamento de Inputs para Containers Wolf (Steam, ES-DE e Heroic)
# ==============================================================================
# Executado via `source` pelo /entrypoint.sh (como root, com `set -e` ativo) em
# /etc/cont-init.d/99-isolate-inputs.sh, e em modo daemon via `--isolate-inputs-daemon`.
#
# Regras:
#   1. Gamepads virtuais do Wolf: garante acesso (0666) e metadados udev em
#      /run/udev/data/c<major>:<minor> usando major:minor DECIMAIS do sysfs
#      (nunca pré-cria nós `mknod` para `*[Ww]olf*`, evitando corrida com `fake-udev`).
#   2. Outros dispositivos virtuais do Wolf (mouse, teclado, touch, motion):
#      mantidos intactos (nunca marcados como joystick nem bloqueados).
#   3. Controles virtuais não-Wolf (/sys/devices/virtual/*, ex.: Steam Input):
#      auto-criados via `mknod 0666` quando ausentes, com metadados udev, nunca bloqueados.
#   4. Joysticks/gamepads físicos do host (fora de /sys/devices/virtual/*):
#      bloqueados dentro do container com chmod 000.
# ==============================================================================

_ISOLATE_PIDFILE="/run/isolate-inputs.pid"

_isolate_run_python() {
  python3 - "$@" <<'PYEOF'
import atexit
import os
import re
import select
import signal
import socket
import stat
import sys
import time

PIDFILE = "/run/isolate-inputs.pid"
NETLINK_KOBJECT_UEVENT = 15

EXCLUDE_RE = re.compile(
    r"keyboard|mouse|touch|trackpad|keypad|number\s*pad|numpad|"
    r"consumer\s+control|system\s+control|motion|accelerometer|"
    r"power\s+button|sleep\s+button|\bhda\s",
    re.IGNORECASE,
)

JOYSTICK_RE = re.compile(
    r"gamepad|joystick|controller|x-?box|dualsense|dualshock|nintendo|"
    r"8bitdo|easysmx|shanwan|flydigi|\b(?:joy|game|d-?)?pad\b",
    re.IGNORECASE,
)

UDEV_PROFILES = {
    "wolf-xbox": (
        "I:1\nE:ID_INPUT=1\nE:ID_INPUT_JOYSTICK=1\nE:ID_BUS=usb\n"
        "E:ID_VENDOR=Microsoft\nE:ID_VENDOR_ID=045e\n"
        "E:ID_MODEL=Xbox_One_Controller\nE:ID_MODEL_ID=02ea\n"
        "E:ID_REVISION=0408\nE:ID_SERIAL=noserial\nE:ID_TYPE=hid\n"
        "G:seat\nG:uaccess\nQ:seat\nQ:uaccess\nV:1\n",
        "E:ID_VENDOR_ID=045e",
    ),
    "steam-virtual": (
        "I:1\nE:ID_INPUT=1\nE:ID_INPUT_JOYSTICK=1\nE:ID_BUS=usb\n"
        "E:ID_VENDOR=Valve\nE:ID_VENDOR_ID=28de\n"
        "E:ID_MODEL=Steam_Virtual_Gamepad\nE:ID_MODEL_ID=11ff\n"
        "E:ID_TYPE=hid\nG:seat\nG:uaccess\nQ:seat\nQ:uaccess\nV:1\n",
        "E:ID_VENDOR_ID=28de",
    ),
    "generic-joystick": (
        "I:1\nE:ID_INPUT=1\nE:ID_INPUT_JOYSTICK=1\nE:ID_BUS=usb\n"
        "G:seat\nG:uaccess\nQ:seat\nQ:uaccess\nV:1\n",
        None,
    ),
}


def read_text(path: str) -> str:
    try:
        with open(path, "r", encoding="utf-8", errors="ignore") as f:
            return f.read().strip()
    except OSError:
        return ""


def has_joystick_cap(base: str, devname: str, sys_class_dir: str = "/sys/class/input") -> bool:
    if base.startswith("js"):
        return True
    dev_dir = os.path.join(sys_class_dir, base, "device")
    try:
        with os.scandir(dev_dir) as it:
            for entry in it:
                if entry.name.startswith("js"):
                    return True
    except OSError:
        pass
    if EXCLUDE_RE.search(devname):
        return False
    return bool(JOYSTICK_RE.search(devname))


def write_udev_joystick(devnum: str, profile: str) -> None:
    if not devnum:
        return
    dbfile = f"/run/udev/data/c{devnum}"
    content, required_line = UDEV_PROFILES[profile]
    existing = read_text(dbfile)
    if existing:
        lines = set(existing.splitlines())
        if "E:ID_INPUT_JOYSTICK=1" in lines and (required_line is None or required_line in lines):
            return
    try:
        os.makedirs("/run/udev/data", exist_ok=True)
        with open(dbfile, "w", encoding="utf-8") as f:
            f.write(content)
    except OSError:
        pass


def ensure_virtual_devnode(dev_path: str, devnum: str) -> None:
    if ":" not in devnum:
        return
    try:
        major_s, minor_s = devnum.split(":", 1)
        major, minor = int(major_s), int(minor_s)
    except ValueError:
        return
    try:
        st = os.lstat(dev_path)
        if stat.S_ISCHR(st.st_mode) and os.major(st.st_rdev) == major and os.minor(st.st_rdev) == minor:
            return
        os.unlink(dev_path)
    except FileNotFoundError:
        pass
    except OSError:
        pass

    try:
        os.makedirs("/dev/input", exist_ok=True)
        os.mknod(dev_path, stat.S_IFCHR | 0o666, os.makedev(major, minor))
        os.chmod(dev_path, 0o666)
    except OSError:
        pass


def ensure_mode_0666(dev_path: str) -> None:
    try:
        mode = stat.S_IMODE(os.lstat(dev_path).st_mode)
        if mode not in (0o666, 0o777):
            os.chmod(dev_path, 0o666)
    except OSError:
        pass


def cleanup_stale_devnodes() -> None:
    try:
        entries = list(os.scandir("/dev/input"))
    except OSError:
        return
    for entry in entries:
        base = entry.name
        if not (base.startswith("js") or base.startswith("event")):
            continue
        if os.path.exists(f"/sys/class/input/{base}"):
            continue
        try:
            st = os.lstat(entry.path)
            if (
                stat.S_ISCHR(st.st_mode)
                and st.st_uid == 0
                and st.st_gid == 0
                and stat.S_IMODE(st.st_mode) == 0o666
            ):
                maj, min_ = os.major(st.st_rdev), os.minor(st.st_rdev)
                os.unlink(entry.path)
                try:
                    os.unlink(f"/run/udev/data/c{maj}:{min_}")
                except OSError:
                    pass
        except OSError:
            pass


def create_non_wolf_virtual_devnodes() -> None:
    try:
        entries = list(os.scandir("/sys/class/input"))
    except OSError:
        return
    for entry in entries:
        base = entry.name
        if not (base.startswith("js") or base.startswith("event")):
            continue
        dev_link = os.path.join(entry.path, "device")
        try:
            devpath = os.path.realpath(dev_link)
        except OSError:
            continue
        if not devpath.startswith("/sys/devices/virtual/"):
            continue
        devname = read_text(os.path.join(dev_link, "name"))
        if not devname:
            continue
        # Nunca pré-criar nós para dispositivos do Wolf: o próprio Wolf cria e aciona fake-udev.
        if "wolf" in devname.lower() or EXCLUDE_RE.search(devname):
            continue
        if has_joystick_cap(base, devname):
            devnum = read_text(os.path.join(entry.path, "dev"))
            ensure_virtual_devnode(f"/dev/input/{base}", devnum)


def isolate_input_devices(verbose: bool = False) -> None:
    cleanup_stale_devnodes()
    create_non_wolf_virtual_devnodes()

    try:
        entries = list(os.scandir("/dev/input"))
    except OSError:
        return

    for entry in entries:
        base = entry.name
        if not (base.startswith("js") or base.startswith("event")):
            continue
        sys_base = f"/sys/class/input/{base}"
        dev_link = f"{sys_base}/device"
        devname = read_text(f"{dev_link}/name")
        if not devname:
            continue
        devnum = read_text(f"{sys_base}/dev")
        try:
            devpath = os.path.realpath(dev_link)
        except OSError:
            devpath = ""
        devname_l = devname.lower()

        # 1. Dispositivos virtuais do Wolf
        if "wolf" in devname_l:
            if EXCLUDE_RE.search(devname):
                continue
            if has_joystick_cap(base, devname):
                ensure_mode_0666(entry.path)
                profile = "wolf-xbox" if ("x-box" in devname_l or "xbox" in devname_l) else "generic-joystick"
                write_udev_joystick(devnum, profile)
            continue

        # 2. Dispositivos virtuais não-Wolf (ex.: Steam Virtual Gamepad via uinput)
        if devpath.startswith("/sys/devices/virtual/"):
            if has_joystick_cap(base, devname):
                ensure_mode_0666(entry.path)
                vid = read_text(f"{dev_link}/id/vendor")
                pid = read_text(f"{dev_link}/id/product")
                profile = "steam-virtual" if (vid == "28de" and pid == "11ff") else "generic-joystick"
                write_udev_joystick(devnum, profile)
            continue

        # 3. Dispositivos físicos do host: bloqueia apenas joysticks/gamepads
        if has_joystick_cap(base, devname):
            try:
                mode = stat.S_IMODE(os.lstat(entry.path).st_mode)
                if mode != 0:
                    os.chmod(entry.path, 0)
                    if verbose:
                        print(f"[Isolamento] Bloqueado joystick físico: {entry.path} ({devname})", flush=True)
            except OSError:
                pass


def dev_input_signature() -> tuple:
    sig = []
    try:
        with os.scandir("/dev/input") as it:
            for entry in it:
                name = entry.name
                if not (name.startswith("js") or name.startswith("event")):
                    continue
                try:
                    st = os.lstat(entry.path)
                    sig.append((name, st.st_rdev, stat.S_IMODE(st.st_mode)))
                except OSError:
                    pass
    except OSError:
        pass
    sig.sort()
    return tuple(sig)


def cleanup_pidfile() -> None:
    try:
        if read_text(PIDFILE) == str(os.getpid()):
            os.unlink(PIDFILE)
    except OSError:
        pass


def run_daemon() -> None:
    try:
        with open(PIDFILE, "w", encoding="utf-8") as f:
            f.write(f"{os.getpid()}\n")
    except OSError:
        pass

    atexit.register(cleanup_pidfile)
    for sig in (signal.SIGTERM, signal.SIGINT):
        signal.signal(sig, lambda _s, _f: sys.exit(0))

    sock = None
    try:
        sock = socket.socket(socket.AF_NETLINK, socket.SOCK_RAW, NETLINK_KOBJECT_UEVENT)
        sock.bind((os.getpid(), 1))
        sock.setblocking(False)
    except OSError:
        if sock is not None:
            try:
                sock.close()
            except OSError:
                pass
        sock = None

    isolate_input_devices(verbose=False)
    last_sig = dev_input_signature()
    last_reconcile = time.monotonic()
    burst_until = 0.0

    while True:
        now = time.monotonic()
        timeout = 0.25 if now < burst_until else 1.0
        input_uevent = False

        if sock is not None:
            try:
                rlist, _, _ = select.select([sock], [], [], timeout)
                if rlist:
                    while True:
                        try:
                            pkt = sock.recv(8192)
                        except BlockingIOError:
                            break
                        if not pkt:
                            break
                        if b"SUBSYSTEM=input\x00" in pkt or b"/input/" in pkt:
                            input_uevent = True
            except OSError:
                time.sleep(timeout)
        else:
            time.sleep(timeout)

        now = time.monotonic()
        if input_uevent:
            burst_until = now + 2.5

        cur_sig = dev_input_signature()
        if input_uevent or cur_sig != last_sig or (now - last_reconcile) >= 10.0:
            isolate_input_devices(verbose=False)
            last_sig = dev_input_signature()
            last_reconcile = time.monotonic()


if __name__ == "__main__":
    args = sys.argv[1:]
    if "--daemon" in args:
        run_daemon()
    else:
        isolate_input_devices(verbose=("--verbose" in args))
PYEOF
}

# Fallback puro Bash (usado apenas se python3 não existir no container)
_isolate_write_udev_joystick_bash() {
  local devnum="$1" profile="$2"
  [ -n "$devnum" ] || return 0
  local dbfile="/run/udev/data/c${devnum}"
  mkdir -p /run/udev/data 2>/dev/null || return 0
  if [ "$profile" = "wolf-xbox" ]; then
    printf 'I:1\nE:ID_INPUT=1\nE:ID_INPUT_JOYSTICK=1\nE:ID_BUS=usb\nE:ID_VENDOR=Microsoft\nE:ID_VENDOR_ID=045e\nE:ID_MODEL=Xbox_One_Controller\nE:ID_MODEL_ID=02ea\nE:ID_REVISION=0408\nE:ID_SERIAL=noserial\nE:ID_TYPE=hid\nG:seat\nG:uaccess\nQ:seat\nQ:uaccess\nV:1\n' > "$dbfile" 2>/dev/null || true
  elif [ "$profile" = "steam-virtual" ]; then
    printf 'I:1\nE:ID_INPUT=1\nE:ID_INPUT_JOYSTICK=1\nE:ID_BUS=usb\nE:ID_VENDOR=Valve\nE:ID_VENDOR_ID=28de\nE:ID_MODEL=Steam_Virtual_Gamepad\nE:ID_MODEL_ID=11ff\nE:ID_TYPE=hid\nG:seat\nG:uaccess\nQ:seat\nQ:uaccess\nV:1\n' > "$dbfile" 2>/dev/null || true
  else
    printf 'I:1\nE:ID_INPUT=1\nE:ID_INPUT_JOYSTICK=1\nE:ID_BUS=usb\nG:seat\nG:uaccess\nQ:seat\nQ:uaccess\nV:1\n' > "$dbfile" 2>/dev/null || true
  fi
}

_isolate_has_joystick_cap_bash() {
  local base="$1" devname="$2"
  [[ "$base" == js* ]] && return 0
  compgen -G "/sys/class/input/${base}/device/js*" >/dev/null 2>&1 && return 0
  local devname_l="${devname,,}"
  case "$devname_l" in
    *keyboard*|*mouse*|*touch*|*trackpad*|*keypad*|*number\ pad*|*numpad*|*consumer\ control*|*system\ control*|*motion*|*accelerometer*|*power\ button*|*sleep\ button*|*hda\ *)
      return 1
      ;;
  esac
  if [[ "$devname_l" =~ gamepad|joystick|controller|x-?box|dualsense|dualshock|nintendo|8bitdo|easysmx|shanwan|flydigi|\b(joy|game|d-?)?pad\b ]]; then
    return 0
  fi
  return 1
}

_isolate_input_devices_bash() {
  local verbose="${1:-0}" dev base devname devnum devpath perms vid pid
  for dev in /dev/input/js* /dev/input/event*; do
    [ -e "$dev" ] || continue
    base="${dev##*/}"
    [ -r "/sys/class/input/${base}/device/name" ] || continue
    IFS= read -r devname < "/sys/class/input/${base}/device/name" 2>/dev/null || continue
    [ -n "$devname" ] || continue
    IFS= read -r devnum < "/sys/class/input/${base}/dev" 2>/dev/null || devnum=""
    devpath=$(readlink -f "/sys/class/input/${base}/device" 2>/dev/null || true)
    case "$devname" in
      *[Ww]olf*)
        _isolate_has_joystick_cap_bash "$base" "$devname" || continue
        perms=$(stat -c '%a' "$dev" 2>/dev/null || true)
        [ "$perms" = "666" ] || [ "$perms" = "777" ] || chmod 0666 "$dev" 2>/dev/null || true
        case "$devname" in
          *X-Box*|*Xbox*|*xbox*) _isolate_write_udev_joystick_bash "$devnum" "wolf-xbox" ;;
          *) _isolate_write_udev_joystick_bash "$devnum" "generic-joystick" ;;
        esac
        continue
        ;;
    esac
    case "$devpath" in
      /sys/devices/virtual/*)
        if _isolate_has_joystick_cap_bash "$base" "$devname"; then
          perms=$(stat -c '%a' "$dev" 2>/dev/null || true)
          [ "$perms" = "666" ] || [ "$perms" = "777" ] || chmod 0666 "$dev" 2>/dev/null || true
          IFS= read -r vid < "/sys/class/input/${base}/device/id/vendor" 2>/dev/null || vid=""
          IFS= read -r pid < "/sys/class/input/${base}/device/id/product" 2>/dev/null || pid=""
          if [ "$vid" = "28de" ] && [ "$pid" = "11ff" ]; then
            _isolate_write_udev_joystick_bash "$devnum" "steam-virtual"
          else
            _isolate_write_udev_joystick_bash "$devnum" "generic-joystick"
          fi
        fi
        continue
        ;;
    esac
    if _isolate_has_joystick_cap_bash "$base" "$devname"; then
      perms=$(stat -c '%a' "$dev" 2>/dev/null || true)
      if [ "$perms" != "0" ] && [ "$perms" != "000" ]; then
        chmod 000 "$dev" 2>/dev/null || true
        [ "$verbose" = "1" ] && echo "[Isolamento] Bloqueado joystick físico: ${dev} (${devname})"
      fi
    fi
  done
}

# Modo daemon (executado em processo próprio via `bash <script> --isolate-inputs-daemon`)
if [ "${1:-}" = "--isolate-inputs-daemon" ]; then
  if command -v python3 >/dev/null 2>&1; then
    _isolate_run_python --daemon
    exit $?
  fi
  trap 'rm -f "${_ISOLATE_PIDFILE}"' EXIT INT TERM
  echo "$$" > "${_ISOLATE_PIDFILE}" 2>/dev/null || true
  while true; do
    _isolate_input_devices_bash 0
    sleep 1
  done
  exit 0
fi

# Execução inicial (sourced pelo /entrypoint.sh — NÃO usar `exit` aqui!)
if command -v python3 >/dev/null 2>&1; then
  echo "[Isolamento] Aplicando isolamento imediato de inputs (engine Netlink Python, zero forks)..."
  _isolate_run_python --once --verbose
else
  echo "[Isolamento] Aplicando isolamento imediato de inputs (fallback Bash)..."
  _isolate_input_devices_bash 1
fi

# Garante instância única do daemon em background
_ISOLATE_RUNNING=0
if [ -f "${_ISOLATE_PIDFILE}" ]; then
  _ISOLATE_OLD_PID=$(cat "${_ISOLATE_PIDFILE}" 2>/dev/null || true)
  if [ -n "${_ISOLATE_OLD_PID}" ] && kill -0 "${_ISOLATE_OLD_PID}" 2>/dev/null; then
    _ISOLATE_RUNNING=1
  fi
fi

if [ "${_ISOLATE_RUNNING}" -eq 0 ]; then
  _ISOLATE_SCRIPT="${BASH_SOURCE[0]:-/etc/cont-init.d/99-isolate-inputs.sh}"
  echo "[Isolamento] Iniciando daemon único de monitoramento em segundo plano..."
  nohup bash "${_ISOLATE_SCRIPT}" --isolate-inputs-daemon </dev/null >/dev/null 2>&1 &
  disown 2>/dev/null || true
else
  echo "[Isolamento] Daemon já em execução (PID ${_ISOLATE_OLD_PID}); ignorando duplicata."
fi

unset _ISOLATE_RUNNING _ISOLATE_OLD_PID _ISOLATE_SCRIPT _ISOLATE_PIDFILE
