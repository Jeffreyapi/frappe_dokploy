#!/usr/bin/env bash
set -Eeuo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
log() { printf '[site] %s\n' "$*" >&2; }
die() { log "$*"; exit 1; }

wait_prereqs() {
  wait-for-it -t 120 "${DB_HOST:-db}:${DB_PORT:-3306}"
  wait-for-it -t 120 "${REDIS_CACHE:-redis-cache:6379}"
  wait-for-it -t 120 "${REDIS_QUEUE:-redis-queue:6379}"
}
sync_apps_list() {
  # `sites/` est un volume : l'apps.txt de l'image n'y est copié qu'à la création du volume.
  # Sans cette synchro, une app ajoutée après le premier déploiement échoue en
  # « App X not in apps.txt ». /opt/apps.txt est la liste de l'image (hors volume).
  [[ -f /opt/apps.txt ]] || return 0
  cp /opt/apps.txt sites/apps.txt
}
configure_common() {
  # `bench init` crée ce fichier ; `bench set-config -g` l'ouvre sans le créer. Un volume `sites`
  # né avant l'image courante ne le contient pas et Docker ne le repeuple jamais.
  [[ -f sites/common_site_config.json ]] || printf '{}\n' > sites/common_site_config.json
  bench set-config -g db_host "${DB_HOST:-db}"
  bench set-config -gp db_port "${DB_PORT:-3306}"
  bench set-config -g redis_cache "redis://${REDIS_CACHE:-redis-cache:6379}"
  bench set-config -g redis_queue "redis://${REDIS_QUEUE:-redis-queue:6379}"
  bench set-config -gp socketio_port "${SOCKETIO_PORT:-9000}"
  bench set-config -g chromium_path "${CHROMIUM_PATH:-/usr/bin/chromium-headless-shell}"
  bench set-config -gp chromium_start_timeout "${CHROMIUM_START_TIMEOUT:-10}"
  python3 "$SCRIPT_DIR/apply_config.py" --bench "$PWD" --scope common
}
require_site_exists() {
  [[ -f "sites/$SITE_NAME/site_config.json" ]] || die "Incomplete or missing site: $SITE_NAME"
  bench --site "$SITE_NAME" list-apps --format json >/dev/null
}
ensure_site() {
  if [[ ! -d "sites/$SITE_NAME" ]]; then
    bench new-site "$SITE_NAME" --db-root-username root --db-root-password "$DB_ROOT_PASSWORD" \
      --mariadb-user-host-login-scope='%' --admin-password "$ADMIN_PASSWORD"
  fi
  require_site_exists
}
ensure_encryption_key() {
  # Frappe ne crée `encryption_key` que paresseusement (au premier secret chiffré) : un site neuf n'en a pas, et
  # `backup.py` refuse alors de sauvegarder (« no encryption_key »). `get_encryption_key` la crée si elle manque et ne
  # remplace jamais une clé existante. Sa valeur de retour est la clé : stdout part dans /dev/null, jamais dans les logs.
  bench --site "$SITE_NAME" execute frappe.utils.password.get_encryption_key >/dev/null
}
enable_maintenance() {
  bench --site "$SITE_NAME" set-config -p maintenance_mode 1
  bench --site "$SITE_NAME" set-config -p pause_scheduler 1
}
disable_maintenance() {
  bench --site "$SITE_NAME" set-config -p pause_scheduler 0
  bench --site "$SITE_NAME" set-config -p maintenance_mode 0
}
migration_failed() {
  local status=$?
  trap - ERR
  # Do not reopen a partially migrated/restored database.
  enable_maintenance || log "Could not reassert maintenance; stop application services"
  log "Operation failed ($status). Maintenance retained. Fix the cause and rerun update."
  exit "$status"
}
parse_uninstall_apps() {
  # Remplit UNINSTALL_LIST avec les noms Frappe de UNINSTALL_APPS, dans l'ordre reçu (dépendantes
  # d'abord : c'est l'appelant, Quai, qui l'ordonne). Exécutée dans le shell courant : un nom
  # invalide arrête tout avant que le moindre `bench` ne tourne.
  UNINSTALL_LIST=()
  local list="${UNINSTALL_APPS:-}" app names=()
  [[ -n "$list" ]] || return 0
  IFS=',' read -ra names <<< "$list"
  for app in "${names[@]}"; do
    [[ "$app" =~ ^[a-z][a-z0-9_]*$ ]] || die "Invalid app name in UNINSTALL_APPS"
    [[ "$app" != frappe ]] || die "frappe cannot be uninstalled"
    UNINSTALL_LIST+=("$app")
  done
}
is_installed() {
  # 0 = installée, 1 = absente. Une liste illisible n'est PAS « absente » : on s'arrête, sinon une
  # panne de `bench` ferait passer une désinstallation ratée pour réussie.
  local listing rc=0
  listing="$(bench --site "$SITE_NAME" list-apps --format json)" || die "Cannot list the apps of $SITE_NAME"
  python3 -c '
import json, sys
try:
    apps = json.loads(sys.argv[2])[sys.argv[3]]
except Exception:
    sys.exit(2)
sys.exit(0 if sys.argv[1] in apps else 1)' "$1" "$listing" "$SITE_NAME" || rc=$?
  [[ $rc -le 1 ]] || die "Cannot read the app list of $SITE_NAME"
  return "$rc"
}
uninstall_apps() {
  # `bench uninstall-app` charge le code de l'app (hooks before_uninstall) : l'image courante doit
  # donc encore la contenir. Idempotent : une app déjà absente du site est ignorée, ce qui permet
  # de rejouer l'opération après un échec partiel. `--no-backup` : la sauvegarde se prend avant,
  # vers S3 (une copie locale dans le volume ne protégerait rien). Le premier échec arrête tout
  # (trap ERR → maintenance conservée) : les autres services n'attendent que ce conteneur.
  local app
  parse_uninstall_apps
  [[ ${#UNINSTALL_LIST[@]} -gt 0 ]] || return 0
  for app in "${UNINSTALL_LIST[@]}"; do
    if is_installed "$app"; then
      log "Uninstalling $app"
      bench --site "$SITE_NAME" uninstall-app "$app" --yes --no-backup
    else
      log "$app is not installed, nothing to uninstall"
    fi
  done
  for app in "${UNINSTALL_LIST[@]}"; do
    ! is_installed "$app" || die "$app is still installed after uninstall-app"
  done
}
install_apps() {
  python3 "$SCRIPT_DIR/apply_config.py" --bench "$PWD" --scope site --site "$SITE_NAME"
  local apps installed app kept=()
  apps="${APPS:-}"
  if [[ -z "$apps" ]]; then
    apps="$(python3 -c 'import json,sys; print(",".join(a["name"] for a in json.load(open(sys.argv[1]))))' "${APPS_MANIFEST:-/opt/apps-manifest.json}")"
  fi
  # Une app en cours de désinstallation ne doit jamais être réinstallée dans le même passage, même
  # si elle figure encore dans le manifeste de l'image (APPS vide = tout le manifeste).
  parse_uninstall_apps
  if [[ ${#UNINSTALL_LIST[@]} -gt 0 && -n "$apps" ]]; then
    IFS=',' read -ra app_names <<< "$apps"
    for app in "${app_names[@]}"; do
      [[ " ${UNINSTALL_LIST[*]} " == *" $app "* ]] || kept+=("$app")
    done
    apps="$(IFS=,; echo "${kept[*]:-}")"
  fi
  # Frappe seul : `new-site` l'a déjà installé, il n'y a rien d'autre à installer.
  if [[ -z "$apps" ]]; then
    log "No additional apps to install (Frappe only)"
    return 0
  fi
  installed="$(bench --site "$SITE_NAME" list-apps --format json)"
  IFS=',' read -ra app_names <<< "$apps"
  for app in "${app_names[@]}"; do
    [[ "$app" =~ ^[a-z][a-z0-9_]*$ ]] || die "Invalid app name"
    if ! python3 -c 'import json,sys; sys.exit(sys.argv[1] not in json.loads(sys.argv[2])[sys.argv[3]])' "$app" "$installed" "$SITE_NAME"; then
      bench --site "$SITE_NAME" install-app "$app"
    fi
  done
  installed="$(bench --site "$SITE_NAME" list-apps --format json)"
  python3 -c 'import json,sys; missing=set(sys.argv[1].split(","))-set(json.loads(sys.argv[2])[sys.argv[3]]); assert not missing, missing' "$apps" "$installed" "$SITE_NAME"
}
migrate_site() {
  # Assets are built and checked in CI, never rebuilt on a production host.
  [[ -z "${SKIP_FIXTURES:-}" ]] || die "Runtime fixture mutation is unsupported; fix fixtures in source"
  python3 "$SCRIPT_DIR/apply_config.py" --bench "$PWD" --scope site --site "$SITE_NAME"
  bench --site "$SITE_NAME" migrate
  cp -a /opt/image-assets/. sites/assets/
  bench --site "$SITE_NAME" clear-cache
  bench --site "$SITE_NAME" clear-website-cache
}
backup_local() {
  python3 "$SCRIPT_DIR/backup.py" create
}
main() {
  : "${SITE_NAME:?SITE_NAME required}"
  : "${DEPLOYMENT_ID:?DEPLOYMENT_ID required}"
  : "${DB_ROOT_PASSWORD:?DB_ROOT_PASSWORD required}"
  : "${ADMIN_PASSWORD:?ADMIN_PASSWORD required}"
  [[ "$SITE_NAME" =~ ^[a-zA-Z0-9][a-zA-Z0-9.-]*$ && "$SITE_NAME" != *..* ]] || die "Invalid site name"
  local action="${1:-update}"
  parse_uninstall_apps
  # Désinstaller n'a de sens que sur un site existant, dans son état courant : jamais à la création
  # ni après une restauration (qui réinstallerait les apps du backup).
  if [[ -n "${UNINSTALL_APPS:-}" && ( "$action" == create || "$action" == restore ) ]]; then
    die "UNINSTALL_APPS is only supported by the update action"
  fi
  wait_prereqs
  sync_apps_list
  configure_common
  if [[ "$action" == configure ]]; then return; fi
  # Serialize lifecycle operations across site-manager containers sharing this volume.
  mkdir -p sites/.lifecycle-locks
  exec 9>"sites/.lifecycle-locks/$SITE_NAME"
  flock -n 9 || die "Another lifecycle operation is already running"
  case "$action" in
    create)
      ensure_site
      ensure_encryption_key
      enable_maintenance
      trap migration_failed ERR
      install_apps
      migrate_site
      disable_maintenance
      trap - ERR
      ;;
    update)
      require_site_exists
      ensure_encryption_key
      enable_maintenance
      trap migration_failed ERR
      uninstall_apps
      install_apps
      migrate_site
      disable_maintenance
      trap - ERR
      ;;
    restore)
      ensure_site
      enable_maintenance
      trap migration_failed ERR
      if [[ -n "${RESTORE_DIRECTORY:-}" ]]; then
        python3 "$SCRIPT_DIR/backup.py" restore --directory "$RESTORE_DIRECTORY"
      else
        python3 "$SCRIPT_DIR/backup.py" restore
      fi
      install_apps
      migrate_site
      disable_maintenance
      trap - ERR
      ;;
    backup)
      require_site_exists
      backup_local
      ;;
    *) die "Expected create, update, restore, backup or configure";;
  esac
  log "Operation completed: $action"
}
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; fi
