#!/usr/bin/env bash
# 321r: отправка алерта в Telegram. Работает с ЛЮБОЙ ноды (простой curl, без лидера) —
# уведомления переживают смерть любой машины. Токен — /etc/db/secrets/telegram.env (НЕ в git).
# Использование: tg-alert.sh "текст сообщения"
set -u
. /etc/db/secrets/telegram.env 2>/dev/null || exit 0
[ -n "${TG_BOT_TOKEN:-}" ] && [ -n "${TG_CHAT_ID:-}" ] || exit 0
MSG="${1:-без текста}"
HOST="$(hostname | cut -d. -f1)"
# Дедупликация: одинаковый алерт с ноды — не чаще раза в 15 минут. Шторм одинаковых
# сообщений гасит канал связи и маскирует новые проблемы (альфа-тест: 20+ подряд
# «голос не записан» при кратковременном сбое роя).
DEDUP_DIR=/run/tg-alert-dedupe
mkdir -p "$DEDUP_DIR" 2>/dev/null || true
key="$(printf '%s' "$MSG" | md5sum | cut -d' ' -f1)"
stamp="$DEDUP_DIR/$key"
if [ -f "$stamp" ] && [ $(( $(date +%s) - $(stat -c %Y "$stamp" 2>/dev/null || echo 0) )) -lt 900 ]; then
  exit 0
fi
touch "$stamp" 2>/dev/null || true
# Тихий фейл: алертер никогда не должен ломать вызывающий скрипт
curl -sS --max-time 15 -X POST "https://api.telegram.org/bot${TG_BOT_TOKEN}/sendMessage" \
  --data-urlencode "chat_id=${TG_CHAT_ID}" \
  --data-urlencode "text=321r · ${HOST}: ${MSG}" >/dev/null 2>&1 || true
exit 0
