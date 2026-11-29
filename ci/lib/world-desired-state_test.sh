#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
source ./world-desired-state.sh

tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
digest=sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
version=2026.09.10-abcde
sha=0123456789012345678901234567890123456789
runtime_sha=abcdef0123456789abcdef0123456789abcdef01

cat > "$tmp/deployment.yaml" <<'EOF'
apiVersion: apps/v1
kind: Deployment
spec:
  template:
    metadata:
      annotations:
        lepinoid.dev/world-bundle-digest: "old"
        other: "keep"
    spec: {}
EOF
world_desired_set_annotation "$digest" "$tmp/deployment.yaml"
before=$(sha256sum "$tmp/deployment.yaml")
world_desired_set_annotation "$digest" "$tmp/deployment.yaml"
! world_desired_set_annotation sha256:bad "$tmp/deployment.yaml"
sed 's/^        other:/        lepinoid.dev\/world-bundle-digest: "duplicate"\n        other:/' "$tmp/deployment.yaml" > "$tmp/duplicate.yaml"
! world_desired_set_annotation "$digest" "$tmp/duplicate.yaml"
cat > "$tmp/no-annotations.yaml" <<'EOF'
spec:
  template:
    metadata:
      labels: {app: test}
    spec: {}
EOF
world_desired_set_annotation "$digest" "$tmp/no-annotations.yaml"
grep -qxF "        lepinoid.dev/world-bundle-digest: \"$digest\"" "$tmp/no-annotations.yaml"

# Real-file-structure fixture: mirror of the actual lepinoid/deployment.yaml nesting
# (2-space template, 4-space metadata, 6-space annotations, 8-space key) with a
# comment inside the annotations block and a trailing labels block. Asserts the
# annotation VALUE is actually replaced and the digest appears nowhere stale.
cat > "$tmp/real.yaml" <<'EOF'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: lepinoid
spec:
  replicas: 1
  strategy:
    type: Recreate
  template:
    metadata:
      annotations:
        # world-bundle.yml / update-world-versions.yml が desired digest で更新する。
        # この annotation 変更が Pod template を変えるため rollout が発生する。
        lepinoid.dev/world-bundle-digest: ""
      labels:
        app: lepinoid
    spec:
      imagePullSecrets:
        - name: ghcr-pull-secret
EOF
world_desired_set_annotation "$digest" "$tmp/real.yaml"
grep -qxF "        lepinoid.dev/world-bundle-digest: \"$digest\"" "$tmp/real.yaml"
test "$(grep -c 'lepinoid.dev/world-bundle-digest:' "$tmp/real.yaml")" -eq 1
# rerunning is idempotent: byte-identical after a second update
before=$(sha256sum "$tmp/real.yaml")
world_desired_set_annotation "$digest" "$tmp/real.yaml"
printf '%s\n' "$before" | awk '{print $1}' > "$tmp/b1"; sha256sum "$tmp/real.yaml" | awk '{print $1}' > "$tmp/b2"
cmp "$tmp/b1" "$tmp/b2"
# existing annotation with a stale value is replaced, not left
test "$(grep -c 'old' "$tmp/real.yaml")" -eq 0

world_desired_write_configmap "$digest" "$version" "$sha" "$tmp/world.yaml"
printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: lepinoid-runtime-worlds\ndata:\n  digest: "%s"\n  version: "%s"\n  gitCommitSha: "%s"\n' "$digest" "$version" "$sha" > "$tmp/expected.yaml"
cmp "$tmp/world.yaml" "$tmp/expected.yaml"
world_desired_write_configmap "$digest" '' '' "$tmp/initial.yaml"
fingerprint=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
world_desired_write_configmap "$digest" "$version" "$sha" "$tmp/runtime.yaml" "$fingerprint" "$runtime_sha"
grep -qxF "  pool-fingerprint: \"$fingerprint\"" "$tmp/runtime.yaml"
grep -qxF "  importerSha: \"$runtime_sha\"" "$tmp/runtime.yaml"
mkdir -p "$tmp/repo/lepinoid"
cp "$tmp/real.yaml" "$tmp/repo/lepinoid/deployment.yaml"
cp "$tmp/no-annotations.yaml" "$tmp/repo/lepinoid/velocity.yaml"
cat >> "$tmp/repo/lepinoid/deployment.yaml" <<'EOF'
      initContainers:
        - image: ghcr.io/lepinoid/plugin-updater:keep
        - image: ghcr.io/lepinoid/lepinoid:old-runtime
      containers:
        - image: ghcr.io/lepinoid/lepinoid:old-runtime
          env:
            - {name: LEPINOID_RESOURCE_PACK_BASE_URL, value: "https://pack-dev.lepinoid.net"}
