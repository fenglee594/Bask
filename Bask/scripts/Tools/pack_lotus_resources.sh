#!/bin/sh
set -eu

project_dir="$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)"
mode=${1:-pack}
source_dir=${2:-"$project_dir/WebResources"}
bundle="$project_dir/LotusResources.bundle"
key_file="$project_dir/Lotus/LotusVinyasaResourceKeys.swift"

case "$mode" in
    pack|verify) ;;
    *) printf '%s\n' 'Usage: pack_lotus_resources.sh [pack|verify] [source-directory]' >&2; exit 2 ;;
esac

scratch="$(mktemp -d "${TMPDIR:-/tmp}/lotus-resource-tool.XXXXXXXX")"
key_stage=
trap 'rm -rf "$scratch"; if [ -n "$key_stage" ]; then rm -f "$key_stage"; fi' EXIT

if [ ! -f "$key_file" ]; then
    if [ -e "$bundle" ] || [ "$mode" = verify ]; then
        printf '%s\n' 'Missing LotusVinyasaResourceKeys.swift. Restore the key source before rebuilding this bundle.' >&2
        exit 1
    fi
    key="$(openssl rand -base64 32)"
    key_stage="$(mktemp "$project_dir/Lotus/.LotusVinyasaResourceKeys.XXXXXXXX")"
    cat > "$key_stage" <<EOF
// Keep this file with the matching LotusResources.bundle.
import CryptoKit
import Foundation

enum LotusVinyasaResourceKeys {
    static let matMasterKey = SymmetricKey(data: Data(base64Encoded: "$key")!)
}
EOF
    ln "$key_stage" "$key_file" 2>/dev/null || [ -f "$key_file" ]
fi

xcrun --sdk macosx swiftc -O -parse-as-library \
    "$project_dir/Lotus/LotusVinyasaResourceFormat.swift" "$key_file" \
    "$project_dir/Tools/LotusResourcePacker.swift" -o "$scratch/packer"
"$scratch/packer" "$mode" "$source_dir" "$bundle"
