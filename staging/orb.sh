#!/usr/bin/env bash
# Run the K3s staging harness inside an Amp orb, using this worktree.
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"
export PATH="$HOME/.local/bin:$PATH"
if ! command -v mise >/dev/null || ! mise which k3d >/dev/null 2>&1; then
  .agents/setup
fi
if ! docker info >/dev/null 2>&1; then
  # shellcheck disable=SC2016 # Resolve the group inside the supervised service.
  amp orb service start staging-docker --command 'sudo -n dockerd --group "$(id -gn)"'
  for _ in {1..15}; do
    if docker info >/dev/null 2>&1; then
      break
    fi
    sleep 1
  done
  docker info --format 'Docker {{.ServerVersion}} ready' || exit 1
fi

STAGING_WORKTREE=1 exec mise exec -- staging/staging.sh "$@"
