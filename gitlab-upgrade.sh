#!/usr/bin/env bash
set -euo pipefail

# ===== Config (override via env or flags) ==============================
MODE="${MODE:-auto}"                 # auto|omnibus|docker|helm
OS_UPDATE="${OS_UPDATE:-true}"       # true|false  (update OS packages)
TARGET_VERSION="${TARGET_VERSION:-}" # e.g. 17.8.6  (exact version; empty = latest patch in current minor for Omnibus; latest tag for Docker/Helm)
GITLAB_EDITION="${GITLAB_EDITION:-ce}" # ee|ce (Omnibus/Docker)
GITLAB_URL="${GITLAB_URL:-http://localhost}" # for API-maintenance mode if used
ADMIN_TOKEN="${ADMIN_TOKEN:-}"       # optional: GitLab admin PAT for API-based maintenance mode
COMPOSE_FILE="${COMPOSE_FILE:-docker-compose.yml}" # if docker-compose is used
HELM_RELEASE="${HELM_RELEASE:-gitlab}"
HELM_NAMESPACE="${HELM_NAMESPACE:-gitlab}"
# =====================================================================

log() { printf '[%s] %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$*" ; }
run() { log "+ $*"; eval "$@"; }

usage() {
  cat <<'EOF'
Usage:
  MODE=omnibus|docker|helm OS_UPDATE=true|false TARGET_VERSION=<ver> GITLAB_EDITION=ee|ce ./gitlab-update.sh

Examples:
  # Omnibus patch within current minor + OS update:
  MODE=omnibus OS_UPDATE=true ./gitlab-update.sh

  # Pin exactly to 17.8.7 on Omnibus:
  MODE=omnibus TARGET_VERSION=17.8.7 ./gitlab-update.sh

  # Docker (image refresh to latest 17.8 tag you specify):
  MODE=docker TARGET_VERSION=17.8.7 ./gitlab-update.sh

  # Helm (upgrade to chart that maps to target app version):
  MODE=helm TARGET_VERSION=7.7.3 ./gitlab-update.sh  # (example chart version)
EOF
}

# ===== APT pin helpers for Omnibus (Debian/Ubuntu) ======================
PKG="gitlab-${GITLAB_EDITION}"   # resolves to gitlab-ce or gitlab-ee

normalize_version() {
  # Accept "17.11.7", "17.11.7-ce.0", "17.11.7-ee.0" and normalize to full string.
  local v="$1" ed="$GITLAB_EDITION"
  [[ "$v" =~ -(ce|ee)\.0$ ]] && { echo "$v"; return; }
  echo "${v}-${ed}.0"
}

apt_version_exists() {
  local want="$1"
  sudo apt-get update -qq >/dev/null 2>&1 || true
  apt-cache madison "$PKG" | awk '{print $3}' | grep -xq "$want"
}

apt_hold_gitlab()   { sudo apt-mark hold   "$PKG" >/dev/null 2>&1 || true; }
apt_unhold_gitlab() { sudo apt-mark unhold "$PKG" >/dev/null 2>&1 || true; }

# ----- Detection helpers ------------------------------------------------
is_cmd() { command -v "$1" >/dev/null 2>&1; }

detect_mode() {
  if [[ "$MODE" != "auto" ]]; then echo "$MODE"; return; fi
  if [[ -x /opt/gitlab/bin/gitlab-ctl ]]; then echo "omnibus"; return; fi
  if is_cmd docker; then
    if docker ps --format '{{.Image}}' | grep -qiE 'gitlab/gitlab-(ee|ce)'; then echo "docker"; return; fi
  fi
  if is_cmd helm && helm status "$HELM_RELEASE" -n "$HELM_NAMESPACE" >/dev/null 2>&1; then
    echo "helm"; return
  fi
  echo "omnibus"
}

# =================== Interactive selection (optional) ===================
# Run this if you want interactive selection. Set INTERACTIVE=true to force.
INTERACTIVE_DEFAULT="${INTERACTIVE:-true}"

prompt_yesno() { # $1=prompt  (y=default)
  read -r -p "$1 [Y/n]: " _yn
  [[ -z "${_yn:-}" || "${_yn}" =~ ^[Yy]$ ]]
}

prompt_value() { # $1=prompt  -> echoes value (can be empty)
  read -r -p "$1: " _val
  echo "${_val}"
}

list_package_versions_apt() { # $1=package
  apt-get update -qq >/dev/null 2>&1 || true
  apt-cache madison "$1" | awk '{print $3}' | sort -Vr
}

list_package_versions_dnf_yum() { # $1=package, $2=dnf|yum
  local tool="$2"
  if [[ "$tool" == "dnf" ]]; then
    dnf --showduplicates list "$1" 2>/dev/null | awk 'NR>1 {print $2}' | sort -Vr
  else
    yum --showduplicates list "$1" 2>/dev/null | awk 'NR>1 {print $2}' | sort -Vr
  fi
}

list_package_versions_zypper() { # $1=package
  zypper --non-interactive refresh >/dev/null 2>&1 || true
  zypper search -s "$1" | awk 'NR>2 && $0 !~ /Repository/ {print $4}' | sort -Vr
}

list_helm_chart_versions() {
  helm repo add gitlab https://charts.gitlab.io >/dev/null 2>&1 || true
  helm repo update >/dev/null 2>&1 || true
  helm search repo gitlab/gitlab --versions | awk 'NR>1 {print $2}' | head -30
}

interactive_select_mode_and_version() {
  # 1) Mode selection
  echo "Available modes:"
  echo "  1) omnibus  (Linux package: apt/dnf/yum/zypper)"
  echo "  2) docker   (gitlab/gitlab-ee or gitlab/gitlab-ce)"
  echo "  3) helm     (GitLab chart)"
  echo "  4) auto     (detect)"
  local choice
  choice=$(prompt_value "Select mode [1-4] (default: auto)")
  case "$choice" in
    1) MODE="omnibus" ;;
    2) MODE="docker" ;;
    3) MODE="helm" ;;
    4|"") MODE="auto" ;;
    *) echo "Invalid choice; using auto"; MODE="auto" ;;
  esac

  # If auto, resolve to concrete mode (detect_mode must be defined above this block)
  local _detected
  _detected="$(detect_mode 2>/dev/null || echo omnibus)"
  [[ "$MODE" == "auto" ]] && MODE="$_detected"
  echo "Mode selected: $MODE"

  # 2) Edition selection (relevant for omnibus/docker)
  if [[ "$MODE" == "omnibus" || "$MODE" == "docker" ]]; then
    echo "Select GitLab edition:"
    echo "  1) ce  (Community Edition)"
    echo "  2) ee  (Enterprise Edition)"
    local ed_choice
    ed_choice=$(prompt_value "Choose edition [1-2] (default: ${GITLAB_EDITION:-ce})")
    case "$ed_choice" in
      1|"") GITLAB_EDITION="ce" ;;
      2)     GITLAB_EDITION="ee" ;;
      *)     echo "Invalid choice; defaulting to CE"; GITLAB_EDITION="ce" ;;
    esac
    echo "Edition selected: $GITLAB_EDITION"
  fi

  # 3) List versions per mode and accept input
  case "$MODE" in
    omnibus)
      local PACKAGE="gitlab-${GITLAB_EDITION}"  # ee|ce
      echo "Listing available package versions for: $PACKAGE"
      if command -v apt-get >/dev/null 2>&1; then
        list_package_versions_apt "$PACKAGE" | tee /tmp/_gitlab_versions.txt
      elif command -v dnf >/dev/null 2>&1; then
        list_package_versions_dnf_yum "$PACKAGE" dnf | tee /tmp/_gitlab_versions.txt
      elif command -v yum >/dev/null 2>&1; then
        list_package_versions_dnf_yum "$PACKAGE" yum | tee /tmp/_gitlab_versions.txt
      elif command -v zypper >/dev/null 2>&1; then
        list_package_versions_zypper "$PACKAGE" | tee /tmp/_gitlab_versions.txt
      else
        echo "No supported package manager detected to list versions."
      fi
      echo
      echo "Tip: copy an exact version string (e.g., 17.11.7-ce.0 or 18.2.4-ce.0)."
      local want_series
      want_series=$(prompt_value "Optionally filter by series (e.g., 17.11 or 18.2). Leave blank to skip")
      if [[ -n "$want_series" && -s /tmp/_gitlab_versions.txt ]]; then
        echo "Filtered:"; grep -E "^${want_series//./\\.}" /tmp/_gitlab_versions.txt || true
      fi
      local sel
      sel=$(prompt_value "Enter exact TARGET_VERSION from the list (or leave blank to let script decide latest in current minor)")
      if [[ -n "$sel" ]]; then
        TARGET_VERSION="$sel"
        echo "TARGET_VERSION set to: $TARGET_VERSION"
      else
        echo "No TARGET_VERSION provided; the script will auto-resolve if supported."
      fi
      ;;

    docker)
      echo "Docker tags aren␙t reliably listable here."
      echo "Common tag = GitLab app version (e.g., 17.11.7 or 18.2.4)."
      echo "Examples: gitlab/gitlab-${GITLAB_EDITION}:18.2.4"
      local tag
      tag=$(prompt_value "Enter Docker image tag (blank = latest)")
      TARGET_VERSION="${tag:-latest}"
      echo "TARGET_VERSION set to: $TARGET_VERSION"
      ;;

    helm)
      echo "Listing recent GitLab chart versions (chart != app version):"
      if command -v helm >/dev/null 2>&1; then
        list_helm_chart_versions | tee /tmp/_gitlab_chart_versions.txt
        local chart_ver
        chart_ver=$(prompt_value "Enter chart version (blank = latest)")
        if [[ -n "$chart_ver" ]]; then
          TARGET_VERSION="$chart_ver"
          echo "TARGET_VERSION (chart) set to: $TARGET_VERSION"
        else
          echo "No chart version chosen; helm will upgrade to latest."
        fi
      else
        echo "Helm not found; cannot list chart versions."
      fi
      ;;

    *)
      echo "Unknown mode '$MODE'; skipping interactive version selection."
      ;;
  esac
}

