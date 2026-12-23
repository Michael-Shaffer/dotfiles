#!/usr/bin/env bash
# install.sh — set up the dotfiles on a fresh machine (Linux / macOS / WSL).
#
# Usage:  ./install.sh          (safe default: installs tools + symlinks)
#         ./install.sh --no-tools   (only symlink configs, skip package install)
#         ./install.sh --no-symlinks
#         ./install.sh --no-mcp     (skip rendering MCP client configs)
#         ./install.sh --adopt      (replace existing files with symlinks, backing them up)
#         ./install.sh --all
#
# Safe by default: it never overwrites a real file or a symlink that still
# resolves, and asks before installing packages. Toggle each with --yes.
#
# --adopt is for the first run on a machine that already has real config files
# where the symlinks should go. It backs each one up and links the repo copy in
# its place. Without it those paths are skipped and the repo copy does nothing.
#
# Dangling symlinks are the exception: a link whose target is gone (typically
# because the repo was moved or renamed since the last install) has nothing
# worth keeping, so it is relinked in place — no --adopt, no backup.

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
INSTALL_TOOLS=1
DO_SYMLINKS=1
DO_MCP=1
ADOPT=0
ASSUME_YES=0

for arg in "$@"; do
  case "$arg" in
    --no-tools) INSTALL_TOOLS=0 ;;
    --no-symlinks) DO_SYMLINKS=0 ;;
    --no-mcp) DO_MCP=0 ;;
    --adopt) ADOPT=1 ;;
    --yes) ASSUME_YES=1 ;;
    --all) INSTALL_TOOLS=1; DO_SYMLINKS=1; DO_MCP=1 ;;
    *) echo "Unknown option: $arg"; exit 1 ;;
  esac
done

confirm() {
  [ "$ASSUME_YES" -eq 1 ] && return 0
  read -r -p "$1 [y/N] " ans
  [[ "$ans" == [yY]* ]]
}

os="$(uname -s)"
echo "Detected OS: $os"

# ---------------------------------------------------------------------------
# Symlink configuration files
# ---------------------------------------------------------------------------
link() {
  local src="$1" dst="$2"

  # Already pointing at the repo: nothing to do.
  if [ -L "$dst" ] && [ "$(readlink "$dst")" = "$src" ]; then
    echo "  = ok    $dst"
    return
  fi

  # Dangling symlink: the target is gone (the repo was moved, say), so there is
  # nothing to preserve. Replace it in place — no --adopt, no backup. readlink
  # is only for the message; under Git Bash it prints the Windows target as a
  # POSIX path, which is fine.
  if [ -L "$dst" ] && [ ! -e "$dst" ]; then
    local old
    old="$(readlink "$dst")"
    rm "$dst"
    ln -s "$src" "$dst"
    echo "  ~ relinked $dst (was dangling -> $old)"
    return
  fi

  if [ -e "$dst" ] || [ -L "$dst" ]; then
    if [ "$ADOPT" -eq 1 ]; then
      local bak="$dst.pre-dotfiles.$(date +%Y%m%d-%H%M%S)"
      mv "$dst" "$bak"
      ln -s "$src" "$dst"
      echo "  ~ adopted $dst (was moved to $(basename "$bak"))"
    else
      echo "  ~ skip  $dst (exists; --adopt to replace)"
    fi
    return
  fi

  mkdir -p "$(dirname "$dst")"
  ln -s "$src" "$dst"
  echo "  ~ linked $src -> $dst"
}

# Git Bash / MSYS silently COPIES on `ln -s` unless Developer Mode is on or
# MSYS=winsymlinks:nativestrict is set. A copy looks like success but breaks the
# whole point: edits stop propagating back to the repo. Check before linking.
symlinks_work() {
  local d t
  d="$(mktemp -d)" || return 1
  : > "$d/src"
  ln -s "$d/src" "$d/dst" 2>/dev/null
  [ -L "$d/dst" ] && t=0 || t=1
  rm -rf "$d"
  return "$t"
}

if [ "$DO_SYMLINKS" -eq 1 ] && ! symlinks_work; then
  echo "!! This shell cannot create symlinks — 'ln -s' copies instead."
  echo "   Configs would be copied, and your edits would never reach the repo."
  case "$os" in
    MINGW*|MSYS*|CYGWIN*)
      echo "   You are in Git Bash. Either:"
      echo "     - run this inside WSL instead (recommended; see README), or"
      echo "     - enable Windows Developer Mode and re-run with"
      echo "       MSYS=winsymlinks:nativestrict ./bin/install.sh"
      ;;
    *) echo "   Check filesystem support (some network/FAT mounts lack symlinks)." ;;
  esac
  if ! confirm "Continue anyway (configs will be copied, not linked)?"; then
    echo "   Aborted."
    exit 1
  fi
