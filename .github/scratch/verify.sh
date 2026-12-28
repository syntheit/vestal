#!/usr/bin/env bash
# verify.sh NAME: the four samples; prints the result, exits with the number that failed
set -u
failed=0
export RUNNER_TEMP=${RUNNER_TEMP:-/tmp}
for name in dashboard-default dashboard-full starter-homelab starter-focus; do
  sample="$PWD/Resources/samples/$name" other="$RUNNER_TEMP/other/$name" pictures="$RUNNER_TEMP/pictures/$1/$name"
  mkdir -p "$other" "$pictures"
  cp "$sample"/data/* "$other"
  for file in "$other"/*.json; do
    jq 'walk(if type == "array" and length > 1 then .[1:] | reverse else . end)' "$file" > "$RUNNER_TEMP/other.json"
    cp "$RUNNER_TEMP/other.json" "$file"
  done
  echo null > "$other/media.json"
  echo "== $1 $name"
  scripts/sandbox.sh env PICTURES="$pictures" ${WINDOW:+WINDOW=$WINDOW} "$PWD/dist/Vestal.app/Contents/MacOS/vestal" bench-render --poll 5 --other "$other" --verify \
    --config "$sample/config.json" --data "$sample/data" --at "$(jq -r .at "$sample/sample.json")" --size "$(jq -r '.size | join("x")' "$sample/sample.json")" || failed=$((failed + 1))
done
echo "== $1: $failed of 4 failed"
exit "$failed"
