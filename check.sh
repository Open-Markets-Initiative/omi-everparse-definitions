#!/bin/sh
#
# Verify every definition in this repository.
#
#   ./check.sh                 verify all of them
#   ./check.sh nasdaq          verify the ones under a directory
#   ./check.sh path/to.3d      verify one
#
# Each definition is given to everparse, which proves the validators it writes: that they read
# no byte outside the buffer, read no byte twice, and accept exactly what the definition
# describes. A definition that is not proved fails, as does one whose proof needs more than
# MEMORY megabytes, 12288 unless set: unbounded, a large one exhausts a hosted runner, which is
# then lost with every definition still to come.
#
# Once proved, its validators are written as C and compiled (CC, or cc). Writing the C can take
# far more memory than proving it, so it too is given at most MEMORY megabytes. A
# definition whose C cannot be written within that, or within LIMIT, is reported as proved
# without its C and does not fail; C that is written and does not compile fails.
#
# EVERPARSE names the everparse.sh of an unpacked release; without it, everparse.sh is looked
# for on the path.
#
# Definitions are tried side by side, as many at once as JOBS says or the machine has
# processors, each in a directory of its own. A large definition can take several gigabytes
# while it is verified, so on a small machine set JOBS lower.
#
# SHARD=i/n verifies one definition in every n, starting from the i-th, so n machines can
# share the work.
#
# LIMIT is the seconds a definition's proof may take, 1800 unless set: one that has not finished
# by then is stopped and reported as failing. Its C is given LIMIT seconds again, of its own.
# Each definition is reported as it finishes, with
# the seconds it took, and a check that is itself stopped names the definitions it was still
# verifying, so a run that ends early still says which definition it ended on.

set -u

target=${1:-.}

if [ -f "$target" ]; then
  definitions=$target
else
  definitions=$(find "$target" -name '*.3d' | sort)
fi

if [ -n "${SHARD:-}" ]; then
  definitions=$(echo "$definitions" | awk -v shard="${SHARD%/*}" -v shards="${SHARD#*/}" 'NR % shards == shard % shards')
fi

if [ -z "$definitions" ]; then
  echo "no definitions under $target"
  exit 1
fi

everparse=${EVERPARSE:-$(command -v everparse.sh)}

if [ -z "$everparse" ]; then
  echo "everparse.sh not found: set EVERPARSE to the everparse.sh of an unpacked release"
  exit 1
fi

failures=$(mktemp -d)
unwritten=$(mktemp -d)
running=$(mktemp -d)
jobs=${JOBS:-$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 1)}
limit=${LIMIT:-1800}
memory=${MEMORY:-12288}
count=$(echo "$definitions" | wc -l)

export everparse failures unwritten running limit memory

