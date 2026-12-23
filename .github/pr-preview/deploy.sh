#!/usr/bin/env bash
# Copies a pull request's files into pr-<number>/ on the gh-pages branch and
# keeps previews.json (the list behind the index page) up to date.
#
# The PR's files are treated as data: copied, never run.
#
# Required env: PR_NUMBER, PAGES_REMOTE, TEMPLATE_DIR, WORK_DIR
# Open PRs also need PR_DIR. Optional: PR_SHA, PR_TITLE, PR_AUTHOR, PR_URL,
# PR_STATE (open | closed | merged), PAGES_BRANCH, MAX_MB.
set -euo pipefail

: "${PR_NUMBER:?}" "${PAGES_REMOTE:?}" "${TEMPLATE_DIR:?}" "${WORK_DIR:?}"
PAGES_BRANCH=${PAGES_BRANCH:-gh-pages}
PR_STATE=${PR_STATE:-open}
MAX_MB=${MAX_MB:-50}

if ! [[ "$PR_NUMBER" =~ ^[0-9]+$ ]]; then
  echo "PR_NUMBER must be a number" >&2
  exit 1
fi

rm -rf "$WORK_DIR"
mkdir -p "$WORK_DIR"
stage="$WORK_DIR/stage"
pages="$WORK_DIR/pages"

if [[ "$PR_STATE" == "open" ]]; then
  : "${PR_DIR:?}"
  mkdir -p "$stage"
  # No symlinks (they could point at files on the runner), no git internals,
  # no workflows.
  cp -a "$PR_DIR"/. "$stage"/
  rm -rf "$stage/.git" "$stage/.github"
  find "$stage" -type l -delete
  printf '%s' "${PR_SHA:-}" > "$stage/.pr-preview-sha"

  size_mb=$(du -sm "$stage" | cut -f1)
  if (( size_mb > MAX_MB )); then
    echo "::error::This PR is ${size_mb} MB, previews are capped at ${MAX_MB} MB." >&2
    exit 1
  fi
fi

for attempt in 1 2 3 4 5; do
  rm -rf "$pages"
  if git ls-remote --exit-code --heads "$PAGES_REMOTE" "$PAGES_BRANCH" > /dev/null 2>&1; then
    git clone --quiet --depth 1 --branch "$PAGES_BRANCH" "$PAGES_REMOTE" "$pages"
  else
    git init --quiet "$pages"
    git -C "$pages" checkout --quiet --orphan "$PAGES_BRANCH"
    git -C "$pages" remote add origin "$PAGES_REMOTE"
  fi

  if [[ "$PR_STATE" == "open" ]]; then
    rm -rf "$pages/pr-$PR_NUMBER"
    mkdir -p "$pages/pr-$PR_NUMBER"
    cp -a "$stage"/. "$pages/pr-$PR_NUMBER"/
  fi

  # Serve files as they are, and keep Vercel from building this branch.
  touch "$pages/.nojekyll"
  cp "$TEMPLATE_DIR/index.html" "$pages/index.html"
  printf '{ "git": { "deploymentEnabled": false } }\n' > "$pages/vercel.json"

  [[ -s "$pages/previews.json" ]] || echo '{}' > "$pages/previews.json"
  jq --arg n "$PR_NUMBER" --arg title "${PR_TITLE:-}" --arg author "${PR_AUTHOR:-}" \
     --arg url "${PR_URL:-}" --arg sha "${PR_SHA:-}" --arg state "$PR_STATE" \
     --arg now "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '
       if $state == "open" or has($n) then
         .[$n] = ((.[$n] // {}) + {
           number: ($n | tonumber), title: $title, author: $author,
           url: $url, state: $state
         } + (if $state == "open" then { sha: $sha, updated: $now } else {} end))
       else . end
     ' "$pages/previews.json" > "$pages/previews.json.tmp"
  mv "$pages/previews.json.tmp" "$pages/previews.json"

  git -C "$pages" add --all
  if git -C "$pages" diff --cached --quiet; then
    echo "Nothing changed, gh-pages is already up to date."
    exit 0
  fi
  git -C "$pages" -c user.name="github-actions[bot]" \
    -c user.email="41898282+github-actions[bot]@users.noreply.github.com" \
    commit --quiet -m "Preview for #$PR_NUMBER ($PR_STATE)"

  # Never force push: if another PR got there first, start over on top of it.
  if git -C "$pages" push --quiet origin "$PAGES_BRANCH"; then
    echo "Published pr-$PR_NUMBER/ to $PAGES_BRANCH."
    exit 0
  fi
  echo "Push was rejected (attempt $attempt), retrying."
  sleep $(( attempt * 2 ))
done

echo "::error::Could not push to $PAGES_BRANCH after 5 attempts." >&2
exit 1
