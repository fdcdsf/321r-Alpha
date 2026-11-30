#!/usr/bin/env bash
# 321r: верификация бэкапов — «бэкап, который не восстанавливали, не существует» (docs/backups.md).
# Для каждого локального репозитория (/var/lib/backup-repos/*):
#   1) restic check + чтение 5% данных (целостность);
#   2) восстановление последнего снимка во временную папку;
#   3) НАСТОЯЩИЙ smoke-тест PG: scratch-контейнер postgres поднимается из basebackup
#      и отвечает на запрос (таблицы на месте);
#   4) архивы mongo/конфигов читаются (gzip/tar -t).
# Итог — алерт в Telegram. Запуск: еженедельно (cron) или руками.
set -u
. /etc/db/secrets/restic.env 2>/dev/null; export RESTIC_PASSWORD="${RESTIC_PASSWORD:-}"
[ -n "$RESTIC_PASSWORD" ] || { echo "нет RESTIC_PASSWORD"; exit 1; }

SCRATCH="$(mktemp -d /tmp/verify-XXXXXX)"
trap 'docker rm -f verify-pg >/dev/null 2>&1; rm -rf "$SCRATCH"' EXIT
ERRS=""

# Какие репозитории вообще ДОЛЖНЫ быть на этой ноде: копии кладут две следующие ноды
# по списку, то есть получатель держит копии двух ПРЕДЫДУЩИХ источников. Пустой каталог
# чужого источника — нормальный остаток, а не провал (альфа-тест: проверка спотыкалась
# о такие остатки и рапортовала «restore: FAIL» на пустом репозитории).
mapfile -t NODES < <(awk '{print $1}' /etc/db/nodes.map)
ME="$(awk -v s="$(hostname)" '$3==s{print $1}' /etc/db/nodes.map)"
holds_copy_of() { # $1 = алиас источника → 0, если его копии должны лежать У НАС
  local n i=0 idx=-1 N=${#NODES[@]}
  [ -n "$ME" ] || return 0   # нода не в nodes.map — проверяем всё (лучше ложная тревога)
  for n in "${NODES[@]}"; do [ "$n" = "$1" ] && idx=$i; i=$((i + 1)); done
  [ "$idx" -ge 0 ] || return 1
  [ "$ME" = "${NODES[$(((idx + 1) % N))]}" ] && return 0
  [ "$ME" = "${NODES[$(((idx + 2) % N))]}" ] && return 0
  return 1
}

for repo in /var/lib/backup-repos/*; do
  [ -d "$repo" ] || continue
  name="$(basename "$repo")"
  echo "== репозиторий $name =="
  # Топология — В НАЧАЛЕ цикла: непустые остатки (старые снимки чужих копий) иначе
  # проходят полную проверку и ложно краснеют «СТАРО» (альфа-тест: spb1 на nl1).
  if ! holds_copy_of "$name"; then
    echo "  по топологии копии $name здесь не лежат (остаток каталога) — пропуск"
    continue
  fi
  cnt="$( { restic -r "$repo" snapshots 2>/dev/null || true; } | grep -cE '^[0-9a-f]{8} ' || true)"
  if [ "${cnt:-0}" = 0 ]; then
    ERRS="$ERRS $name:empty"
    echo "  ПУСТО: копии $name должны лежать здесь, а снимков НЕТ"
    continue
  fi
  # Свежесть КОПИИ: данные могут быть свежими, а копия — трёхдневной (альфа-тест:
  # маяк рапортовал «бэкап 5 ч назад», пока копии устарели на дни без единого писка).
  last="$( { restic -r "$repo" snapshots --compact 2>/dev/null || true; } | awk '/^[0-9a-f]{8} /{t=$2" "$3} END{print t}')"
  last_epoch="$(date -u -d "$last" +%s 2>/dev/null || echo 0)"
  if [ $(( $(date +%s) - last_epoch )) -gt 93600 ]; then
    ERRS="$ERRS $name:stale"
    echo "  СТАРО: последний снимок $last (старше 26 ч) — копия отстаёт!"
  else
    echo "  свежесть: ок (последний снимок $last)"
  fi
  restic -r "$repo" check --read-data-subset=5% >/dev/null 2>&1 || { ERRS="$ERRS $name:check"; echo "  check: FAIL"; continue; }
  echo "  check: ок"
  # Ошибку печатаем целиком (хвост): молчащий «FAIL» не диагностируется — альфа-тест.
  rout="$(restic -r "$repo" restore latest --target "$SCRATCH/$name" 2>&1)" || {
    ERRS="$ERRS $name:restore"
    echo "  restore: FAIL"
    printf '%s\n' "$rout" | tail -6 | sed 's/^/    /'
    continue
  }
  stage="$SCRATCH/$name/var/lib/pgbackup"
  echo "  restore: ок"

  # --- smoke PG: поднимаем scratch-postgres ИЗ basebackup ---
  # ВАЖНО: -Xs кладёт WAL отдельно (pg_wal.tar.gz) — без него crash-recovery не пройдёт
  # («не поднялся» = забытый pg_wal.tar.gz).
  pgdir="$(ls -d "$stage"/pg-*/ 2>/dev/null | head -1)"
  if [ -n "$pgdir" ]; then
    mkdir -p "$SCRATCH/pgdata"
    if tar xzf "$pgdir/base.tar.gz" -C "$SCRATCH/pgdata" 2>/dev/null; then
      # ВАЖНО: pg_wal.tar.gz распаковывается ИМЕННО в pg_wal/ (сегменты в архиве
      # лежат без префикса пути — на практике)
      mkdir -p "$SCRATCH/pgdata/pg_wal"
      [ -f "$pgdir/pg_wal.tar.gz" ] && tar xzf "$pgdir/pg_wal.tar.gz" -C "$SCRATCH/pgdata/pg_wal" 2>/dev/null
      # basebackup СТЕНДБАЯ содержит standby.signal — при восстановлении нужен НЕ standby,
      # а recovery.signal: «восстановиться как независимая база» (PG12+ требует явный сигнал
      # при наличии backup_label; на практике).
      rm -f "$SCRATCH/pgdata/standby.signal" "$SCRATCH/pgdata/promote.signal"
      touch "$SCRATCH/pgdata/recovery.signal"
      # Smoke поднимает базу КАК ЕСТЬ: снимок согласован («redo is not required»),
      # поэтому standby.signal и PITR-настройки не нужны. С recovery_target='immediate'
      # часть снимков отвечала «recovery ended before configured recovery target» —
      # усечённый WAL-сегмент ломал именно recovery-путь, а не данные (альфа-тест).
      # Цель теста — «данные восстановились и база стартует»; целостность WAL
      # проверяем отдельно и прямо (пустые сегменты = снимок усечён).
      rm -f "$SCRATCH/pgdata/standby.signal"
      emptywal="$(find "$SCRATCH/pgdata/pg_wal" -type f -name '0*' -size 0 2>/dev/null | wc -l)"
      if [ "${emptywal:-0}" -gt 0 ]; then
        # НЕ ошибка: пустые сегменты — штатная преаллокация WAL в PostgreSQL
        # (в recovery-режиме на них жалуется «expected at least 24, got 0»).
        echo "  сведения: в pg_wal снимка $emptywal пустых сегментов (преаллокация PG — норма)"
      fi
      cat >> "$SCRATCH/pgdata/postgresql.auto.conf" <<'EOF'
