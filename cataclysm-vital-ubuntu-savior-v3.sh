#!/usr/bin/env bash
# cataclysm-vital-ubuntu-savior-v3.sh
# Robust Ubuntu 24.04 workstation/server bootstrap for tools captured in installed-tools.txt.
#
# Design goals:
# - keep apt repositories explicit and signed with keyrings;
# - install dependency layers in a sane order;
# - retry flaky network work;
# - do not abort the whole run when one optional tool fails;
# - record a useful end-of-run summary and a full log.

set -Eeuo pipefail

export DEBIAN_FRONTEND=noninteractive

# -----------------------------
# User-tunable switches
# -----------------------------
# Use 1/0, true/false, yes/no.
: "${RUN_UPGRADE:=1}"
: "${INSTALL_DESKTOP_SUPPORT:=1}"
: "${INSTALL_SNAP_APPS:=1}"
: "${INSTALL_GOOGLE_CHROME:=1}"
: "${INSTALL_DOCKER:=1}"
: "${INSTALL_DOTNET:=1}"
: "${INSTALL_NODE_TOOLS:=1}"
: "${INSTALL_BUN_TOOLS:=1}"
: "${INSTALL_RUST_TOOLS:=1}"
: "${INSTALL_PYTHON_TOOLS:=1}"
: "${INSTALL_AI_TOOLS:=1}"
: "${INSTALL_PLAYWRIGHT_BROWSERS:=0}"       # Heavy download; opt in.
: "${STRICT_OS:=0}"                         # Exit if not Ubuntu 24.04.
: "${STRICT_SUMMARY_EXIT:=0}"               # Exit 2 if optional steps failed.
: "${FORCE_REFRESH_KEYS:=0}"
: "${NODE_MAJOR:=22}"
: "${PNPM_VERSION:=10}"
: "${RETRY_ATTEMPTS:=3}"
: "${RETRY_DELAY_SECONDS:=5}"

export PATH="$HOME/.local/bin:$HOME/.duckdb/cli/latest:$HOME/.bun/bin:$HOME/.cargo/bin:$HOME/.dotnet/tools:$HOME/.local/share/pnpm:$HOME/.atuin/bin:$HOME/.opencode/bin:$PATH"

SCRIPT_NAME="$(basename "$0")"
SCRIPT_STARTED_AT="$(date '+%Y%m%d-%H%M%S')"
STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/cataclysm-vital-ubuntu-savior"
LOG_DIR="$STATE_DIR/logs"
TMP_DIR="$(mktemp -d -t cataclysm-savior.XXXXXX)"
LOG_FILE="$LOG_DIR/run-$SCRIPT_STARTED_AT.log"
OK_STEPS_FILE="$TMP_DIR/ok-steps.txt"
FAILED_STEPS_FILE="$TMP_DIR/failed-steps.txt"
WARNINGS_FILE="$TMP_DIR/warnings.txt"
FAILED_PACKAGES_FILE="$TMP_DIR/failed-packages.txt"
APT_REPO_CHANGED_FILE="$TMP_DIR/apt-repo-changed"
PROFILE_FILE="$HOME/.profile"
PROFILE_MARKER_BEGIN="# >>> cataclysm-vital-ubuntu-savior >>>"
PROFILE_MARKER_END="# <<< cataclysm-vital-ubuntu-savior <<<"

mkdir -p "$LOG_DIR"
touch "$OK_STEPS_FILE" "$FAILED_STEPS_FILE" "$WARNINGS_FILE" "$FAILED_PACKAGES_FILE"

# tee all output into the log, preserving terminal output.
exec > >(tee -a "$LOG_FILE") 2>&1

usage() {
  cat <<USAGE
$SCRIPT_NAME - robust Ubuntu 24.04 tool bootstrap

Run as a normal sudo-capable user, not root:
  bash $SCRIPT_NAME

Useful switches:
  INSTALL_PLAYWRIGHT_BROWSERS=1 bash $SCRIPT_NAME    # also install Playwright browsers/deps
  STRICT_SUMMARY_EXIT=1 bash $SCRIPT_NAME            # non-zero exit if optional steps fail
  NODE_MAJOR=24 bash $SCRIPT_NAME                    # choose Node major via nvm

Default behaviour installs apt groups, Docker, .NET 8/9/10, Python CLI tools,
Node/npm/pnpm/Bun globals, Rust/cargo tools, and AI CLIs. VS Code extensions are
intentionally not handled in this script. Zsh prompt/shell setup lives in
./zsh-ohmyzsh-powerlevel10k-setup.sh.
USAGE
}

if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
  usage
  exit 0
fi

log() {
  printf '\n[%s] %s\n' "$(date '+%F %T')" "$*"
}

warn() {
  local message="$*"
  printf '[%s] WARNING: %s\n' "$(date '+%F %T')" "$message"
  printf '%s\n' "$message" >>"$WARNINGS_FILE"
}

record_ok() {
  printf '%s\n' "$*" >>"$OK_STEPS_FILE"
}

record_step_failure() {
  printf '%s\n' "$*" >>"$FAILED_STEPS_FILE"
}

record_package_failure() {
  printf '%s\n' "$*" >>"$FAILED_PACKAGES_FILE"
}

mark_apt_changed() {
  : >"$APT_REPO_CHANGED_FILE"
}

as_bool() {
  case "${1:-}" in
    1|true|TRUE|yes|YES|y|Y|on|ON) return 0 ;;
    *) return 1 ;;
  esac
}

