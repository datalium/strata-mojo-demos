#!/usr/bin/env bash
# Runs demos against the pinned strata-mojo engine (scripts/engine.sh).
#
#   pixi run demo                      every demo, in order
#   pixi run demo 04                   one demo, by its number or folder name
#   pixi run demo 01 07                several
#   pixi run demo 09 -- freeze <path>  one demo, with arguments for it
#
# Each demo is one program, demos/NN-name/main.mojo, that checks its own claims and exits non-zero
# when one is false. A demo that takes arguments lists, in its folder's `runs` file, the runs
# `pixi run demo` makes of it when none are given: one line of arguments per run, in order.
#
# Each demo is built, then run, rather than `mojo run`: a demo can end while a thread the engine
# gave up on still runs, and `mojo run` frees the compiled code under it when main returns, which
# crashes the program after its checks passed (Mojo 1.3). A built program exits cleanly.
set -uo pipefail
cd "$(dirname "$0")/.."

engine="$(bash scripts/engine.sh)" || exit 1

names=()
program_args=()
explicit=false
while [ $# -gt 0 ]; do
  if [ "$1" = "--" ]; then
    shift
    program_args=("$@")
    explicit=true
    break
  fi
  names+=("$1")
  shift
done

files=()
if [ ${#names[@]} -gt 0 ]; then
  for arg in "${names[@]}"; do
    name="${arg#demos/}"
    name="${name%/}"
    matches=(demos/"$name"*/main.mojo)
    if [ ${#matches[@]} -ne 1 ] || [ ! -f "${matches[0]}" ]; then
      echo "No single demo matches '$arg'" >&2
      exit 1
    fi
    files+=("${matches[0]}")
  done
else
  files=(demos/[0-9][0-9]-*/main.mojo)
fi

if $explicit && [ ${#files[@]} -ne 1 ]; then
  echo "Arguments after -- go to one demo: name exactly one" >&2
  exit 1
fi

bin="$(mktemp -d)"
trap 'rm -rf "$bin"' EXIT

failed=()
for file in "${files[@]}"; do
  dir="$(dirname "$file")"
  if [ ${#files[@]} -gt 1 ]; then
    echo "=== $dir"
  fi
  program="$bin/$(basename "$dir")"
  if ! mojo build -I "$engine" "$file" -o "$program"; then
    $explicit && exit 1
    failed+=("$dir")
    continue
  fi
  runs=()
  if $explicit; then
    runs=("${program_args[*]}")
  elif [ -f "$dir/runs" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in "" | "#"*) continue ;; esac
      runs+=("$line")
    done < "$dir/runs"
  else
    runs=("")
  fi
  for run in "${runs[@]}"; do
    if $explicit; then
      # One demo, run as asked: exit with its own code (2 for a usage error, say).
      "$program" "${program_args[@]}"
      exit $?
    else
      # shellcheck disable=SC2086 # a runs line is split into arguments on spaces
      "$program" $run || { failed+=("$dir"); break; }
    fi
  done
done

if [ ${#failed[@]} -gt 0 ]; then
  echo "FAILED: ${failed[*]}" >&2
  exit 1
fi
