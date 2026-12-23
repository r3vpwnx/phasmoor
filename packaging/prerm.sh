#!/bin/sh
# On upgrade the kill switch is deliberately LEFT in place: the new helper starts in the "blocked" state and the
# user reconnects, so an unattended upgrade never turns protection off. Only removal undoes everything.
set -e
case "$1" in
  remove|purge|deconfigure)
    if [ -d /run/systemd/system ]; then
      systemctl disable --now phasmoor-helper.service >/dev/null 2>&1 || true
    fi
    /usr/lib/phasmoor/phasmoor-helper cleanup || true
    ;;
  *)
    ;;
esac
exit 0
