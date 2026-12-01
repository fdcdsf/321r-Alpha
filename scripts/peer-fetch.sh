#!/usr/bin/env bash
# peer-fetch.sh — обмен артефактами между нодами: НОРМА, а не авария.
#
# Блокировки международных зеркал (PPA, Docker Hub, прочие репозитории) — штатное
# условие работы в РФ: из конкретного дата-центра источник может не отвечать годами
# (альфа-тест: den1 не достучался до ppa.launchpadcontent.net ни по IPv4, ни по IPv6).
# Поэтому продукт В ПЕРВУЮ ОЧЕРЕДЬ берёт пакеты и образы у соседей по мешу: так
# быстрее, надёжнее и не зависит от одного зеркала. Интернет — лишь ещё один источник.
#
#   peer-fetch.sh pkg <пакет>...      — .deb с донорской ноды → установка
#   peer-fetch.sh image <образ>       — docker save с донора → docker load
#   peer-fetch.sh donors              — кто в кластере может быть донором
#
# Донор — любая нода меша, где артефакт УЖЕ есть (для пакетов — установлен, для
# образов — скачан). Сами артефакты идут по мешу напрямую, мастер не участвует.
set -euo pipefail

MAP=/etc/db/nodes.map
LOG=/var/log/peer-fetch.log

say() { printf '%s %s\n' "$(date '+%H:%M:%S')" "$*"; }
me_alias() { awk -v s="$(hostname)" '$3==s{print $1}' "$MAP"; }
me_ip()    { awk -v s="$(hostname)" '$3==s{print $2}' "$MAP"; }

peers() { # все ноды, кроме меня: "alias mesh-ip pub-ip"
  local me; me="$(me_alias)"
  awk -v me="$me" '$1!=me{print $1, $2, $4}' "$MAP"
}

reachable() { # $1=mesh-ip $2=pub-ip → печатает адрес, куда реально можно попасть
  if ssh -p 2222 -o BatchMode=yes -o ConnectTimeout=6 "root@$1" true 2>/dev/null; then
    echo "$1"
  elif [ -n "${2:-}" ] && ssh -p 2222 -o BatchMode=yes -o ConnectTimeout=6 "root@$2" true 2>/dev/null; then
    echo "$2"
  fi
  return 0
}

cmd="${1:-}"; shift || true

# Без карты нод соседей не узнать — говорим прямо, а не сыплем awk-фаталами.
need_map() {
  [ -s "$MAP" ] || { say "✗ нет $MAP — не знаю соседей (карту создаёт шаг db или add)"; exit 1; }
}

case "$cmd" in

  donors)
    need_map
    say "кто чем богат (по мешу):"
    for a in $(peers | awk '{print $1}'); do
      ip="$(peers | awk -v x="$a" '$1==x{print $2}')"
      n="$(ssh -p 2222 -o BatchMode=yes -o ConnectTimeout=8 "root@$ip" 'docker images -q 2>/dev/null | wc -l' 2>/dev/null || echo '?')"
      say "  $a ($ip): образов docker — $n"
    done
    ;;

  pkg)
    [ $# -ge 1 ] || { say "нужно имя пакета"; exit 1; }
    need_map
    say "пакеты [$*] — ищу донора среди соседей (это нормальный путь)"
    # Донора ищем СНАЧАЛА среди той же ОС: .deb с Ubuntu на Debian (и наоборот) —
    # это разные сборки, даже если пакет называется так же. В кластере смесь
    # дистрибутивов — штатное дело, поэтому правило, а не пожелание.
    my_id="$(. /etc/os-release; echo "$ID $VERSION_CODENAME")"
    donor="" dip="" dpas=""
    for pass in same any; do
      for a in $(peers | awk '{print $1}'); do
        mip="$(peers | awk -v x="$a" '$1==x{print $2}')"
        pip="$(peers | awk -v x="$a" '$1==x{print $3}')"
        ip="$(reachable "$mip" "$pip")"
        [ -n "$ip" ] || continue
        pid="$(ssh -p 2222 -o BatchMode=yes "root@$ip" '. /etc/os-release; echo "$ID $VERSION_CODENAME"' 2>/dev/null || true)"
        if [ "$pass" = same ] && [ "$pid" != "$my_id" ]; then continue; fi
        if ssh -p 2222 -o BatchMode=yes "root@$ip" \
             "dpkg -s $1 2>/dev/null | grep -q 'Status: install ok installed'"; then
          donor="$a"; dip="$ip"; dpas="$pass"; pid_seen="$pid"; break 2
        fi
      done
    done
    [ -n "$donor" ] || { say "✗ среди соседей нет ноды с пакетом $1 — ставьте из интернета"; exit 1; }
    if [ "$dpas" = any ]; then
      say "! донор $donor с другой ОС ($pid_seen ≠ $my_id) — .deb может не подойти; лучше донор той же системы"
    fi
    say "донор: $donor ($dip) — переношу .deb по мешу"
    ssh -p 2222 -o BatchMode=yes "root@$dip" \
      "command -v dpkg-repack >/dev/null || apt-get install -y -qq dpkg-repack >/dev/null 2>&1
       rm -rf /tmp/peer-fetch && mkdir -p /tmp/peer-fetch
       cd /tmp/peer-fetch && dpkg-repack $* >/dev/null 2>&1
       ls /tmp/peer-fetch/*.deb 2>/dev/null | wc -l" >>"$LOG" 2>&1 || true
    tmp="$(mktemp -d)"
    scp -P 2222 -q "root@$dip:/tmp/peer-fetch/*.deb" "$tmp/" 2>/dev/null || true
    ssh -p 2222 -o BatchMode=yes "root@$dip" 'rm -rf /tmp/peer-fetch' 2>/dev/null || true
    ls "$tmp"/*.deb >/dev/null 2>&1 || { say "✗ не удалось вынести .deb с донора — см. $LOG"; rm -rf "$tmp"; exit 1; }
    DEBIAN_FRONTEND=noninteractive dpkg -i "$tmp"/*.deb >/dev/null 2>&1 \
      || DEBIAN_FRONTEND=noninteractive apt-get install -f -y -qq >/dev/null 2>&1
    rm -rf "$tmp"
    say "пакеты [$*] установлены с донора $donor"
    ;;

  image)
    [ $# -ge 1 ] || { say "нужно имя образа"; exit 1; }
    need_map
    img="$1"
    docker image inspect "$img" >/dev/null 2>&1 && { say "образ $img уже есть"; exit 0; }
    say "образ $img — ищу донора среди соседей (это нормальный путь)"
    for a in $(peers | awk '{print $1}'); do
      mip="$(peers | awk -v x="$a" '$1==x{print $2}')"
      pip="$(peers | awk -v x="$a" '$1==x{print $3}')"
      ip="$(reachable "$mip" "$pip")"
      [ -n "$ip" ] || continue
      if ssh -p 2222 -o BatchMode=yes "root@$ip" \
           "docker image inspect '$img' >/dev/null 2>&1"; then
        say "донор: $a ($ip) — переношу образ по мешу"
        ssh -p 2222 -o BatchMode=yes "root@$ip" "docker save '$img'" | docker load >/dev/null 2>&1 \
          || { say "✗ перенос образа с $a не удался"; exit 1; }
        say "образ $img установлен с донора $a"
        exit 0
      fi
    done
    say "✗ среди соседей нет образа $img — пробуйте docker pull (нужен доступ к реестру)"
    exit 1
    ;;

  *)
    sed -n '2,16p' "$0" | sed 's/^# \{0,1\}//'
    exit 1
    ;;
esac
