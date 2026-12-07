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

# Меш (awg0): интерфейс лежит ИЛИ рукопожатия старше 120 с — поднимаем сами.
# Альфа-тест: дрилл mesh-down оставил ноду с остановленным мешом, а её лечение шло
# через этот же меш — нода осталась вне управления, и следующие проверки (ddns,
# restore) ложно падали. Нода с упавшим мешом должна лечиться САМА, не дожидаясь
# центра: управление идёт через меш, и снаружи её уже не достучаться.
if [ -f /etc/amnezia/amneziawg/wg0.conf ] && [ "$(cut -d. -f1 /proc/uptime)" -gt 120 ]; then
  hs=""
  if command -v awg >/dev/null 2>&1; then
    # Синтаксис с именем интерфейса ОБЯЗАТЕЛЕН: «awg show latest-handshakes»
    # amneziawg-tools читает как имя интерфейса («File name too long») и отдаёт
    # пустоту — проверка считала живой меш мёртвым и перезапускала его (альфа-тест).
    # Интерфейс — wg0 (awg0 — это имя сервиса). «|| true» — иначе под pipefail
    # неудачная замена роняет весь скрипт под set -e.
    hs="$( { awg show wg0 latest-handshakes 2>/dev/null || true; } | awk '{print $2}' | sort -n | tail -1)"
  fi
  stale=1
  # Порог — 15 минут, а НЕ 120 секунд: WireGuard переустанавливает ключ каждые
  # 120 с (REKEY_AFTER_TIME), и «рукопожатие 120-секундной давности» — норма.
  # Порог на границе ре-киа превращал лечение в пилу: рестарт туннеля каждые
  # 2 минуты → обрывы raft → потеря кворума Swarm → ФЕНС → шторм «голос не
  # записан» (вся серия тревог альфа-теста — от этого порога).
  [ -n "$hs" ] && [ "$hs" -gt 0 ] 2>/dev/null && [ $(( $(date +%s) - hs )) -lt 900 ] && stale=0
  # Рукопожатие ≠ связь: пир может «рукопожиматься», а трафик не идти (альфа-тест:
  # у hel1 «6 пиров», а пинг проходил к одному). Пингуем mesh-адрес первого соседа.
  if [ "$stale" = 0 ]; then
    nb="$(awk -v me="$(hostname)" '$3!=me{print $2; exit}' /etc/db/nodes.map 2>/dev/null)"
    if [ -n "$nb" ] && ! ping -c1 -W2 "$nb" >/dev/null 2>&1; then
      stale=1
    fi
  fi
  if [ "$(systemctl is-active awg0 2>/dev/null || true)" = "active" ] && [ "$stale" = 0 ]; then
    rm -f /run/321r-mesh-heal.state   # меш здоров — ограничение на повторы снимается
  else
    # Ограничение действует только в ПРЕДЕЛАХ одной поломки и не чаще раза в 15 минут:
    # при СТОЙКОМ обрыве транспорта (связь между площадками) перезапуск не поможет,
    # и лечение не должно пилить туннель каждые 3 минуты.
    last="$(stat -c %Y /run/321r-mesh-heal.state 2>/dev/null || echo 0)"
    if [ $(( $(date +%s) - last )) -ge 900 ]; then
      (
        flock -n 9 || exit 0
        touch /run/321r-mesh-heal.state
        echo "$(date -Is) mesh-heal: awg0 неактивен или рукопожатия старше 15 мин (hs=${hs:-нет}) — перезапуск" >> /var/log/mesh-heal.log
        systemctl restart awg0 >/dev/null 2>&1 || true
      ) 9>/var/lock/321r-mesh-heal.lock
    fi
  fi
fi
