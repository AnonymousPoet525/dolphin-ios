#!/bin/bash
# Verifies that the checked-out tree is upstream DolphiniOS v5.0.0b6 plus exactly the verified
# 13-file Skylander patch, and nothing else outside this CI scaffolding.
set -euo pipefail

BASE_COMMIT="7cac54161659421ed95c2cd1c0b0746539a4cd38"
PATCH=".github/skylander-test-build/skylander-sky-loading-fix.patch"
EXPECTED_PATCH_SHA256="488c7a04d338908c2d08c5694780001b8cfc56391f6e76be20b862e56cf5bc1f"

actual_sha=$(shasum -a 256 "$PATCH" | cut -d' ' -f1)
if [ "$actual_sha" != "$EXPECTED_PATCH_SHA256" ]; then
  echo "::error::Patch file hash is $actual_sha, expected $EXPECTED_PATCH_SHA256"
  exit 1
fi
echo "Patch file SHA-256 OK: $actual_sha"

if ! git cat-file -e "${BASE_COMMIT}^{commit}" 2>/dev/null; then
  git fetch --no-tags --depth=1 origin "$BASE_COMMIT"
fi
if ! git merge-base --is-ancestor "$BASE_COMMIT" HEAD; then
  echo "::error::HEAD is not based on upstream v5.0.0b6 ($BASE_COMMIT)"
  exit 1
fi
echo "Base commit OK: $BASE_COMMIT is an ancestor of $(git rev-parse HEAD)"

# The set of changed files must be exactly the patch's files (CI scaffolding excluded).
expected_files=$(awk '/^diff --git /{print substr($3, 3)}' "$PATCH" | sort)
changed_files=$(git diff --name-only "$BASE_COMMIT" HEAD -- . \
  ':(exclude).github/workflows/skylander-ios-test-build.yml' \
  ':(exclude).github/skylander-test-build' | sort)
if [ "$expected_files" != "$changed_files" ]; then
  echo "::error::Changed files differ from the verified patch"
  diff <(echo "$expected_files") <(echo "$changed_files") || true
  exit 1
fi
echo "Changed files OK: $(echo "$changed_files" | wc -l | tr -d ' ') files, same as the patch"

# Every file must be byte-identical to the patch's post-image (full 40-character blob IDs).
status=0
while read -r file blob; do
  got=$(git rev-parse "HEAD:$file")
  if [ "$got" != "$blob" ]; then
    echo "::error::$file is $got, patch expects $blob"
    status=1
  else
    echo "  OK $file"
  fi
done < <(awk '/^diff --git /{f = substr($3, 3)} /^index /{split($2, h, /\.\./); print f, h[2]}' "$PATCH")
exit $status
