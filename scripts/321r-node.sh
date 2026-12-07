#!/usr/bin/env bash
# 321r-node.sh — жизненный цикл ноды кластера: добавление и снятие.
#
# Зачем: добавление ноды было пятишаговой ручной процедурой (inventory, повторный
# прогон установщика, nodes.map на всех нодах, placement, приёмка) — каждая ошибка
# на шаге ломала кластер молча. Теперь одна команда; бот (docs/telegram.md) — тонкая
# обёртка над этим же движком, консоль — запасной и полный вариант.
#
#   321r-node.sh check <ip> [--password=...]        — что за сервер и готов ли
#   321r-node.sh add <имя> <ip> [--password=...] [--role=state|work|bulk]
#                      [--no-db] [--yes]            — ввести ноду в кластер
#   321r-node.sh remove <имя> [--yes]               — вывести ноду из кластера
#   321r-node.sh status                            — состав и свежесть карт
#
# Пароль — ТОЛЬКО для первого ключевого доступа (дальше работает ключ кластера).
# Пароль можно передать и переменной R321_NODE_PASSWORD (так делает бот) —
# он нигде не сохраняется и не пишется в логи.
set -euo pipefail

REPO="${REPO:-/opt/321r}"
INV="$REPO/install/inventory.conf"
MAP=/etc/db/nodes.map
LOG=/var/log/321r-node.log

say()  { printf '%s %s\n' "$(date '+%H:%M:%S')" "$*"; }
ok()   { say "✓ $*"; }
warn() { say "! $*"; }
die()  { say "✗ $*" >&2; exit 1; }

# ---------- инвентарь ----------
# Парсим ТОЛЬКО блок NODES=( ... ): в inventory.conf есть ещё и APPS= с похожими
# строками в кавычках — жадный grep принимал приложения за ноды (альфа-тест).
node_lines()  { awk '/^NODES=\(/,/^)/' "$INV" 2>/dev/null | grep -E '^\s*"[a-z0-9-]+ ' | sed 's/.*"\(.*\)".*/\1/'; }
node_names()  { node_lines | awk '{print $1}'; }
node_mesh()   { awk -v a="$1" '$1==a{print $2}' "$MAP" 2>/dev/null; }
node_ip_of()  { node_lines | awk -v a="$1" '$1==a{print $2}'; }
node_role()   { node_lines | awk -v a="$1" '$1==a{print $4}'; }
in_cluster()  { node_names | grep -qx "$1"; }

next_mesh_ip() {
  local max n
  max="$(node_lines | awk '{print $3}' | sed -n 's/^10\.66\.0\.\([0-9]*\)$/\1/p' | sort -n | tail -1)"
  n=$(( ${max:-0} + 1 ))
  [ "$n" -ge 254 ] && die "в 10.66.0.0/24 закончились адреса"
  echo "10.66.0.$n"
}

# ---------- ssh к новому серверу (до ключа кластера — по паролю) ----------
# $1=ip $2=пароль (можно пустым — тогда уже заложен ключ) $3=команда
probe() {
  local ip="$1" pw="$2" cmd="$3"
  if [ -n "$pw" ] && command -v sshpass >/dev/null 2>&1; then
    SSHPASS="$pw" sshpass -e ssh -p 22 -o StrictHostKeyChecking=accept-new -o ConnectTimeout=15 "root@$ip" "$cmd" 2>/dev/null
  else
    ssh -p 22 -o BatchMode=yes -o ConnectTimeout=15 "root@$ip" "$cmd" 2>/dev/null \
      || ssh -p 2222 -o BatchMode=yes -o ConnectTimeout=15 "root@$ip" "$cmd" 2>/dev/null
  fi
}