cleanup() {
  if [[ -n "${SUDO_KEEPALIVE_PID:-}" ]]; then
    kill "$SUDO_KEEPALIVE_PID" >/dev/null 2>&1 || true
  fi
  rm -rf "$TMP_DIR"
}

print_file_if_nonempty() {
  local title="$1"
  local file="$2"
  if [[ -s "$file" ]]; then
    printf '\n%s\n' "$title"
    sed 's/^/  - /' "$file"
  fi
}

finish() {
  local status="$1"
  trap - EXIT

  printf '\n============================================================\n'
  printf 'Cataclysm Ubuntu Savior summary\n'
  printf 'Log: %s\n' "$LOG_FILE"
  printf 'Exit status before summary: %s\n' "$status"

  print_file_if_nonempty "Completed steps:" "$OK_STEPS_FILE"
  print_file_if_nonempty "Warnings:" "$WARNINGS_FILE"
  print_file_if_nonempty "Optional steps that failed:" "$FAILED_STEPS_FILE"
  print_file_if_nonempty "APT packages that failed individually:" "$FAILED_PACKAGES_FILE"

  if [[ -s "$FAILED_STEPS_FILE" || -s "$FAILED_PACKAGES_FILE" ]]; then
    printf '\nSome optional work failed. The script kept going by design. Inspect the log above.\n'
    if as_bool "$STRICT_SUMMARY_EXIT" && [[ "$status" -eq 0 ]]; then
      cleanup
      exit 2
    fi
  fi

  if grep -Rqs "packages.microsoft.com.*ubuntu.*24\.04" /etc/apt/sources.list /etc/apt/sources.list.d 2>/dev/null; then
    printf '\nNote: a Microsoft Ubuntu package feed appears to be configured. For .NET on Ubuntu 24.04, current guidance is to avoid mixing Microsoft and Ubuntu feeds. I did not remove it automatically.\n'
  fi

  cleanup
  exit "$status"
}
trap 'finish $?' EXIT

retry() {
  local attempts="$RETRY_ATTEMPTS"
  local delay="$RETRY_DELAY_SECONDS"
  local status=0
  local i

  for ((i = 1; i <= attempts; i++)); do
    if "$@"; then
      return 0
    else
      status=$?
    fi
    if (( i < attempts )); then
      warn "Command failed with status $status; retrying in ${delay}s: $*"
      sleep "$delay"
    fi
  done

  return "$status"
}

run_step() {
  local name="$1"
  shift
  log "▶ $name"

  if ( set -Eeuo pipefail; "$@" ); then
    log "✓ $name"
    record_ok "$name"
    return 0
  else
    local status=$?
    warn "Step failed with status $status: $name"
    record_step_failure "$name (status $status)"
    return 0
  fi
}

run_step_critical() {
  local name="$1"
  shift
  log "▶ $name"

  if ( set -Eeuo pipefail; "$@" ); then
    log "✓ $name"
    record_ok "$name"
    return 0
  else
    local status=$?
    warn "Critical step failed with status $status: $name"
    exit "$status"
  fi
}

require_normal_sudo_user() {
  if [[ "${EUID}" -eq 0 ]]; then
    log "Run this as a normal user with sudo, not as root."
    exit 1
  fi

  sudo -v

  # Keep sudo warm during long compiles/downloads.
  while true; do
    sudo -n true >/dev/null 2>&1 || true
    sleep 60
  done &
  SUDO_KEEPALIVE_PID=$!
}

require_ubuntu_sanity() {
  # shellcheck disable=SC1091
  source /etc/os-release
  local arch
  arch="$(dpkg --print-architecture)"

  log "Detected OS: ${PRETTY_NAME:-unknown}; arch: $arch"

  if [[ "${ID:-}" != "ubuntu" || "${VERSION_ID:-}" != "24.04" ]]; then
    local message="This script is tuned for Ubuntu 24.04. Detected ${PRETTY_NAME:-unknown}."
    if as_bool "$STRICT_OS"; then
      log "$message"
      exit 1
    fi
    warn "$message Continuing because STRICT_OS=0."
  fi

  if [[ "$arch" != "amd64" ]]; then
    warn "Architecture is $arch, not amd64. Some vendor repos/binaries may not provide packages."
  fi
}

apt_update() {
  retry sudo apt-get update
}

apt_upgrade_current_system() {
  if as_bool "$RUN_UPGRADE"; then
    retry sudo apt-get upgrade -y
    sudo apt-get autoremove -y || true
    sudo apt-get clean || true
  else
    log "RUN_UPGRADE=0; skipping apt upgrade/autoremove/clean."
  fi
}

