#!/usr/bin/env bash
# zsh-ohmyzsh-powerlevel10k-setup.sh
# Separate Zsh / Oh My Zsh / Powerlevel10k bootstrap for Ubuntu/Debian-style hosts.
# Designed to be re-runnable, conservative with dotfiles, and loud about warnings.

set -Eeuo pipefail
IFS=$'\n\t'

SCRIPT_NAME="$(basename "$0")"
TS="$(date +%Y%m%d-%H%M%S)"
STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/cataclysm-zsh-setup"
BACKUP_DIR="$STATE_DIR/backups/$TS"
LOG_DIR="$STATE_DIR/logs"
LOG_FILE="$LOG_DIR/$SCRIPT_NAME.$TS.log"
TARGET_ZDOTDIR="${ZDOTDIR:-$HOME}"
ZSHRC="$TARGET_ZDOTDIR/.zshrc"
ZSH_LOCAL="$TARGET_ZDOTDIR/.zshrc.local"
OMZ_DIR="${ZSH:-$HOME/.oh-my-zsh}"
ZSH_CUSTOM_DIR="${ZSH_CUSTOM:-$OMZ_DIR/custom}"
FONT_DIR="$HOME/.local/share/fonts/MesloLGS_NF"

INSTALL_APT=1
INSTALL_FONTS=1
SET_DEFAULT_SHELL=1
GENERATE_P10K_CONFIG=1
RESET_P10K=0
UPDATE_EXISTING=1
INSTALL_OPTIONAL_ZSH_Z=0
INSTALL_HISTORY_SUBSTRING=0
STRICT_SUMMARY_EXIT="${STRICT_SUMMARY_EXIT:-0}"

COMPLETED=()
WARNINGS=()
FAILED_OPTIONAL=()

usage() {
  cat <<'EOF'
Usage: ./zsh-ohmyzsh-powerlevel10k-setup.sh [options]

Options:
  --help                    Show this help.
  --no-apt                  Do not run apt; assumes zsh/git/curl/fzf/etc already exist.
  --skip-fonts              Do not install MesloLGS NF fonts.
  --skip-chsh               Do not attempt to set zsh as the login shell.
  --no-p10k-config          Do not create ~/.p10k.zsh; Powerlevel10k wizard may run on first shell.
  --reset-p10k              Back up and replace an existing ~/.p10k.zsh with the generated lean config.
  --no-update               Do not git-pull existing Oh My Zsh/theme/plugin repositories.
  --with-zsh-z              Install agkozak/zsh-z and use it instead of the zoxide plugin.
  --with-history-search     Install zsh-history-substring-search. Off by default because it can conflict
                            with zsh-syntax-highlighting load-order expectations.

Environment toggles:
  STRICT_SUMMARY_EXIT=1     Exit non-zero if optional steps failed.

What it does:
  - Installs/updates Oh My Zsh using the unattended installer.
  - Installs/updates Powerlevel10k.
  - Installs/updates custom plugins:
      zsh-completions, fzf-tab, zsh-autosuggestions, zsh-syntax-highlighting.
  - Optionally installs zsh-z and zsh-history-substring-search.
  - Backs up ~/.zshrc and writes a deterministic managed .zshrc.
  - Uses ~/.zshrc.local as the personal extension point instead of merging legacy shell state.
EOF
}

parse_args() {
  while (($#)); do
    case "$1" in
      --help|-h) usage; exit 0 ;;
      --no-apt) INSTALL_APT=0 ;;
      --skip-fonts) INSTALL_FONTS=0 ;;
      --skip-chsh) SET_DEFAULT_SHELL=0 ;;
      --no-p10k-config) GENERATE_P10K_CONFIG=0 ;;
      --reset-p10k) RESET_P10K=1 ;;
      --no-update) UPDATE_EXISTING=0 ;;
      --with-zsh-z) INSTALL_OPTIONAL_ZSH_Z=1 ;;
      --with-history-search) INSTALL_HISTORY_SUBSTRING=1 ;;
      *) printf 'Unknown option: %s\n\n' "$1" >&2; usage >&2; exit 2 ;;
    esac
    shift
  done
}

init_logging() {
  mkdir -p "$LOG_DIR" "$BACKUP_DIR" "$TARGET_ZDOTDIR" "$HOME/.local/bin"
  touch "$LOG_FILE"
  exec > >(tee -a "$LOG_FILE") 2>&1
}

