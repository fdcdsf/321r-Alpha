#!/usr/bin/env bash
# 321r-balance — автобалансер нагрузки кластера. Запускать на мастере:
#
#   321r-balance.sh           отчёт: раскладка против ресурсов и вердикт
#   321r-balance.sh --apply   выровнять автоматически:
#                             · серверы Zabbix HA → две ноды с большим запасом памяти
#                             · Komodo Core → нода с большим запасом памяти
#                             БД намеренно НЕ двигает: ими управляют db-guard
#                             (фейловеры) и app-move/app-member (плановые процедуры).
#
# Зачем: раскладка «по позиции» слепа к железу — тяжёлое уходило на самую слабую
# ноду и давало load 13+ при 4 ядрах, кворумные штормы и двойные промоушены
# (наблюдение альфа-теста). Теперь раскладка следует за ресурсами.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
if [ -f /opt/321r/install/lib.sh ]; then
  export INV="${INV:-/opt/321r/install/inventory.conf}"
  . /opt/321r/install/lib.sh
elif [ -f "$HERE/../install/lib.sh" ]; then
  export INV="${INV:-$HERE/../install/inventory.conf}"
  . "$HERE/../install/lib.sh"
else
  echo "нет lib.sh — запускайте на мастере кластера (или из репозитория)" >&2
  exit 1
fi

APPLY=0
if [ "${1:-}" = "--apply" ]; then APPLY=1; fi

echo "=== Ресурсы нод ==="
printf '%-8s %10s %6s %8s  %s\n' "нода" "RAM МБ" "CPU" "load" "замечание"
for a in $(node_names); do
  info="0 0 0"
  info="$(nssh "$a" 'echo "$(free -m | awk "/Mem:/{print \$2}") $(nproc) $(cut -d" " -f1 /proc/loadavg)"' 2>/dev/null)" || info="0 0 0"
  set -- $info
  note=""
  if awk -v l="${3:-0}" -v c="${2:-1}" 'BEGIN{exit !(l>c)}'; then note="ПЕРЕГРУЖЕНА (load > ядер)"; fi
  printf '%-8s %10s %6s %8s  %s\n' "$a" "${1:-0}" "${2:-0}" "${3:-0}" "$note"
done

echo
echo "=== Раскладка ==="
zbx_now=""
for a in $(node_names); do
  if (nssh "$a" 'docker ps --format "{{.Names}}" | grep -qx zabbix-server' 2>/dev/null); then
    zbx_now="$zbx_now $a"
  fi
done
ZABBIX_ROW=""
for row in "${APPS[@]}"; do
  if [ "$(app_name "$row")" = zabbix ]; then ZABBIX_ROW="$row"; fi
done
zbx_target=""
if [ -n "$ZABBIX_ROW" ]; then
  mapfile -t _z < <(sorted_by_ram $(app_placement "$ZABBIX_ROW"))
  zbx_target="${_z[0]:-} ${_z[1]:-}"
fi
echo "  серверы Zabbix: сейчас:${zbx_now:- нет} | цель: ${zbx_target:- (нет APPS zabbix)}"

komodo_now="$(docker service inspect komodo_core --format '{{range .Spec.TaskTemplate.Placement.Constraints}}{{.}} {{end}}' 2>/dev/null | grep -o 'node.labels.name == [^ ]*' | awk '{print $3}' || true)"
komodo_target="$(sorted_by_ram | head -1)"
echo "  Komodo Core:    сейчас: ${komodo_now:-?} | цель: $komodo_target"

echo "  первичные БД (сведения; их балансируют db-guard и app-move):"
for row in "${APPS[@]}"; do
  app="$(app_name "$row")"; engine="$(app_engine "$row")"
  for a in $(app_placement "$row"); do
    r="?"
    if [ "$engine" = pg ]; then
      r="$(nssh "$a" "docker exec -u postgres pg-$app psql -U postgres -tAc 'SELECT pg_is_in_recovery()' 2>/dev/null")" || r="?"
    else
      r="$(nssh "$a" "docker exec mongod-$app mongosh --quiet --eval 'try{print(rs.status().myState)}catch(e){print(-1)}' 2>/dev/null")" || r="?"
    fi
    if [ "$r" = f ] || [ "$r" = 1 ]; then
      echo "    $app → $a"
      break
    fi
  done
done

echo
echo "=== Вердикт ==="
bad=0
for a in $(node_names); do
  if (nssh "$a" 'awk -v l="$(cut -d" " -f1 /proc/loadavg)" -v c="$(nproc)" "BEGIN{exit !(l>c)}"' 2>/dev/null); then
    echo "  ! $a: нагрузка выше числа ядер"
    bad=1
  fi
done
norm() { echo "$*" | tr ' ' '\n' | sort | tr '\n' ' '; }
if [ -n "$zbx_target" ] && [ "$(norm $zbx_now)" != "$(norm $zbx_target)" ]; then
  echo "  ! серверы Zabbix стоят не на самых ёмких нодах"
  bad=1
fi
if [ -n "$komodo_now" ] && [ "$komodo_now" != "$komodo_target" ]; then
  echo "  ! Komodo Core стоит не на самой ёмкой ноде"
  bad=1
fi

if [ "$APPLY" = 1 ]; then
  echo
  echo "=== Балансировка ==="
  if [ -n "$zbx_target" ] && [ "$(norm $zbx_now)" != "$(norm $zbx_target)" ]; then
    for a in $zbx_now; do
      case " $zbx_target " in *" $a "*) continue ;; esac
      (nssh "$a" 'cd /opt/zabbix && docker compose stop server >/dev/null 2>&1') || true
      echo "  $a: сервер Zabbix остановлен"
    done
    for a in $zbx_target; do
      case " $zbx_now " in *" $a "*) continue ;; esac
      (nssh "$a" 'cd /opt/zabbix && docker compose up -d server >/dev/null 2>&1') || true
      echo "  $a: сервер Zabbix запущен (active/standby выберет Zabbix HA сам)"
    done
  fi
  if [ -n "$komodo_now" ] && [ "$komodo_now" != "$komodo_target" ]; then
    if docker service update --quiet \
        --constraint-rm "node.labels.name == $komodo_now" \
        --constraint-add "node.labels.name == $komodo_target" \
        komodo_core >/dev/null 2>&1; then
      echo "  Komodo Core: переезд $komodo_now → $komodo_target"
    else
      echo "  ! Komodo Core не переехал — смотрите: docker service ps komodo_core"
    fi
  fi
  echo "готово; проверьте: bash /opt/321r/install/install.sh --check"
elif [ "$bad" = 0 ]; then
  echo "  ✓ баланс в норме"
else
  echo "  выровнять: 321r-balance.sh --apply"
fi
