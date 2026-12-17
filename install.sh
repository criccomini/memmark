#!/usr/bin/env bash
# install.sh - Install memmark (single-file Bash tool) into a bin directory.
# - Installs from local memmark.sh (next to install.sh or in CWD) by default, or from a URL via --url.
# - Detects a suitable bin dir (prefers $HOME/.local/bin) and provides PATH guidance.
# - Avoids sudo; choose a writable directory for the current user unless --bin-dir points elsewhere.

set -euo pipefail
IFS=$' \t\n'
export LC_ALL=C

# Default URL to fetch memmark.sh if not provided and local file is missing
DEFAULT_MEMMARK_URL="https://raw.githubusercontent.com/criccomini/memmark/main/memmark.sh"

TMP_FILE=""
cleanup_tmp() {
  if [[ -n "${TMP_FILE:-}" && -f "${TMP_FILE:-}" ]]; then
    rm -f "$TMP_FILE" 2>/dev/null || true
  fi
}
trap cleanup_tmp EXIT

usage() {
  cat <<'USAGE'
install.sh - Install memmark

Usage:
  ./install.sh [--bin-dir DIR] [--name NAME] [--url URL] [--force]

Options:
  --bin-dir DIR   Target directory to install into (default: auto-detect).
  --name NAME     Installed command name (default: memmark).
  --url URL       Download memmark.sh from URL instead of using local memmark.sh.
  --force         Overwrite existing target if it exists.
  -h, --help      Show this help.

Examples:
  ./install.sh                                   # install from local memmark.sh into ~/.local/bin
  ./install.sh --bin-dir /usr/local/bin          # install to /usr/local/bin (must be writable)
  ./install.sh --url https://raw.githubusercontent.com/<org>/<repo>/main/memmark.sh
USAGE
}

have_cmd() { command -v "$1" >/dev/null 2>&1; }

require_opt_arg() {
  local opt="$1" argc="$2"
  if [[ $argc -lt 2 ]]; then
    echo "[install] Option $opt requires an argument." >&2
    usage >&2
    exit 2
  fi
}

