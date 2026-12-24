#!/usr/bin/env bash
# locate_engagement.sh [run_id]
#
# One-shot ser10 diagnostic. Finds a run's folder (across any clone of the
# repo on this machine), checks whether its pcaps and the analyzer are present,
# records git state and disk space, and SAVES the whole report under
# results/diag/ so it can be pushed and read from GitHub. Nothing to paste.
set -u

run_id="${1:-C1b_r1_20261219_143221}"
cd "$(dirname "$(readlink -f "$0")")/../.." 2>/dev/null || cd "$HOME/DC-DC-Security" || exit 1
repo="$(pwd)"
ts="$(date -u '+%Y%m%d_%H%M%S')"
out_dir="${repo}/results/diag"
mkdir -p "$out_dir"
rep="${out_dir}/locate_${run_id}_${ts}.txt"

roots="/home /root /mnt /data /opt /srv /tmp"

{
  echo "# locate_engagement report"
  echo "run_id   : $run_id"
  echo "when     : $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
  echo "host     : $(hostname)"
  echo "repo cwd : $repo"
  echo

  echo "== git state =="
  echo "branch: $(git -C "$repo" rev-parse --abbrev-ref HEAD 2>&1)"
  git -C "$repo" log --oneline -5 2>&1
  echo "-- status -sb --"
  git -C "$repo" status -sb 2>&1
  echo

  echo "== tooling present in this repo? =="
  ls -la "$repo/tools/host/analyze_engagement.sh" 2>&1
  ls -la "$repo/tools/host/capture_engagement.sh" 2>&1
  echo

  echo "== run dir in THIS repo =="
  d="$repo/results/engagements/$run_id"
  if [ -d "$d" ]; then
    echo "FOUND: $d"
    ls -laR "$d" 2>&1
  else
    echo "NOT present in this repo at: $d"
  fi
  echo

  echo "== search the machine for the run dir =="
  echo "-- directories named $run_id --"
  find $roots -maxdepth 8 -type d -name "$run_id" 2>/dev/null
  echo "-- untrusted_segment.pcap anywhere (with size) --"
  find $roots -maxdepth 10 -type f -name 'untrusted_segment.pcap' 2>/dev/null -exec ls -lh {} \;
  echo "-- every *.pcap under any results/engagements tree --"
  find $roots -maxdepth 12 -path '*results/engagements*' -name '*.pcap' 2>/dev/null -exec ls -lh {} \;
  echo

  echo "== other clones of DC-DC-Security on this machine =="
  find /home /root /mnt /data /opt -maxdepth 6 -type d -name '.git' 2>/dev/null | while read -r g; do
    r="$(dirname "$g")"
    if git -C "$r" remote -v 2>/dev/null | grep -qi 'DC-DC-Security'; then
      echo "clone: $r  (branch $(git -C "$r" rev-parse --abbrev-ref HEAD 2>/dev/null))"
    fi
  done
  echo

  echo "== disk space where the repo lives =="
  df -h "$repo" 2>&1
} > "$rep" 2>&1

echo "Report saved: $rep"
echo
echo "Push it so it can be read from GitHub:"
echo "  cd \"$repo\" && git add results/diag && git commit -m 'diag: locate $run_id' && git push"
