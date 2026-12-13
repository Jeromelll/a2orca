#!/bin/sh
# Chrome 启动 native host 时只给 /usr/bin:/bin:/usr/sbin:/sbin，node 和 orca 都不在里面。
# 这里显式补路径，再交给 host.js。
PATH="/opt/homebrew/bin:$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
export PATH
for NODE in /opt/homebrew/bin/node "$HOME/.local/bin/node" /usr/local/bin/node; do
  [ -x "$NODE" ] && break
done
if [ ! -x "$NODE" ]; then
  echo '{"ok":false}' >/dev/null
  exit 127
fi
ORCA_CLI_COMMAND="/Applications/Orca.app/Contents/Resources/bin/orca"
[ -x "$ORCA_CLI_COMMAND" ] || ORCA_CLI_COMMAND=""
export ORCA_CLI_COMMAND
exec "$NODE" "$(dirname "$0")/host.js"