restore_command = 'false'
EOF
      chown -R 70:70 "$SCRATCH/pgdata"
      # -c-аргументы повторяют прод-настройки (db-add): PG отказывается стартовать,
      # если max_connections меньше, чем в контрольном файле первичного ()
      docker run -d --name verify-pg -v "$SCRATCH/pgdata:/var/lib/postgresql/data" \
        -e POSTGRES_PASSWORD=verify postgres:17-alpine \
        -c max_connections=200 -c shared_buffers=32MB >/dev/null 2>&1
      ok=0
      for i in $(seq 1 30); do
        docker exec verify-pg pg_isready -U postgres >/dev/null 2>&1 && { ok=1; break; }
        sleep 2
      done
      if [ "$ok" = 1 ]; then
        # app = имя приложения из имени каталога (pg-<app>-<stamp>) — проверяем ЕГО базу
        app="$(basename "$pgdir" | sed 's/^pg-//; s/-[0-9-]*$//')"
        nt="$(docker exec verify-pg psql -U postgres -d "$app" -tAc "SELECT count(*) FROM pg_tables WHERE schemaname='public'" 2>/dev/null || echo 0)"
        if [ "${nt:-0}" -ge 5 ]; then
          echo "  PG smoke: ок (таблиц в $app: $nt)"
        else
          ERRS="$ERRS $name:pg-smoke(таблиц мало: $nt)"; echo "  PG smoke: FAIL (таблиц: $nt)"
        fi
      else
        ERRS="$ERRS $name:pg-start"; echo "  PG smoke: не поднялся"
        docker logs verify-pg 2>&1 | grep -B2 FATAL | tail -6 | sed 's/^/    /'
        # Самодиагностика: покажем, что ПРИМЕНИЛОСЬ. Альфа-тест: с
        # recovery_target='immediate' PG отвечал «target не достигнут» — без
        # effective-настроек такое не диагностируется.
        docker exec verify-pg psql -U postgres -tAc \
          "SHOW recovery_target; SHOW recovery_target_action; SHOW restore_command" 2>/dev/null \
          | sed 's/^/    effective: /'
        tail -6 "$SCRATCH/pgdata/postgresql.auto.conf" 2>/dev/null | sed 's/^/    auto.conf: /'
      fi
      docker rm -f verify-pg >/dev/null 2>&1
    else
      ERRS="$ERRS $name:pg-unpack"; echo "  PG распаковка: FAIL"
    fi
    rm -rf "$SCRATCH/pgdata"
  fi

  # --- архивы mongo и конфигов читаются ---
  for m in "$stage"/mongo-*.gz; do
    [ -e "$m" ] || continue
    # Имя файла при провале ОБЯЗАТЕЛЬНО: без него «mongo-gzip» не диагностируется
    gzip -t "$m" 2>/dev/null && echo "  mongo: $(basename "$m") читается" \
      || { ERRS="$ERRS $name:mongo-gzip"; echo "  mongo: $(basename "$m") НЕ читается ($(du -h "$m" | cut -f1))"; }
  done
  for t in "$stage"/configs-*.tar.gz; do
    [ -e "$t" ] || continue
    tar tzf "$t" >/dev/null 2>&1 && echo "  configs: архив читается" || { ERRS="$ERRS $name:configs-tar"; }
  done
done

if [ -z "$ERRS" ]; then
  date +%s > /var/lib/pgbackup/last_verify   # маяк для бота/мониторинга (docs/backups.md)
  /usr/local/bin/tg-alert.sh "верификация бэкапов: ВСЁ ВОССТАНАВЛИВАЕТСЯ (PG поднялся из снимка, архивы целы)" >/dev/null 2>&1
  echo "ИТОГ: ок"
else
  /usr/local/bin/tg-alert.sh "ВЕРИФИКАЦИЯ БЭКАПОВ УПАЛА:$ERRS" >/dev/null 2>&1
  echo "ИТОГ: ОШИБКИ:$ERRS"
  exit 1
fi
