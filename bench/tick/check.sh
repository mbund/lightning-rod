#!/usr/bin/env bash
# The standard check for a change to the simulation: the working tree against a git ref, the
# same way every time.
#
#   bench/tick/check.sh [--ref REF] [--out DIR] [--rounds N] [--cases a,b,...] [all|traces|digests|oracle|matrix|wire|bandwidth]
#
#   traces   Scenes against seeded vanilla, tick by tick: TNT in water and a TNT chain, and the fire
#            room, held to what vanilla printed (oracles/vanilla/golden). No REF is built for it.
#   digests  Sleeping entities' state matches every tick: with sleep and without, and against REF;
#            and idle mobs, sheep among them, as the herd and in full, and skeletons shooting at
#            night, their arrows asleep and awake, and items on the ground, merging and not, and a
#            player walking off and back, what it left stopping and ticking again.
#   oracle   Tracking holds to the brute-force rule every tick (--check-tracking) in mixed scenes.
#   matrix   Per tick, by alternating rounds: CPU and wall time, and instructions, loads, L1 and
#            L2 misses when perf can count them. No kind may get slower than REF.
#   all      Traces, digests, oracle and matrix, then bandwidth (the default).
#   wire     What every client receives matches REF byte for byte, tick for tick: for a change that
#            must not alter replication. Not part of all, as many changes alter it on purpose.
#   bandwidth  What clients receive of item scenes is no more than vanilla's ServerEntity would
#            send them, items on its own schedule.
#
# REF defaults to HEAD, so a run measures what is not committed yet. It is built in its own
# worktree under DIR and kept there for the next run. A REF older than the bench's own flags
# (--warm, --digest, --check-tracking, --perf-control) cannot be measured.
#
# Benches run one at a time, pinned to BENCH_CPUS; builds run niced on BUILD_CPUS with JOBS
# jobs, so the machine stays usable. Every knob is an environment variable:
#   BENCH_CPUS (8-15)  BUILD_CPUS (0-7)  JOBS (2)  RELEASES (1.21.8)  PERF (perf)
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
root=$(git -C "$here" rev-parse --show-toplevel)
ref=HEAD
out=${TMPDIR:-/tmp}/lightning-rod-check
rounds=2
only=""
mode=all
while [ $# -gt 0 ]; do
    case $1 in
        --ref) ref=$2; shift 2 ;;
        --out) out=$2; shift 2 ;;
        --rounds) rounds=$2; shift 2 ;;
        --cases) only=$2; shift 2 ;;
        all | traces | digests | oracle | matrix | wire | bandwidth) mode=$1; shift ;;
        -h | --help) sed -n '2,25p' "$0"; exit 0 ;;
        *) echo "unknown argument: $1" >&2; exit 2 ;;
    esac
done
bench_cpus=${BENCH_CPUS:-8-15}
build_cpus=${BUILD_CPUS:-0-7}
jobs=${JOBS:-2}
releases=${RELEASES:-1.21.8}
perf=${PERF:-perf}
mkdir -p "$out"
report="$out/report.txt"
: > "$report"
say() { echo "$*" | tee -a "$report"; }

build() { # source tree, prefix
    (cd "$1/bench/tick" && nice -n 10 taskset -c "$build_cpus" zig build -Doptimize=ReleaseSafe -Dreleases="$releases" -j"$jobs" -p "$2")
}

commit=$(git -C "$root" rev-parse "$ref")
say "check: working tree against $ref ($commit)"
build "$root" "$out/new"
# Only digests, wire and matrix compare with REF.
if [ "$mode" != traces ] && [ "$mode" != oracle ] && [ "$mode" != bandwidth ] && [ ! -x "$out/ref-$commit/bin/tick-bench" ]; then
    rm -rf "$out/ref-source"
    git -C "$root" worktree prune
    git -C "$root" worktree add --detach "$out/ref-source" "$commit" > /dev/null
    build "$out/ref-source" "$out/ref-$commit"
    git -C "$root" worktree remove --force "$out/ref-source"