apt_install_set() {
  local label="$1"
  shift
  local pkgs=("$@")
  local failed=0
  local pkg

  if (( ${#pkgs[@]} == 0 )); then
    return 0
  fi

  log "APT install group: $label (${#pkgs[@]} packages)"

  if retry sudo apt-get install -y --no-install-recommends "${pkgs[@]}"; then
    return 0
  fi

  warn "APT group failed, trying packages individually: $label"

  sudo apt-get update || true

  for pkg in "${pkgs[@]}"; do
    if dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null | grep -q 'install ok installed'; then
      log "Already installed: $pkg"
      continue
    fi

    if retry sudo apt-get install -y --no-install-recommends "$pkg"; then
      log "Installed: $pkg"
    else
      warn "APT package failed: $pkg"
      record_package_failure "$label: $pkg"
      failed=1
    fi
  done

  return "$failed"
}

ensure_sudo_dir() {
  sudo install -d -m "${2:-0755}" "$1"
}

install_key_from_url() {
  local url="$1"
  local dest="$2"
  local mode="${3:-0644}"
  local dearmor="${4:-0}"
  local raw_key
  local tmp_key

  raw_key="$TMP_DIR/key-raw-$(basename "$dest").tmp"
  tmp_key="$TMP_DIR/key-$(basename "$dest").tmp"

  if [[ -f "$dest" ]] && ! as_bool "$FORCE_REFRESH_KEYS"; then
    log "Key already present: $dest"
    return 0
  fi

  log "Installing key: $dest"
  retry curl -fsSL "$url" -o "$raw_key"

  if as_bool "$dearmor"; then
    if gpg --dearmor --yes -o "$tmp_key" "$raw_key"; then
      sudo install -m "$mode" "$tmp_key" "$dest"
    else
      warn "Could not dearmor key from $url; installing raw key as fallback."
      sudo install -m "$mode" "$raw_key" "$dest"
    fi
  else
    sudo install -m "$mode" "$raw_key" "$dest"
  fi
}

write_sudo_file_if_changed() {
  local path="$1"
  local content="$2"
  local mode="${3:-0644}"
  local tmp_file

  tmp_file="$TMP_DIR/file-$(basename "$path").tmp"

  printf '%s' "$content" >"$tmp_file"

  if sudo test -f "$path" && sudo cmp -s "$tmp_file" "$path"; then
    log "File already correct: $path"
    return 0
  fi

  log "Writing: $path"
  sudo install -D -m "$mode" "$tmp_file" "$path"
  mark_apt_changed
}

add_ppa_if_missing() {
  local ppa="$1"
  local needle="$2"

  if grep -Rqs "$needle" /etc/apt/sources.list /etc/apt/sources.list.d 2>/dev/null; then
    log "PPA already present: $ppa"
    return 0
  fi

  retry sudo add-apt-repository -y "$ppa"
  mark_apt_changed
}

setup_dotnet_backports_repo() {
  # .NET 10 and .NET 8 are available from Ubuntu 24.04 feeds; .NET 9 is provided via Ubuntu .NET backports.
  add_ppa_if_missing "ppa:dotnet/backports" "dotnet/backports"
}

setup_fastfetch_repo() {
  # Matches the existing script/inventory. If Ubuntu's own fastfetch is good enough for you, set INSTALL_FASTFETCH_PPA=0.
  : "${INSTALL_FASTFETCH_PPA:=1}"
  if as_bool "$INSTALL_FASTFETCH_PPA"; then
    add_ppa_if_missing "ppa:zhangsongcui3371/fastfetch" "zhangsongcui3371/fastfetch"
  fi
}

setup_ytdlp_repo() {
  : "${INSTALL_YTDLP:=1}"
  if as_bool "$INSTALL_YTDLP"; then
    add_ppa_if_missing "ppa:tomtomtom/yt-dlp" "tomtomtom/yt-dlp"
  fi
}

setup_qsv_repo() {
  local keyring="/usr/share/keyrings/qsv-deb.gpg"
  local listfile="/etc/apt/sources.list.d/qsv.list"
  local repo_line='deb [signed-by=/usr/share/keyrings/qsv-deb.gpg] https://dathere.github.io/qsv-deb-releases ./'

  install_key_from_url "https://dathere.github.io/qsv-deb-releases/qsv-deb.gpg" "$keyring" 0644 1
  write_sudo_file_if_changed "$listfile" "${repo_line}\n"
}

setup_postgresql_repo() {
  # shellcheck disable=SC1091
  source /etc/os-release
  local codename="${VERSION_CODENAME:-noble}"
  local keyring="/usr/share/postgresql-common/pgdg/apt.postgresql.org.asc"
  local listfile="/etc/apt/sources.list.d/pgdg.list"
  local repo_line="deb [signed-by=$keyring] https://apt.postgresql.org/pub/repos/apt ${codename}-pgdg main"

  ensure_sudo_dir "/usr/share/postgresql-common/pgdg"
  install_key_from_url "https://www.postgresql.org/media/keys/ACCC4CF8.asc" "$keyring" 0644 0
  write_sudo_file_if_changed "$listfile" "${repo_line}\n"
}

setup_docker_repo() {
  # shellcheck disable=SC1091
  source /etc/os-release
  local codename="${VERSION_CODENAME:-noble}"
  local arch
  arch="$(dpkg --print-architecture)"
  local keyring="/etc/apt/keyrings/docker.asc"
  local listfile="/etc/apt/sources.list.d/docker.list"
  local repo_line="deb [arch=$arch signed-by=$keyring] https://download.docker.com/linux/ubuntu ${codename} stable"

  ensure_sudo_dir "/etc/apt/keyrings"
  install_key_from_url "https://download.docker.com/linux/ubuntu/gpg" "$keyring" 0644 0
  write_sudo_file_if_changed "$listfile" "${repo_line}\n"
}

remove_docker_conflicts() {
  if ! as_bool "$INSTALL_DOCKER"; then
    return 0
  fi

  local conflicts=(
    docker.io docker-doc docker-compose docker-compose-v2 podman-docker containerd runc
  )

  # Official Docker docs ask these to be removed before installing Docker Engine packages.
  sudo apt-get remove -y "${conflicts[@]}" || true
}

setup_github_cli_repo() {
  local keyring="/etc/apt/keyrings/githubcli-archive-keyring.gpg"
  local listfile="/etc/apt/sources.list.d/github-cli.list"
  local arch
  arch="$(dpkg --print-architecture)"
  local repo_line="deb [arch=$arch signed-by=$keyring] https://cli.github.com/packages stable main"

  ensure_sudo_dir "/etc/apt/keyrings"
  install_key_from_url "https://cli.github.com/packages/githubcli-archive-keyring.gpg" "$keyring" 0644 0
  write_sudo_file_if_changed "$listfile" "${repo_line}\n"
}

setup_google_cloud_repo() {
  local keyring="/usr/share/keyrings/cloud.google.gpg"
  local listfile="/etc/apt/sources.list.d/google-cloud-sdk.list"
  local repo_line="deb [signed-by=$keyring] https://packages.cloud.google.com/apt cloud-sdk main"

  ensure_sudo_dir "/usr/share/keyrings"
  install_key_from_url "https://packages.cloud.google.com/apt/doc/apt-key.gpg" "$keyring" 0644 1
  write_sudo_file_if_changed "$listfile" "${repo_line}\n"
}

setup_cloudflare_repo() {
  # shellcheck disable=SC1091
  source /etc/os-release
  local codename="${VERSION_CODENAME:-noble}"
  local keyring="/usr/share/keyrings/cloudflare-main.gpg"
  local listfile="/etc/apt/sources.list.d/cloudflared.list"
  local repo_line="deb [signed-by=$keyring] https://pkg.cloudflare.com/cloudflared ${codename} main"

  ensure_sudo_dir "/usr/share/keyrings"
  install_key_from_url "https://pkg.cloudflare.com/cloudflare-main.gpg" "$keyring" 0644 0
  write_sudo_file_if_changed "$listfile" "${repo_line}\n"
}

setup_stripe_repo() {
  local keyring="/usr/share/keyrings/stripe.gpg"
  local listfile="/etc/apt/sources.list.d/stripe.list"
  local repo_line="deb [signed-by=$keyring] https://packages.stripe.dev/stripe-cli-debian-local stable main"

  ensure_sudo_dir "/usr/share/keyrings"
  install_key_from_url "https://packages.stripe.dev/api/security/keypair/stripe-cli-gpg/public" "$keyring" 0644 1
  write_sudo_file_if_changed "$listfile" "${repo_line}\n"
}

setup_tailscale_repo() {
  # shellcheck disable=SC1091
  source /etc/os-release
  local codename="${VERSION_CODENAME:-noble}"
  local keyring="/usr/share/keyrings/tailscale-archive-keyring.gpg"
  local listfile="/etc/apt/sources.list.d/tailscale.list"
  local repo_line

  ensure_sudo_dir "/usr/share/keyrings"
  install_key_from_url "https://pkgs.tailscale.com/stable/ubuntu/${codename}.noarmor.gpg" "$keyring" 0644 0

  repo_line="deb [signed-by=$keyring] https://pkgs.tailscale.com/stable/ubuntu ${codename} main"
  write_sudo_file_if_changed "$listfile" "${repo_line}\n"
}

setup_repo_optional() {
  local name="$1"
  shift

  log "Repository setup: $name"
  if "$@"; then
    log "Repository ready: $name"
  else
    local status=$?
    warn "Repository setup failed with status $status: $name"
    record_step_failure "apt repository: $name (status $status)"
  fi
}

setup_all_third_party_repos() {
  setup_repo_optional ".NET backports" setup_dotnet_backports_repo
  setup_repo_optional "fastfetch PPA" setup_fastfetch_repo
  setup_repo_optional "yt-dlp PPA" setup_ytdlp_repo
  setup_repo_optional "qsv" setup_qsv_repo
  setup_repo_optional "PostgreSQL PGDG" setup_postgresql_repo
  setup_repo_optional "GitHub CLI" setup_github_cli_repo
  if as_bool "$INSTALL_DOCKER"; then
    setup_repo_optional "Docker" setup_docker_repo
  fi
  setup_repo_optional "Google Cloud CLI" setup_google_cloud_repo
  setup_repo_optional "Cloudflare cloudflared" setup_cloudflare_repo
  setup_repo_optional "Stripe CLI" setup_stripe_repo
  setup_repo_optional "Tailscale" setup_tailscale_repo
  refresh_apt_after_repo_changes
}

refresh_apt_after_repo_changes() {
  if [[ -f "$APT_REPO_CHANGED_FILE" ]]; then
    log "APT repositories changed; refreshing package lists."
    apt_update
  else
    log "APT repositories unchanged; skipping extra apt update."
  fi
}

install_base_packages() {
  apt_update
  apt_install_set "base repo/download tooling" \
    apt-transport-https \
    ca-certificates \
    curl \
    wget \
    gnupg \
    gpg \
    dirmngr \
    lsb-release \
    software-properties-common \
    sudo \
    rsync \
    lsof \
    unzip \
    bzip2 \
    tar \
    xz-utils \
    lzma \
    p7zip-full
}

install_security_system_packages() {
  apt_install_set "security and system operations" \
    apparmor \
    unattended-upgrades \
    update-notifier-common \
    ufw \
    fail2ban \
    sysstat \
    sysfsutils \
    ethtool \
    efibootmgr \
    rfkill \
    wireless-tools \
    wpasupplicant \
    cifs-utils \
    smbclient \
    openssh-server
}

install_build_dev_packages() {
  apt_install_set "build and development headers" \
    build-essential \
    gcc \
    g++ \
    make \
    cmake \
    pkg-config \
    python-is-python3 \
    python3-full \
    python3-dev \
    python3-pip \
    python3-venv \
    python3.12-venv \
    python3-virtualenv \
    python3-psutil \
    pipx \
    libssl-dev \
    zlib1g-dev \
    libbz2-dev \
    libreadline-dev \
    libsqlite3-dev \
    libboost-dev \
    liblua5.3-dev \
    lua5.3 \
    nlohmann-json3-dev \
    libopencv-dev \
    libproj-dev \
    libpq-dev
}

install_core_cli_packages() {
  local packages=(
    apache2-utils
    bat
    bpytop
    btop
    bubblewrap
    dialog
    dnsutils
    fd-find
    fzf
    gh
    git
    glances
    htop
    iotop
    iputils-ping
    jq
    mc
    mkcert
    nala
    nano
    ncdu
    net-tools
    nmap
    pandoc
    qsv
    rclone
    ripgrep
    shellcheck
    speedtest-cli
    sqlite3
    sshpass
    tig
    tldr
    tmux
    tree
    xclip
    eza
    zoxide
    zsh
  )

  if as_bool "${INSTALL_FASTFETCH_PPA:-1}"; then
    packages+=(fastfetch)
  fi
  if as_bool "${INSTALL_YTDLP:-1}"; then
    packages+=(yt-dlp)
  fi

  apt_install_set "core cli, terminal, monitoring, networking" "${packages[@]}"
}

install_media_geo_packages() {
  apt_install_set "media, browser support, geospatial" \
    ffmpeg \
    gdal-bin \
    osm2pgsql \
    pyosmium \
    fonts-freefont-ttf \
    fonts-ipafont-gothic \
    fonts-liberation \
    fonts-noto-color-emoji \
    fonts-tlwg-loma-otf \
    fonts-unifont \
    fonts-wqy-zenhei \
    gstreamer1.0-libav \
    gstreamer1.0-plugins-bad \
    gstreamer1.0-plugins-base \
    gstreamer1.0-plugins-good
}

install_desktop_support_packages() {
  if ! as_bool "$INSTALL_DESKTOP_SUPPORT"; then
    log "INSTALL_DESKTOP_SUPPORT=0; skipping desktop/headless helper packages."
    return 0
  fi

  apt_install_set "desktop/headless/keyring support" \
    dbus-x11 \
    upower \
    xvfb \
    x11-apps \
    xauth \
    libsecret-1-0 \
    libgtk-3-0t64 \
    libgtk-4-1 \
    libnss3 \
    libasound2t64
}

install_third_party_apt_packages() {
  local packages=(
    cloudflared
    google-cloud-cli
    postgresql-client-17
    stripe
    tailscale
  )

  if as_bool "$INSTALL_DOCKER"; then
    packages+=(docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin)
  fi

  if as_bool "$INSTALL_DOTNET"; then
    packages+=(dotnet-sdk-8.0 dotnet-sdk-9.0 dotnet-sdk-10.0)
  fi

  apt_install_set "third-party apt tools" "${packages[@]}"
}

install_google_chrome() {
  if ! as_bool "$INSTALL_GOOGLE_CHROME"; then
    log "INSTALL_GOOGLE_CHROME=0; skipping Google Chrome."
    return 0
  fi

  if [[ "$(dpkg --print-architecture)" != "amd64" ]]; then
    warn "Google Chrome official .deb is 64-bit x86; skipping on non-amd64."
    return 0
  fi

  local deb="$TMP_DIR/google-chrome-stable_current_amd64.deb"
  retry curl -fsSL -o "$deb" "https://dl.google.com/linux/direct/google-chrome-stable_current_amd64.deb"
  sudo apt-get install -y "$deb"
}

install_snap_apps() {
  if ! as_bool "$INSTALL_SNAP_APPS"; then
    log "INSTALL_SNAP_APPS=0; skipping snap apps."
    return 0
  fi

  apt_install_set "snap support" snapd

  if ! command -v snap >/dev/null 2>&1; then
    warn "snap command unavailable after snapd install; skipping snap apps."
    return 1
  fi

  if sudo snap list chromium >/dev/null 2>&1; then
    sudo snap refresh chromium || true
  else
    sudo snap install chromium
  fi

  if sudo snap list cups >/dev/null 2>&1; then
    sudo snap refresh cups || true
  else
    sudo snap install cups
  fi
}

post_configure_services() {
  if command -v systemctl >/dev/null 2>&1; then
    if systemctl list-unit-files 2>/dev/null | grep -q '^docker\.service' && as_bool "$INSTALL_DOCKER"; then
      sudo systemctl enable --now docker || warn "Could not enable/start docker; this can happen in WSL/containers."
    fi
  fi

  if as_bool "$INSTALL_DOCKER" && getent group docker >/dev/null 2>&1; then
    sudo usermod -aG docker "$USER" || warn "Could not add $USER to docker group."
    warn "Docker group membership requires a fresh login/session before docker works without sudo."
  fi

  if command -v ufw >/dev/null 2>&1; then
    sudo ufw allow OpenSSH >/dev/null 2>&1 || true
  fi
}

write_managed_block() {
  local file="$1"
  local begin_marker="$2"
  local end_marker="$3"
  local block_content="$4"
  local existing tmp

  mkdir -p "$(dirname "$file")"
  touch "$file"
  tmp="$TMP_DIR/$(basename "$file").managed"

  awk -v begin="$begin_marker" -v end="$end_marker" '
    $0 == begin { skip=1; next }
    $0 == end { skip=0; next }
    !skip { print }
  ' "$file" >"$tmp"

  existing="$(<"$tmp")"
  if [[ -n "$existing" ]]; then
    printf '%s\n\n' "$existing" >"$tmp"
  else
    : >"$tmp"
  fi

  printf '%s\n%s\n%s\n' "$begin_marker" "$block_content" "$end_marker" >>"$tmp"
  mv "$tmp" "$file"
}

configure_profile_environment() {
  local block
  export PNPM_HOME="$HOME/.local/share/pnpm"
  export BUN_INSTALL="$HOME/.bun"
  export NVM_DIR="$HOME/.nvm"
  export PATH="$HOME/.local/bin:$HOME/.duckdb/cli/latest:$BUN_INSTALL/bin:$HOME/.cargo/bin:$HOME/.dotnet/tools:$PNPM_HOME:$HOME/.atuin/bin:$HOME/.opencode/bin:$PATH"

  block=$(cat <<'EOF'
export PNPM_HOME="$HOME/.local/share/pnpm"
export BUN_INSTALL="$HOME/.bun"
export NVM_DIR="$HOME/.nvm"
export PATH="$HOME/.local/bin:$HOME/.duckdb/cli/latest:$BUN_INSTALL/bin:$HOME/.cargo/bin:$HOME/.dotnet/tools:$PNPM_HOME:$HOME/.atuin/bin:$HOME/.opencode/bin:$PATH"
[ -s "$NVM_DIR/nvm.sh" ] && . "$NVM_DIR/nvm.sh"
EOF
)

  write_managed_block "$PROFILE_FILE" "$PROFILE_MARKER_BEGIN" "$PROFILE_MARKER_END" "$block"
}

configure_common_alias_binaries() {
  mkdir -p "$HOME/.local/bin"

  if command -v fdfind >/dev/null 2>&1 && ! command -v fd >/dev/null 2>&1; then
    ln -sf "$(command -v fdfind)" "$HOME/.local/bin/fd"
  fi

  if command -v batcat >/dev/null 2>&1 && ! command -v bat >/dev/null 2>&1; then
    ln -sf "$(command -v batcat)" "$HOME/.local/bin/bat"
  fi
}

install_pipx_tool() {
  local package="$1"
  local app_name="${2:-$package}"

  if pipx list 2>/dev/null | grep -qi "package $package "; then
    pipx upgrade "$package" || warn "pipx upgrade failed for $package"
  else
    pipx install "$package" || warn "pipx install failed for $package"
  fi

  if ! command -v "$app_name" >/dev/null 2>&1; then
    warn "pipx package installed/updated but command not found yet: $app_name"
  fi
}

install_python_user_tools() {
  if ! as_bool "$INSTALL_PYTHON_TOOLS"; then
    log "INSTALL_PYTHON_TOOLS=0; skipping Python user tools."
    return 0
  fi

  python3 -m pipx ensurepath || pipx ensurepath || true

  install_pipx_tool trache trache

  # uv is the cleanest route for CLI-style Python tools on modern Ubuntu.
  retry curl -LsSf https://astral.sh/uv/install.sh -o "$TMP_DIR/install-uv.sh"
  sh "$TMP_DIR/install-uv.sh"
  export PATH="$HOME/.local/bin:$PATH"

  if command -v uv >/dev/null 2>&1; then
    uv self update || true
    uv tool install --upgrade ruff || warn "uv tool install ruff failed"
    uv tool install --upgrade pdm || warn "uv tool install pdm failed"
  else
    warn "uv command not found after installer; trying ruff and pdm via pipx."
    install_pipx_tool ruff ruff
    install_pipx_tool pdm pdm
  fi
}

install_duckdb_cli() {
  retry curl -fsSL https://install.duckdb.org -o "$TMP_DIR/install-duckdb.sh"
  sh "$TMP_DIR/install-duckdb.sh"
}

install_micromamba() {
  local platform
  local archive="$TMP_DIR/micromamba.tar.bz2"
  local extract_dir="$TMP_DIR/micromamba"

  case "$(uname -m)" in
    x86_64) platform="linux-64" ;;
    aarch64|arm64) platform="linux-aarch64" ;;
    *)
      warn "Unsupported micromamba architecture: $(uname -m)"
      return 1
      ;;
  esac

  mkdir -p "$extract_dir" "$HOME/.local/bin"
  retry curl -Ls "https://micro.mamba.pm/api/micromamba/${platform}/latest" -o "$archive"
  tar -xjf "$archive" -C "$extract_dir" bin/micromamba
  install -m 0755 "$extract_dir/bin/micromamba" "$HOME/.local/bin/micromamba"
}

