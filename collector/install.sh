#!/usr/bin/env bash
# Install the collector for the current user on this machine. Needs
# ~/.config/dev-hub/collector.json (hub URL, token, host) to exist.
set -euo pipefail
src=$(cd "$(dirname "$0")" && pwd)
dst=~/.local/share/dev-hub/collector
mkdir -p "$dst" ~/.config/systemd/user
cp "$src"/*.py "$dst"/
cat > ~/.config/systemd/user/dev-hub-collect.service <<UNIT
[Unit]
Description=Dev Hub collector (AI usage + host snapshot)
After=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/bin/python3 -I "$dst/dev_hub_collect.py"
TimeoutStartSec=4min
Nice=10
UNIT
cat > ~/.config/systemd/user/dev-hub-collect.timer <<UNIT
[Unit]
Description=Run the Dev Hub collector every 5 minutes

[Timer]
OnCalendar=*:0/5
Persistent=true
RandomizedDelaySec=20

[Install]
WantedBy=timers.target
UNIT
systemctl --user daemon-reload
if [ -f ~/.config/dev-hub/collector.json ]; then
  chmod 600 ~/.config/dev-hub/collector.json
else
  echo "missing ~/.config/dev-hub/collector.json" >&2
fi
echo "enable with: systemctl --user enable --now dev-hub-collect.timer"
