#!/usr/bin/env bash
# 321r-heal — ЕДИНСТВЕННАЯ лечилка кластера. Один тик в минуту, одна таблица.
#
# Философия: лечилка не должна быть умнее болезни. Три обязанности, одна таблица
# симптомов, одни часы, один замок. Всё, что раньше жило в отдельных скриптах с
# разными порогами (unhealthy-restart лечил и контейнеры, и маску, и меш) — здесь.
#
# ТАБЛИЦА (симптом → действие → порог):
#   контейнер unhealthy         → docker restart                немедленно
#   маска: порт 9446 молчит     → перерегистрация узла          после 5 мин от старта
#   меш: нет трафика/рукопожатий → systemctl restart awg0       после 15 мин, раз в 15 мин
#
# Правила, выученные альфа-тестом:
#   1) порог НЕ на границе нормы (120 с = интервал ре-киа WireGuard — лечение
#      превращалось в пилу и рвало raft);
#   2) у лечения есть холодный период (постоянный обрыв не должен пилить);
#   3) проверка обязана смотреть на ЯВЛЕНИЕ (трафик), а не на его тень (рукопожатие).
set -euo pipefail

# ─────────── ПОРОГИ: единственное место в продукте ───────────
MASK_GRACE=300        # маска: не лечить первые 5 минут после старта ноды
MESH_STALE=900        # меш: тишина дольше 15 минут = поломка (ре-киа каждые 120 с!)
MESH_COOLDOWN=900     # меш: повтор того же лечения не чаще 15 минут
# ────────────────────────────────────────────────────────────

LOG_HEAL=/var/log/321r-heal.log
MASK_LOG=/var/log/mask-heal.log
MESH_LOG=/var/log/mesh-heal.log
STATE=/run/321r-heal

mkdir -p "$STATE"

# ---------- 1) контейнеры: unhealthy ----------
# docker перезапускает ПАДАЮЩИЕ контейнеры, но зависший со статусом unhealthy
# живёт мёртвым вечно. Это и есть смысл лечилки.
ids="$(docker ps --filter health=unhealthy --format '{{.ID}}' || true)"
if [ -n "$ids" ]; then
  for id in $ids; do
    name="$(docker inspect -f '{{.Name}}' "$id" 2>/dev/null | sed 's|^/||')"
    echo "$(date -Is) контейнер $name unhealthy → перезапуск" >> "$LOG_HEAL"
    docker restart "$id" >/dev/null 2>&1 || true
  done
fi

# ---------- 2) маска VPN: порт 9446 молчит ----------
# Узел зарегистрирован, но inbound молчит = разошёлся секрет регистрации.
# Лечение — перерегистрация; грейс 5 минут, чтобы не мешать нормальному старту.
if [ -d /opt/remnanode ] && [ "$(cut -d. -f1 /proc/uptime)" -gt "$MASK_GRACE" ]; then
  if ! ss -tln | grep -q ':9446 '; then
    (
      flock -n 9 || exit 0
      echo "$(date -Is) порт 9446 молчит — перерегистрация узла маски" >> "$MASK_LOG"
      if /usr/local/bin/remnawave-node-renew.sh >> "$MASK_LOG" 2>&1; then
        echo "$(date -Is) узел вылечен" >> "$MASK_LOG"
      else
        echo "$(date -Is) лечение не помогло — см. лог выше" >> "$MASK_LOG"
      fi
    ) 9>/var/lock/321r-mask-heal.lock
  fi
fi

# ---------- 3) меш: туннель жив, если идёт ТРАФИК ----------
# Проверяем и рукопожатия, и пинг: рукопожатие — тень явления (пир может
# «рукопожиматься», а пакеты не ходить), а лечить надо явление.
if [ -f /etc/amnezia/amneziawg/wg0.conf ] && [ "$(cut -d. -f1 /proc/uptime)" -gt 120 ]; then
  hs=""
  if command -v awg >/dev/null 2>&1; then
    # Синтаксис с именем интерфейса обязателен: «awg show latest-handshakes»
    # amneziawg-tools читает как имя интерфейса («File name too long») и отдаёт пустоту.
    hs="$( { awg show wg0 latest-handshakes 2>/dev/null || true; } | awk '{print $2}' | sort -n | tail -1)"
  fi
  alive=1
  # а) рукопожатие свежее? (порог MESH_STALE — см. правило №1)
  [ -n "$hs" ] && [ "$hs" -gt 0 ] 2>/dev/null && [ $(( $(date +%s) - hs )) -lt "$MESH_STALE" ] || alive=0
  # б) а трафик вообще идёт до соседа?
  if [ "$alive" = 1 ]; then
    nb="$(awk -v me="$(hostname)" '$3!=me{print $2; exit}' /etc/db/nodes.map 2>/dev/null || true)"
    if [ -n "$nb" ] && ! ping -c1 -W2 "$nb" >/dev/null 2>&1; then
      alive=0
    fi
  fi
  if [ "$(systemctl is-active awg0 2>/dev/null || true)" = "active" ] && [ "$alive" = 1 ]; then
    rm -f "$STATE/mesh"    # меш здоров — холодный период снимается
  else
    last="$(stat -c %Y "$STATE/mesh" 2>/dev/null || echo 0)"
    if [ $(( $(date +%s) - last )) -ge "$MESH_COOLDOWN" ]; then
      (
        flock -n 9 || exit 0
        touch "$STATE/mesh"
        echo "$(date -Is) меш молчит (hs=${hs:-нет}) — перезапуск awg0" >> "$MESH_LOG"
        systemctl restart awg0 >/dev/null 2>&1 || true
      ) 9>/var/lock/321r-mesh-heal.lock
    fi
  fi
fi

exit 0