log() {
  printf '\n[%s] %s\n' "$(date '+%F %T')" "$*"
}

warn() {
  WARNINGS+=("$*")
  printf '\n[%s] WARNING: %s\n' "$(date '+%F %T')" "$*" >&2
}

die() {
  printf '\n[%s] ERROR: %s\n' "$(date '+%F %T')" "$*" >&2
  printf 'Log: %s\n' "$LOG_FILE" >&2
  exit 1
}

on_error() {
  local exit_code=$?
  local line_no=${1:-unknown}
  printf '\n[%s] ERROR: command failed near line %s with exit code %s\n' "$(date '+%F %T')" "$line_no" "$exit_code" >&2
  printf 'Log: %s\n' "$LOG_FILE" >&2
  exit "$exit_code"
}
trap 'on_error $LINENO' ERR

have() {
  command -v "$1" >/dev/null 2>&1
}

retry() {
  local attempts="$1"
  local delay="$2"
  shift 2
  local i rc
  for ((i = 1; i <= attempts; i++)); do
    if "$@"; then
      return 0
    else
      rc=$?
    fi

    if (( i < attempts )); then
      warn "Attempt $i/$attempts failed: $*; retrying in ${delay}s"
      sleep "$delay"
    fi
  done

  return "$rc"
}

run_step() {
  local criticality="$1"
  local name="$2"
  shift 2

  log "==> $name"
  if "$@"; then
    COMPLETED+=("$name")
    log "OK: $name"
    return 0
  else
    local rc=$?
    if [[ "$criticality" == "critical" ]]; then
      die "$name failed with exit code $rc"
    fi

    FAILED_OPTIONAL+=("$name")
    warn "$name failed with exit code $rc; continuing"
    return 0
  fi
}

require_normal_user() {
  if [[ "${EUID}" -eq 0 ]]; then
    die "Run this as your normal user, not as root. It will ask sudo only for apt/chsh."
  fi
}

require_sudo_when_needed() {
  if [[ "$INSTALL_APT" -eq 1 || "$SET_DEFAULT_SHELL" -eq 1 ]]; then
    sudo -v || die "sudo authentication failed"
    while true; do
      sudo -n true 2>/dev/null || true
      sleep 60
      kill -0 "$$" 2>/dev/null || exit 0
    done &
    SUDO_KEEPALIVE_PID=$!
    trap '[[ -n "${SUDO_KEEPALIVE_PID:-}" ]] && kill "$SUDO_KEEPALIVE_PID" 2>/dev/null || true' EXIT
  fi
}

apt_install_critical() {
  sudo apt-get install -y --no-install-recommends "$@"
}

apt_install_optional_group() {
  local packages=("$@")
  if sudo apt-get install -y --no-install-recommends "${packages[@]}"; then
    return 0
  fi

  warn "Optional apt group failed; falling back package-by-package: ${packages[*]}"
  local failed=0
  local pkg
  for pkg in "${packages[@]}"; do
    if ! sudo apt-get install -y --no-install-recommends "$pkg"; then
      warn "Optional apt package failed or is unavailable: $pkg"
      failed=1
    fi
  done
  return "$failed"
}

install_apt_prereqs() {
  [[ "$INSTALL_APT" -eq 1 ]] || { log "Skipping apt by request"; return 0; }

  export DEBIAN_FRONTEND=noninteractive
  retry 3 5 sudo apt-get update

  apt_install_critical \
    ca-certificates \
    curl \
    git \
    zsh

  apt_install_optional_group \
    fontconfig \
    fonts-powerline \
    fzf \
    zoxide \
    eza \
    bat \
    fd-find \
    ripgrep
}

ensure_debian_command_shims() {
  mkdir -p "$HOME/.local/bin"

  if ! have bat && have batcat; then
    ln -sfn "$(command -v batcat)" "$HOME/.local/bin/bat"
    log "Created ~/.local/bin/bat -> batcat"
  fi

  if ! have fd && have fdfind; then
    ln -sfn "$(command -v fdfind)" "$HOME/.local/bin/fd"
    log "Created ~/.local/bin/fd -> fdfind"
  fi
}

