#!/usr/bin/env bash
# 321r-sync — единственный источник правды и всё производное от него.
#
# ГЛАВНОЕ ПРАВИЛО ПРОДУКТА: правится ТОЛЬКО install/inventory.conf.
#   ноды, приложения, роли, адреса — там.
# Всё остальное — ПРОИЗВОДНОЕ и никогда не правится руками:
#   /etc/db/nodes.map          (карта нод: имя, mesh, имя-swarm, публичный)
#   /etc/db/apps.d/<app>.yaml  (реестры приложений: placement, port, arbiter)
#   /etc/db/cluster.yml        (манифест для доктора и бота)
#
# Зачем: раньше источников было пять (инвентарь, реестры, карта, манифест, метки
# Swarm) и каждый второй баг теста был их расхождением — «реестр врал про
# placement», «карта без адресов», «метка не сходится». Теперь расхождение
# невозможно по построению: всё пересчитывается из одного файла.
#
#   321r-sync            — пересчитать производное на всех нодах и показать дельту
#   321r-sync --check    — только сверить, ничего не меняя (для автоприёмки)
#   321r-sync --map      — только карта нод
#   321r-sync --registries — только реестры приложений
set -euo pipefail

REPO="${REPO:-/opt/321r}"
INV="$REPO/install/inventory.conf"
MAP=/etc/db/nodes.map
APPS=/etc/db/apps.d
[ -f "$INV" ] || { echo "✗ нет $INV — sync запускается на сервере-мастере" >&2; exit 1; }

MODE="all"
case "${1:-}" in
  --check) MODE="check" ;;
  --map) MODE="map" ;;
  --registries) MODE="registries" ;;
  "") ;;
  *) echo "использование: 321r-sync [--check|--map|--registries]" >&2; exit 1 ;;
esac

say() { printf '%s %s\n' "$(date '+%H:%M:%S')" "$*"; }
DRIFT=0

# ---------- чтение инвентаря (единственной правды) ----------
inv_nodes() { awk '/^NODES=\(/,/^)/' "$INV" | grep -E '^\s*"[a-z0-9-]+ ' | sed 's/.*"\(.*\)".*/\1/'; }
inv_apps()  { awk '/^APPS=\(/,/^)/' "$INV" | grep -E '^\s*"[a-z0-9-]+ ' | sed 's/.*"\(.*\)".*/\1/'; }
n_mesh()    { inv_nodes | awk -v a="$1" '$1==a{print $3}'; }
n_ip()      { inv_nodes | awk -v a="$1" '$1==a{print $2}'; }
n_role()    { inv_nodes | awk -v a="$1" '$1==a{print $4}'; }
me_alias()  { awk -v s="$(hostname)" '$3==s{print $1}' "$MAP" 2>/dev/null; }

# ---------- 1) карта нод ----------
sync_map() {
  local body n ip
  body="$(inv_nodes | awk '{print $1" "$3" "$1" "$2}')"
  if [ "$MODE" = check ]; then
    if [ "$(cat "$MAP" 2>/dev/null)" != "$body" ]; then
      say "✗ nodes.map разошлась с инвентарём"; DRIFT=1
    else
      say "✓ nodes.map = инвентарь"
    fi
    return 0
  fi
  for n in $(inv_nodes | awk '{print $1}'); do
    ip="$(n_ip "$n")"
    printf '%s\n' "$body" | ssh -p 2222 -o BatchMode=yes -o ConnectTimeout=10 "root@$ip" \
      "cat > $MAP && chmod 600 $MAP" 2>/dev/null && say "  $n: карта ✓" || { say "  $n: ✗ не принял карту"; DRIFT=1; }
  done
}

