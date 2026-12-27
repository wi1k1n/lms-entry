#!/usr/bin/env bash
# Installs or updates my server setup on a fresh Ubuntu 24.04 VPS:
#
#   bash -c "$(curl -fsSL https://raw.githubusercontent.com/wi1k1n/lms-entry/main/install.sh)"
#
# Signs in to GitHub with a one-time code (OAuth device flow), downloads the private repository
# and runs its setup.sh. There are no secrets in this file: the client ID below is public, and
# only accounts with access to the repository get anything.
#
# This is the only copy. It relies on one thing in the private repository: setup.sh in its root,
# which reads LMS_GITHUB_USER to offer the SSH keys of the account that signed in.

set -euo pipefail

CLIENT_ID="${LMS_CLIENT_ID:-Iv23litNnzXvr2FslzAy}" # GitHub App: read-only access to the repositories
REPO="wi1k1n/local-media-server"
BRANCH="${LMS_BRANCH:-main}"
DIR="/opt/local-media-server"
GITHUB="https://github.com"
API="https://api.github.com"

say() { printf '\n\033[1m%s\033[0m\n' "$*"; }
die() {
  printf '\033[31mError:\033[0m %s\n' "$*" >&2
  exit 1
}

# json FIELD < document
json() { python3 -c 'import json, sys; v = json.load(sys.stdin).get(sys.argv[1]); print("" if v is None else v)' "$1"; }

post() { # post URL key=value...
  local url="$1" args=() kv
  shift
  for kv in "$@"; do args+=(--data-urlencode "$kv"); done
  curl -fsS -X POST -H 'Accept: application/json' "${args[@]}" "$url"
}

api() { curl -fsS -H 'Accept: application/vnd.github+json' -H @- "$API/$1" <<<"Authorization: Bearer $LMS_TOKEN"; }

# Sets LMS_TOKEN. The token expires after 8 hours and is never written to disk.
sign_in() {
  local start device interval deadline answer error
  start="$(post "$GITHUB/login/device/code" "client_id=$CLIENT_ID")" || die "GitHub refused to start the sign-in."
  device="$(json device_code <<<"$start")"
  [ -n "$device" ] || die "GitHub refused to start the sign-in: $(json error_description <<<"$start")"
  interval="$(json interval <<<"$start")"
  deadline=$((SECONDS + $(json expires_in <<<"$start")))

  say "Sign in to GitHub"
  printf 'On any device, open  \033[1m%s\033[0m\nand enter the code   \033[1m%s\033[0m\n\nWaiting...\n' \
    "$(json verification_uri <<<"$start")" "$(json user_code <<<"$start")"

  while [ "$SECONDS" -lt "$deadline" ]; do
    sleep "$interval"
    answer="$(post "$GITHUB/login/oauth/access_token" "client_id=$CLIENT_ID" "device_code=$device" \
      "grant_type=urn:ietf:params:oauth:grant-type:device_code")" || continue
    LMS_TOKEN="$(json access_token <<<"$answer")"
    if [ -n "$LMS_TOKEN" ]; then
      export LMS_TOKEN
      return
    fi
    error="$(json error <<<"$answer")"
    case "$error" in
      authorization_pending) ;;
      slow_down) interval=$((interval + 5)) ;;
      expired_token) break ;;
      access_denied) die "The sign-in was cancelled on GitHub." ;;
      *) die "GitHub sign-in failed: $error" ;;
    esac
  done
  die "The code expired. Run the command again."
}

# git with the token taken from the environment, for GitHub only.
github_git() {
  # shellcheck disable=SC2016 # expanded by the shell git starts, not here
  GIT_TERMINAL_PROMPT=0 git \
    -c credential.helper= \
    -c "credential.$GITHUB.helper=!f() { [ \"\$1\" = get ] && printf 'username=x-access-token\npassword=%s\n' \"\$LMS_TOKEN\"; }; f" \
    "$@"
}

download() {
  if [ -d "$DIR/.git" ]; then
    say "Updating $DIR"
    github_git -C "$DIR" fetch -q origin
    git -C "$DIR" checkout -q "$BRANCH"
    git -C "$DIR" merge --ff-only -q "origin/$BRANCH" 2>/dev/null ||
      die "$DIR has changes that are not on GitHub. See: git -C $DIR status"
  else
    say "Downloading to $DIR"
    install -d -m 0700 "$DIR"
    github_git clone -q --branch "$BRANCH" "$GITHUB/$REPO.git" "$DIR"
  fi
  # Only optional services live in submodules, so a missing one is not fatal.
  git -C "$DIR" submodule -q sync
  github_git -C "$DIR" submodule -q update --init ||
    echo "Warning: a submodule could not be downloaded. Is the GitHub App installed on its repository too?" >&2
}

main() {
  if [ "$(id -u)" -ne 0 ]; then
    [ -n "${BASH_EXECUTION_STRING:-}" ] || die "Run this as root."
    exec sudo LMS_BRANCH="$BRANCH" LMS_CLIENT_ID="$CLIENT_ID" bash -c "$BASH_EXECUTION_STRING" install.sh "$@"
  fi
  # shellcheck source=/dev/null
  . /etc/os-release
  [ "$ID $VERSION_ID" = "ubuntu 24.04" ] || die "This needs Ubuntu 24.04; this is ${PRETTY_NAME:-something else}."

  say "Preparing"
  # A brand-new VPS is often still installing packages.
  if command -v cloud-init >/dev/null; then cloud-init status --wait >/dev/null 2>&1 || true; fi
  export DEBIAN_FRONTEND=noninteractive
  apt-get -qq -o DPkg::Lock::Timeout=300 update
  apt-get -qq -o DPkg::Lock::Timeout=300 install -y git curl ca-certificates python3 >/dev/null

  sign_in
  LMS_GITHUB_USER="$(api user | json login)"
  export LMS_GITHUB_USER
  echo "Signed in as $LMS_GITHUB_USER."
  api "repos/$REPO" >/dev/null 2>&1 ||
    die "No access to $REPO. Install the GitHub App on it: $GITHUB/settings/installations"

  download
  unset LMS_TOKEN
  exec bash "$DIR/setup.sh" "$@"
}

# Everything is in functions, so a partly downloaded script does nothing.
main "$@"
