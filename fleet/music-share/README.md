# music-share

Keeps MP's music share (`/mnt/bebop`) connected on P1-P4, QUAD and HIDEF. Without it, a
Pi that starts while MP is down stays disconnected until BEBOP is opened. A timer checks
every minute; it does nothing while MP is unreachable.

Installed by hand, not by sync-fleet: `music-share-check` to `/usr/local/sbin/` (755), the two
units to `/etc/systemd/system/`, then `systemctl enable --now music-share.timer`.
Log: `journalctl -u music-share`.