fi

if [ "$DO_SYMLINKS" -eq 1 ]; then
  echo "==> Linking configs"
  link "$REPO_DIR/shell/.bashrc"   "$HOME/.bashrc"
  link "$REPO_DIR/dircolors"       "$HOME/.dircolors"
  link "$REPO_DIR/shell/agentrc.sh" "$HOME/.agentrc"
  link "$REPO_DIR/starship.toml"   "$HOME/.config/starship.toml"
  link "$REPO_DIR/wezterm.lua"     "$HOME/.config/wezterm/wezterm.lua"
  link "$REPO_DIR/nvim"            "$HOME/.config/nvim"
  link "$REPO_DIR/tmux.conf"       "$HOME/.tmux.conf"
  link "$REPO_DIR/bin/twatch"      "$HOME/.local/bin/twatch"   # TrackIt watcher pause

  # Coloured tracebacks for a python3 older than 3.13 (newer ones have them).
  if command -v python3 >/dev/null && python3 -c 'import sys; sys.exit(sys.version_info >= (3, 13))' 2>/dev/null; then
    link "$REPO_DIR/python/usercustomize.py" "$(python3 -m site --user-site)/usercustomize.py"
  fi

  # Agent config. ~/.claude.json is deliberately absent: it is session state,
  # not config. MCP servers get rendered into it further down instead.
  echo "==> Linking agent configs"
  link "$REPO_DIR/ai/claude/settings.json" "$HOME/.claude/settings.json"
  link "$REPO_DIR/ai/claude/commands"      "$HOME/.claude/commands"
  link "$REPO_DIR/ai/claude/CLAUDE.md"     "$HOME/.claude/CLAUDE.md"
fi

# ---------------------------------------------------------------------------
# Package installation per platform
# ---------------------------------------------------------------------------
# Neovim from the official release tarball, into ~/.local (no sudo). Used where
# the distro copy is missing or too old — Ubuntu 22.04's apt ships 0.6, which
# modern plugins refuse to load on. Re-running upgrades to the latest release.
install_neovim() {
  local arch minor
  if command -v nvim >/dev/null; then
    minor="$(nvim --version | head -n1 | sed -n 's/^NVIM v0\.\([0-9]*\).*/\1/p')"
    if [ -z "$minor" ] || [ "$minor" -ge 10 ]; then
      echo "  ~ nvim already installed ($(nvim --version | head -n1))"
      return
    fi
    echo "  ! $(nvim --version | head -n1) is too old; installing the official release"
  fi

  case "$(uname -m)" in
    x86_64) arch=x86_64 ;;
    aarch64|arm64) arch=arm64 ;;
    *) echo "  ! no Neovim release for $(uname -m); install it yourself"; return ;;
  esac

  local url="https://github.com/neovim/neovim/releases/latest/download/nvim-linux-$arch.tar.gz"
  local tmp_dir
  tmp_dir="$(mktemp -d)"
  curl -fsSL "$url" -o "$tmp_dir/nvim.tar.gz"
  rm -rf "$HOME/.local/opt/nvim"
  mkdir -p "$HOME/.local/opt" "$HOME/.local/bin"
  tar -xzf "$tmp_dir/nvim.tar.gz" -C "$tmp_dir"
  mv "$tmp_dir/nvim-linux-$arch" "$HOME/.local/opt/nvim"
  rm -rf "$tmp_dir"
  ln -sfn "$HOME/.local/opt/nvim/bin/nvim" "$HOME/.local/bin/nvim"
  echo "  ~ installed $("$HOME/.local/bin/nvim" --version | head -n1) -> ~/.local/bin/nvim"
}

# uv (Python versions, venvs, packages) from Astral's official installer, into
# ~/.local/bin. UV_NO_MODIFY_PATH keeps it out of .bashrc, which already puts
# ~/.local/bin on PATH and sets up completion. Upgrade later with: uv self update
install_uv() {
  if command -v uv >/dev/null || [ -x "$HOME/.local/bin/uv" ]; then
    echo "  ~ uv already installed ($("$(command -v uv || echo "$HOME/.local/bin/uv")" --version))"
    return
  fi
  curl -LsSf https://astral.sh/uv/install.sh | env UV_NO_MODIFY_PATH=1 sh
  echo "  ~ installed $("$HOME/.local/bin/uv" --version) -> ~/.local/bin/uv"
}