# ---------- check: что за сервер ----------
do_check() {
  local ip="${1:?нужен IP сервера}" pw="${2:-}"
  [ -n "$pw" ] || pw="${R321_NODE_PASSWORD:-}"
  say "проверяю сервер $ip ..."
  local facts
  facts="$(probe "$ip" "$pw" 'echo "host=$(hostname)"; . /etc/os-release; echo "os=$PRETTY_NAME"; echo "cpu=$(nproc)"; echo "ram=$(( $(awk "/MemTotal/{print \$2}" /proc/meminfo) / 1024 ))"; echo "disk=$(df -m / | awk "NR==2{print \$4}")"; echo "virt=$(systemd-detect-virt 2>/dev/null || echo "?")"' )" \
    || die "сервер $ip не отвечает по ssh (нет sshpass или неверный пароль)"
  printf '%s\n' "$facts" | sed 's/^/  /'
  local ram cpu disk virt role
  ram="$(printf '%s\n' "$facts" | sed -n 's/^ram=//p')"
  cpu="$(printf '%s\n' "$facts" | sed -n 's/^cpu=//p')"
  disk="$(printf '%s\n' "$facts" | sed -n 's/^disk=//p')"
  virt="$(printf '%s\n' "$facts" | sed -n 's/^virt=//p')"
  case "$virt" in
    kvm|qemu|vmware|hyperv|microsoft|xen) : ;;
    *) warn "виртуализация '$virt' — AmneziaWG требует модуль ядра; на OpenVZ/LXC меш не встанет" ;;
  esac
  # ОС: продукт рассчитан на Debian/Ubuntu; другие дистрибутивы — только с проверкой
  # вручную (пакеты, DKMS, имена служб в шагах установки).
  os="$(printf '%s\n' "$facts" | sed -n 's/^os=//p')"
  case "${os,,}" in
    *debian*|*ubuntu*) : ;;
    *) warn "ОС '$os' вне списка проверенных (Debian/Ubuntu) — шаги установки могут не подойти" ;;
  esac
  [ "${ram:-0}" -ge 1000 ] || warn "RAM ${ram:-?} МБ — меньше 1 ГБ, установчик будет недоволен"
  # Реальный минимум — 2 ГБ: docker + traefik + gerbil + панель + haproxy + меш +
  # fail2ban занимают ~1.5–2 ГБ ДО баз данных. Альфа-тест: нода с 955 МБ удержала
  # установку, но панель падала на обычных запросах, dockerd зависал в raft.
  [ "${ram:-0}" -ge 2000 ] || warn "RAM ${ram:-?} МБ — ниже реального минимума (2 ГБ): панель и менеджер Swarm на такой ноде не удержатся"
  [ "${disk:-0}" -ge 10240 ] || warn "свободно $(( ${disk:-0} / 1024 )) ГБ диска — меньше 10 ГБ, образы Docker могут не поместиться"
  role=work
  [ "${ram:-0}" -ge 8000 ] && role=state
  [ "${ram:-0}" -lt 2000 ] && role=bulk
  echo
  say "профиль: роль=$role, ${cpu:-?} vCPU, ${ram:-?} МБ RAM, $(( ${disk:-0} / 1024 )) ГБ диска"
  say "к добавлению: 321r-node.sh add <имя> $ip --role=$role"
}