load_nvm() {
  export NVM_DIR="$HOME/.nvm"
  # shellcheck disable=SC1091
  [[ -s "$NVM_DIR/nvm.sh" ]] && source "$NVM_DIR/nvm.sh"
}

install_nvm_node_and_npm_globals() {
  if ! as_bool "$INSTALL_NODE_TOOLS"; then
    log "INSTALL_NODE_TOOLS=0; skipping Node/npm/pnpm tools."
    return 0
  fi

  export NVM_DIR="$HOME/.nvm"
  mkdir -p "$NVM_DIR"

  if [[ ! -s "$NVM_DIR/nvm.sh" ]]; then
    local nvm_version
    nvm_version="$(curl -fsSL https://api.github.com/repos/nvm-sh/nvm/releases/latest 2>/dev/null | sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n1 || true)"
    nvm_version="${nvm_version:-v0.40.3}"
    log "Installing nvm $nvm_version"
    retry curl -fsSL "https://raw.githubusercontent.com/nvm-sh/nvm/${nvm_version}/install.sh" -o "$TMP_DIR/install-nvm.sh"
    PROFILE=/dev/null bash "$TMP_DIR/install-nvm.sh"
  fi

  load_nvm
  if ! command -v nvm >/dev/null 2>&1; then
    warn "nvm command unavailable after installation."
    return 1
  fi

  nvm install "$NODE_MAJOR"
  nvm alias default "$NODE_MAJOR"
  nvm use "$NODE_MAJOR"

  node --version
  npm --version

  corepack enable || true

  local npm_packages=(
    "@ast-grep/cli@latest"
    "@playwright/cli@latest"
    "@qwen-code/qwen-code@latest"
    "@google/gemini-cli@latest"
    "@github/copilot@latest"
    "agent-browser@latest"
    "npm-check-updates@latest"
    "npm-check@latest"
    "pnpm@${PNPM_VERSION}"
    "ralphy-cli@latest"
    "react-doctor@latest"
    "renovate@latest"
  )

  local pkg
  for pkg in "${npm_packages[@]}"; do
    if npm install -g "$pkg"; then
      log "npm global installed/updated: $pkg"
    else
      warn "npm global install failed: $pkg"
      record_step_failure "npm global: $pkg"
    fi
  done

  export PNPM_HOME="$HOME/.local/share/pnpm"
  mkdir -p "$PNPM_HOME"
  export PATH="$PNPM_HOME:$PATH"

  if command -v pnpm >/dev/null 2>&1; then
    pnpm config set global-bin-dir "$PNPM_HOME" || true
    local pnpm_packages=(
      "@fission-ai/openspec@latest"
    )
    for pkg in "${pnpm_packages[@]}"; do
      if pnpm add -g "$pkg"; then
        log "pnpm global installed/updated: $pkg"
      else
        warn "pnpm global install failed: $pkg"
        record_step_failure "pnpm global: $pkg"
      fi
    done
  else
    warn "pnpm command unavailable after npm install; skipping pnpm globals."
  fi

  if as_bool "$INSTALL_PLAYWRIGHT_BROWSERS"; then
    if command -v playwright-cli >/dev/null 2>&1; then
      playwright-cli install --with-deps chromium || warn "playwright-cli browser install failed"
    elif command -v playwright >/dev/null 2>&1; then
      playwright install --with-deps chromium || warn "playwright browser install failed"
    fi
  fi

  if command -v agent-browser >/dev/null 2>&1; then
    agent-browser install || warn "agent-browser install failed"
  fi
}