fi
new="$out/new/bin/tick-bench"
old="$out/ref-$commit/bin/tick-bench"
bench() { taskset -c "$bench_cpus" "$@"; }
failed=0

# Scenes against seeded vanilla 26.2, reduced by oracles/vanilla/digest.pl to one line per tick. Chains
# keep only what HotSpot's sin and cos leave exact. Regenerate a golden with oracles/vanilla/run.sh.
trace_scenes=(
    "tnt-water-64-1||--tnt-water=64 --ticks=300 --tnt-trace=1"
    "tnt-chain-512-1|--exact|--tnt-chain=512 --ticks=300 --tnt-trace=1"
    "fire-2||--ticks=3000 --fire-trace=2"
)
if [ "$mode" = all ] || [ "$mode" = traces ]; then
    for entry in "${trace_scenes[@]}"; do
        IFS='|' read -r name reduce args <<< "$entry"
        # shellcheck disable=SC2086
        bench "$new" --players=1 --mode=idle --stream --warm=800 --samples=1 $args 2>&1 |
            "$root/oracles/vanilla/digest.pl" $reduce > "$out/trace-$name.txt"
        golden="$root/oracles/vanilla/golden/$name.trace"
        lines=$(wc -l < "$out/trace-$name.txt")
        differ=$(diff "$out/trace-$name.txt" "$golden" | grep -c '^<' || true)
        first=$(diff "$out/trace-$name.txt" "$golden" | grep -m1 -o '^< trace tick=[0-9]*' | cut -d= -f2 || true)
        say "traces $name: $lines ticks of $(wc -l < "$golden"), $differ differ from vanilla${first:+, first at tick $first}"
        if [ "$lines" -ne "$(wc -l < "$golden")" ] || [ "$differ" -ne 0 ]; then failed=1; fi
    done
fi

# Every kind at once, sleeping and woken, with digests every tick.
digest_scene=(--players=8 --mode=moving --cows=256 --orbs=256 --drops=256 --arrows=200 --volley-interval=40 --boats=64 --stream --digest --ticks=400)
# Each kind's state, by name. Packet counts follow the stream's timing, which varies run to run.
scene_digests() {
    bench "$@" 2>&1 | grep '^digest' |
        awk '{ line = ""; for (i = 2; i <= NF; i++) { split($i, kv, "="); if (kv[1] ~ /^(tick|mobs|orbs|projectiles|items|boats|sand)$/) line = line " " $i } print substr(line, 2) }'
}
digests() { scene_digests "$1" "${digest_scene[@]}" "${@:2}"; }

