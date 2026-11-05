#!/usr/bin/env bash
# Install an exported FlexNet-API vector set as test/vectors/flexapi-vectors.json
# and record which one it is (FluxNet stays self-contained, ADR-0012). The export
# is a plain data file (bytes, field meanings, grade measured/derived/inferred);
# where it comes from is not part of this tree.
#
# Usage: test/vectors/sync-flexapi-vectors.sh <exported vectors .json>
#        (or set FLEXAPI_VECTORS_EXPORT to its path)
# Writes test/vectors/flexapi-vectors.json and flexapi-vectors.source.
set -euo pipefail

src=${1:-${FLEXAPI_VECTORS_EXPORT:-}}
[ -n "$src" ] || { echo "usage: sync-flexapi-vectors.sh <exported vectors .json>" >&2; exit 2; }
[ -f "$src" ] || { echo "no such file: $src" >&2; exit 2; }
here=$(cd "$(dirname "$0")" && pwd)

read -r schema count grades < <(python3 -I -c '
import json, sys
d = json.load(open(sys.argv[1]))
g = sorted({v["provenance"]["grade"] for v in d["vectors"]})
print(d["schema"], len(d["vectors"]), ",".join(g))' "$src")

cp "$src" "$here/flexapi-vectors.json"
sha=$(shasum -a 256 "$here/flexapi-vectors.json" | cut -d' ' -f1)

cat > "$here/flexapi-vectors.source" <<SRC
# flexapi-vectors.json: the exported FlexNet-API vector set (written by
# sync-flexapi-vectors.sh; do not edit)
set: exported vector set, schema $schema
sha256: $sha
vectors: $count
grades: $grades
SRC
echo "installed $count vectors (schema $schema, sha256 $sha)"
