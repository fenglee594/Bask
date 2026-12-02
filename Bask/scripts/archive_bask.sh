#!/bin/sh

set -eu

project_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)

python3 "$project_dir/scripts/sync_facebook_from_feishu.py" --project Bask --project-dir "$project_dir"

exec xcodebuild -workspace "$project_dir/Bask.xcworkspace" -scheme Bask \
    -destination 'generic/platform=iOS' archive "$@"
