#!/usr/bin/env bash
# Ephemeral staging cluster for this repository.
#
# Creates a throwaway K3s cluster in Docker with k3d, installs Argo CD and
# External Secrets at the chart versions committed in this checkout, then has
# Argo CD deploy apps from a Git revision on GitHub and waits for them to become
# Synced and Healthy. It never talks to the production cluster: every kubectl
# and helm call names the staging kube context explicitly.
#
# Usage:
#   staging/staging.sh up                   create the cluster and platform
#   staging/staging.sh test APP...          deploy APPs and wait for them
#   staging/staging.sh test --changed REF   deploy apps changed since REF
#   staging/staging.sh changed REF          print apps changed since REF
#   staging/staging.sh down                 delete the cluster
#
# Environment:
#   STAGING_REVISION   Git revision Argo CD deploys (default: HEAD, must be pushed)
#   STAGING_REPO_URL   Git repository Argo CD pulls from (default: this repo on GitHub)
#   STAGING_TIMEOUT    seconds to wait for apps to become healthy (default: 600)
#   STAGING_K3S_IMAGE  K3s image (default below; keep it on production's version)
#   STAGING_WORKTREE   set to 1 in an Amp orb to test tracked, unpushed edits
set -euo pipefail

ROOT=$(git rev-parse --show-toplevel)
cd "$ROOT"

PROD_REPO_URL=https://github.com/dkarter/k3s-cluster-apps.git
CLUSTER=${STAGING_CLUSTER:-k3s-staging}
CONTEXT=k3d-$CLUSTER
K3S_IMAGE=${STAGING_K3S_IMAGE:-rancher/k3s:v1.37.3-k3s1}
TIMEOUT=${STAGING_TIMEOUT:-600}
OUT=${STAGING_OUT:-$ROOT/tmp/staging}
REPO_URL=${STAGING_REPO_URL:-$PROD_REPO_URL}
REVISION=${STAGING_REVISION:-$(git rev-parse HEAD)}
LAST_STORE=
WORKTREE=${STAGING_WORKTREE:-0}
SNAPSHOT_DIR=
GIT_SERVICE=

# Apps staging only renders through Argo CD instead of deploying, because they
# need production hardware, real credentials, or replace what staging stubs.
declare -A RENDER_ONLY=(
  ["argo-cd"]="staging installs Argo CD itself from this chart version"
  ["external-secrets"]="staging installs External Secrets itself, with a fake 1Password store"
  ["onepassword-connect"]="needs real 1Password credentials"
  ["cloudflare-tunnel"]="needs a real Cloudflare tunnel token"
  ["tailscale"]="needs real Tailscale credentials"
  ["tailscale-dns"]="needs real Tailscale credentials"
  ["tsidp"]="needs real Tailscale credentials"
  ["longhorn"]="needs real disks and iSCSI; staging stores volumes on local disk"
  ["common"]="defines Longhorn storage classes; staging replaces them with local ones"
  ["media-common"]="mounts the NAS over SMB; staging stubs its volumes"
  ["csi-driver-smb"]="needs the NAS"
  ["nextcloud"]="mounts the NAS over SMB"
  ["metallb"]="conflicts with the K3s built-in load balancer staging uses"
  ["speedtest-exporter"]="pinned to node k3s6"
  ["wg-easy"]="amd64 only; staging runs on arm64 like the Pis"
)

# Fake 1Password values. Every field gets FAKE_SECRET, which passes common
# API key and password checks; fields that need another format are overridden
# by 1Password item and field.
FAKE_SECRET=stagingfakesecret0123456789abcde
FAKE_SECRET_OVERRIDES='{
  "freshrss": {"FRESHRSS_USER": "--user staging --password stagingpassword"},
  "gluetun": {"WIREGUARD_PRIVATE_KEY": "c3RhZ2luZ2Zha2V3aXJlZ3VhcmRrZXkwMTIzNDU2Nzg="},
  "gluetun-qbittorrent": {"WIREGUARD_PRIVATE_KEY": "c3RhZ2luZ2Zha2V3aXJlZ3VhcmRrZXkwMTIzNDU2Nzg="},
  "livebook": {"LIVEBOOK_SECRET_KEY_BASE": "stagingfakesecretkeybase0123456789abcdefghijklmnopqrstuvwxyz0123"}
}'

