#!/usr/bin/env bash
# 321r-update.sh — обновление продукта на мастере и раздача по нодам.
#
# Зачем: копия продукта в /opt/321r живёт на мастере и НЕ обновляется сама — пока
# её обновляют руками, установщик работает с устаревшими скриптами (альфа-тест:
# новая нода ставилась со старым шагом меша и падала, хотя в репозитории всё было
# вылечено). Одна команда обновляет копию и рассылает скрипты по нодам.
#
#   321r-update.sh <каталог-с-продуктом>   — обычно /root/321r-update (или точка монтирования)
#   321r-update.sh --from-git <url>        — стянуть git-репозиторий (нужны права на чтение)
#
# Ожидаемая структура источника: каталоги install/, scripts/ (+ docs/ — по желанию).
set -euo pipefail

DST="${DST:-/opt/321r}"
MAP=/etc/db/nodes.map
say() { printf '%s %s\n' "$(date '+%H:%M:%S')" "$*"; }
die() { say "✗ $*" >&2; exit 1; }

SRC=""
if [ "${1:-}" = "--from-git" ]; then
  url="${2:?нужен url репозитория}"
  SRC="$(mktemp -d)"
  say "тяну $url ..."
  git clone --depth 1 "$url" "$SRC" >/dev/null 2>&1 || die "git clone не прошёл (нет доступа к $url)"
elif [ -n "${1:-}" ]; then
  SRC="$1"
else
  die "укажите каталог с продуктом или --from-git <url> (структура: install/, scripts/)"
fi
[ -d "$SRC/scripts" ] && [ -d "$SRC/install" ] || die "в источнике нет scripts/ и install/"

say "== обновляю $DST =="
cp -f "$SRC"/scripts/*.sh "$DST/scripts/" 2>/dev/null || true
cp -f "$SRC"/scripts/*.py "$DST/scripts/" 2>/dev/null || true
cp -f "$SRC"/install/*.sh "$DST/install/" 2>/dev/null || true
[ -d "$SRC/docs" ] && cp -rf "$SRC/docs" "$DST/" 2>/dev/null || true
ok=1
say "  install/ и scripts/ обновлены"

say "== раздаю скрипты по нодам =="
for n in $(awk '{print $1}' "$MAP"); do
  ip="$(awk -v a="$n" '$1==a{print $2}' "$MAP")"
  if scp -P 2222 -o BatchMode=yes -o ConnectTimeout=10 "$DST"/scripts/*.sh "root@$ip:/usr/local/bin/" 2>/dev/null; then
    ssh -p 2222 -o BatchMode=yes "root@$ip" 'chmod 755 /usr/local/bin/*.sh' 2>/dev/null || true
    say "  $n ✓"
  else
    say "  $n ✗ — не приняла скрипты (недоступна?)"
    ok=0
  fi
done

# Бот (tgbot.py) — python-код: раздаём и перезапускаем ТАМ, ГДЕ ОН ЖИВЁТ (control).
# Иначе новые правки лежат файлом, а бот работает со старыми (альфа-тест).
say "== перезапуск бота (где он активен) =="
for n in $(awk '{print $1}' "$MAP"); do
  ip="$(awk -v a="$n" '$1==a{print $2}' "$MAP")"
  if scp -P 2222 -o BatchMode=yes -o ConnectTimeout=10 "$DST"/scripts/*.py "root@$ip:/usr/local/bin/" 2>/dev/null; then
    st="$(ssh -p 2222 -o BatchMode=yes "root@$ip" 'systemctl is-active tgbot.service 2>/dev/null' 2>/dev/null || true)"
    if [ "$st" = "active" ]; then
      ssh -p 2222 -o BatchMode=yes "root@$ip" 'systemctl restart tgbot.service' 2>/dev/null && say "  $n: бот перезапущен ✓"
    fi
  fi
done

echo
[ "$ok" = 1 ] && say "ПРОДУКТ ОБНОВЛЁН на мастере и всех нодах" || say "обновлено с замечаниями — смотрите вывод выше"
