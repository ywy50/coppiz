#!/usr/bin/env bash
# Use only after release.py verify in the isolated publication job.
set -euo pipefail
tag=$GITHUB_REF_NAME
[[ $GITHUB_EVENT_NAME == push && $GITHUB_REF == "refs/tags/$tag" ]]
[[ $tag =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]
head=$(git rev-parse HEAD)
[[ $head == "$GITHUB_SHA" && $head == "$(git rev-parse "refs/tags/$tag^{commit}")" ]]
local_tag=$(git rev-parse "refs/tags/$tag")
remote_tag=$(gh api "repos/$GITHUB_REPOSITORY/git/ref/tags/$tag" --jq .object.sha)
if [[ $local_tag != "$remote_tag" ]]; then
    echo "The remote tag changed during the build." >&2
    exit 1
fi
gh release create "$tag" --verify-tag --repo "$GITHUB_REPOSITORY" \
    --title "coppiz $tag" --notes-file "$RUNNER_TEMP/notes.md" "$RUNNER_TEMP/artifacts/"*