# ---------- add ----------
do_add() {
  local name="${1:?нужно имя ноды}" ip="${2:?нужен IP}" pw="" role="" with_db=1 assume=0 force=0
  shift 2
  for a in "$@"; do
    case "$a" in
      --password=*) pw="${a#*=}" ;;
      --role=*)     role="${a#*=}" ;;
      --no-db)      with_db=0 ;;
      --force)      force=1 ;;
      --yes|-y)     assume=1 ;;
      *) die "неизвестный аргумент: $a" ;;
    esac
  done
  [ -n "$pw" ] || pw="${R321_NODE_PASSWORD:-}"
  [ -f "$INV" ] || die "нет $INV — add запускается на сервере-мастере"
  if in_cluster "$name"; then
    # Готовность — маркер, поставленный в САМОМ КОНЦЕ ввода (после всех шагов и
    # приёмки): Swarm+меш — промежуточные признаки, по ним прерванный ввод
    # объявлялся завершённым, хотя шаги БД/DNS/агентов не выполнялись (альфа-тест).
    if [ -f "/var/lib/321r/enrolled-$name" ]; then
      die "нода $name уже полностью добавлена (маркер /var/lib/321r/enrolled-$name)"
    fi
    warn "нода $name уже в инвентаре — возобновляю ввод с шага установщика"
  fi
  node_names | awk '{print $2}' | grep -qx "$ip" && die "IP $ip уже занят другой нодой"
  case "$name" in
    *[!a-z0-9-]*) die "имя ноды: только строчные буквы, цифры и дефис" ;;
  esac

  say "== 1/6 предпроверка сервера $ip =="
  do_check "$ip" "$pw" >/dev/null   # факты уже печатались; тут важен код возврата
  local ram; ram="$(probe "$ip" "$pw" 'awk "/MemTotal/{print int(\$2/1024)}" /proc/meminfo')"
  # Реальный минимум — 2 ГБ (см. do_check): меньше — установка обречена, и честнее
  # отказать ДО изменений, чем тратить час пользователя. --force — сознательный выбор.
  if [ "${ram:-0}" -lt 2000 ] && [ "$force" != 1 ]; then
    die "RAM ${ram:-?} МБ — ниже минимума продукта (2 ГБ): панель и менеджер Swarm не удержатся. Если понимаете риск — повторите с --force"
  fi
  [ -n "$role" ] || { role=work; [ "${ram:-0}" -ge 8000 ] && role=state; [ "${ram:-0}" -lt 2000 ] && role=bulk; }
  # mesh-адрес: новый — следующий свободный; при возобновлении — УЖЕ закреплённый
  # в инвентаре (иначе адрес поедет и nodes.map разойдётся с реестром).
  local mip
  if in_cluster "$name"; then
    mip="$(node_lines | awk -v a="$name" '$1==a{print $3}')"
  else
    mip="$(next_mesh_ip)"
  fi
  say "  имя=$name, mesh=$mip, роль=$role, RAM=${ram:-?} МБ"

  if [ "$assume" != 1 ]; then
    printf '  Ввести ноду в кластер? [y/N] '; read -r ans
    case "$ans" in y|Y|д|Д|да|Да) : ;; *) say "отменено"; exit 0 ;; esac
  fi

  say "== 2/6 инвентарь =="
  if in_cluster "$name"; then
    ok "inventory.conf: строка $name уже есть (возобновление)"
  else
    local tmp; tmp="$(mktemp)"
    # строку — в КОНЕЦ блока NODES: порядок списка задаёт mesh-адреса и цепь бэкапов
    awk -v ins="  \"$name $ip $mip $role\"" '
      /^NODES=\(/ { inb=1 }
      inb && /^\)/ && !done { print ins; done=1; inb=0 }
      { print }
    ' "$INV" > "$tmp" && mv "$tmp" "$INV"
    grep -q "\"$name $ip $mip $role\"" "$INV" || die "строка не попала в инвентарь"
    ok "inventory.conf: '$name $ip $mip $role'"
  fi

  say "== 3/6 установщик (доступ, меш, swarm, слой БД, dns, агенты) =="
  # Инструменты и КАРТА нод — ДО установки: шаг меша зовёт peer-fetch, а тот ищет
  # соседей по /etc/db/nodes.map, которую иначе создаст только шаг db (позже меша) —
  # получалась петля «инструмент есть, а соседей он не знает» (альфа-тест).
  say "  доставляю peer-fetch и nodes.map на ноду (нужны шагу меша)..."
  # Формат карты: имя mesh-адрес имя-swarm ПУБЛИЧНЫЙ-адрес — последний столбец даёт
  # запасной путь туда же, когда меша ещё нет (установка) или он уже упал (авария).
  mapbody="$(node_lines | awk '{print $1" "$3" "$1" "$2}')"
  { cat "$REPO/scripts/peer-fetch.sh"; } | probe "$ip" "$pw" \
      'cat > /usr/local/bin/peer-fetch.sh && chmod 755 /usr/local/bin/peer-fetch.sh' 2>/dev/null \
    && ok "peer-fetch на месте" || warn "peer-fetch не доставился"
  # Карту — ПЕРЕЗАПИСЬЮ авторитетным содержимым: «не трогать существующую» оставляло
  # старый трёхколоночный формат без публичных адресов (альфа-тест: запасной путь
  # не знал, куда падать).
  printf '%s\n' "$mapbody" | probe "$ip" "$pw" \
      'mkdir -p /etc/db && cat > /etc/db/nodes.map && chmod 600 /etc/db/nodes.map' 2>/dev/null \
    && ok "nodes.map доставлена ($(printf '%s\n' "$mapbody" | wc -l) строк, 4 столбца)" || warn "nodes.map не доставилась"
  export R321_NODE_PASSWORD="$pw"
  ( cd "$REPO" && ./install/install.sh --from=preflight --to=swarm ) >>"$LOG" 2>&1 \
    || die "шаг preflight..swarm не прошёл — см. $LOG"
  ( cd "$REPO" && ./install/install.sh --from=db --to=db ) >>"$LOG" 2>&1 \
    || die "шаг db не прошёл — см. $LOG"
  ( cd "$REPO" && ./install/install.sh --from=dns --to=dns ) >>"$LOG" 2>&1 \
    || die "шаг dns не прошёл — см. $LOG"
  # backup — ОБЯЗАТЕЛЬНЫЙ шаг: он генерирует расписание бэкапов с окном под ноду
  # и цепочку копий; без него нода остаётся без бэкапов вообще (альфа-тест:
  # дайджест честно сообщил «den1: бэкапа НИКОГДА не было»).
  ( cd "$REPO" && ./install/install.sh --from=backup --to=backup ) >>"$LOG" 2>&1 \
    || die "шаг backup не прошёл — см. $LOG"
  ( cd "$REPO" && ./install/install.sh --from=pangolin --to=komodo ) >>"$LOG" 2>&1 \
    || die "шаг pangolin..komodo не прошёл — см. $LOG"
  ok "установщик отработал (детали: $LOG)"

  say "== 4/6 nodes.map на всех нодах =="
  # Карту ПЕРЕСОБИРАЕМ из инвентаря целиком: она производна от реестра, и «дописать
  # строку» — значит оставить старые строки без публичных адресов (запасной путь
  # при упавшем меше). Формат: имя mesh-адрес имя-swarm публичный-адрес.
  local n ipn mapbody
  mapbody="$(node_lines | awk '{print $1" "$3" "$1" "$2}')"
  for n in $(node_names); do
    ipn="$(node_ip_of "$n")"
    printf '%s\n' "$mapbody" | ssh -p 2222 -o BatchMode=yes "root@$ipn" \
      "cat > $MAP && chmod 600 $MAP" 2>/dev/null || warn "$n: карту не записал"
  done
  ok "nodes.map пересобрана из инвентаря на $(node_names | wc -l) нодах (4 столбца)"

  say "== 5/6 базы данных =="
  if [ "$with_db" = 1 ] && [ "${ram:-0}" -ge 1800 ]; then
    warn "заводить реплики БД — отдельным решением: данные нового узла только вторые копии."
    warn "команда: app-member add <app> $name  (после проверки правил placement)"
  else
    say "  БД на новой ноде не заводим (правило: только вторые копии) — см. docs/databases.md"
  fi

  say "== 6/6 приёмка =="
  local hs sw
  hs="$(ssh -p 2222 -o BatchMode=yes "root@$ip" 'awg show wg0 latest-handshakes 2>/dev/null | awk "\$2>0" | wc -l' 2>/dev/null || echo '?')"
  sw="$(docker node ls --format '{{.Hostname}} {{.Status}} {{.ManagerStatus}}' 2>/dev/null | grep -c "$name" || true)"
  local total; total="$(node_names | wc -l)"
  say "  рукопожатий меша: $hs из $(( total - 1 )) ожидаемых"
  [ "$sw" -ge 1 ] && ok "нода в Swarm" || warn "ноды нет в docker node ls"
  mkdir -p /var/lib/321r
  date -Is > "/var/lib/321r/enrolled-$name"   # маркер полного ввода (см. проверку выше)
  echo
  ok "НОДА $name ВВЕДЕНА. Проверки: install/install.sh --check; полный чек-лист — docs/add-node.md"
}