install_oh_my_zsh() {
  if [[ -d "$OMZ_DIR/.git" && -f "$OMZ_DIR/oh-my-zsh.sh" ]]; then
    log "Oh My Zsh already exists at $OMZ_DIR"
    if [[ "$UPDATE_EXISTING" -eq 1 ]]; then
      if ! retry 3 5 git -C "$OMZ_DIR" pull --ff-only; then
        warn "Could not update Oh My Zsh; keeping the existing checkout"
      fi
    fi
    return 0
  fi

  if [[ -e "$OMZ_DIR" && ! -f "$OMZ_DIR/oh-my-zsh.sh" ]]; then
    local backup="$BACKUP_DIR/oh-my-zsh.nonstandard"
    warn "$OMZ_DIR exists but does not look like Oh My Zsh; moving it to $backup"
    mv "$OMZ_DIR" "$backup"
  elif [[ -e "$OMZ_DIR" && -f "$OMZ_DIR/oh-my-zsh.sh" ]]; then
    warn "$OMZ_DIR exists but is not a git checkout; using it without updates"
    return 0
  fi

  local installer
  installer="$(mktemp)"
  retry 3 5 curl -fsSL -o "$installer" \
    https://raw.githubusercontent.com/ohmyzsh/ohmyzsh/master/tools/install.sh

  RUNZSH=no CHSH=no KEEP_ZSHRC=yes sh "$installer" --unattended --keep-zshrc
  rm -f "$installer"

  [[ -f "$OMZ_DIR/oh-my-zsh.sh" ]] || return 1
}

clone_or_update_repo() {
  local name="$1"
  local repo="$2"
  local dest="$3"

  mkdir -p "$(dirname "$dest")"

  if [[ -d "$dest/.git" ]]; then
    log "$name already exists at $dest"
    if [[ "$UPDATE_EXISTING" -eq 1 ]]; then
      git -C "$dest" remote set-url origin "$repo" || true
      if ! retry 3 5 git -C "$dest" pull --ff-only; then
        warn "Could not update $name; keeping the existing checkout at $dest"
      fi
    fi
    return 0
  fi

  if [[ -e "$dest" ]]; then
    local backup
    backup="$BACKUP_DIR/$(basename "$dest").non-git"
    warn "$dest exists but is not a git checkout; moving it to $backup"
    mv "$dest" "$backup"
  fi

  retry 3 5 git clone --depth=1 "$repo" "$dest"
}

install_powerlevel10k_and_plugins() {
  [[ -d "$ZSH_CUSTOM_DIR" ]] || mkdir -p "$ZSH_CUSTOM_DIR"

  clone_or_update_repo \
    "Powerlevel10k" \
    https://github.com/romkatv/powerlevel10k.git \
    "$ZSH_CUSTOM_DIR/themes/powerlevel10k"

  clone_or_update_repo \
    "zsh-completions" \
    https://github.com/zsh-users/zsh-completions.git \
    "$ZSH_CUSTOM_DIR/plugins/zsh-completions"

  clone_or_update_repo \
    "fzf-tab" \
    https://github.com/Aloxaf/fzf-tab.git \
    "$ZSH_CUSTOM_DIR/plugins/fzf-tab"

  clone_or_update_repo \
    "zsh-autosuggestions" \
    https://github.com/zsh-users/zsh-autosuggestions.git \
    "$ZSH_CUSTOM_DIR/plugins/zsh-autosuggestions"

  clone_or_update_repo \
    "zsh-syntax-highlighting" \
    https://github.com/zsh-users/zsh-syntax-highlighting.git \
    "$ZSH_CUSTOM_DIR/plugins/zsh-syntax-highlighting"

  if [[ "$INSTALL_OPTIONAL_ZSH_Z" -eq 1 ]]; then
    clone_or_update_repo \
      "zsh-z" \
      https://github.com/agkozak/zsh-z.git \
      "$ZSH_CUSTOM_DIR/plugins/zsh-z"
  fi

  if [[ "$INSTALL_HISTORY_SUBSTRING" -eq 1 ]]; then
    clone_or_update_repo \
      "zsh-history-substring-search" \
      https://github.com/zsh-users/zsh-history-substring-search.git \
      "$ZSH_CUSTOM_DIR/plugins/zsh-history-substring-search"
  fi
}

