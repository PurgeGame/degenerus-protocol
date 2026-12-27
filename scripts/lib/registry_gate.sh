# shellcheck shell=bash
# Shared by check-rng-window.sh and check-rng-taint.sh. Sourced, not run.
# The caller sets RED and NC and holds the `fails` counter.

# report_drift LABEL KEYS: one FAIL line per "a|b|c|d" key, printed "LABEL: a b in c (d)".
report_drift() {
  local a b c d
  [[ -n "$2" ]] || return 0
  while IFS='|' read -r a b c d; do
    [[ -z "$a$b$c$d" ]] && continue
    printf "%bFAIL%b %s: %s %s in %s (%s)\n" "$RED" "$NC" "$1" "$a" "$b" "$c" "$d"
    fails=$((fails+1))
  done <<< "$2"
}

# registry_drift LIVE MANIFEST UNREGISTERED_LABEL STALE_LABEL: two-way diff of sorted key files.
registry_drift() {
  report_drift "$3" "$(comm -23 "$1" "$2" || true)"
  report_drift "$4" "$(comm -13 "$1" "$2" || true)"
}

# class_summary MANIFEST: row count per class (column 1).
class_summary() {
  printf "manifest classes: "
  awk -F'\t' '/^#/||/^[[:space:]]*$/{next} $1=="CLASS"{next} {c[$1]++} END{n=0; for(k in c){printf "%s%s=%d", (n++? ", ":""), k, c[k]}; print ""}' "$1"
}
