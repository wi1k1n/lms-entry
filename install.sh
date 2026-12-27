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
# which reads LMS_GITHUB_USER to offer the SSH keys of the account that signed in and, with
# --attach, shows a run that lost its terminal.
#
# Running it again is always safe. The sign-in is remembered for 8 hours, so that is all it takes
# after any failure.

set -Eeuo pipefail

CLIENT_ID="${LMS_CLIENT_ID:-Iv23litNnzXvr2FslzAy}" # GitHub App: read-only access to the repositories
REPO="wi1k1n/local-media-server"
BRANCH="${LMS_BRANCH:-main}"
DIR="/opt/local-media-server"
GITHUB="https://github.com"
API="https://api.github.com"
TOKEN_FILE="/run/lms-github-token" # in memory, readable by root only, gone after a reboot

say() { printf '\n\033[1m%s\033[0m\n' "$*"; }
die() {
  printf '\033[31mError:\033[0m %s\n' "$*" >&2
  exit 1
}

trap 'printf "\033[31mSomething went wrong\033[0m, see above. It is safe to run the same command again.\n" >&2' ERR

# json FIELD < document
json() { python3 -c 'import json, sys; v = json.load(sys.stdin).get(sys.argv[1]); print("" if v is None else v)' "$1"; }

post() { # post URL key=value...
  local url="$1" args=() kv
  shift
  for kv in "$@"; do args+=(--data-urlencode "$kv"); done
  curl -fsS -X POST -H 'Accept: application/json' "${args[@]}" "$url"
}

api() { # api PATH [curl options]
  curl -sS --retry 4 --retry-all-errors --max-time 60 "${@:2}" \
    -H 'Accept: application/vnd.github+json' -H @- "$API/$1" <<<"Authorization: Bearer $LMS_TOKEN"
}

retry() { # retry COMMAND...
  local try
  for try in 1 2 3 4; do
    "$@" && return
    [ "$try" -eq 4 ] || { echo "Trying again in $((try * 5)) seconds..." && sleep $((try * 5)); }
  done
  return 1
}

# Uses the remembered token while GitHub accepts it, otherwise asks for a sign-in. Then makes sure
# the repository is accessible, without a new sign-in if it isn't.
get_access() {
  local status reply
  LMS_TOKEN="$(cat "$TOKEN_FILE" 2>/dev/null || true)"
  export LMS_TOKEN
  while true; do
    status=401
    # Not -o /dev/null: with it, retries fail in curl 8.5 (Ubuntu 24.04).
    [ -z "$LMS_TOKEN" ] || status="$(api "repos/$REPO" -w '\n%{http_code}' | tail -n 1 || true)"
    case "$status" in
      200) break ;;
      401)
        rm -f "$TOKEN_FILE"
        until sign_in; do echo "The code expired. Here is a new one."; done
        (umask 077 && printf '%s' "$LMS_TOKEN" >"$TOKEN_FILE")
        ;;
      404)
        say "No access to $REPO as $(api user -f | json login)"
        echo "Install the GitHub App on the repository: $GITHUB/settings/installations"
        read -rp "Then press Enter, or type s to sign in with another account: " reply </dev/tty
        [[ "$reply" != [sS]* ]] || LMS_TOKEN=""
        ;;
      *) die "GitHub does not answer properly (HTTP $status). Run the command again later; you stay signed in." ;;
    esac
  done
  LMS_GITHUB_USER="$(api user -f | json login)"
  export LMS_GITHUB_USER
  echo "Signed in as $LMS_GITHUB_USER."
}

# Sets LMS_TOKEN, which GitHub accepts for 8 hours. Fails when the code was not entered in time.
sign_in() {
  local start device interval deadline answer error
  start="$(retry post "$GITHUB/login/device/code" "client_id=$CLIENT_ID")" || die "GitHub refused to start the sign-in."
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
    [ -z "$LMS_TOKEN" ] || return 0
    error="$(json error <<<"$answer")"
    case "$error" in
      authorization_pending) ;;
      slow_down) interval=$((interval + 5)) ;;
      expired_token) return 1 ;;
      access_denied) die "The sign-in was cancelled on GitHub." ;;
      *) die "GitHub sign-in failed: $error" ;;
    esac
  done
  return 1
}

# git with the token taken from the environment, for GitHub only.
github_git() {
  # shellcheck disable=SC2016 # expanded by the shell git starts, not here
  GIT_TERMINAL_PROMPT=0 git \
    -c credential.helper= \
    -c "credential.$GITHUB.helper=!f() { [ \"\$1\" = get ] && printf 'username=x-access-token\npassword=%s\n' \"\$LMS_TOKEN\"; }; f" \
    "$@"
}

# Into a temporary folder, so a cut-off download is never mistaken for a finished one.
clone() {
  rm -rf "$DIR.new"
  install -d -m 0700 "$DIR.new"
  github_git clone -q --branch "$BRANCH" "$GITHUB/$REPO.git" "$DIR.new"
}

download() {
  if [ -d "$DIR/.git" ]; then
    say "Updating $DIR"
    retry github_git -C "$DIR" fetch -q origin
    git -C "$DIR" checkout -q "$BRANCH"
    git -C "$DIR" merge --ff-only -q "origin/$BRANCH" 2>/dev/null ||
      die "$DIR has changes that are not on GitHub (see: git -C $DIR status).
To go on with what is there, without updating: sudo $DIR/setup.sh"
  else
    say "Downloading to $DIR"
    [ -z "$(ls -A "$DIR" 2>/dev/null)" ] || die "$DIR already holds something else. Move it away first."
    retry clone
    rm -rf "$DIR"
    mv "$DIR.new" "$DIR"
  fi
  # Only optional services live in submodules, so a missing one is not fatal.
  git -C "$DIR" submodule -q sync
  retry github_git -C "$DIR" submodule -q update --init ||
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

  # Still running, or finished after the connection was lost? Then show that instead of starting over.
  if grep -qs '= "--attach"' "$DIR/setup.sh"; then
    if bash "$DIR/setup.sh" --attach; then
      printf '\nTo update or run the setup again, use the same command once more.\n'
      return
    fi
  fi

  say "Preparing"
  # A brand-new VPS is often still installing packages.
  if command -v cloud-init >/dev/null; then cloud-init status --wait >/dev/null 2>&1 || true; fi
  export DEBIAN_FRONTEND=noninteractive
  # Finishes package installs that were cut off earlier; otherwise does nothing.
  dpkg --configure -a --force-confdef --force-confold >/dev/null 2>&1 || true
  if ! command -v git >/dev/null || ! command -v curl >/dev/null || ! command -v python3 >/dev/null; then
    retry apt-get -qq -o DPkg::Lock::Timeout=300 update
    retry apt-get -qq -o DPkg::Lock::Timeout=300 install -y git curl ca-certificates python3 >/dev/null
  fi

  get_access
  download
  unset LMS_TOKEN
  exec bash "$DIR/setup.sh" "$@"
}

# Everything is in functions, so a partly downloaded script does nothing.
main "$@"