# ---------- remove ----------
do_remove() {
  local name="${1:?нужно имя ноды}" assume=0
  shift || true
  for a in "$@"; do case "$a" in --yes|-y) assume=1 ;; *) die "неизвестный аргумент: $a" ;; esac; done
  [ -f "$INV" ] || die "нет $INV — remove запускается на сервере-мастере"
  in_cluster "$name" || die "нет ноды $name в инвентаре"
  local total; total="$(node_names | wc -l)"
  [ "$total" -gt 3 ] || die "в кластере $total нод(ы) — правило: минимум 3, снятие отменено"

  # СЦЕНАРИЙ ОПРЕДЕЛЯЕТСЯ САМ: узел достижим — плановое снятие; нет — «датацентр
  # исчез». Предупреждать заранее не будут, и требовать ssh к мёртвому серверу
  # нельзя: выжившие обязаны вычистить призрак сами (альфа-тест, правка пользователя).
  local nipa; nipa="$(node_ip_of "$name" 2>/dev/null || node_mesh "$name")"
  local lost=1
  [ -n "$nipa" ] && ssh -p 2222 -o BatchMode=yes -o ConnectTimeout=6 "root@$nipa" 'true' 2>/dev/null && lost=0

  say "== проверки безопасности =="
  if [ "$lost" = 1 ]; then
    warn "$name НЕДОСТУПЕН — рассматриваю как потерянный узел (датацентр/сервер исчез)"
    warn "его данные на диске недоступны: полагаюсь на копии по правилу 3-2-1"
  fi
  # 1) первичные БД: на живой ноде — просим перенести; на потерянной — db-guard уже
  #    назначил нового (фейловер), но сверяем реестр, чтобы не осталось вранья.
  local app prim
  for app in $(ls /etc/db/apps.d/*.yaml 2>/dev/null | sed 's#.*/##; s/\.yaml$//'); do
    if grep -q "^primary: *$name" "/etc/db/apps.d/$app.yaml" 2>/dev/null; then
      if [ "$lost" = 1 ]; then
        warn "реестр считает первичным $app потерянную ноду — правлю после снятия (db-guard уже назначил нового)"
      else
        warn "на $name первичный $app — сначала app-move $app $name <другая>"
      fi
    fi
  done
  # 2) живой первичный ищем по данным (только для достижимой ноды)
  local n rec
  if [ "$lost" = 0 ]; then
    for app in $(ls /etc/db/apps.d/*.yaml 2>/dev/null | sed 's#.*/##; s/\.yaml$//'); do
      engine="$(sed -n 's/^engine: *//p' "/etc/db/apps.d/$app.yaml" | tr -d ' ')"
      [ "$engine" = pg ] || continue
      rec="$(ssh -p 2222 -o BatchMode=yes "root@$nipa" "docker exec -u postgres pg-$app psql -U postgres -tAc 'SELECT pg_is_in_recovery()'" 2>/dev/null || echo '?')"
      [ "$rec" = f ] && warn "$name держит ПЕРВИЧНЫЙ $app — сначала app-move $app $name <другая>"
    done
  fi
  echo
  if [ "$lost" = 1 ]; then
    say "что будет сделано (узел потерян): призрак вычищается силами выживших —"
    say "placement БД, инвентарь, nodes.map, запись в Swarm. Ничего не шлём на мёртвый сервер."
  else
    say "что будет сделано: нода уходит из placement всех БД (данные остаются на диске),"
    say "из инвентаря, из nodes.map на всех нодах и из Swarm. Сервер НЕ стирается."
  fi
  if [ "$assume" != 1 ]; then
    printf '  Вывести ноду %s? [y/N] ' "$name"; read -r ans
    case "$ans" in y|Y|д|Д|да|Да) : ;; *) say "отменено"; exit 0 ;; esac
    printf '  Подтверждаю снятие %s (это изменит кластер) [yes/N] ' "$name"; read -r ans
    [ "$ans" = yes ] || { say "отменено"; exit 0; }
  fi

  say "== 1/4 убираю из placement БД =="
  for app in $(ls /etc/db/apps.d/*.yaml 2>/dev/null | sed 's#.*/##; s/\.yaml$//'); do
    if grep -q "$name" "/etc/db/apps.d/$app.yaml" 2>/dev/null; then
      ssh -p 2222 -o BatchMode=yes "root@$(node_ip_of "$(node_names | head -1)")" \
        "/usr/local/bin/app-member.sh remove $app $name" 2>&1 | tail -2 | sed 's/^/  /' || warn "$app: не убрался"
    fi
  done

  say "== 2/4 Swarm (пока нода ещё достижима по своим адресам!) =="
  # ПОРЯДОК ВАЖЕН: адреса ноды стираются следующим шагом, и «выйти из роя»
  # потом уже некому (альфа-тест: запись в рое оставалась навсегда).
  ssh -p 2222 -o BatchMode=yes -o ConnectTimeout=8 "root@$(node_ip_of "$name")" \
    'docker swarm leave --force >/dev/null 2>&1' 2>/dev/null || true
  docker node update --availability drain "$name" 2>/dev/null || true
  docker node demote "$name" 2>/dev/null || true
  ok_sw=""
  for i in 1 2 3 4 5 6; do
    docker node rm "$name" >/dev/null 2>&1 && { ok_sw=1; break; }
    sleep 5
  done
  if [ -n "$ok_sw" ]; then
    ok "Swarm: $name удалён (сервер не тронут)"
  else
    warn "$name: не удалился из Swarm — выполните: docker node demote $name && docker node rm $name"
  fi

  say "== 3/4 инвентарь и nodes.map =="
  local tmp; tmp="$(mktemp)"
  grep -v "\"$name " "$INV" > "$tmp" && mv "$tmp" "$INV"
  rm -f "/var/lib/321r/enrolled-$name"   # маркер полного ввода больше не актуален
  ok "inventory.conf: строка $name удалена"
  for n in $(node_names) "$name"; do
    ipn="$(node_ip_of "$n")"; [ -n "$ipn" ] || ipn="$(node_mesh "$n")"
    ssh -p 2222 -o BatchMode=yes "root@$ipn" "sed -i '/^$name /d' $MAP" 2>/dev/null || warn "$n: строку не удалил"
  done
  ok "nodes.map: строка $name удалена везде"

  say "== 4/4 бэкапы и мониторинг =="
  say "  цепочка копий пересчитается из nodes.map автоматически; Zabbix: уберите хост $name"
  echo
  ok "НОДА $name ВЫВЕДЕНА. Проверка: 321r-node.sh status"
}

do_status() {
  say "состав кластера (инвентарь / nodes.map):"
  local n
  for n in $(node_names); do
    printf '  %-8s %-16s mesh=%-12s роль=%s\n' "$n" "$(node_ip_of "$n")" "$(node_mesh "$n" 2>/dev/null || echo '?')" "$(node_role "$n")"
  done
  # Живучесть — не украшение: она отвечает на вопрос «датацентр исчез — выживем?».
  # Кворум менеджеров Swarm: ⌊M/2⌋+1; потерять без потери решений можно M-(⌊M/2⌋+1).
  local m; m="$(node_names | wc -l)"
  say "живучесть: переживает внезапную потерю $(( m - (m / 2 + 1) )) узлов (кворум $(( m / 2 + 1 )) из $m)"
  say "всего нод: $m; инвентарь: $INV"
}

case "${1:-}" in
  check)  shift; do_check "$@" ;;
  add)    shift; do_add "$@" ;;
  remove) shift; do_remove "$@" ;;
  status) do_status ;;
  *) sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'; exit 1 ;;
esac