if [ "$mode" = all ] || [ "$mode" = digests ]; then
    digests "$new" > "$out/digest-new.txt"
    digests "$new" --no-sleep --no-item-sleep > "$out/digest-awake.txt"
    digests "$old" > "$out/digest-ref.txt"
    lines=$(wc -l < "$out/digest-new.txt")
    awake=$(diff "$out/digest-new.txt" "$out/digest-awake.txt" | grep -c '^<' || true)
    against=$(diff "$out/digest-new.txt" "$out/digest-ref.txt" | grep -c '^<' || true)
    say "digests: $lines lines, $awake differ from sleep off, $against differ from $ref"
    if [ "$lines" -eq 0 ] || [ "$awake" -ne 0 ] || [ "$against" -ne 0 ]; then failed=1; fi
    # Idle mobs of every species that idles, cows and sheep, ticking as the herd and each in
    # full: the working tree alone, as older refs know no sheep.
    digests "$new" --sheep=256 > "$out/digest-herd.txt"
    digests "$new" --sheep=256 --no-herd > "$out/digest-full.txt"
    herd_lines=$(wc -l < "$out/digest-herd.txt")
    full=$(diff "$out/digest-herd.txt" "$out/digest-full.txt" | grep -c '^<' || true)
    say "herd digests: $herd_lines lines with sheep, $full differ from every mob's full tick"
    if [ "$herd_lines" -eq 0 ] || [ "$full" -ne 0 ]; then failed=1; fi
    # Skeletons shooting a survival player at night, their arrows sleeping and not: the working
    # tree alone, as older refs know no skeletons.
    night=(--skeletons=64 --survival --time=18000)
    digests "$new" "${night[@]}" > "$out/digest-night.txt"
    digests "$new" "${night[@]}" --no-sleep --no-item-sleep > "$out/digest-night-awake.txt"
    night_lines=$(wc -l < "$out/digest-night.txt")
    night_awake=$(diff "$out/digest-night.txt" "$out/digest-night-awake.txt" | grep -c '^<' || true)
    say "night digests: $night_lines lines with skeletons, $night_awake differ from sleep off"
    if [ "$night_lines" -eq 0 ] || [ "$night_awake" -ne 0 ]; then failed=1; fi
    # Items on the ground a third of a block apart, sleeping and not: of nine kinds none merges
    # and each sleeps through its merge checks, of one kind they merge into stacks and sleep
    # beside full ones. On covered ground they lie in and on low blocks, some never to despawn,
    # while blocks under them go and come back. The working tree alone, as older refs lay no ground.
    for variant in "9" "1" "1 --ground-blocks" "1 --ground-blocks --item-checkpoints=30 --restart-at=200"; do
        ground=(--players=1 --mode=idle --ground=2048 --ground-kinds=$variant)
        digests "$new" "${ground[@]}" > "$out/digest-ground.txt"
        digests "$new" "${ground[@]}" --no-sleep --no-item-sleep > "$out/digest-ground-awake.txt"
        ground_lines=$(wc -l < "$out/digest-ground.txt")
        ground_awake=$(diff "$out/digest-ground.txt" "$out/digest-ground-awake.txt" | grep -c '^<' || true)
        say "ground digests, kinds $variant: $ground_lines lines, $ground_awake differ from sleep off"
        if [ "$ground_lines" -eq 0 ] || [ "$ground_awake" -ne 0 ]; then failed=1; fi
    done
    # Projectiles a restart leaves out of memory a while come back as they left: tick by tick,
    # their times counted from now, as those that came straight back, the gap's length later.
    gap=60
    gap_scene=(--players=1 --mode=idle --arrows=200 --flying=200 --digest --relative-digests --restart-at=100 --ticks=400 --samples=1)
    for length in 0 $gap; do
        bench "$new" "${gap_scene[@]}" --restart-gap=$length 2>&1 | grep '^digest' |
            sed -E 's/.*tick=([0-9]+).* projectiles=([0-9a-f]+).*/\1 \2/' > "$out/digest-gap-$length.txt"
    done
    join <(awk -v gap=$gap '$1 >= 100 && $1 < 400 - gap { print $1 + gap, $2 }' "$out/digest-gap-0.txt" | sort -k1,1) \
        <(awk -v gap=$gap '$1 >= 100 + gap { print $1, $2 }' "$out/digest-gap-$gap.txt" | sort -k1,1) > "$out/digest-gap.txt"
    gap_lines=$(wc -l < "$out/digest-gap.txt")
    gap_differ=$(awk '$2 != $3' "$out/digest-gap.txt" | wc -l)
    say "projectile restart gap: $gap_lines ticks after it, $gap_differ differ from no gap"
    if [ "$gap_lines" -eq 0 ] || [ "$gap_differ" -ne 0 ]; then failed=1; fi
    # A player walks off and back: what it leaves stops ticking in memory, some of it leaves
    # memory, and all of it ticks again once the player is home, every kind sleeping and not,
    # arrows stuck in ice over water and items sliding on it. The working tree alone, as older
    # refs know no walking back.
    pause=(--players=1 --mode=one_moving --walk=1 --walk-back=240 --warm=800 --view-distance=20 --simulation-distance=7
        --orbs=256 --orb-origin=-60.5 --drops=256 --drop-stack=2 --arrows=100 --volley-interval=80 --sand=16 --sand-interval=25
        --boats=64 --ice --stream --digest --ticks=1600 --samples=1)
    scene_digests "$new" "${pause[@]}" > "$out/digest-pause.txt"
    scene_digests "$new" "${pause[@]}" --no-sleep --no-item-sleep > "$out/digest-pause-awake.txt"
    pause_lines=$(wc -l < "$out/digest-pause.txt")
    pause_awake=$(diff "$out/digest-pause.txt" "$out/digest-pause-awake.txt" | grep -c '^<' || true)
    say "pause digests: $pause_lines lines with a player away and back, $pause_awake differ from sleep off"
    if [ "$pause_lines" -eq 0 ] || [ "$pause_awake" -ne 0 ]; then failed=1; fi