# Run interactive prompt only if enabled and in a TTY
if [[ "$INTERACTIVE_DEFAULT" == "true" && -t 1 ]]; then
  echo "---- Interactive mode ----"
  if prompt_yesno "Do you want to choose mode/edition/version interactively?"; then
    interactive_select_mode_and_version
  fi
fi
# ================= End interactive selection block ===================

# ----- Common: maintenance mode ----------------------------------------
enable_maintenance() {
  log "Enabling maintenance mode&"
  if [[ -n "$ADMIN_TOKEN" ]]; then
    # API method (works on CE/EE)
    run "curl -sfS --request PUT --header 'PRIVATE-TOKEN: $ADMIN_TOKEN' \
      '$GITLAB_URL/api/v4/application/settings?maintenance_mode=true&maintenance_mode_message=Upgrading%20GitLab' >/dev/null"
  else
    # Rails console (works on CE/EE)
    run "sudo gitlab-rails runner '::Gitlab::CurrentSettings.update!(maintenance_mode: true, maintenance_mode_message: \"Upgrading GitLab\")'"
  fi
}

disable_maintenance() {
  log "Disabling maintenance mode&"
  if [[ -n "$ADMIN_TOKEN" ]]; then
    run "curl -sfS --request PUT --header 'PRIVATE-TOKEN: $ADMIN_TOKEN' \
      '$GITLAB_URL/api/v4/application/settings?maintenance_mode=false' >/dev/null"
  else
    run "sudo gitlab-rails runner '::Gitlab::CurrentSettings.update!(maintenance_mode: false)'"
  fi
}

