#!/bin/ash
set -eu
BACKUP="${1:-}"
if [ -z "$BACKUP" ]; then
    BACKUP="$(ls -1dt /root/podkop-route-check-backups/* 2>/dev/null | head -n 1)"
fi
[ -n "$BACKUP" ] || { echo "Не найден каталог бэкапа"; exit 1; }
[ -s "$BACKUP/files.tar.gz" ] || { echo "Не найден $BACKUP/files.tar.gz"; exit 1; }
tar -xzf "$BACKUP/files.tar.gz" -C /
echo "Файлы восстановлены из $BACKUP/files.tar.gz"
echo "При необходимости обнови LuCI в браузере (Ctrl+F5)."
