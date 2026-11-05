#!/usr/bin/env bash
# Copy the shared FlexNet-API test vectors from the analysis repo into FluxNet
# and record where they came from (FluxNet stays self-contained, ADR-0012).
#
# Usage: test/vectors/sync-flexapi-vectors.sh <path to the analysis repo>
# Writes test/vectors/flexapi-vectors.json and flexapi-vectors.source.
set -euo pipefail

src_repo=${1:?usage: sync-flexapi-vectors.sh <analysis repo>}
rel=doc/data/flexapi-vectors.json
here=$(cd "$(dirname "$0")" && pwd)

[ -f "$src_repo/$rel" ] || { echo "no $rel in $src_repo" >&2; exit 2; }
if [ -n "$(git -C "$src_repo" status --porcelain -- "$rel")" ]; then
  echo "warning: $rel has uncommitted changes in $src_repo" >&2
fi
commit=$(git -C "$src_repo" log -1 --format=%H -- "$rel")

cp "$src_repo/$rel" "$here/flexapi-vectors.json"
sha=$(shasum -a 256 "$here/flexapi-vectors.json" | cut -d' ' -f1)
count=$(python3 -I -c 'import json,sys; print(len(json.load(open(sys.argv[1]))["vectors"]))' "$here/flexapi-vectors.json")

cat > "$here/flexapi-vectors.source" <<SRC
# Provenance of flexapi-vectors.json (written by sync-flexapi-vectors.sh; do not edit)
source_repo: flexnet32 analysis repo
source_path: $rel
source_commit: $commit
sha256: $sha
vectors: $count
schema_doc: doc/data/flexapi-vectors.md (in the analysis repo)
SRC
echo "synced $count vectors from $commit (sha256 $sha)"
