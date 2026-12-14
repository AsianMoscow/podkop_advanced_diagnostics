#!/bin/ash
set -eu

PKG_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
PODKOP=/usr/bin/podkop
MAIN=/www/luci-static/resources/view/podkop/main.js
BACKEND=/usr/lib/podkop/route_check.sh
ACL=/usr/share/rpcd/acl.d/luci-app-podkop.json
STAMP="$(date +%Y%m%d-%H%M%S)"
BACKUP_ROOT=/root/podkop-route-check-backups
BACKUP="$BACKUP_ROOT/$STAMP"

say() { printf '%s\n' "$*"; }
restore_on_failure() {
    if [ -s "$BACKUP/files.tar.gz" ]; then
        say "Ошибка установки. Восстанавливаю файлы из $BACKUP/files.tar.gz"
        tar -xzf "$BACKUP/files.tar.gz" -C / || true
    fi
}
fail() { say "ОШИБКА: $*"; restore_on_failure; exit 1; }

[ "$(id -u)" = 0 ] || fail "Запусти установщик от root"
[ -x "$PODKOP" ] || fail "Не найден $PODKOP"
[ -f "$MAIN" ] || fail "Не найден $MAIN"
[ -f "$ACL" ] || fail "Не найден ACL $ACL"
[ -s "$PKG_DIR/main.js" ] || fail "В архиве отсутствует main.js"
[ -s "$PKG_DIR/route_check.sh" ] || fail "В архиве отсутствует route_check.sh"
command -v sysupgrade >/dev/null 2>&1 || fail "Не найдена команда sysupgrade"
command -v tar >/dev/null 2>&1 || fail "Не найдена команда tar"

mkdir -p "$BACKUP" || fail "Не удалось создать каталог бэкапа"
say "[1/6] Создаю штатный бэкап конфигурации OpenWrt…"
sysupgrade -b "$BACKUP/openwrt-config.tar.gz" >/dev/null 2>&1 || fail "sysupgrade -b завершился ошибкой"
[ -s "$BACKUP/openwrt-config.tar.gz" ] || fail "Архив конфигурации пуст"

say "[2/6] Создаю дополнительный бэкап файлов Podkop и sing-box…"
tar -czf "$BACKUP/files.tar.gz" -C / \
    usr/bin/podkop \
    usr/lib/podkop \
    www/luci-static/resources/view/podkop \
    usr/share/rpcd/acl.d/luci-app-podkop.json \
    etc/config/podkop \
    etc/sing-box/config.json || fail "Не удалось создать архив файлов"
tar -tzf "$BACKUP/files.tar.gz" >/dev/null 2>&1 || fail "Архив файлов не прошёл проверку"

say "[3/6] Проверяю исходную версию main.js…"
CURRENT_SHA="$(sha256sum "$MAIN" | awk '{print $1}')"
EXPECTED_SHA=987d9d4abf66cc739d6d93907b854e2b6a849a0fb4b25fd9bb77991690f5b0fe
[ "$CURRENT_SHA" = "$EXPECTED_SHA" ] || fail "Версия main.js изменилась (SHA256=$CURRENT_SHA). Установка остановлена, бэкап уже создан."

say "[4/6] Устанавливаю backend и интерфейс…"
mkdir -p /usr/lib/podkop
cp "$PKG_DIR/route_check.sh" "$BACKEND" || fail "Не удалось установить backend"
chmod 755 "$BACKEND" || fail "Не удалось выставить права backend"
cp "$PKG_DIR/main.js" "$MAIN" || fail "Не удалось установить main.js"

say "[5/6] Добавляю команды в существующий dispatch Podkop…"
if ! grep -q '^route_check_start)$' "$PODKOP"; then
    awk '
      /^\*\)$/ && !inserted {
        print "route_check_start)"
        print "    /usr/lib/podkop/route_check.sh start"
        print "    ;;"
        print "route_check_status)"
        print "    /usr/lib/podkop/route_check.sh status"
        print "    ;;"
        inserted=1
      }
      { print }
      END { if (!inserted) exit 2 }
    ' "$PODKOP" > "$PODKOP.tmp" || fail "Не удалось добавить обработчики команд"
    cat "$PODKOP.tmp" > "$PODKOP" || fail "Не удалось обновить /usr/bin/podkop"
    rm -f "$PODKOP.tmp"
fi
if ! grep -q 'route_check_start.*Start route diagnostics' "$PODKOP"; then
    awk '
      /global_check.*Run global system check/ {
        print
        print "    route_check_start        Start route diagnostics"
        print "    route_check_status       Get route diagnostics status"
        inserted=1
        next
      }
      { print }
      END { if (!inserted) exit 2 }
    ' "$PODKOP" > "$PODKOP.help.tmp" || fail "Не удалось обновить справку Podkop"
    cat "$PODKOP.help.tmp" > "$PODKOP" || fail "Не удалось сохранить справку Podkop"
    rm -f "$PODKOP.help.tmp"
fi

say "[6/6] Проверяю установленные файлы…"
sh -n "$PODKOP" || fail "Синтаксическая ошибка в /usr/bin/podkop"
sh -n "$BACKEND" || fail "Синтаксическая ошибка backend"
grep -q '^route_check_start)$' "$PODKOP" || fail "Команда route_check_start не зарегистрирована"
grep -q '^route_check_status)$' "$PODKOP" || fail "Команда route_check_status не зарегистрирована"
[ "$(sha256sum "$MAIN" | awk '{print $1}')" = "$(sha256sum "$PKG_DIR/main.js" | awk '{print $1}')" ] || fail "Контрольная сумма main.js не совпадает"

say ""
say "Установка завершена."
say "Бэкап: $BACKUP"
say "Откат: sh $PKG_DIR/rollback.sh $BACKUP"
say "Проверь страницу Podkop → Диагностика. Конфигурация sing-box и ACL не изменялись."
