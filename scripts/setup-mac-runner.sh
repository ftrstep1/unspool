#!/bin/bash
# Sets up this Mac as Unspool's build machine (a GitHub Actions self-hosted runner, label "unspool-mac").
#
#   curl -fsSL https://raw.githubusercontent.com/ftrstep1/unspool/main/scripts/setup-mac-runner.sh | bash -s <token>
#
# <token> is a runner registration token (repo Settings > Actions > Runners > New self-hosted runner,
# or `gh api -X POST repos/ftrstep1/unspool/actions/runners/registration-token`); it expires after an hour.
# Safe to run again: it replaces the previous setup.
set -euo pipefail
TOKEN="${1:?Run this with the registration token after it: ... | bash -s <token>}"
REPO_URL="https://github.com/ftrstep1/unspool"
DIR="$HOME/unspool-runner"

[[ "$(uname -m)" == "arm64" ]] || { echo "This is meant for an Apple Silicon Mac."; exit 1; }

if ! xcode-select -p >/dev/null 2>&1; then
  echo "Apple's command line tools are needed. Click Install in the window that opens, wait for it to finish, then run this same command again."
  xcode-select --install || true
  exit 1
fi

for b in /opt/homebrew/bin/brew /usr/local/bin/brew; do
  if ! command -v brew >/dev/null 2>&1 && [[ -x "$b" ]]; then eval "$("$b" shellenv)"; fi
done
if ! command -v brew >/dev/null 2>&1; then
  echo "==> Installing Homebrew (it asks for your Mac login password; nothing shows while you type it)"
  /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)" </dev/tty
  eval "$(/opt/homebrew/bin/brew shellenv)"
fi
echo "==> Installing build tools (cmake, dvdauthor)"
brew install cmake dvdauthor

VERSION="$(curl -fsSL https://api.github.com/repos/actions/runner/releases/latest | sed -n 's/.*"tag_name": *"v\([^"]*\)".*/\1/p')"
[[ -n "$VERSION" ]] || { echo "Couldn't find the latest GitHub runner version."; exit 1; }
mkdir -p "$DIR"
cd "$DIR"
if [[ -f .runner ]]; then
  echo "==> Replacing the previous setup"
  ./svc.sh stop >/dev/null 2>&1 || true
  ./svc.sh uninstall >/dev/null 2>&1 || true
  rm -f .runner .credentials .credentials_rsaparams .service
fi
echo "==> Downloading the GitHub Actions runner $VERSION"
curl -fsSL -o runner.tgz "https://github.com/actions/runner/releases/download/v$VERSION/actions-runner-osx-arm64-$VERSION.tar.gz"
tar xzf runner.tgz
rm runner.tgz

NAME="$(scutil --get ComputerName 2>/dev/null | tr -c 'A-Za-z0-9-\n' '-' || hostname -s)"
./config.sh --unattended --replace --url "$REPO_URL" --token "$TOKEN" --name "${NAME:-unspool-mac}" --labels unspool-mac
./svc.sh install
./svc.sh start
echo
echo "Done. This Mac now builds Unspool whenever it's logged in. (Files live in $DIR.)"
