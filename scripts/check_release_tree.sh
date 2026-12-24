#!/usr/bin/env bash
# Stops with exit code 1 unless the binaries can be traced to a version tag:
# no changed or new files, and HEAD has the tag v<version in pubspec.yaml>.
#
# build.sh runs it. By hand, in the root of the repository:
#   bash scripts/check_release_tree.sh
set -e

version="$(awk '/^version:/ { print $2; exit }' pubspec.yaml)"

changes="$(git status --porcelain --untracked-files=normal)"
if [ -n "$changes" ]; then
  echo "ERROR: the working tree is not clean:" >&2
  echo "$changes" >&2
  echo "Commit or remove these files. For a build for your own use: ./build.sh build-macos --local" >&2
  exit 1
fi

tags="$(git tag --points-at HEAD)"
if ! grep -Fxq "v$version" <<<"$tags"; then
  echo "ERROR: this commit has no tag v$version, the version in pubspec.yaml." >&2
  echo "Tags of this commit: ${tags:-none}" >&2
  echo "See RELEASING.md. For a build for your own use: ./build.sh build-macos --local" >&2
  exit 1
fi