# a check stopped before it finishes (a hosted job out of time, a cancelled run) names the definitions
# it was still verifying and how long each had run, since those are the ones that never answered
stopped() {
  echo "stopped while verifying:"
  now=$(date +%s)
  for marker in "$running"/*; do
    [ -e "$marker" ] || continue
    read -r start definition < "$marker"
    echo "  $definition, $((now - start))s in"
    echo "::error file=$definition::stopped after $((now - start))s while everparse was verifying it"
  done
  exit 143
}

trap stopped TERM INT

echo "verifying $count definitions, $jobs at a time, each for at most ${limit}s, within ${memory} MB"

# one definition: tried in a directory of its own, its result written the moment it is known, and its
# log kept only when it fails. A definition everparse is still proving after LIMIT seconds is stopped
# and reported as a failure of its own, so one that will not finish cannot hold up the rest
echo "$definitions" | xargs -P "$jobs" -n 1 sh -c '
  definition=$1
  module=$(basename "$definition" .3d)
  work=$(mktemp -d)
  # the path of the definition as one file name; the leading ./ find writes is dropped, or every name would
  # begin with a dot and be hidden from the globs that list them (the stopped list came out empty)
  name=$(echo "${definition#./}" | tr "/" "_")
  marker="$running/$name"
  start=$(date +%s)

  echo "$start $definition" > "$marker"
  echo "start $definition"
  mkdir "$work/out"
  cp "$definition" "$work/"

  # one everparse step, given what is left of LIMIT seconds since the stage it belongs to began;
  # without timeout on the path the steps run unbounded
  run() {
    since=$1
    shift
    left=$((limit - $(date +%s) + since))
    [ "$left" -gt 0 ] || return 124

    if command -v timeout > /dev/null 2>&1; then
      timeout --kill-after=60 "$left" "$everparse" --odir out "$@"
    else
      "$everparse" --odir out "$@"
    fi
  }

  # the proof: the F* written, then its interface and its implementation proved, under MEMORY megabytes
  # too, or one large definition takes the whole machine and the hosted runner with it
  (cd "$work" \
    && { ulimit -v $((memory * 1024)) 2> /dev/null || true; } \
    && run "$start" --no_batch "$module.3d" \
    && run "$start" --__micro_step verify "out/$module.fsti" \
    && run "$start" --__micro_step verify "out/$module.fst") > "$work/log" 2>&1
  proved=$?
  written=1
  compiled=1

  # the C: extracted and written under MEMORY megabytes and a LIMIT of its own, then compiled
  if [ "$proved" -eq 0 ]; then
    begun=$(date +%s)

    (cd "$work" \
      && { ulimit -v $((memory * 1024)) 2> /dev/null || true; } \
      && run "$begun" --__micro_step copy_everparse_h \
      && run "$begun" --__micro_step extract "out/$module.fst" \
      && run "$begun" --__produce_c_from_existing_krml "$module.3d") > "$work/c.log" 2>&1
    written=$?

    if [ "$written" -eq 0 ]; then
      ${CC:-cc} -c -I "$work/out" -o "$work/validators.o" "$work/out/$module.c" >> "$work/c.log" 2>&1 \
        && ${CC:-cc} -c -I "$work/out" -o "$work/wrapper.o" "$work/out/${module}Wrapper.c" >> "$work/c.log" 2>&1
      compiled=$?
    fi
  fi

  seconds=$(($(date +%s) - start))
  rm -f "$marker"

  # what went wrong, when something did, and the log that says so
  why=""
  log="$work/c.log"

  if [ "$proved" -ne 0 ]; then
    log="$work/log"

    case "$proved" in
      124|137) why="took longer than ${limit}s to prove" ;;
      *)
        if grep -q -i -E "out of memory|out_of_memory|not enough heap memory|cannot allocate|bad_alloc" "$work/log"; then
          why="needed more than ${memory} MB to prove"
        else
          why="failed to prove"
        fi ;;
    esac
  elif [ "$written" -ne 0 ]; then
    case "$written" in
      124|137) why="its C took longer than ${limit}s to write" ;;
      *)
        # what F* (ocaml) and its tools say when the bound is reached
        if grep -q -i -E "out of memory|out_of_memory|not enough heap memory|cannot allocate|bad_alloc" "$work/c.log"; then
          why="its C needed more than ${memory} MB to write"
        else
          why="its C could not be written (exit $written)"
        fi ;;
    esac
  elif [ "$compiled" -ne 0 ]; then
    why="wrote C that does not compile"
  fi

  if [ -z "$why" ]; then
    echo "ok    ${seconds}s $definition"
  elif [ "$proved" -eq 0 ] && [ "$written" -ne 0 ]; then
    # proved, so not a failure: what failed is the room to extract it
    echo "ok    ${seconds}s $definition: proved, but $why"
    echo "::warning file=$definition::everparse proved it, but $why (${seconds}s)"
    echo "PROVED $definition: $why (${seconds}s)" > "$unwritten/$name"
  else
    echo "FAIL  ${seconds}s $definition: $why"
    echo "::error file=$definition::everparse $why (${seconds}s)"
    echo "FAIL $definition: $why (${seconds}s)" > "$failures/$name"
    tail -n 40 "$log" | sed "s/^/      /" >> "$failures/$name"
  fi

  rm -rf "$work"
' check

# the failures again, together and in the order of their names, whatever order they finished in:
# each was written under its own path, so listing them is sorting them. The definitions proved
# without their C follow, since they are what a reader of the C would miss
failed=$(find "$failures" -type f | wc -l)
proved=$(find "$unwritten" -type f | wc -l)

if [ "$failed" -gt 0 ]; then
  cat "$failures"/*
fi

if [ "$proved" -gt 0 ]; then
  cat "$unwritten"/*
fi

rm -rf "$failures" "$unwritten" "$running"

echo "everparse: tried $count definitions, $failed failed, $proved proved without their C"
[ "$failed" -eq 0 ]