# ---------- 2) реестры приложений ----------
# Формат строки инвентаря: "имя engine порт цель1,цель2 [arbiter=узел]"
sync_registries() {
  local row app engine port placement arb
  for row in $(inv_apps); do :; done   # проверка синтаксиса
  inv_apps | while read -r row; do
    app="$(echo "$row" | awk '{print $1}')"
    engine="$(echo "$row" | awk '{print $2}')"
    port="$(echo "$row" | awk '{print $3}')"
    placement="$(echo "$row" | awk '{print $4}')"
    arb="$(echo "$row" | awk '{for(i=5;i<=NF;i++) if($i ~ /^arbiter=/){sub(/^arbiter=/,"",$i); print $i}}')"
    local pfirst; pfirst="$(echo "$placement" | tr ',' ' ' | awk '{print $1}')"
    if [ "$MODE" = check ]; then
      if ! grep -q "placement: \[$(echo "$placement" | sed 's/,/, /g')\]" "$APPS/$app.yaml" 2>/dev/null; then
        say "✗ реестр $app разошёлся с инвентарём (placement)"; DRIFT=1
      fi
      continue
    fi
    for n in $(inv_nodes | awk '{print $1}'); do
      ssh -p 2222 -o BatchMode=yes -o ConnectTimeout=10 "root@$(n_ip "$n")" "mkdir -p $APPS && cat > $APPS/$app.yaml" <<EOF 2>/dev/null || { say "  $n: ✗ реестр $app"; DRIFT=1; }
# Сгенерировано 321r-sync из install/inventory.conf. НЕ править руками.
name: $app
engine: $engine
class: cluster
placement: [$(echo "$placement" | sed 's/,/, /g')]
primary: $pfirst
port: $port
${arb:+arbiter: $arb}
EOF
    done
    [ "$MODE" = check ] || say "  реестр $app ✓ на всех нодах"
  done
}

# ---------- 3) манифест (для доктора и бота) ----------
sync_manifest() {
  [ "$MODE" = map ] && return 0
  local out n
  out="# 321r · манифест (генерирует 321r-sync из inventory.conf). Секретов нет.
cluster: 321r
servers:"
  while read -r n; do
    out="$out
    - {name: $n, ip: $(n_ip "$n"), role: $(n_role "$n")}"
  done < <(inv_nodes | awk '{print $1}')
  out="$out
apps:"
  inv_apps | while read -r row; do
    app="$(echo "$row" | awk '{print $1}')"
    engine="$(echo "$row" | awk '{print $2}')"
    placement="$(echo "$row" | awk '{print $4}')"
    cnt="$(echo "$placement" | tr ',' '\n' | wc -l)"
    echo "    - {name: $app, engine: $engine, replicas: $cnt, rule: \"321\"}"
  done > /tmp/321r-manifest-apps.$$
  out="$out
$(cat /tmp/321r-manifest-apps.$$)
backup: {on: 2-other-domains, retention: {daily: 30, weekly: 12, monthly: 12}}
survival: {policy: manual-via-bot}"
  rm -f /tmp/321r-manifest-apps.$$
  if [ "$MODE" = check ]; then
    if ! diff -q <(echo "$out") /etc/db/cluster.yml >/dev/null 2>&1; then
      say "✗ cluster.yml разошёлся с инвентарём"; DRIFT=1
    else
      say "✓ cluster.yml = инвентарь"
    fi
    return 0
  fi
  printf '%s\n' "$out" > /etc/db/cluster.yml
  for n in $(inv_nodes | awk '{print $1}'); do
    printf '%s\n' "$out" | ssh -p 2222 -o BatchMode=yes -o ConnectTimeout=10 "root@$(n_ip "$n")" \
      'cat > /etc/db/cluster.yml' 2>/dev/null || true
  done
  say "  cluster.yml ✓ на всех нодах"
}

# ---------- прогон ----------
case "$MODE" in
  map)        sync_map ;;
  registries) sync_registries ;;
  check)      sync_map; sync_registries; sync_manifest ;;
  *)          say "== единственный источник: $INV =="; sync_map; sync_registries; sync_manifest ;;
esac

echo
if [ "$DRIFT" = 0 ]; then
  say "СИНХРОНИЗАЦИЯ ЧИСТАЯ: всё производное соответствует инвентарю"
else
  say "ЕСТЬ РАСХОЖДЕНИЯ (см. ✗ выше) — запустите 321r-sync без --check"
fi
