#!/usr/bin/env bash
set -euo pipefail
umask 077
root=$(cd "$(dirname "$0")/.." && pwd)
if [[ "$(uname -s)" != Darwin ]]; then echo "本脚本使用 macOS 桌面包。其他平台见 apps/client/README.md。" >&2; exit 1; fi
usage() {
  echo "用法：scripts/run_desktop_demo.sh [--demo | --screen] [--release]"
  echo "  --demo    测试画面、测试音调和键鼠回显（双窗演示默认）"
  echo "  --screen  本机屏幕、系统声音和真实键鼠，由收到连接的一方逐次审批"
}
source_mode=${RD_UI_SOURCE:-${RD_DEMO_SOURCE:-synthetic}}
build_mode=debug
for opt in "$@"; do
  case "$opt" in
    --demo) source_mode=synthetic ;;
    --screen) source_mode=screen ;;
    --release) build_mode=release ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
  esac
done
case "$source_mode" in
  screen) input_mode=${RD_UI_INPUT_BACKEND:-os} ;;
  synthetic) input_mode=echo ;;
  *) usage >&2; exit 2 ;;
esac
cd "$root/apps/client"
if [[ -n "${RD_DEMO_APP:-}" ]]; then
  gui="$RD_DEMO_APP/Contents/MacOS/remote_desktop"
  if [[ ! -x "$gui" ]]; then echo "找不到可运行的桌面应用：$RD_DEMO_APP" >&2; exit 2; fi
else
  flutter pub get
  flutter build macos "--$build_mode"
  case "$build_mode" in release) product=Release ;; *) product=Debug ;; esac
  gui="$PWD/build/macos/Build/Products/$product/remote_desktop.app/Contents/MacOS/remote_desktop"
fi
work=$(mktemp -d "${TMPDIR:-/tmp}/rd-desktop.XXXXXXXX")
inbox="${RD_DEMO_INBOX:-$HOME/Downloads/RemoteDesktop-Demo}"
control_pid= host_pid= viewer_pid=
finish(){
  for pid in "$host_pid" "$viewer_pid" "$control_pid"; do
    if [[ -n "$pid" ]]; then kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; fi
  done
  rm -rf -- "$work"
}
trap finish EXIT
trap 'exit 130' INT TERM
(cd "$root/services/control" && go build -o "$work/control" ./cmd/control)
sh tool/local_ca.sh "$work" >"$work/tls.log" 2>&1 || { cat "$work/tls.log" >&2; exit 1; }
port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')
password=$(openssl rand -hex 24)
unset CONTROL_KEY DATABASE_URL TURN_URLS TURN_SECRET RD_STUN_URL RD_FORCE_TURN RD_SCREEN_HELPER RD_NODE_DIR RD_WOL_MAP
CONTROL_ADDR="127.0.0.1:$port" TLS_CERT="$work/server.pem" TLS_KEY="$work/server.key" SEED_EMAIL=demo@example.test SEED_PASSWORD="$password" "$work/control" >"$work/control.log" 2>&1 &
control_pid=$!
python3 - "$port" <<'READY'
import socket, sys, time
for _ in range(100):
    try:
        with socket.create_connection(("127.0.0.1", int(sys.argv[1])), .2): break
    except OSError: time.sleep(.05)
else: sys.exit("本地控制服务未就绪")
READY
export RD_UI_SERVER="https://127.0.0.1:$port/v1" RD_UI_EMAIL=demo@example.test RD_UI_PASSWORD="$password" RD_CA_DER="$work/ca.der" RD_LOOPBACK_ICE=1
export RD_UI_SOURCE="$source_mode" RD_UI_INPUT_BACKEND="$input_mode"
RD_UI_NAME="Studio Mac" RD_IDENTITY_DIR="$work/studio" RD_INBOX="$inbox/studio" "$gui" &
host_pid=$!
RD_UI_NAME="Desk Mac" RD_IDENTITY_DIR="$work/desk" RD_INBOX="$inbox/desk" "$gui" &
viewer_pid=$!
echo "Studio Mac 和 Desk Mac 已启动。两边登录后，在「全部设备」点另一台的「远程控制」。断开后可互换方向。不同账号使用八位协助码，由对方逐次批准。"
echo "接收文件保存在 ${inbox}。关闭两个窗口后，控制服务自动退出。"
wait "$host_pid"
host_pid=
wait "$viewer_pid"
viewer_pid=