# ----- Common: pre/post checks -----------------------------------------
pre_checks() {
  log "Running pre-upgrade checks&"
  run "sudo gitlab-rake gitlab:check"
  run "sudo gitlab-rake gitlab:doctor:secrets"
}

post_checks() {
  log "Running post-upgrade checks&"
  run "sudo gitlab-rake gitlab:check"
}

pause_runners_block_new_jobs() {
  log "Blocking new CI job requests (temporary nginx rule)&"
  echo "nginx['custom_gitlab_server_config'] = \"location ^~ /api/v4/jobs/request {\\n deny all;\\n return 503;\\n}\\n\"" | sudo tee /etc/gitlab/gitlab.rb >/dev/null
  run "sudo gitlab-ctl reconfigure"
}

unblock_new_jobs() {
  log "Reverting CI job block&"
  # remove the custom config line(s)
  run "sudo sed -i '/custom_gitlab_server_config/d' /etc/gitlab/gitlab.rb || true"
  run "sudo gitlab-ctl reconfigure"
}

# ----- OS packages update ----------------------------------------------
update_os_packages() {
  [[ "$OS_UPDATE" != "true" ]] && { log "Skipping OS update (OS_UPDATE=false)"; return; }
  log "Updating OS packages&"
  if is_cmd apt-get; then
    run "sudo apt-get update"
    run "sudo DEBIAN_FRONTEND=noninteractive apt-get -y upgrade"
  elif is_cmd dnf; then
    run "sudo dnf -y upgrade"
  elif is_cmd yum; then
    run "sudo yum -y update"
  elif is_cmd zypper; then
    run "sudo zypper refresh"
    run "sudo zypper -n update"
  else
    log "OS package manager not detected; skipping OS update."
  fi
}