fi

# What clients receive, hashed player by player. Without arrows: their volleys fill output, and
# what backpressure lets through depends on how fast it drains. Without streaming: when terrain
# reaches each client varies run to run.
wire_scene=(--players=8 --mode=moving --cows=256 --orbs=256 --drops=256 --digest --ticks=400 --samples=1)
wires() {
    bench "$1" "${wire_scene[@]}" 2>&1 | grep '^digest' | grep -o 'tick=[0-9]* .*wire=[0-9a-f]*' | awk '{print $1, $NF}'
}

if [ "$mode" = wire ]; then
    wires "$new" > "$out/wire-new.txt"
    wires "$old" > "$out/wire-ref.txt"
    lines=$(wc -l < "$out/wire-new.txt")
    if ! grep -q wire= "$out/wire-ref.txt"; then
        say "wire: $ref has no wire digest, cannot compare"
        failed=1
    else
        differ=$(diff "$out/wire-new.txt" "$out/wire-ref.txt" | grep -c '^<' || true)
        first=$(diff "$out/wire-new.txt" "$out/wire-ref.txt" | grep -m1 '^<' | awk '{print $2}' || true)
        say "wire: $lines ticks, $differ differ from $ref${first:+, first at $first}"
        if [ "$lines" -eq 0 ] || [ "$differ" -ne 0 ]; then failed=1; fi
    fi
fi

oracle_scenes=(
    "--players=32 --mode=moving --cows=256 --drops=1024 --orbs=512 --ticks=300"
    "--players=32 --mode=moving --arrows=5000 --volley-interval=100 --ticks=300"
    "--players=1 --mode=idle --flying=20000 --ticks=100"
    "--players=64 --mode=moving --cows=128 --ticks=300"
)
if [ "$mode" = all ] || [ "$mode" = oracle ]; then
    for scene in "${oracle_scenes[@]}"; do
        # shellcheck disable=SC2086
        if output=$(bench "$new" $scene --stream --warm=800 --check-tracking 2>&1); then status=0; else status=$?; fi
        problems=$(echo "$output" | grep -ciE 'mismatch|panic|error' || true)
        say "oracle: exit $status, $problems problems :: $scene"
        if [ "$status" -ne 0 ] || [ "$problems" -ne 0 ]; then failed=1; fi
    done
fi

cases=(
    "herd-idle|--players=1 --mode=idle --cows=1024 --ticks=1000"
    "herd-moving|--players=32 --mode=moving --cows=1024 --ticks=600"
    "items-idle|--players=32 --mode=idle --drops=4096 --ticks=600"
    "items-moving|--players=32 --mode=moving --drops=4096 --ticks=600"
    "orbs-moving|--players=32 --mode=moving --orbs=2048 --ticks=600"
    "arrows-volley|--players=32 --mode=idle --arrows=1000 --volley-interval=40 --ticks=600"
    "arrows-big|--players=32 --mode=moving --arrows=5000 --volley-interval=100 --ticks=600"
    "arrows-flying|--players=1 --mode=idle --flying=20000 --ticks=100"
    "arrows-32x20k|--players=32 --mode=moving --arrows=20000 --volley-interval=300 --ticks=300"
    "players-moving|--players=128 --mode=moving --ticks=600"
)
# Hybrid machines count on the cores the benches run on.
events=instructions,mem_uops_retired.all_loads,mem_load_uops_retired.l1_miss,mem_load_uops_retired.l2_miss
if "$perf" list 2> /dev/null | grep -q cpu_atom; then
    events=cpu_atom/instructions/,cpu_atom/mem_uops_retired.all_loads/,cpu_atom/mem_load_uops_retired.l1_miss/,cpu_atom/mem_load_uops_retired.l2_miss/
