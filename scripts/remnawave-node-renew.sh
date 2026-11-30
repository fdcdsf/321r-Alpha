#!/usr/bin/env bash
# 321r · перерегистрация узла маски Remnawave — штатное лечение «маска мертва».
#
#   remnawave-node-renew.sh [alias]     перерегистрировать узел (по умолчанию — своя нода)
#
# Симптом: страница VPN/маски не отвечает, порт 9446 молчит, а в панели Remnawave
# узел стоит с is_connected=false. Причина: локальный секрет узла и запись в панели
# разошлись (наследие прерванной регистрации) — панель не отдаёт конфиг, ядро
# работает без inbound маски. Лечение: снять узел с регистрации, утерять локальный
# секрет и зарегистрировать заново (inbound маски назначается при регистрации).
#
# Идемпотентно. Запускать на узле или с мастера. Секреты других узлов не трогает.
set -euo pipefail
ALIAS="${1:-$(hostname)}"
ME="$(hostname)"
HERE="$(cd "$(dirname "$0")" && pwd)"

# домен и mesh-ip берём из штатных мест кластера
DOMAIN="${DOMAIN:-$(grep '^CF_ZONE_NAME=' /etc/ddns.env 2>/dev/null | cut -d= -f2 || true)}"
[ -n "$DOMAIN" ] || { echo "нет домена: передай DOMAIN=..." >&2; exit 1; }
MESH="$(awk -v a="$ALIAS" '$1==a{print $3}' /etc/db/nodes.map)"
[ -n "$MESH" ] || { echo "узел $ALIAS не найден в /etc/db/nodes.map" >&2; exit 1; }

echo "== перерегистрация узла маски: $ALIAS ($MESH), домен $DOMAIN"

# 1) снять узел с регистрации (БД через VIP — тот же приём, что у wildcard-repair)
if [ -r /etc/db/secrets/remnawave.env ]; then
  . /etc/db/secrets/remnawave.env
  PSQL=(docker exec -i -e PGPASSWORD="$APP_PASSWORD" pg-remnawave psql -X -qAt -h 10.66.0.99 -p 5433 -U remnawave -d remnawave)
  "${PSQL[@]}" -c "DELETE FROM config_profile_inbounds_to_nodes WHERE node_uuid IN (SELECT uuid FROM nodes WHERE name='node-$ALIAS')" >/dev/null
  "${PSQL[@]}" -c "DELETE FROM nodes WHERE name='node-$ALIAS'" >/dev/null
  echo "  узел снят с регистрации в панели"
else
  echo "  нет /etc/db/secrets/remnawave.env — снятие с регистрации пропущено" >&2
fi

# 2) локальная чистка: секрет и контейнер (compose-файл остаётся)
docker rm -f remnanode >/dev/null 2>&1 || true
rm -f "/etc/db/secrets/remnanode-$ALIAS.env"
echo "  локальный секрет и контейнер удалены"

# 3) заново: remnawave-nodes.py создаёт секрет, регистрирует узел с inbound маски, поднимает
python3 "$HERE/remnawave-nodes.py" --mode install \
  --panel-url "https://rem.$DOMAIN" \
  --admin-file /etc/db/secrets/remnawave-admin.json \
  --ssh-key /root/.ssh/id_cluster \
  --compose /opt/remnanode/docker-compose.yml \
  --node "$ALIAS:$MESH"

# 4) проверка результата
sleep 10
if [ -n "${PSQL[0]:-}" ]; then
  "${PSQL[@]}" -c "SELECT name, is_connected FROM nodes WHERE name='node-$ALIAS'" | sed 's/^/  панель: /'
fi
if ss -tln | grep -q ':9446 '; then
  echo "  порт 9446 слушает — маска поднята"
else
  echo "  порт 9446 молчит — смотрите: docker logs remnanode" >&2
  exit 1
fi