install_bun_and_globals() {
  if ! as_bool "$INSTALL_BUN_TOOLS"; then
    log "INSTALL_BUN_TOOLS=0; skipping Bun tools."
    return 0
  fi

  retry curl -fsSL https://bun.sh/install -o "$TMP_DIR/install-bun.sh"
  bash "$TMP_DIR/install-bun.sh"

  export BUN_INSTALL="$HOME/.bun"
  export PATH="$BUN_INSTALL/bin:$PATH"

  if ! command -v bun >/dev/null 2>&1; then
    warn "bun command unavailable after installer."
    return 1
  fi

  bun --version

  local bun_packages=(
    "@posthog/cli@latest"
    "playwright@latest"
    "yepanywhere@latest"
  )

  local pkg
  for pkg in "${bun_packages[@]}"; do
    if bun add -g "$pkg"; then
      log "bun global installed/updated: $pkg"
    else
      warn "bun global install failed: $pkg"
      record_step_failure "bun global: $pkg"
    fi
  done
}

install_rust_and_cargo_tools() {
  if ! as_bool "$INSTALL_RUST_TOOLS"; then
    log "INSTALL_RUST_TOOLS=0; skipping Rust/Cargo tools."
    return 0
  fi

  export CARGO_HOME="${CARGO_HOME:-$HOME/.cargo}"
  export RUSTUP_HOME="${RUSTUP_HOME:-$HOME/.rustup}"
  export PATH="$CARGO_HOME/bin:$PATH"

  if [[ ! -x "$CARGO_HOME/bin/rustup" ]]; then
    retry curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs -o "$TMP_DIR/rustup-init.sh"
    sh "$TMP_DIR/rustup-init.sh" -y --profile default --default-toolchain stable
  fi

  # shellcheck disable=SC1091
  [[ -s "$CARGO_HOME/env" ]] && source "$CARGO_HOME/env"

  rustup toolchain install stable
  rustup default stable
  rustup component add rustfmt clippy rust-src rust-analyzer || true

  local cargo_crates=(
    fallow-cli
    git-delta
    lychee
    xan
    yazi-fm
  )

  local crate
  for crate in "${cargo_crates[@]}"; do
    if cargo install --locked "$crate"; then
      log "cargo installed/updated: $crate"
    elif cargo install "$crate"; then
      log "cargo installed/updated without --locked: $crate"
    else
      warn "cargo install failed: $crate"
      record_step_failure "cargo install: $crate"
    fi
  done

}