install_meslo_fonts() {
  [[ "$INSTALL_FONTS" -eq 1 ]] || { log "Skipping font install by request"; return 0; }

  mkdir -p "$FONT_DIR"

  local -A fonts=(
    ["MesloLGS NF Regular.ttf"]="https://raw.githubusercontent.com/romkatv/powerlevel10k-media/master/MesloLGS%20NF%20Regular.ttf"
    ["MesloLGS NF Bold.ttf"]="https://raw.githubusercontent.com/romkatv/powerlevel10k-media/master/MesloLGS%20NF%20Bold.ttf"
    ["MesloLGS NF Italic.ttf"]="https://raw.githubusercontent.com/romkatv/powerlevel10k-media/master/MesloLGS%20NF%20Italic.ttf"
    ["MesloLGS NF Bold Italic.ttf"]="https://raw.githubusercontent.com/romkatv/powerlevel10k-media/master/MesloLGS%20NF%20Bold%20Italic.ttf"
  )

  local file url
  for file in "${!fonts[@]}"; do
    url="${fonts[$file]}"
    if [[ -s "$FONT_DIR/$file" ]]; then
      log "Font already installed: $file"
      continue
    fi
    retry 3 5 curl -fsSL -o "$FONT_DIR/$file" "$url"
  done

  if have fc-cache; then
    fc-cache -f "$HOME/.local/share/fonts" >/dev/null || warn "fc-cache returned a warning"
  else
    warn "fc-cache not found; font cache was not refreshed"
  fi
}

write_p10k_config() {
  [[ "$GENERATE_P10K_CONFIG" -eq 1 ]] || { log "Skipping ~/.p10k.zsh generation by request"; return 0; }

  local p10k="$HOME/.p10k.zsh"
  if [[ -f "$p10k" && "$RESET_P10K" -ne 1 ]]; then
    log "$p10k already exists; leaving it alone. Use --reset-p10k to replace it."
    return 0
  fi

  if [[ -f "$p10k" ]]; then
    cp -a "$p10k" "$BACKUP_DIR/.p10k.zsh"
    log "Backed up existing ~/.p10k.zsh to $BACKUP_DIR/.p10k.zsh"
  fi

  cat > "$p10k" <<'EOF'
# Generated by cataclysm zsh setup.
# This is deliberately lean. Run `p10k configure` later for the full interactive wizard.

# Lean Unicode/Nerd Font mode. MesloLGS NF is recommended for full icon coverage.
typeset -g POWERLEVEL9K_MODE=nerdfont-complete

# Prompt layout.
typeset -g POWERLEVEL9K_LEFT_PROMPT_ELEMENTS=(
  os_icon
  dir
  vcs
  prompt_char
)

typeset -g POWERLEVEL9K_RIGHT_PROMPT_ELEMENTS=(
  status
  command_execution_time
  background_jobs
  context
  time
)

# Startup/performance.
typeset -g POWERLEVEL9K_INSTANT_PROMPT=quiet
typeset -g POWERLEVEL9K_DISABLE_CONFIGURATION_WIZARD=true

# Directory display.
typeset -g POWERLEVEL9K_SHORTEN_STRATEGY=truncate_to_unique
typeset -g POWERLEVEL9K_SHORTEN_DIR_LENGTH=2
typeset -g POWERLEVEL9K_DIR_MAX_LENGTH=80

# Behaviour.
typeset -g POWERLEVEL9K_PROMPT_ADD_NEWLINE=true
typeset -g POWERLEVEL9K_COMMAND_EXECUTION_TIME_THRESHOLD=3
typeset -g POWERLEVEL9K_TIME_FORMAT='%D{%H:%M:%S}'
typeset -g POWERLEVEL9K_STATUS_OK=false
typeset -g POWERLEVEL9K_STATUS_ERROR=true

# Keep right prompt close to the edge.
typeset -g ZLE_RPROMPT_INDENT=0
EOF
}

plugin_exists() {
  local plugin="$1"
  [[ -d "$OMZ_DIR/plugins/$plugin" || -d "$ZSH_CUSTOM_DIR/plugins/$plugin" ]]
}

