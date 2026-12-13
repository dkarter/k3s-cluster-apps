#!/usr/bin/env bash
set -euo pipefail
umask 077

config=${KUBECONFIG:-"$HOME/.kube/config"}
if [[ "$config" == *:* ]]; then
  echo "Set KUBECONFIG to the single file that contains the k3s context." >&2
  exit 1
fi
if [[ ! -f "$config" ]]; then
  echo "Kubeconfig not found: $config" >&2
  exit 1
fi
if [[ -L "$config" ]]; then
  echo "Set KUBECONFIG to the file itself, rather than a symlink: $config" >&2
  exit 1
fi
config=$(realpath "$config")

# Use the same lock path as kubectl config writers.
lock="$config.lock"
mkdir "$lock"
trap 'unlink "$lock/server.yaml" 2>/dev/null || :; unlink "$lock/config" 2>/dev/null || :; rmdir "$lock"' EXIT

# shellcheck disable=SC2016
if ! local_user=$(yq -er '
  (.contexts[] | select(.name == "k3s") | .context.user) as $name |
  .users[] | select(.name == $name) |
  select(.user | (has("client-certificate-data") and has("client-key-data"))) | .name
' "$config"); then
  echo "The k3s context must have an existing user with embedded certificate and key data." >&2
  exit 1
fi

ssh -4 -T -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=yes k3s0 '
  config=/etc/rancher/k3s/k3s.yaml
  k3s kubectl --kubeconfig="$config" --request-timeout=5s get nodes -o name >/dev/null &&
    cat "$config"
' >"$lock/server.yaml"

# shellcheck disable=SC2016
LOCAL_USER="$local_user" REMOTE_CONFIG="$lock/server.yaml" yq -e '
  load(strenv(REMOTE_CONFIG)) as $remote |
  ($remote.contexts[] | select(.name == $remote."current-context") | .context.user) as $remote_user |
  [$remote.users[] | select(.name == $remote_user) | .user] as $users |
  select(($users | length) == 1) |
  $users[0] as $credentials |
  select(
    (($credentials."client-certificate-data" // "") != "") and
    (($credentials."client-key-data" // "") != "")
  ) |
  with(.users[] | select(.name == strenv(LOCAL_USER)) | .user;
    ."client-certificate-data" = $credentials."client-certificate-data" |
    ."client-key-data" = $credentials."client-key-data"
  )
' "$config" >"$lock/config"

kubectl --kubeconfig="$lock/config" --context=k3s config view --minify >/dev/null
mv -f "$lock/config" "$config"
echo "Refreshed the k3s credentials in $config."