choose_bin_dir() {
  # Prefer a user-writable bin dir. Create $HOME/.local/bin or $HOME/bin if needed.
  local candidates=()
  candidates+=("$HOME/.local/bin")
  candidates+=("$HOME/bin")
  # If common system dirs are writable, consider them (no sudo here)
  [[ -w "/usr/local/bin" ]] && candidates+=("/usr/local/bin")

  local d
  for d in "${candidates[@]}"; do
    if [[ -d "$d" ]]; then
      if [[ -w "$d" ]]; then echo "$d"; return 0; fi
    else
      # attempt to create only for HOME-based dirs
      case "$d" in
        "$HOME"/*)
          mkdir -p "$d" 2>/dev/null || true
          if [[ -d "$d" && -w "$d" ]]; then echo "$d"; return 0; fi
          ;;
      esac
    fi
  done

  # Nothing suitable
  echo ""; return 1
}

in_path_dir() {
  # Return 0 if directory $1 appears as a full PATH segment (ignoring trailing slashes; no globbing)
  local dir="${1%/}"
  [[ -z "$dir" ]] && dir="/"
  local remaining="${PATH:-}:" segment
  while [[ -n "$remaining" ]]; do
    segment="${remaining%%:*}"
    remaining="${remaining#*:}"
    [[ -z "$segment" ]] && continue
    segment="${segment%/}"
    [[ -z "$segment" ]] && segment="/"
    [[ "$segment" == "$dir" ]] && return 0
  done
  return 1
}

download_to_tmp() {
  local dl_url="$1"
  local tmpdir="${TMPDIR:-/tmp}"
  tmpdir="${tmpdir%/}"
  if ! TMP_FILE=$(mktemp "${tmpdir}/memmark.XXXXXX" 2>/dev/null); then
    echo "[install] Failed to create temporary file." >&2
    exit 1
  fi
  if have_cmd curl; then
    echo "[install] Downloading from $dl_url ..."
    curl -fsSL "$dl_url" -o "$TMP_FILE"
  elif have_cmd wget; then
    echo "[install] Downloading from $dl_url ..."
    wget -qO "$TMP_FILE" "$dl_url"
  else
    echo "[install] Need curl or wget to download from URL." >&2
    exit 1
  fi
}

main() {
  local bin_dir="" bin_dir_set=0 name="memmark" url="" url_set=0 force=0

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --bin-dir) require_opt_arg "$1" "$#"; bin_dir="$2"; bin_dir_set=1; shift 2 ;;
      --name)    require_opt_arg "$1" "$#"; name="$2"; shift 2 ;;
      --url)     require_opt_arg "$1" "$#"; url="$2"; url_set=1; shift 2 ;;
      --force)   force=1; shift ;;
      -h|--help) usage; exit 0 ;;
      *) echo "Unknown argument: $1" >&2; usage >&2; exit 2 ;;
    esac
  done

  if [[ $bin_dir_set -eq 1 && -z "$bin_dir" ]]; then
    echo "[install] --bin-dir cannot be empty." >&2
    exit 2
  fi
  if [[ -z "$name" || "$name" == *"/"* || "$name" == "." || "$name" == ".." ]]; then
    echo "[install] Invalid --name: '$name'" >&2
    exit 2
  fi
  if [[ $url_set -eq 1 && -z "$url" ]]; then
    echo "[install] --url cannot be empty." >&2
    exit 2
  fi

  if [[ -z "$bin_dir" ]]; then
    if ! bin_dir=$(choose_bin_dir); then
      echo "[install] Could not find a writable bin directory automatically." >&2
      echo "[install] Provide one via --bin-dir, e.g. \"$HOME/.local/bin\" or \"/usr/local/bin\"." >&2
      exit 1
    fi
  else
    if [[ ! -d "$bin_dir" ]]; then
      if ! mkdir -p "$bin_dir" 2>/dev/null; then
        echo "[install] Failed to create directory: $bin_dir" >&2
        exit 1
      fi
    fi
    if [[ ! -w "$bin_dir" ]]; then
      echo "[install] Directory is not writable: $bin_dir" >&2
      exit 1
    fi
  fi

  local dest="${bin_dir%/}/$name"
  if [[ -d "$dest" ]]; then
    echo "[install] Target $dest is a directory." >&2
    exit 1
  fi
  # Check destination before downloading so we never waste network I/O or leak temp files
  if [[ ( -e "$dest" || -L "$dest" ) && $force -ne 1 ]]; then
    echo "[install] Target $dest already exists. Use --force to overwrite." >&2
    exit 1
  fi

  local src=""
  if [[ -n "$url" ]]; then
    download_to_tmp "$url"
    src="$TMP_FILE"
  else
    local script_dir=""
    if [[ -n "${BASH_SOURCE[0]:-}" && -f "${BASH_SOURCE[0]}" ]]; then
      script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
    fi
    if [[ -n "$script_dir" && -f "$script_dir/memmark.sh" ]]; then
      src="$script_dir/memmark.sh"
    elif [[ -f "./memmark.sh" ]]; then
      src="./memmark.sh"
    else
      echo "[install] Local memmark.sh not found. Downloading from default URL: $DEFAULT_MEMMARK_URL"
      download_to_tmp "$DEFAULT_MEMMARK_URL"
      src="$TMP_FILE"
    fi
  fi

  if [[ -e "$dest" && "$src" -ef "$dest" ]]; then
    chmod +x "$dest"
    echo "[install] Source and target are the same file ($dest); ensured executable."
  else
    echo "[install] Installing to $dest"
    install -m 0755 "$src" "$dest" 2>/dev/null || {
      # fallback to cp + chmod if install(1) is not available or fails
      rm -f "$dest" 2>/dev/null || true
      cp "$src" "$dest"
      chmod 0755 "$dest"
    }
  fi

  # PATH guidance
  if in_path_dir "$bin_dir"; then
    echo "[install] Success. Run: $name --help"
  else
    echo "[install] Success, but $bin_dir is not on your PATH."
    echo "[install] Add it to your shell config, e.g.:"
    if [[ "${SHELL:-}" == *"zsh"* ]]; then
      echo "  echo 'export PATH=\"$bin_dir:\$PATH\"' >> ~/.zshrc && source ~/.zshrc"
    elif [[ "${SHELL:-}" == *"bash"* ]]; then
      echo "  echo 'export PATH=\"$bin_dir:\$PATH\"' >> ~/.bashrc && source ~/.bashrc"
    else
      echo "  export PATH=\"$bin_dir:\$PATH\"  # add this to your shell profile"
    fi
  fi
}

if [[ -z "${BASH_SOURCE[0]:-}" || "${BASH_SOURCE[0]}" == "$0" ]]; then
  if [[ $# -gt 0 ]]; then main "$@"; else main; fi
fi