# App-of-apps manifests; staging deploys their children directly.
declare -A SKIP=(["media-apps"]=1)

k() { kubectl --context "$CONTEXT" --request-timeout=30s "$@"; }
log() { printf '\n==> %s\n' "$*" >&2; }
die() {
  echo "error: $*" >&2
  exit 1
}

app_manifests() { ls apps/*.yml apps/media/*/application.yml; }

manifest_for() {
  local app=$1 file
  for file in $(app_manifests); do
    if [[ $(yq '.metadata.name' "$file") == "$app" ]]; then
      echo "$file"
      return
    fi
  done
  die "no Argo CD Application named '$app' under apps/"
}

chart_version() { yq ".spec.sources[] | select(.chart == \"$2\") | .targetRevision" "$1"; }

# Files and directories in this repository an app's manifest deploys from.
app_inputs() {
  local file=$1
  echo "$file"
  yq '(.spec.source, .spec.sources[]?) | select(.path != null) | .path + "/"' "$file"
  # shellcheck disable=SC2016 # $values is Argo CD syntax, not a shell variable.
  yq '(.spec.source, .spec.sources[]?) | .helm.valueFiles[]? | sub("^\$values/"; "")' "$file"
}

cmd_changed() {
  local base=${1:?usage: staging.sh changed BASE_REF} file app input inputs changed
  if [[ $WORKTREE == 1 ]]; then
    base=$(git merge-base "$base" HEAD) || return
    changed=$(git diff --no-renames --name-only "$base" --) || return
  else
    changed=$(git diff --no-renames --name-only "$base"...HEAD) || return
  fi
  [[ -n $changed ]] || return 0
  while IFS= read -r file; do
    case $file in
    apps/media/jobs/*) printf 'warning: staging does not deploy standalone media Job manifests: %s\n' "$file" >&2 ;;
    esac
  done <<<"$changed"
  for file in $(app_manifests); do
    app=$(yq '.metadata.name' "$file") || return
    [[ -z ${SKIP[$app]:-} ]] || continue
    inputs=$(app_inputs "$file") || return
    while read -r input; do
      if grep -qxF -- "$input" <<<"$changed" || { [[ $input == */ ]] && [[ $'\n'$changed == *$'\n'"$input"* ]]; }; then
        echo "$app"
        break
      fi
    done <<<"$inputs"
  done
  # Changes to staging itself get a smoke test on a small app.
  if grep -qE '^(staging/|\.github/workflows/staging\.yml$|mise\.(toml|lock)$)' <<<"$changed"; then
    echo linkding
  fi
}

cleanup() {
  if [[ -n $GIT_SERVICE ]]; then
    amp orb service stop "$GIT_SERVICE" >/dev/null || true
  fi
  if [[ -n $SNAPSHOT_DIR ]]; then
    rm -rf -- "$SNAPSHOT_DIR"
  fi
  rm -f -- "$KUBECONFIG"
}

