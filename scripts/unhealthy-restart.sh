#!/usr/bin/env bash
# unhealthy-restart.sh — перезапуск зависших (unhealthy) контейнеров.
#
# Зачем: docker перезапускает контейнер только когда тот ПАДАЕТ (exit). Контейнер,
# зависший со статусом "unhealthy" (например, Pangolin без доступа к БД при старте),
# живёт мёртвым ВЕЧНО. Этот скрипт чинит такие случаи автоматически.
# Запуск: cron/systemd-timer раз в минуту на каждой ноде.
set -euo pipefail
IDS=$(docker ps --filter health=unhealthy --format '{{.ID}}')
if [[ -n "$IDS" ]]; then
  for id in $IDS; do
    echo "unhealthy-restart: перезапускаю $(docker inspect -f '{{.Name}}' "$id")"
    docker restart "$id" >/dev/null
  done
fi

# Маска VPN: узел зарегистрирован, но его inbound молчит (порт 9446 тих) —
# лечим перерегистрацией узла (remnawave-node-renew.sh). Альфа-тест: узел с
# разошедшимся секретом регистрации навсегда оставался без inbound маски, пока
# его не перерегистрировали руками. Грейс 5 минут — иначе лечим нормальный пуск.
if [ -d /opt/remnanode ] && [ "$(cut -d. -f1 /proc/uptime)" -gt 300 ]; then
  if ! ss -tln | grep -q ':9446 '; then
    (
      flock -n 9 || exit 0
      echo "$(date -Is) mask-heal: порт 9446 молчит — перерегистрация узла маски" >> /var/log/mask-heal.log
      if /usr/local/bin/remnawave-node-renew.sh >> /var/log/mask-heal.log 2>&1; then
        echo "$(date -Is) mask-heal: узел вылечен" >> /var/log/mask-heal.log
      else
        echo "$(date -Is) mask-heal: лечение не помогло — см. лог выше" >> /var/log/mask-heal.log
      fi
    ) 9>/var/lock/321r-mask-heal.lock
  fi
fi
