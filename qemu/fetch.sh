#!/bin/bash
# Downloads everything in sources.list to .work/downloads and checks it.
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p .work/downloads
failed=0
while read -r name _ checksum address; do
    [[ -n $name && $name != \#* ]] || continue
    file=.work/downloads/${address##*/}
    if [ ! -f "$file" ]; then
        echo "$name: $address"
        curl -fsSL --retry 3 -o "$file.part" "$address" && mv "$file.part" "$file" || { failed=1; continue; }
    fi
    echo "$checksum  $file" | shasum -a 256 -c --quiet - || { failed=1; rm "$file"; }
done < sources.list
[ $failed = 0 ] || { echo "not everything could be downloaded" >&2; exit 1; }