serve_worktree() {
  local tree gateway service port
  mkdir -p .amp/in/orb-backup
  SNAPSHOT_DIR=$(mktemp -d "$ROOT/.amp/in/orb-backup/staging.XXXXXXXX")
  # Start empty so paths removed from the real index cannot survive in the snapshot.
  # An orphan snapshot excludes git history, credentials and untracked files.
  GIT_INDEX_FILE=$SNAPSHOT_DIR/index git read-tree --empty
  git ls-files -z | GIT_INDEX_FILE=$SNAPSHOT_DIR/index git update-index --add --remove -z --stdin
  tree=$(GIT_INDEX_FILE=$SNAPSHOT_DIR/index git write-tree)
  REVISION=$(git -c user.name=Staging -c user.email=staging@example.invalid commit-tree "$tree" -m 'Staging worktree snapshot')
  git init -q --bare "$SNAPSHOT_DIR/snapshot.git"
  git --git-dir="$SNAPSHOT_DIR/snapshot.git" fetch -q --no-tags "$ROOT" "$REVISION:refs/heads/main"
  git --git-dir="$SNAPSHOT_DIR/snapshot.git" symbolic-ref HEAD refs/heads/main

  gateway=$(docker network inspect "k3d-$CLUSTER" --format '{{(index .IPAM.Config 0).Gateway}}')
  service=${SNAPSHOT_DIR##*.}
  service=staging-git-${service,,}
  # Bind only to the staging Docker network; do not create an Amp portal.
  GIT_SERVICE=$service
  port=$(amp orb service start "$service" --cwd "$SNAPSHOT_DIR" \
    --command "git daemon --reuseaddr --export-all --base-path=. --listen=$gateway --port=\"\$PORT\"" |
    sed -n 's/.*: started, port \([0-9]*\).*/\1/p')
  [[ -n $port ]] || die "could not find the staging Git service port"
  REPO_URL=git://$gateway:$port/snapshot.git
  for _ in {1..10}; do
    if timeout 3s git ls-remote "$REPO_URL" HEAD >/dev/null 2>&1; then
      return
    fi
    sleep 1
  done
  die "staging Git service is not reachable"
}

cmd_up() {
  start_platform
  deploy_apps monitoring-crds
}

# Creates the cluster and installs Argo CD, External Secrets and MetalLB CRDs.
start_platform() {
  local platform_key
  if ! k3d cluster get "$CLUSTER" >/dev/null 2>&1; then
    log "Creating cluster $CLUSTER ($K3S_IMAGE)"
    # The worker mimics a production media node so node rules match: it has
    # the media label and the k3s2 hostname, and it is not a control plane.
    # With one server, k3d's API load balancer only adds startup time.
    k3d cluster create "$CLUSTER" --image "$K3S_IMAGE" --agents 1 --no-lb --wait --timeout 3m \
      --kubeconfig-update-default=false --kubeconfig-switch-context=false \
      --k3s-node-label 'media=true@agent:0' \
      --k3s-node-label 'kubernetes.io/hostname=k3s2@agent:0'
  fi
  export KUBECONFIG
  KUBECONFIG=$(mktemp)
  trap cleanup EXIT
  k3d kubeconfig get "$CLUSTER" >"$KUBECONFIG"
  if [[ $WORKTREE == 1 ]]; then
    serve_worktree
    # Keep the checkpoint in k3d itself, so deleting the cluster clears it.
    platform_key=$(
      {
        declare -f install_platform install_argocd install_external_secrets install_metallb_crds
        git hash-object --no-filters apps/{argo-cd,external-secrets,metallb}.yml \
          staging/fixtures/storage/*.yml
      } | git hash-object --stdin
    )
    if [[ $(k -n argo-cd get configmap staging-platform --ignore-not-found -o jsonpath='{.data.key}') == "$platform_key" ]] && platform_ready; then
      log 'Reusing healthy staging platform'
      return
    fi
    # Clear a matching but unhealthy checkpoint before attempting repairs.
    k -n argo-cd delete configmap staging-platform --ignore-not-found >/dev/null
  fi

  install_platform
  if [[ $WORKTREE == 1 ]]; then
    k -n argo-cd create configmap staging-platform --from-literal="key=$platform_key" >/dev/null
  fi
}

platform_ready() {
  local namespace
  for namespace in argo-cd external-secrets; do
    k -n "$namespace" get deployment,statefulset -l "app.kubernetes.io/instance=$namespace" -o json |
      jq -e '(.items | length > 0) and all(.items[];
        .status.observedGeneration == .metadata.generation and
        (.status.readyReplicas // 0) == .spec.replicas and
        (.status.updatedReplicas // 0) == .spec.replicas)' >/dev/null || return 1
  done
  k wait --for=condition=Established --timeout=0s \
    crd/externalsecrets.external-secrets.io crd/ipaddresspools.metallb.io >/dev/null 2>&1
}

install_platform() {
  local argo_pid secrets_pid metallb_pid failed=0
  # Production storage class names, backed by the node's local disk.
  k apply -f staging/fixtures/storage/ >/dev/null

  # Join all three jobs before using their APIs or recording a warm checkpoint.
  install_argocd &
  argo_pid=$!
  install_external_secrets &
  secrets_pid=$!
  install_metallb_crds &
  metallb_pid=$!
  wait "$argo_pid" || {
    log 'Argo CD setup failed'
    failed=1
  }
  wait "$secrets_pid" || {
    log 'External Secrets setup failed'
    failed=1
  }
  wait "$metallb_pid" || {
    log 'MetalLB CRD setup failed'
    failed=1
  }
  ((failed == 0)) || die 'staging platform setup failed'

  sync_fake_secrets
}

install_argocd() {
  log "Installing Argo CD $(chart_version apps/argo-cd.yml argo-cd)"
  # Persisting resource health puts it on the Application, where diagnose reads
  # it. Only resources that explicitly request an absent controller bypass the
  # address check. Workload health and the native ingress still count.
  helm upgrade --install argo-cd argo-cd --kube-context "$CONTEXT" \
    --repo https://argoproj.github.io/argo-helm --version "$(chart_version apps/argo-cd.yml argo-cd)" \
    --namespace argo-cd --create-namespace --wait --timeout 10m --values - >/dev/null <<'EOF'
dex:
  enabled: false
notifications:
  enabled: false
configs:
  params:
    controller.resource.health.persist: 'true'
  cm:
    resource.customizations.health.networking.k8s.io_Ingress: |
      if obj.spec.ingressClassName == "tailscale" then
        return {status = "Healthy", message = "Staging has no Tailscale ingress controller"}
      end
      if obj.status ~= nil and obj.status.loadBalancer ~= nil and obj.status.loadBalancer.ingress ~= nil and #obj.status.loadBalancer.ingress > 0 then
        return {status = "Healthy"}
      end
      return {status = "Progressing", message = "Waiting for the ingress controller to assign an address"}
    resource.customizations.health.Service: |
      if obj.spec.type ~= "LoadBalancer" then
        return {status = "Healthy"}
      end
      if obj.spec.loadBalancerClass == "metallb.io/load-balancer" then
        return {status = "Healthy", message = "Staging does not allocate MetalLB addresses"}
      end
      if obj.status ~= nil and obj.status.loadBalancer ~= nil and obj.status.loadBalancer.ingress ~= nil and #obj.status.loadBalancer.ingress > 0 then
        return {status = "Healthy"}
      end
      return {status = "Progressing", message = "Waiting for the load balancer to assign an address"}
EOF
}

install_external_secrets() {
  log "Installing External Secrets $(chart_version apps/external-secrets.yml external-secrets)"
  helm upgrade --install external-secrets external-secrets --kube-context "$CONTEXT" \
    --repo https://charts.external-secrets.io --version "$(chart_version apps/external-secrets.yml external-secrets)" \
    --namespace external-secrets --create-namespace >/dev/null
  # The webhook pod starts before the cert controller fills its certificate
  # Secret, and the kubelet can take over a minute to refresh the mounted copy.
  # Once the certificate exists, a restarted pod mounts it immediately.
  local deadline=$((SECONDS + 600))
  until [[ -n $(k -n external-secrets get secret external-secrets-webhook -o jsonpath='{.data.tls\.crt}') ]]; do
    ((SECONDS < deadline)) || die 'External Secrets did not create its webhook certificate'
    sleep 1
  done
  if [[ $(k -n external-secrets get deployment external-secrets-webhook -o jsonpath='{.status.readyReplicas}') != 1 ]]; then
    k -n external-secrets rollout restart deployment external-secrets-webhook >/dev/null
  fi
  # Share the deadline with the certificate wait, like the helm --wait it replaces.
  until k -n external-secrets get deployment -l app.kubernetes.io/instance=external-secrets -o json |
    jq -e '(.items | length > 0) and all(.items[];
      .status.observedGeneration == .metadata.generation and
      (.status.readyReplicas // 0) == .spec.replicas and
      (.status.updatedReplicas // 0) == .spec.replicas and
      (.status.replicas // 0) == .spec.replicas)' >/dev/null; do
    ((SECONDS < deadline)) || die 'External Secrets did not become ready'
    sleep 1
  done
}

install_metallb_crds() {
  # Apps declare MetalLB address pools; staging serves them with the K3s load
  # balancer, so it installs only MetalLB's resource types.
  log "Installing MetalLB $(chart_version apps/metallb.yml metallb) CRDs"
  helm template metallb metallb --repo https://metallb.github.io/metallb \
    --version "$(chart_version apps/metallb.yml metallb)" |
    yq 'select(.kind == "CustomResourceDefinition")' | k apply --server-side -f - >/dev/null
  k create namespace metallb-system --dry-run=client -o yaml | k apply -f - >/dev/null
}

# Replaces the 1Password store with External Secrets' fake provider. Every
# remote key and property the cluster's ExternalSecrets ask for gets a dummy
# value, so apps start with placeholder credentials.
sync_fake_secrets() {
  local data store
  data=$(k get externalsecrets.external-secrets.io -A -o json | jq -c --arg secret "$FAKE_SECRET" --argjson overrides "$FAKE_SECRET_OVERRIDES" '
    [ .items[] | . as $es
      | ( (.spec.data // [])[] | {key: .remoteRef.key, prop: .remoteRef.property} ),
        ( (.spec.dataFrom // [])[] | select(.extract) | .extract.key as $key
          | ([$es.spec.target.template.data // {} | .[] | scan("\\.([A-Za-z_][A-Za-z0-9_]*)") | .[0]]
             | if length == 0 then [null] else . end)[]
          | {key: $key, prop: .} )
    ]
    | group_by(.key)
    | map(.[0].key as $key | {key: $key,
        value: (([.[].prop | select(. != null) | {(.): $secret}] | add // {}) + ($overrides[$key] // {}) | tojson)})')
  store=$(jq -n --argjson data "$data" '{
    apiVersion: "external-secrets.io/v1", kind: "ClusterSecretStore",
    metadata: {name: "onepassword-connect"},
    spec: {provider: {fake: {data: $data}}}}')
  if [[ $store != "$LAST_STORE" ]]; then
    # The fake provider always warns that it is unmaintained; hide only that.
    k apply -f - <<<"$store" 2> >(grep -v "isn't currently maintained" >&2) >/dev/null
    LAST_STORE=$store
    k annotate externalsecrets.external-secrets.io -A --all --overwrite "force-sync=$(date +%s)" >/dev/null
  fi
}

# Applies an app's Application, pointed at the staging revision.
apply_app() {
  local app=$1 file namespace
  file=$(manifest_for "$app")
  namespace=$(yq '.spec.destination.namespace' "$file")
  # Stand-ins for what other apps provide in production, such as the media
  # volumes from media-common. One worker node lets ReadWriteOnce volumes stand
  # in for shared ReadWriteMany ones.
  if [[ -d staging/fixtures/$namespace ]]; then
    k apply -f "staging/fixtures/$namespace/namespace.yml" >/dev/null
    k apply -f "staging/fixtures/$namespace/" >/dev/null
  fi
  PROD_REPO_URL=$PROD_REPO_URL REPO_URL=$REPO_URL REVISION=$REVISION RENDER_ONLY=${RENDER_ONLY[$app]:+1} yq '
    with((.spec.source, .spec.sources[]?) | select(.repoURL == strenv(PROD_REPO_URL));
      .repoURL = strenv(REPO_URL) | .targetRevision = strenv(REVISION))
    | .metadata.namespace = "argo-cd"
    | .spec.destination.server = "https://kubernetes.default.svc"
    | del(.spec.destination.name)
    | .spec.syncPolicy.retry = {"limit": 150, "backoff": {"duration": "5s", "factor": 1, "maxDuration": "5s"}}
    | with(select(strenv(RENDER_ONLY) == "1"); del(.spec.syncPolicy.automated))
    | with(select(strenv(RENDER_ONLY) != "1"); .spec.syncPolicy.automated.enabled = true)
  ' "$file" | k apply -f - >/dev/null
}

# One line per app: sync status, health, and the first error condition.
app_status() {
  k -n argo-cd get application "$1" -o json | jq -r '
    # Argo CD omits empty/default Helm fields in comparedTo. Preserve inline
    # values as-is, including false values inside valuesObject.
    def helm_inputs: (.helm // {})
      | with_entries(select(.value != null and .value != false and .value != "" and .value != []))
      | del(.parameters[]? | select(.forceString == false) | .forceString);
    def sources: (if (.sources | length) > 0 then .sources else [.source] end)
      | map([.repoURL, .targetRevision, .path, .chart, .ref, helm_inputs]);
    ((.spec | sources) == (.status.sync.comparedTo | sources)) as $current
  | [
    (if $current then .status.sync.status else "Unknown" end) // "Unknown",
    .status.health.status // "Unknown",
    ([.status.conditions[]? | select(.type | test("Error")) | .message][0]
      // (.status.operationState | select(.phase != "Succeeded") | .message) // "")
  ] | @tsv'
}

deploy_apps() {
  local app sync health error deadline refresh_at failed=()
  local -A pending=()
  for app in "$@"; do
    [[ -z ${pending[$app]:-} ]] || continue
    if [[ -n ${RENDER_ONLY[$app]:-} ]]; then
      log "Rendering $app only: ${RENDER_ONLY[$app]}"
    else
      log "Deploying $app from $REVISION"
    fi
    apply_app "$app"
    pending[$app]=1
  done

  deadline=$((SECONDS + TIMEOUT))
  refresh_at=$((SECONDS + 10))
  while ((${#pending[@]} > 0 && SECONDS < deadline)); do
    sleep 2
    sync_fake_secrets
    for app in "${!pending[@]}"; do
      IFS=$'\t' read -r sync health error < <(app_status "$app")
      if [[ -n ${RENDER_ONLY[$app]:-} ]]; then
        [[ $sync =~ ^(Synced|OutOfSync)$ && -z $error ]] || continue
        echo "PASS $app (render only)"
      else
        [[ $sync == Synced && $health == Healthy ]] || continue
        echo "PASS $app ($sync, $health)"
      fi
      unset "pending[$app]"
    done
    # Argo CD can keep a stale health status after CRDs change; refresh it.
    ((SECONDS >= refresh_at)) || continue
    refresh_at=$((SECONDS + 10))
    for app in "${!pending[@]}"; do
      k -n argo-cd annotate application "$app" --overwrite argocd.argoproj.io/refresh=normal >/dev/null
    done
  done

  for app in "${!pending[@]}"; do
    IFS=$'\t' read -r sync health error < <(app_status "$app")
    echo "FAIL $app ($sync, $health) ${error}"
    diagnose "$app"
    failed+=("$app")
  done
  ((${#failed[@]} == 0)) || die "apps not healthy after ${TIMEOUT}s: ${failed[*]}"
}

# Prints why an app is unhealthy and saves full details under $OUT/<app>.
diagnose() {
  local app=$1 namespace dir pod pods
  namespace=$(k -n argo-cd get application "$app" -o jsonpath='{.spec.destination.namespace}')
  dir=$OUT/$app
  mkdir -p "$dir"
  k -n argo-cd get application "$app" -o yaml >"$dir/application.yml"
  k -n "$namespace" get all,pvc,externalsecrets.external-secrets.io -o wide >"$dir/resources.txt" 2>&1 || true
  k -n "$namespace" get events --sort-by=.lastTimestamp >"$dir/events.txt" 2>&1 || true

  echo "  Unhealthy resources:"
  k -n argo-cd get application "$app" -o json | jq -r '
    .status.resources[]? | select(.health.status? and .health.status != "Healthy")
    | "    \(.kind)/\(.name): \(.health.status) \(.health.message // "")"'
  echo "  Recent warnings:"
  k -n "$namespace" get events --field-selector type=Warning -o json 2>/dev/null |
    jq -r '.items | sort_by(.lastTimestamp) | .[-10:][] | "    \(.involvedObject.kind)/\(.involvedObject.name): \(.message)"' || true
  # Charts label pods with their release, which matches the app name; fall
  # back to the whole namespace for apps that do not.
  pods=$(k -n "$namespace" get pods -l "app.kubernetes.io/instance=$app" -o json)
  if [[ $(jq '.items | length' <<<"$pods") == 0 ]]; then
    pods=$(k -n "$namespace" get pods -o json)
  fi
  for pod in $(jq -r '.items[] | select(.status.phase == "Pending" or any(.status.containerStatuses[]?; .ready | not)) | .metadata.name' <<<"$pods"); do
    k -n "$namespace" describe pod "$pod" >"$dir/pod-$pod.txt" 2>&1 || true
    k -n "$namespace" logs "$pod" --all-containers --tail=200 >"$dir/logs-$pod.txt" 2>&1 || true
    echo "  Last log lines of pod $pod:"
    tail -n 20 "$dir/logs-$pod.txt" | sed 's/^/    /'
  done
}

cmd_test() {
  local apps=() app deps=() changed
  if [[ ${1:-} == --changed ]]; then
    changed=$(cmd_changed "${2:?usage: staging.sh test --changed BASE_REF}" | sort -u)
    if [[ -z $changed ]]; then
      echo "No deployable apps selected."
      return
    fi
    mapfile -t apps <<<"$changed"
  else
    apps=("$@")
  fi
  ((${#apps[@]} > 0)) || die "usage: staging.sh test APP... | --changed BASE_REF"

  # Argo CD pulls the revision from GitHub, so local commits must be pushed.
  if [[ $WORKTREE != 1 && -z ${CI:-} && $REPO_URL == "$PROD_REPO_URL" ]] && ! git branch -r --contains "$REVISION" | grep -q .; then
    die "commit $REVISION is not on GitHub yet; push it first (Argo CD in staging pulls from GitHub)"
  fi

  for app in "${apps[@]}"; do
    [[ -z ${SKIP[$app]:-} ]] || die "$app is an app-of-apps; stage its child apps instead"
    # Apps with CloudNativePG databases need the operator first.
    if [[ -z ${RENDER_ONLY[$app]:-} ]] &&
      app_inputs "$(manifest_for "$app")" | sed 's#/$##' | xargs grep -rlq 'postgresql.cnpg.io' 2>/dev/null; then
      deps=(cnpg)
    fi
  done

  start_platform
  # Deploy dependencies with the apps. Argo CD retries a sync that needs CRDs
  # or webhooks a dependency has not installed yet.
  deploy_apps monitoring-crds "${deps[@]}" "${apps[@]}"
}

cmd_down() { k3d cluster delete "$CLUSTER"; }

case ${1:-} in
up | test | changed | down)
  command=$1
  shift
  "cmd_$command" "$@"
  ;;
*)
  sed -n '2,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//'
  exit 2
  ;;
esac