build_plugin_list() {
  local wanted=(
    git
    gh
    docker
    dotnet
    python
    pip
    npm
    node
    rust
    fzf
    fzf-tab
  )

  if [[ "$INSTALL_OPTIONAL_ZSH_Z" -eq 1 ]]; then
    wanted+=(zsh-z)
  else
    wanted+=(zoxide)
  fi

  wanted+=(zsh-autosuggestions)

  if [[ "$INSTALL_HISTORY_SUBSTRING" -eq 1 ]]; then
    # Kept before syntax-highlighting to honour zsh-syntax-highlighting's usual “last plugin” rule.
    # Users who prefer the history plugin author's load order can move it after syntax-highlighting.
    wanted+=(zsh-history-substring-search)
  fi

  wanted+=(zsh-syntax-highlighting)

  local actual=()
  local plugin
  for plugin in "${wanted[@]}"; do
    if plugin_exists "$plugin"; then
      actual+=("$plugin")
    else
      warn "Oh My Zsh plugin not found and will be skipped: $plugin"
    fi
  done

  printf '%s\n' "${actual[@]}"
}

write_zshrc() {
  local tmp="$ZSHRC.tmp.$TS"

  if [[ -f "$ZSHRC" ]]; then
    cp -a "$ZSHRC" "$BACKUP_DIR/.zshrc"
    log "Backed up existing .zshrc to $BACKUP_DIR/.zshrc"
  fi

  local plugins=()
  mapfile -t plugins < <(build_plugin_list)

  {
    cat <<'EOF'
# >>> cataclysm-zsh-setup >>>
# Managed Zsh, Oh My Zsh, Powerlevel10k and plugin setup.
# Keep personal aliases/functions in ~/.zshrc.local.

# Enable Powerlevel10k instant prompt. Keep this close to the top of ~/.zshrc.
if [[ -r "${XDG_CACHE_HOME:-$HOME/.cache}/p10k-instant-prompt-${(%):-%n}.zsh" ]]; then
  source "${XDG_CACHE_HOME:-$HOME/.cache}/p10k-instant-prompt-${(%):-%n}.zsh"
fi

# Core paths first so Oh My Zsh plugins can see user-installed tools.
typeset -U path PATH
path=(
  "$HOME/.local/bin"
  "$HOME/bin"
  "$HOME/.cargo/bin"
  "$HOME/.dotnet/tools"
  "$HOME/.bun/bin"
  "$HOME/.local/share/pnpm"
  "$HOME/.atuin/bin"
  "$HOME/.duckdb/cli/latest"
  "$HOME/.opencode/bin"
  $path
)
export PATH

# Runtime/tool homes used by the wider dev bootstrap.
export PNPM_HOME="$HOME/.local/share/pnpm"
export BUN_INSTALL="$HOME/.bun"
export NVM_DIR="$HOME/.nvm"
export DOTNET_CLI_TELEMETRY_OPTOUT=1

[[ -s "$NVM_DIR/nvm.sh" ]] && source "$NVM_DIR/nvm.sh"

ZSH_THEME="powerlevel10k/powerlevel10k"

# Oh My Zsh update cadence: remind, but do not surprise-update on shell startup.
zstyle ':omz:update' mode reminder
zstyle ':omz:update' frequency 14

# History: large, shared, de-duplicated, timestamped.
HISTFILE="${ZDOTDIR:-$HOME}/.zsh_history"
HISTSIZE=50000
SAVEHIST=50000
setopt EXTENDED_HISTORY
setopt INC_APPEND_HISTORY
setopt SHARE_HISTORY
setopt HIST_IGNORE_DUPS
setopt HIST_IGNORE_ALL_DUPS
setopt HIST_REDUCE_BLANKS
setopt HIST_VERIFY
setopt HIST_IGNORE_SPACE

# Shell ergonomics.
setopt AUTO_CD
setopt AUTO_PUSHD
setopt PUSHD_IGNORE_DUPS
setopt PUSHD_SILENT
setopt COMPLETE_IN_WORD
setopt ALWAYS_TO_END
unsetopt BEEP

# zsh-completions: add to fpath before Oh My Zsh runs compinit.
if [[ -d "${ZSH_CUSTOM}/plugins/zsh-completions/src" ]]; then
  fpath=("${ZSH_CUSTOM}/plugins/zsh-completions/src" $fpath)
fi

EOF

    printf 'export ZSH="%s"\n' "$OMZ_DIR"
    printf 'export ZSH_CUSTOM="%s"\n' "$ZSH_CUSTOM_DIR"
    printf 'plugins=(\n'
    local plugin
    for plugin in "${plugins[@]}"; do
      printf '  %s\n' "$plugin"
    done
    printf ')\n\n'

    cat <<'EOF'
source "$ZSH/oh-my-zsh.sh"

# fzf-tab configuration. fzf-tab ignores FZF_DEFAULT_OPTS by default, so keep these scoped.
zstyle ':completion:*' menu no
zstyle ':completion:*:descriptions' format '[%d]'
[[ -n "${LS_COLORS:-}" ]] && zstyle ':completion:*' list-colors ${(s.:.)LS_COLORS}
zstyle ':fzf-tab:*' switch-group '<' '>'
zstyle ':fzf-tab:*' fzf-flags --height=70% --bind=tab:accept
if (( $+commands[eza] )); then
  zstyle ':fzf-tab:complete:cd:*' fzf-preview 'eza -1 --color=always --icons=auto $realpath 2>/dev/null || ls -1 --color=auto $realpath'
else
  zstyle ':fzf-tab:complete:cd:*' fzf-preview 'ls -1 --color=auto $realpath'
fi

# Autosuggestions.
ZSH_AUTOSUGGEST_STRATEGY=(history completion)
ZSH_AUTOSUGGEST_USE_ASYNC=true

# Optional history-substring-search bindings; harmless when the widget is absent.
bindkey '^[[A' history-substring-search-up 2>/dev/null || true
bindkey '^[[B' history-substring-search-down 2>/dev/null || true
bindkey '^P' history-substring-search-up 2>/dev/null || true
bindkey '^N' history-substring-search-down 2>/dev/null || true
HISTORY_SUBSTRING_SEARCH_ENSURE_UNIQUE=1

# zoxide fallback if the Oh My Zsh plugin is unavailable on an older checkout.
if (( $+commands[zoxide] )) && [[ ! -d "$ZSH/plugins/zoxide" && ! -d "$ZSH_CUSTOM/plugins/zoxide" ]]; then
  eval "$(zoxide init zsh)"
fi

# Atuin integration, only if installed and already configured.
if (( $+commands[atuin] )) && [[ -d "$HOME/.local/share/atuin" || -f "$HOME/.config/atuin/config.toml" ]]; then
  eval "$(atuin init zsh)"
fi

# fzf/fd defaults.
if (( $+commands[fd] )); then
  export FZF_DEFAULT_COMMAND='fd --type f --hidden --follow --exclude .git 2>/dev/null'
  export FZF_CTRL_T_COMMAND="$FZF_DEFAULT_COMMAND"
elif (( $+commands[fdfind] )); then
  export FZF_DEFAULT_COMMAND='fdfind --type f --hidden --follow --exclude .git 2>/dev/null'
  export FZF_CTRL_T_COMMAND="$FZF_DEFAULT_COMMAND"
fi
export FZF_DEFAULT_OPTS="${FZF_DEFAULT_OPTS:---height=70% --layout=reverse --border}"

# Sensible aliases. These are intentionally small; put personal preferences in ~/.zshrc.local.
if (( $+commands[eza] )); then
  alias ls='eza --icons=auto --group-directories-first'
  alias ll='eza -lah --icons=auto --group-directories-first --git'
  alias la='eza -lah --icons=auto --group-directories-first --git'
  alias tree='eza --tree --icons=auto'
else
  alias ll='ls -lah'
  alias la='ls -lah'
fi

if (( $+commands[bat] )); then
  alias cat='bat --paging=never'
fi

alias grep='grep --color=auto'
alias gs='git status --short --branch'
alias gd='git diff'
alias gl='git log --oneline --decorate --graph --all -n 30'
alias d='docker'
alias dc='docker compose'
alias py='python3'
alias serve='python3 -m http.server'
alias reload-zsh='exec zsh'

mkcd() {
  mkdir -p -- "$1" && cd -- "$1"
}

extract() {
  [[ $# -eq 1 ]] || { print -u2 'usage: extract <archive>'; return 2; }
  [[ -f "$1" ]] || { print -u2 "not a file: $1"; return 1; }
  case "$1" in
    *.tar.bz2|*.tbz2) tar xjf -- "$1" ;;
    *.tar.gz|*.tgz)   tar xzf -- "$1" ;;
    *.tar.xz|*.txz)   tar xJf -- "$1" ;;
    *.tar)            tar xf -- "$1" ;;
    *.bz2)            bunzip2 -- "$1" ;;
    *.gz)             gunzip -- "$1" ;;
    *.zip)            unzip -- "$1" ;;
    *.7z)             7z x -- "$1" ;;
    *)                print -u2 "cannot extract: $1"; return 1 ;;
  esac
}

