#!/usr/bin/env bash
# Runs a bench/tick trace scene in seeded vanilla and prints the lines bench/tick prints for it.
#
#   oracles/vanilla/run.sh SERVER.jar <water|chain|fire> COUNT TICKS SEED OUT
#
# SERVER.jar is the vanilla server bundle of the gameplay baseline (26.2 today), taken from the
# Loom cache or a local copy, never downloaded again for each run. The agent in src/lr hooks the
# start of every overworld tick, runs the scene's commands and prints the trace. The Lightning Rod
# side of the same scene is `tick-bench --players=1 --mode=idle --stream --warm=800 --samples=1
# --ticks=TICKS` with --tnt-water=COUNT --tnt-trace=SEED, --tnt-chain=COUNT --tnt-trace=SEED, or
# --fire-trace=SEED. digest.pl reduces either to the lines golden/ holds.
#
# Needs java and javac 25 or later on PATH (JAVA_HOME is used if set). Runs in WORK (a fresh
# temporary directory by default) on port 25790, pinned to CPUS (8-15).
set -euo pipefail
if [ $# -ne 6 ]; then sed -n '2,14p' "$0"; exit 2; fi
here=$(cd "$(dirname "$0")" && pwd)
bundle=$(realpath "$1")
out=$(realpath "$6")
bin=${JAVA_HOME:+$JAVA_HOME/bin/}
work=${WORK:-$(mktemp -d)}
mkdir -p "$work/bundle" "$work/classes" "$work/run"
(cd "$work/bundle" && unzip -oq "$bundle" 'META-INF/versions/*' 'META-INF/libraries/*')
classpath=$(find "$work/bundle/META-INF" -name '*.jar' | sort | tr '\n' ':')
"${bin}javac" -nowarn -cp "$classpath" -d "$work/classes" "$here"/src/lr/*.java
printf 'Premain-Class: lr.Agent\n' > "$work/manifest.txt"
"${bin}jar" cfm "$work/agent.jar" "$work/manifest.txt" -C "$work/classes" .
cp "$here/server.properties" "$work/run/"
echo "eula=true" > "$work/run/eula.txt"
rm -rf "$work/run/world"
cd "$work/run"
status=0
taskset -c "${CPUS:-8-15}" "${bin}java" -Xms2G -Xmx2G -javaagent:"$work/agent.jar" \
    -Dlr.load="$2" -Dlr.count="$3" -Dlr.ticks="$4" -Dlr.seed="$5" -Dlr.out="$out" \
    -cp "$classpath" net.minecraft.server.Main --nogui < /dev/null > server.log 2>&1 || status=$?
if grep -qi "exception" server.log; then grep -i -m5 "exception" server.log; exit 1; fi
echo "vanilla exited $status, trace in $out, server log in $work/run/server.log"