fi
counts() { # binary, ticks, args...
    command -v "$perf" > /dev/null || return 0
    local fifo="$out/perf.fifo"
    rm -f "$fifo"
    mkfifo "$fifo"
    # shellcheck disable=SC2068
    "$perf" stat -x, -D -1 --control "fifo:$fifo" -e "$events" -- taskset -c "$bench_cpus" "$1" ${@:3} --samples=1 --perf-control="$fifo" 2>&1 > /dev/null |
        awk -F, -v ticks="$2" '$3 != "" && $1 ~ /^[0-9]/ { name = $3; sub(/^cpu_atom\//, "", name); sub(/\/$/, "", name); sub(/^mem_(load_)?uops_retired\./, "", name); printf "%s=%.0f ", name, $1 / ticks }'
    rm -f "$fifo"
}
if [ "$mode" = all ] || [ "$mode" = matrix ]; then
    if ! command -v "$perf" > /dev/null; then say "matrix: no perf at \`$perf\` (set PERF): CPU and wall only, which other work on the machine skews"; fi
    for entry in "${cases[@]}"; do
        name=${entry%%|*}
        args="${entry#*|} --stream --warm=800"
        if [ -n "$only" ] && ! echo ",$only," | grep -q ",$name,"; then continue; fi
        ticks=$(echo "$args" | grep -o -- '--ticks=[0-9]*' | cut -d= -f2)
        for round in $(seq 1 "$rounds"); do
            for side in ref new; do
                binary=$old
                if [ $side = new ]; then binary=$new; fi
                # shellcheck disable=SC2086
                timing=$(bench "$binary" $args 2>&1 | grep -E '^(idle|moving) ' | tail -1 | awk '{printf "cpu_us=%s wall_us=%s", $4, $5}')
                # shellcheck disable=SC2086
                say "$name r$round $side $timing $(counts "$binary" "$ticks" $args)"
            done
        done
    done
    say "matrix: per tick; compare rounds of one side with the other, not across machines or power modes"
fi

# What clients receive, held to what vanilla's ServerEntity would send them of the same scene: items
# then go on its interval of 20 and whenever ItemEntity.tick marks them needing sync, none asleep.
# Every byte of every packet over the measured ticks counts, spawns and chunks alike on both sides.
if [ "$mode" = all ] || [ "$mode" = bandwidth ]; then
    bytes() { bench "$@" 2>&1 | grep -o 'bytes=[0-9.]*' | cut -d= -f2; }
    for scene in "--ground=2048" "--loop=1024" "--drops=256 --drop-edits=2"; do
        # shellcheck disable=SC2086
        ours=$(bytes "$new" --players=1 --mode=idle --stream --ticks=200 --samples=1 $scene)
        # shellcheck disable=SC2086
        vanilla=$(bytes "$new" --players=1 --mode=idle --stream --ticks=200 --samples=1 $scene --vanilla-item-sync --no-item-sleep)
        verdict=$(awk -v ours="$ours" -v vanilla="$vanilla" 'BEGIN { if (ours == "" || vanilla == "") print "missing"; else if (ours + 0 <= vanilla + 0) print "within"; else print "over" }')
        say "bandwidth $scene: $ours bytes/tick, vanilla $vanilla: $verdict"
        if [ "$verdict" != within ]; then failed=1; fi
    done
fi

if [ $failed -ne 0 ]; then
    say "check: FAILED"
    exit 1
fi
say "check: passed (matrix numbers are for judging, not pass or fail)"
