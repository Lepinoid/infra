#!/usr/bin/env bash
set -euo pipefail

repo_root=$(git rev-parse --show-toplevel)
push_script="$repo_root/ci/lib/world-bundle-push.sh"
real_git=$(command -v git)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

digest=sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
version=2026.12.01-abcde
source_sha=0123456789012345678901234567890123456789
fingerprint=abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789
runtime_sha=abcdef0123456789abcdef0123456789abcdef01

mkdir -p "$work/bin"
cat > "$work/bin/kubectl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
[[ ${1:-} == kustomize ]]
grep -qF "  version: \"$EXPECTED_VERSION\"" lepinoid/world-versions.yaml
printf 'validated\n' >> "$KUSTOMIZE_LOG"
EOF
chmod +x "$work/bin/kubectl"

cat > "$work/bin/git" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
is_push=false
for arg in "$@"; do
  if [[ $arg == push ]]; then is_push=true; fi
done

if [[ $is_push == true ]]; then
  races=$(cat "$RACE_COUNT")
  if [[ $RACE_MODE == always || $races == 0 ]]; then
    races=$((races + 1))
    "$REAL_GIT" -C "$RACER_REPO" fetch --quiet origin main
    printf 'concurrent main update %s\n' "$races" > "$RACER_REPO/racing-$races.txt"
    "$REAL_GIT" -C "$RACER_REPO" add "racing-$races.txt"
    "$REAL_GIT" -C "$RACER_REPO" -c user.name=Race -c user.email=race@example.test \
      commit --quiet -m "concurrent main update $races"
    "$REAL_GIT" -C "$RACER_REPO" push --quiet origin main
    printf '%s\n' "$races" > "$RACE_COUNT"
  fi
fi

exec "$REAL_GIT" "$@"
EOF
chmod +x "$work/bin/git"

setup_scenario() {
  local name=$1
  local scenario="$work/$name"
  mkdir -p "$scenario"
  local bare="$scenario/remote.git"
  local seed="$scenario/seed"
  local local_repo="$scenario/local"
  local racer="$scenario/racer"

  "$real_git" init --quiet --bare --initial-branch=main "$bare"
  "$real_git" clone --quiet "$bare" "$seed"
  mkdir -p "$seed/lepinoid"
  cat > "$seed/lepinoid/world-versions.yaml" <<'EOF'
apiVersion: v1
kind: ConfigMap
metadata:
  name: lepinoid-runtime-worlds
data:
  digest: "sha256:old"
  version: "2026.01.01-aaaaa"
  gitCommitSha: "1111111111111111111111111111111111111111"
EOF
  cat > "$seed/lepinoid/deployment.yaml" <<'EOF'
apiVersion: apps/v1
kind: Deployment
spec:
  template:
    metadata:
      annotations:
        lepinoid.dev/world-bundle-digest: "old"
    spec:
      containers:
        - image: ghcr.io/lepinoid/lepinoid:old-runtime
EOF
  cat > "$seed/lepinoid/velocity.yaml" <<'EOF'
apiVersion: apps/v1
kind: Deployment
spec:
  template:
    metadata:
      annotations:
        lepinoid.dev/world-bundle-digest: "old"
    spec:
      containers:
        - image: ghcr.io/lepinoid/lepinoid:old-velocity
EOF
  cat > "$seed/lepinoid/runtime-version.yaml" <<'EOF'
data:
  source-sha: "1111111111111111111111111111111111111111"
EOF
  "$real_git" -C "$seed" add lepinoid
  "$real_git" -C "$seed" -c user.name=Seed -c user.email=seed@example.test \
    commit --quiet -m "seed desired state"
  "$real_git" -C "$seed" push --quiet origin main
  "$real_git" clone --quiet "$bare" "$local_repo"
  "$real_git" -C "$local_repo" config user.name "Local"
  "$real_git" -C "$local_repo" config user.email local@example.test
  "$real_git" clone --quiet "$bare" "$racer"
  "$real_git" -C "$racer" config user.name "Race"
  "$real_git" -C "$racer" config user.email race@example.test

  cat > "$scenario/desired.json" <<EOF
{"digest":"$digest","version":"$version","gitCommitSha":"$source_sha","poolFingerprint":"$fingerprint","importerSha":"$runtime_sha"}
EOF
  printf '0\n' > "$scenario/race-count"
  : > "$scenario/kustomize.log"

  printf -v "$name" '%s' "$scenario"
}

run_push() {
  local scenario=$1 mode=$2
  (
    cd "$scenario/local"
    PATH="$work/bin:$PATH" \
      REAL_GIT="$real_git" \
      RACER_REPO="$scenario/racer" \
      RACE_COUNT="$scenario/race-count" \
      RACE_MODE="$mode" \
      KUSTOMIZE_LOG="$scenario/kustomize.log" \
      EXPECTED_VERSION="$version" \
      DESIRED="$scenario/desired.json" \
      PUSH_TOKEN=test-token \
      REPOSITORY=Lepinoid/infra \
      PUSH_URL="$scenario/remote.git" \
      bash "$push_script"
  )
}

setup_scenario success
if ! run_push "$success" once; then
  echo "expected push to succeed after one non-fast-forward recovery" >&2
  exit 1
fi
[[ $(cat "$success/race-count") == 1 ]]
[[ $(wc -l < "$success/kustomize.log") -eq 2 ]]
success_head=$("$real_git" --git-dir="$success/remote.git" rev-parse refs/heads/main)
race_head=$("$real_git" -C "$success/racer" rev-parse HEAD)
[[ $("$real_git" --git-dir="$success/remote.git" show -s --format=%P "$success_head") == "$race_head" ]]
[[ $("$real_git" --git-dir="$success/remote.git" show "$success_head:racing-1.txt") == "concurrent main update 1" ]]
grep -qF "  version: \"$version\"" < <("$real_git" --git-dir="$success/remote.git" show "$success_head:lepinoid/world-versions.yaml")
grep -qF "  source-sha: \"$runtime_sha\"" < <("$real_git" --git-dir="$success/remote.git" show "$success_head:lepinoid/runtime-version.yaml")
grep -qF "image: ghcr.io/lepinoid/lepinoid:${runtime_sha:0:7}" \
  < <("$real_git" --git-dir="$success/remote.git" show "$success_head:lepinoid/deployment.yaml")

setup_scenario exhausted
if run_push "$exhausted" always; then
  echo "expected push to fail after exhausting the retry limit" >&2
  exit 1
fi
[[ $(cat "$exhausted/race-count") == 4 ]]
[[ $(wc -l < "$exhausted/kustomize.log") -eq 4 ]]
exhausted_head=$("$real_git" --git-dir="$exhausted/remote.git" rev-parse refs/heads/main)
[[ $("$real_git" -C "$exhausted/racer" rev-parse HEAD) == "$exhausted_head" ]]
for attempt in 1 2 3 4; do
  "$real_git" --git-dir="$exhausted/remote.git" cat-file -e "$exhausted_head:racing-$attempt.txt"
done

echo "all world-bundle push retry tests passed"
