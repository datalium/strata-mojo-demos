#!/usr/bin/env bash
# Prints the directory of the strata-mojo engine the demos build against, fetching it first if needed.
#
# - STRATA_MOJO_PATH set: that checkout, as it is. For trying the demos against an unreleased
#   change in the engine. Don't commit anything that depends on it.
# - Otherwise: the tag pixi.toml pins (STRATA_MOJO_VERSION), cloned once into .strata-mojo/<tag>.
#   It is cloned from STRATA_MOJO_REPO if set, else from ../strata-mojo-preview if that checkout
#   is beside this repo, else from GitHub.
set -euo pipefail
cd "$(dirname "$0")/.."

if [ -n "${STRATA_MOJO_PATH:-}" ]; then
  if [ ! -d "$STRATA_MOJO_PATH/strata" ]; then
    echo "STRATA_MOJO_PATH ($STRATA_MOJO_PATH) has no strata/ package" >&2
    exit 1
  fi
  cd "$STRATA_MOJO_PATH" && pwd
  exit 0
fi

version="${STRATA_MOJO_VERSION:?STRATA_MOJO_VERSION is set in pixi.toml: run this through pixi}"
target=".strata-mojo/$version"

if [ ! -d "$target/strata" ]; then
  source="${STRATA_MOJO_REPO:-}"
  if [ -z "$source" ]; then
    if [ -d ../strata-mojo-preview/.git ]; then
      source="file://$(cd ../strata-mojo-preview && pwd)"
    else
      source="https://github.com/datalium/strata-mojo-preview.git"
    fi
  fi
  echo "Fetching strata-mojo $version from $source" >&2
  mkdir -p .strata-mojo
  rm -rf "$target.partial"
  if ! git -c advice.detachedHead=false clone --quiet --depth 1 --branch "$version" "$source" "$target.partial" >&2; then
    rm -rf "$target.partial"
    echo "Couldn't clone tag $version from $source. In a local checkout, run git fetch --tags first." >&2
    exit 1
  fi
  mv "$target.partial" "$target"
fi

cd "$target" && pwd
