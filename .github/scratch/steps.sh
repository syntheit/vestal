#!/usr/bin/env bash
for name in starter-homelab starter-focus starter-developer; do
  sample="$PWD/Resources/samples/$name"; echo "== $1 $name"
  scripts/sandbox.sh env PATH="$PATH" ${PROFILE:+PROFILE=1} "$PWD/dist/Vestal.app/Contents/MacOS/vestal" bench-render --steps --config "$sample/config.json" --data "$sample/data" \
    --at "$(jq -r .at "$sample/sample.json")" --size "$(jq -r '.size | join("x")' "$sample/sample.json")"
  [ -z "${PROFILE:-}" ] || break
done
