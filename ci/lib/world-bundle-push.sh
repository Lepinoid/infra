#!/usr/bin/env bash
set -euo pipefail

: "${DESIRED:?DESIRED must point to the desired bundle JSON}"
: "${PUSH_TOKEN:?PUSH_TOKEN is required to push desired state}"
: "${REPOSITORY:?REPOSITORY must be set to owner/repo}"

source "$(dirname "${BASH_SOURCE[0]}")/world-desired-state.sh"

push_url=${PUSH_URL:-https://github.com/${REPOSITORY}.git}
max_retries=3
retries=0

digest=$(jq -er .digest "$DESIRED")
version=$(jq -er .version "$DESIRED")
sha=$(jq -er .gitCommitSha "$DESIRED")
fingerprint=$(jq -er .poolFingerprint "$DESIRED")
runtime=$(jq -er .importerSha "$DESIRED")

while :; do
  # The reset below discards the rejected commit; rebuild from the immutable input to preserve its desired state.
  world_desired_update "$digest" "$version" "$sha" "$PWD" "$fingerprint" "$runtime"
  kubectl kustomize . >/dev/null
  git config user.name "github-actions[bot]"
  git config user.email "github-actions[bot]@users.noreply.github.com"
  git add lepinoid/world-versions.yaml lepinoid/deployment.yaml
  if [[ -f lepinoid/velocity.yaml ]]; then git add lepinoid/velocity.yaml; fi
  git add lepinoid/runtime-version.yaml
  if git diff --cached --quiet; then
    echo "Desired world bundle state is already current."
    exit 0
  fi
  git commit -m "chore(lepinoid): update world bundle to $version"

  if push_output=$(git -c \
    "http.https://github.com/.extraheader=AUTHORIZATION: basic $(printf 'x-access-token:%s' "$PUSH_TOKEN" | base64 -w0)" \
    push "$push_url" HEAD:main 2>&1); then
    printf '%s\n' "$push_output"
    exit 0
  else
    push_status=$?
  fi

  printf '%s\n' "$push_output" >&2
  if ! grep -Eiq '(\[rejected\].*(fetch first|non-fast-forward)|non-fast-forward|fetch first)' <<< "$push_output"; then
    echo "Push failed for a reason other than a non-fast-forward rejection; not retrying." >&2
    exit "$push_status"
  fi

  if (( retries >= max_retries )); then
    echo "Push retry limit ($max_retries) exhausted after $((retries + 1)) attempts." >&2
    exit 1
  fi

  retries=$((retries + 1))
  echo "Push was rejected because main advanced; reapplying desired state after fetching main (retry $retries/$max_retries)." >&2
  git fetch origin main
  git reset --hard FETCH_HEAD
done