dotnet_tool_install_or_update() {
  local package="$1"
  export PATH="$HOME/.dotnet/tools:$PATH"

  if dotnet tool update -g "$package"; then
    log "dotnet tool updated: $package"
  elif dotnet tool install -g "$package"; then
    log "dotnet tool installed: $package"
  else
    warn "dotnet tool install/update failed: $package"
    record_step_failure "dotnet tool: $package"
  fi
}

install_dotnet_global_tools() {
  if ! as_bool "$INSTALL_DOTNET"; then
    log "INSTALL_DOTNET=0; skipping .NET global tools."
    return 0
  fi

  if ! command -v dotnet >/dev/null 2>&1; then
    warn "dotnet command unavailable; skipping .NET global tools."
    return 1
  fi

  dotnet --info || true

  dotnet_tool_install_or_update dotnet-outdated-tool
  dotnet_tool_install_or_update dotnet-script
  dotnet_tool_install_or_update ilspycmd
  dotnet_tool_install_or_update jetbrains.resharper.globaltools
}

install_ai_cli_tools() {
  if ! as_bool "$INSTALL_AI_TOOLS"; then
    log "INSTALL_AI_TOOLS=0; skipping AI CLI installers."
    return 0
  fi

  # Native installers or official package routes. Authentication/configuration is intentionally left to first run.
  retry curl -fsSL https://claude.ai/install.sh -o "$TMP_DIR/install-claude.sh"
  bash "$TMP_DIR/install-claude.sh" || warn "Claude Code native installer failed"

  retry curl -fsSL https://chatgpt.com/codex/install.sh -o "$TMP_DIR/install-codex.sh"
  CODEX_NON_INTERACTIVE=1 sh "$TMP_DIR/install-codex.sh" || warn "Codex CLI installer failed"

  retry curl -fsSL https://opencode.ai/install -o "$TMP_DIR/install-opencode.sh"
  bash "$TMP_DIR/install-opencode.sh" || warn "OpenCode installer failed"

  retry curl --proto '=https' --tlsv1.2 -LsSf https://setup.atuin.sh -o "$TMP_DIR/install-atuin.sh"
  sh "$TMP_DIR/install-atuin.sh" --non-interactive || warn "Atuin installer failed"

  retry curl -fsSL https://github.com/aaif-goose/goose/releases/download/stable/download_cli.sh -o "$TMP_DIR/install-goose.sh"
  CONFIGURE=false bash "$TMP_DIR/install-goose.sh" || warn "Goose CLI installer failed"

  retry curl -fsSL https://raw.githubusercontent.com/rtk-ai/rtk/refs/heads/master/install.sh -o "$TMP_DIR/install-rtk.sh"
  sh "$TMP_DIR/install-rtk.sh" || warn "RTK installer failed"

  retry curl -fsSL https://antigravity.google/cli/install.sh -o "$TMP_DIR/install-antigravity-cli.sh"
  bash "$TMP_DIR/install-antigravity-cli.sh" || warn "Antigravity CLI installer failed"
}

