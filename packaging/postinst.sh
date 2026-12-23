#!/bin/sh
set -e
chmod 0755 /usr/lib/phasmoor/phasmoor-helper /usr/lib/phasmoor/sing-box
if [ -d /run/systemd/system ]; then
  systemctl daemon-reload
  systemctl enable phasmoor-helper.service >/dev/null 2>&1 || true
  systemctl restart phasmoor-helper.service || true
fi
# GNOME needs the AppIndicator extension for the top-bar icon; Xfce and KDE show it natively.
exit 0