[[ ! -f "$HOME/.p10k.zsh" ]] || source "$HOME/.p10k.zsh"
# <<< cataclysm-zsh-setup <<<
EOF
    printf '[[ ! -f %q ]] || source %q\n' "$ZSH_LOCAL" "$ZSH_LOCAL"
  } > "$tmp"

  mv "$tmp" "$ZSHRC"
  chmod 0644 "$ZSHRC"

  if [[ ! -f "$ZSH_LOCAL" ]]; then
    cat > "$ZSH_LOCAL" <<'EOF'
# Personal Zsh customisations live here.
# This file is sourced at the end of ~/.zshrc and is not rewritten by the bootstrap script.
EOF
    chmod 0644 "$ZSH_LOCAL"
  fi
}

validate_zshrc() {
  have zsh || return 1
  zsh -n "$ZSHRC"
}

set_default_shell() {
  [[ "$SET_DEFAULT_SHELL" -eq 1 ]] || { log "Skipping chsh by request"; return 0; }

  local zsh_bin
  zsh_bin="$(command -v zsh || true)"
  [[ -n "$zsh_bin" ]] || return 1

  if ! grep -qxF "$zsh_bin" /etc/shells; then
    log "Adding $zsh_bin to /etc/shells"
    echo "$zsh_bin" | sudo tee -a /etc/shells >/dev/null
  fi

  local user_name current_shell
  user_name="$(id -un)"
  current_shell="$(getent passwd "$user_name" | awk -F: '{print $7}')"

  if [[ "$current_shell" == "$zsh_bin" ]]; then
    log "Default shell already set to $zsh_bin"
    return 0
  fi

  if sudo chsh -s "$zsh_bin" "$user_name"; then
    log "Default shell changed to $zsh_bin for $user_name. Log out and back in for login shells."
  else
    warn "Could not change default shell automatically. Run: chsh -s $zsh_bin"
  fi
}

