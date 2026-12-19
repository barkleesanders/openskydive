#!/bin/bash
# OpenSkydive installer: fetch the source, build CUAStream.app, install it, run `cuastream doctor`.
#
#   curl -fsSL https://raw.githubusercontent.com/barkleesanders/openskydive/main/install.sh | bash
#
# Environment (all optional):
#   SIGN_ID            codesign identity; default "-" (ad-hoc). Use your Developer ID for TCC
#                      grants that survive rebuilds.
#   OPENSKYDIVE_REPO   git URL to install from (default: the public repo)
#   OPENSKYDIVE_REF    branch or tag (default: main)
#   OPENSKYDIVE_HOME   working dir for source + build (default: ~/.local/share/openskydive)
#   INSTALL_APP        app destination (default: ~/Applications/CUAStream.app)
#   INSTALL_BIN        CLI symlink (default: ~/.local/bin/cuastream)
set -euo pipefail

REPO="${OPENSKYDIVE_REPO:-https://github.com/barkleesanders/openskydive.git}"
REF="${OPENSKYDIVE_REF:-main}"
WORK="${OPENSKYDIVE_HOME:-$HOME/.local/share/openskydive}"
INSTALL_APP="${INSTALL_APP:-$HOME/Applications/CUAStream.app}"
INSTALL_BIN="${INSTALL_BIN:-$HOME/.local/bin/cuastream}"
SIGN_ID="${SIGN_ID:--}"

say() { printf '==> %s\n' "$*"; }
die() { printf 'openskydive install: %s\n' "$*" >&2; exit 1; }

[[ "$(uname -s)" == "Darwin" ]] || die "macOS only"
major="$(sw_vers -productVersion | cut -d. -f1)"
[[ "$major" -ge 14 ]] || die "macOS 14 or later required (found $(sw_vers -productVersion))"
command -v git >/dev/null || die "git not found (xcode-select --install)"
command -v swift >/dev/null || die "Swift toolchain not found (xcode-select --install)"

if ! command -v cliclick >/dev/null && [[ ! -x /opt/homebrew/bin/cliclick && ! -x /usr/local/bin/cliclick ]]; then
  if command -v brew >/dev/null; then
    say "installing cliclick (Homebrew)"
    brew install cliclick
  else
    say "cliclick not found and Homebrew is missing; install cliclick before using 'cuastream do'"
  fi
fi

mkdir -p "$WORK"
if [[ -d "$WORK/src/.git" ]]; then
  say "updating $WORK/src"
  git -C "$WORK/src" fetch --depth 1 origin "$REF"
  git -C "$WORK/src" checkout -q --detach FETCH_HEAD
else
  say "cloning $REPO ($REF)"
  rm -rf "$WORK/src"
  git clone -q --depth 1 --branch "$REF" "$REPO" "$WORK/src"
fi

say "building and installing (SIGN_ID=$SIGN_ID)"
make -C "$WORK/src" install \
  SIGN_ID="$SIGN_ID" SCRATCH="$WORK/build" INSTALL_APP="$INSTALL_APP" INSTALL_BIN="$INSTALL_BIN"

say "running cuastream doctor"
set +e
"$INSTALL_BIN" doctor
rc=$?
set -e
if [[ $rc -eq 6 ]]; then
  say "grant the permissions listed above to $INSTALL_APP, then re-run: $INSTALL_BIN doctor"
fi
case ":$PATH:" in *":$(dirname "$INSTALL_BIN"):"*) ;; *) say "add $(dirname "$INSTALL_BIN") to your PATH" ;; esac
exit $rc