verify_selected_commands() {
  local commands=(
    git gh jq curl docker dotnet node npm pnpm bun rustup cargo delta lychee xan yazi qsv duckdb uv pdm micromamba
    python3 pipx ruff trache psql sqlite3 gcloud cloudflared tailscale stripe google-chrome chromium
    claude codex opencode atuin goose rtk agy gemini copilot renovate yepanywhere
  )

  local cmd
  for cmd in "${commands[@]}"; do
    if command -v "$cmd" >/dev/null 2>&1; then
      printf '\n--- %s ---\n' "$cmd"
      "$cmd" --version 2>/dev/null | head -n 5 || "$cmd" version 2>/dev/null | head -n 5 || true
    fi
  done
}

main() {
  require_normal_sudo_user
  require_ubuntu_sanity

  run_step_critical "install base packages" install_base_packages
  run_step "upgrade current apt packages" apt_upgrade_current_system
  run_step "add third-party apt repositories" setup_all_third_party_repos

  run_step "remove Docker conflict packages" remove_docker_conflicts
  run_step "install security and system packages" install_security_system_packages
  run_step "install build and development packages" install_build_dev_packages
  run_step "install core CLI packages" install_core_cli_packages
  run_step "install media/geospatial/browser support packages" install_media_geo_packages
  run_step "install desktop/headless support packages" install_desktop_support_packages
  run_step "install third-party apt packages" install_third_party_apt_packages
  run_step "install Google Chrome" install_google_chrome
  run_step "install snap apps" install_snap_apps
  run_step "post-configure services" post_configure_services
  run_step "configure fd/bat convenience symlinks" configure_common_alias_binaries

  run_step "install Python user tools" install_python_user_tools
  run_step "install DuckDB CLI" install_duckdb_cli
  run_step "install micromamba" install_micromamba
  run_step "install Node via nvm and npm/pnpm globals" install_nvm_node_and_npm_globals
  run_step "install Bun and Bun globals" install_bun_and_globals
  run_step "install Rust toolchain and cargo tools" install_rust_and_cargo_tools
  run_step "install .NET global tools" install_dotnet_global_tools
  run_step "install AI CLI tools" install_ai_cli_tools
  run_step "write login-shell environment block" configure_profile_environment
  run_step "verify selected commands" verify_selected_commands

  log "Done. A fresh login is recommended for PATH, Docker group, shell integrations, and snap changes."
}

main "$@"