# ----- Omnibus upgrade --------------------------------------------------
upgrade_omnibus() {
  log "Starting Omnibus (Linux package) upgrade&"
  pre_checks
  pause_runners_block_new_jobs || true
  enable_maintenance || true

  # ---------- Resolve TARGET_VERSION if empty (your existing logic) ----------
  if [[ -z "$TARGET_VERSION" ]]; then
    CURRENT=$(sudo gitlab-rake gitlab:env:info 2>/dev/null | awk -F': ' '/GitLab version/{print $2}' | tr -d ' ')
    MINOR="$(echo "$CURRENT" | awk -F. '{print $1"."$2}')"
    log "Detected current version: $CURRENT ; targeting latest ${MINOR}.x"
    if is_cmd apt-cache; then
      BEST=$(apt-cache madison "gitlab-${GITLAB_EDITION}" | awk -v m="^ *${MINOR//./\\.}\\." '$0 ~ m {print $3}' | head -1)
      if [[ -n "$BEST" ]]; then
        TARGET_VERSION="${BEST%%-*}"   # strip any pkg suffix from the right column
        log "Resolved latest patch in minor via apt-cache: $TARGET_VERSION"
      fi
    elif is_cmd dnf; then
      BEST=$(dnf --showduplicates list "gitlab-${GITLAB_EDITION}" 2>/dev/null | awk -v m=" ${MINOR//./\\.}\\." '$0 ~ m {print $2}' | sort -Vr | head -1)
      [[ -n "$BEST" ]] && TARGET_VERSION="${BEST%%-*}"
      log "Resolved latest patch in minor via dnf: ${TARGET_VERSION:-'(not found)'}"
    elif is_cmd yum; then
      BEST=$(yum --showduplicates list "gitlab-${GITLAB_EDITION}" 2>/dev/null | awk -v m=" ${MINOR//./\\.}\\." '$0 ~ m {print $2}' | sort -Vr | head -1)
      [[ -n "$BEST" ]] && TARGET_VERSION="${BEST%%-*}"
      log "Resolved latest patch in minor via yum: ${TARGET_VERSION:-'(not found)'}"
    elif is_cmd zypper; then
      BEST=$(zypper search -s "gitlab-${GITLAB_EDITION}" | awk -v m="${MINOR//./\\.}\\." '$0 ~ m {print $4}' | sort -Vr | head -1)
      [[ -n "$BEST" ]] && TARGET_VERSION="${BEST%%-*}"
      log "Resolved latest patch in minor via zypper: ${TARGET_VERSION:-'(not found)'}"
    fi
  fi

  # ---------- Package-manager specific install with correct pinning ----------
  if is_cmd apt-get; then
    # Hold to prevent OS updates from bumping GitLab to latest
    apt_hold_gitlab

    # Normalize & verify exact version if provided
    if [[ -n "$TARGET_VERSION" ]]; then
      TARGET_VERSION="$(normalize_version "$TARGET_VERSION")"
      if ! apt_version_exists "$TARGET_VERSION"; then
        log "ERROR: Version '$TARGET_VERSION' not found for $PKG"
        run "apt-cache madison $PKG | awk '{print \$3}' | head -20"
        exit 1
      fi
    fi

    # Safe OS updates while GitLab is held
    update_os_packages

    # Clear any half-installed/cached wrong .debs from previous attempts
    run "sudo apt-get -f install -y || true"
    run "sudo apt-get clean"
    run "sudo rm -f /var/cache/apt/archives/${PKG}_*.deb || true"

    if [[ -n "$TARGET_VERSION" ]]; then
      apt_unhold_gitlab
      run "sudo apt-get update"
      run "sudo apt-get install -y ${PKG}=${TARGET_VERSION}"
      apt_hold_gitlab
    else
      log 'No TARGET_VERSION set; refusing to install latest implicitly. Set TARGET_VERSION (e.g., 17.11.7 or 17.11.7-ce.0).'
      exit 1
    fi

  elif is_cmd dnf; then
    update_os_packages
    if [[ -n "$TARGET_VERSION" ]]; then
      run "sudo dnf -y install gitlab-${GITLAB_EDITION}-${TARGET_VERSION}-${GITLAB_EDITION}.0"
    else
      run "sudo dnf -y install gitlab-${GITLAB_EDITION}"
    fi

  elif is_cmd yum; then
    update_os_packages
    if [[ -n "$TARGET_VERSION" ]]; then
      run "sudo yum -y install gitlab-${GITLAB_EDITION}-${TARGET_VERSION}-${GITLAB_EDITION}.0"
    else
      run "sudo yum -y install gitlab-${GITLAB_EDITION}"
    fi

  elif is_cmd zypper; then
    update_os_packages
    if [[ -n "$TARGET_VERSION" ]]; then
      # SUSE packaging suffix differs (no .0); keep your existing form if it works in your repo
      run "sudo zypper -n install gitlab-${GITLAB_EDITION}=$(normalize_version "$TARGET_VERSION" | sed 's/-\(ce\|ee\)\.0$//')"
    else
      run "sudo zypper -n install gitlab-${GITLAB_EDITION}"
    fi

  else
    log "No supported package manager found."
    exit 2
  fi

  # Reconfigure and sanity checks
  run "sudo gitlab-ctl reconfigure"
  run "sudo gitlab-ctl status"

  disable_maintenance || true
  unblock_new_jobs || true
  post_checks
  log "Omnibus upgrade complete."
}