EOF
cat >> "$tmp/repo/lepinoid/velocity.yaml" <<'EOF'
      containers:
        - image: ghcr.io/lepinoid/lepinoid:old-velocity
EOF
printf 'data:\n  source-sha: "old"\n' > "$tmp/repo/lepinoid/runtime-version.yaml"
world_desired_update "$digest" "$version" "$sha" "$tmp/repo" "$fingerprint" "$runtime_sha"
cmp "$tmp/runtime.yaml" "$tmp/repo/lepinoid/world-versions.yaml"
grep -qxF "        lepinoid.dev/world-bundle-digest: \"$digest\"" "$tmp/repo/lepinoid/velocity.yaml"
test "$(grep -c "image: ghcr.io/lepinoid/lepinoid:${runtime_sha:0:7}$" "$tmp/repo/lepinoid/deployment.yaml")" -eq 2
grep -q 'image: ghcr.io/lepinoid/plugin-updater:keep' "$tmp/repo/lepinoid/deployment.yaml"
# required pack distribution: the base URL survives an image/world update unchanged, and the legacy optional URL never reappears
grep -qxF '            - {name: LEPINOID_RESOURCE_PACK_BASE_URL, value: "https://pack-dev.lepinoid.net"}' "$tmp/repo/lepinoid/deployment.yaml"
test "$(grep -c 'LEPINOID_RESOURCE_PACK_BASE_URL' "$tmp/repo/lepinoid/deployment.yaml")" -eq 1
test "$(grep -c 'LEPINOID_RESOURCE_PACK_URL' "$tmp/repo/lepinoid/deployment.yaml")" -eq 0
if grep -q 'resourcepack[.]zip' "$tmp/repo/lepinoid/deployment.yaml"; then echo "legacy pack URL reappeared" >&2; exit 1; fi
if grep -q 'runtime=' "$tmp/repo/lepinoid/deployment.yaml"; then echo "runtime query reappeared" >&2; exit 1; fi
# a second update (another runtime version) still leaves the base URL byte-identical
base_line_before=$(grep 'LEPINOID_RESOURCE_PACK_BASE_URL' "$tmp/repo/lepinoid/deployment.yaml")
world_desired_update "$digest" "$version" "$sha" "$tmp/repo" "$fingerprint" 2222222222222222222222222222222222222222
test "$(grep 'LEPINOID_RESOURCE_PACK_BASE_URL' "$tmp/repo/lepinoid/deployment.yaml")" = "$base_line_before"
test "$(grep -c 'LEPINOID_RESOURCE_PACK_URL' "$tmp/repo/lepinoid/deployment.yaml")" -eq 0
grep -q 'image: ghcr.io/lepinoid/lepinoid:2222222$' "$tmp/repo/lepinoid/deployment.yaml"
# a world-only update (same runtime sha, different world digest) leaves it byte-identical as well
digest2=sha256:fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210
world_desired_update "$digest2" 2026.11.30-bbbbb "$sha" "$tmp/repo" "$fingerprint" 2222222222222222222222222222222222222222
grep -qxF "        lepinoid.dev/world-bundle-digest: \"$digest2\"" "$tmp/repo/lepinoid/deployment.yaml"
test "$(grep 'LEPINOID_RESOURCE_PACK_BASE_URL' "$tmp/repo/lepinoid/deployment.yaml")" = "$base_line_before"
test "$(grep -c 'LEPINOID_RESOURCE_PACK_URL' "$tmp/repo/lepinoid/deployment.yaml")" -eq 0
if grep -q 'resourcepack[.]zip\|runtime=' "$tmp/repo/lepinoid/deployment.yaml"; then echo "legacy pack URL reappeared" >&2; exit 1; fi
world_desired_update "$digest" "$version" "$sha" "$tmp/repo" "$fingerprint" "$runtime_sha"
grep -q "image: ghcr.io/lepinoid/lepinoid:${runtime_sha:0:7}-velocity$" "$tmp/repo/lepinoid/velocity.yaml"
grep -qxF "  source-sha: \"$runtime_sha\"" "$tmp/repo/lepinoid/runtime-version.yaml"
if command -v yq >/dev/null; then yq '.' "$tmp/deployment.yaml" >/dev/null; elif command -v python3 >/dev/null && python3 -c 'import yaml' 2>/dev/null; then python3 -c 'import yaml,sys; yaml.safe_load(open(sys.argv[1]))' "$tmp/deployment.yaml"; fi
echo "all world-desired-state tests passed"