install_tools() {
  local tools="git curl starship nvim fzf"

  case "$os" in
    Darwin)
      if ! command -v brew >/dev/null; then
        confirm "Homebrew not found. Install it?" && /bin/bash -c \
          "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
      fi
      brew install $tools
      brew install --cask wezterm
      brew install tmux
      ;;

    Linux)
      if grep -qi microsoft /proc/version 2>/dev/null; then
        echo "  (WSL detected)"
      fi
      if command -v apt-get >/dev/null; then
        sudo apt-get update
        sudo apt-get install -y git curl fzf tmux
        # Starship + nvim are newer than apt's copies; prefer the official binaries.
      elif command -v pacman >/dev/null; then
        sudo pacman -S --needed --noconfirm git curl fzf starship neovim tmux
        # Add -s ollama to use the distro package if you prefer (optional).
      elif command -v dnf >/dev/null; then
        sudo dnf install -y git curl fzf starship neovim tmux
      fi

      # Starship (official install)
      if ! command -v starship >/dev/null; then
        confirm "Install Starship?" && curl -sS https://starship.rs/install.sh | sh
      fi

      install_neovim
      ;;

    *) echo "Unsupported OS for auto-install: $os"; return ;;
  esac

  install_uv
}

if [ "$INSTALL_TOOLS" -eq 1 ]; then
  echo "==> Installing tools"
  confirm "Install/update tools now?" && install_tools || echo "  skipped"
fi

# ---------------------------------------------------------------------------
# Optional: ble.sh + atuin (not always in package managers)
# ---------------------------------------------------------------------------
install_ollama() {
  if command -v ollama >/dev/null; then
    echo "  ~ ollama already installed"
    return
  fi
  if confirm "Install Ollama (local LLM runtime for the always-on agent)?"; then
    if command -v brew >/dev/null; then
      brew install --cask ollama
    else
      curl -fsSL https://ollama.com/install.sh | sh
    fi
  fi
}

if [ "$INSTALL_TOOLS" -eq 1 ]; then
  install_ollama
  if [ ! -f "$HOME/.local/share/blesh/ble.sh" ] && confirm "Install ble.sh (bash autosuggestions)?"; then
    # ble.sh dropped its old root install.sh; build from source instead.
    # https://github.com/akinomyoga/ble.sh#get-from-source
    tmp_dir="$(mktemp -d)"
    git clone --recursive --depth 1 --shallow-submodules \
      https://github.com/akinomyoga/ble.sh.git "$tmp_dir/ble.sh"
    make -C "$tmp_dir/ble.sh" install PREFIX="$HOME/.local"
    rm -rf "$tmp_dir"
  fi
  if ! command -v atuin >/dev/null && confirm "Install atuin (fuzzy history)?"; then
    curl --proto '=https' --tlsv1.2 -sSf https://setup.atuin.sh | sh
  fi
fi

# ---------------------------------------------------------------------------
# MCP client configs (see ai/README.md)
# ---------------------------------------------------------------------------
if [ "$DO_MCP" -eq 1 ]; then
  echo "==> MCP servers"
  mcp_env="$HOME/.config/dotfiles/mcp.env"

  if [ ! -f "$mcp_env" ]; then
    if confirm "No $mcp_env yet. Create it from the example?"; then
      mkdir -p "$(dirname "$mcp_env")"
      cp "$REPO_DIR/ai/mcp/mcp.env.example" "$mcp_env"
      chmod 600 "$mcp_env"
      echo "  ~ wrote $mcp_env (chmod 600)"
      echo "  ! edit it before rendering — OBSIDIAN_VAULT_PATH has no default"
    fi
  fi

  # Rendering writes outside the repo, so it stays opt-in even under --yes.
  if [ -f "$mcp_env" ]; then
    echo "  (dry run — nothing written yet)"
    "$REPO_DIR/ai/render.sh" --dry-run || true
    echo
    if confirm "Apply the above to your MCP client configs?"; then
      "$REPO_DIR/ai/render.sh"
    else
      echo "  skipped — run ./ai/render.sh yourself when ready"
    fi
  else
    echo "  skipped — see ai/README.md"
  fi
fi

echo
echo "Done. Open a new terminal (or: source ~/.bashrc)."
echo "Recommended fonts: install a Nerd Font (e.g. JetBrainsMono Nerd Font)."