# ----- Docker upgrade ---------------------------------------------------
upgrade_docker() {
  log "Starting Docker upgrade&"
  # Expect a single-container Omnibus image (gitlab/gitlab-ee or gitlab/gitlab-ce).
  local IMAGE="gitlab/gitlab-${GITLAB_EDITION}"
  local TAG="${TARGET_VERSION:-latest}"

  update_os_packages

  if [[ -f "$COMPOSE_FILE" ]]; then
    log "docker-compose detected ($COMPOSE_FILE). Pulling & recreating&"
    run "docker compose -f '$COMPOSE_FILE' pull"
    run "docker compose -f '$COMPOSE_FILE' up -d"
  else
    log "No compose file; attempting to pull and recreate single container&"
    # Determine current container name
    CID=$(docker ps --filter "ancestor=$IMAGE" --format '{{.ID}}' | head -1)
    if [[ -z "$CID" ]]; then
      log "No running $IMAGE container found. Pulling image anyway."
    fi
    run "docker pull ${IMAGE}:${TAG}"
    # If you use named volumes and run docker run manually, stop and recreate here accordingly.
    log "NOTE: Ensure you restart your GitLab container using your original 'docker run' or compose command with the new tag: ${IMAGE}:${TAG}"
  fi

  log "Docker upgrade: follow your backup/restore and downgrade procedures as needed."
  log "Done."
}

# ----- Helm upgrade -----------------------------------------------------
upgrade_helm() {
  log "Starting Helm (GitLab chart) upgrade&"
  update_os_packages

  # You should set TARGET_VERSION to a chart version known to map to the desired GitLab app version.
  # e.g., helm repo update; helm search repo gitlab/gitlab --versions
  run "helm repo add gitlab https://charts.gitlab.io >/dev/null 2>&1 || true"
  run "helm repo update"
  if [[ -n "$TARGET_VERSION" ]]; then
    run "helm upgrade $HELM_RELEASE gitlab/gitlab -n $HELM_NAMESPACE --version $TARGET_VERSION"
  else
    run "helm upgrade $HELM_RELEASE gitlab/gitlab -n $HELM_NAMESPACE"
  fi

  log "Check upgrade path and version mapping before selecting the chart version."
  log "Done."
}

# ----- Main -------------------------------------------------------------
main() {
  case "$(detect_mode)" in
    omnibus) upgrade_omnibus ;;
    docker)  upgrade_docker ;;
    helm)    upgrade_helm ;;
    *) log "Unknown mode"; usage; exit 1 ;;
  esac
}

main "$@"