print_summary() {
  log "Summary"
  printf 'Completed steps: %s\n' "${#COMPLETED[@]}"
  local item
  for item in "${COMPLETED[@]}"; do
    printf '  - %s\n' "$item"
  done

  if ((${#FAILED_OPTIONAL[@]})); then
    printf '\nOptional failed steps:\n'
    for item in "${FAILED_OPTIONAL[@]}"; do
      printf '  - %s\n' "$item"
    done
  fi

  if ((${#WARNINGS[@]})); then
    printf '\nWarnings:\n'
    for item in "${WARNINGS[@]}"; do
      printf '  - %s\n' "$item"
    done
  fi

  cat <<EOF

Files:
  zshrc:       $ZSHRC
  local file:   $ZSH_LOCAL
  p10k config:  $HOME/.p10k.zsh
  backups:      $BACKUP_DIR
  log:          $LOG_FILE

Next shell:
  exec zsh

Font note:
  Set your terminal font to "MesloLGS NF" or "MesloLGS NF Regular" for full Powerlevel10k icons.
  In VS Code, set terminal.integrated.fontFamily to "MesloLGS NF" on the client side.
EOF

  if [[ "$STRICT_SUMMARY_EXIT" == "1" && ${#FAILED_OPTIONAL[@]} -gt 0 ]]; then
    return 1
  fi
}

main() {
  parse_args "$@"
  init_logging
  require_normal_user
  require_sudo_when_needed

  log "Starting Zsh / Oh My Zsh / Powerlevel10k setup"
  log "Target .zshrc: $ZSHRC"

  run_step critical "Install apt prerequisites" install_apt_prereqs
  run_step optional "Create Debian command shims" ensure_debian_command_shims
  run_step critical "Install or update Oh My Zsh" install_oh_my_zsh
  run_step optional "Install MesloLGS NF fonts" install_meslo_fonts
  run_step critical "Install or update Powerlevel10k and plugins" install_powerlevel10k_and_plugins
  run_step optional "Write lean Powerlevel10k config" write_p10k_config
  run_step critical "Write managed .zshrc" write_zshrc
  run_step critical "Validate .zshrc syntax" validate_zshrc
  run_step optional "Set zsh as default shell" set_default_shell

  print_summary
}

main "$@"
