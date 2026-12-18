#!/usr/bin/env bash
# halmos-xsolver.sh: halmos --solver-command wrapper. A sat or unsat answer is returned only when two
# independent solvers agree; Halmos's default solver (yices) is not used.
#
# yices-smt2 2.6.4 and 2.6.5 answer unsat on a satisfiable query (test/solver-queries/false-unsat.smt2) and sat
# on an unsatisfiable one (test/solver-queries/false-sat.smt2); bitwuzla, z3 and cvc5 give the right answer on both.
#
# Policy: bitwuzla and z3 run in parallel. Agreement on sat or unsat gives that answer (the model is bitwuzla's).
#         Disagreement or an undecided run: cvc5 decides only if it agrees with a definitive answer of one of
#         them; otherwise the answer is "unknown". Every such case is logged with the query kept.
# Missing solver: exit 2 with a message and no answer on stdout (Halmos reports the query as an error).
#
# Usage:  halmos ... --solver-command "$PWD/scripts/halmos-xsolver.sh"      (Halmos appends the .smt2 path)
#         scripts/halmos-xsolver.sh query.smt2
# Env:    XSOLVER_BITWUZLA, XSOLVER_CVC5  binary paths; default is Halmos's pinned download cache
#                                         ($HALMOS_SOLVER_CACHE, default ~/.halmos/solvers), see
#                                         scripts/install-halmos-solvers.py
#         XSOLVER_Z3                      binary path or name; default z3 on PATH (the z3-solver wheel that
#                                         halmos depends on installs one next to halmos)
#         XSOLVER_LOG                     disagreement log (default $TMPDIR/halmos-xsolver-disagreements.log);
#                                         each kept query is written next to it as <log minus .log>-q-<ns>.smt2
set -u

cache=${HALMOS_SOLVER_CACHE:-$HOME/.halmos/solvers}

resolve() { # override default -> prints an executable path or fails
  local want=${1:-$2}
  [ -n "$want" ] || return 1
  case $want in
    */*) [ -x "$want" ] && [ -f "$want" ] && printf '%s\n' "$want" ;;
    *) command -v "$want" ;;
  esac
}
missing=0
B=$(resolve "${XSOLVER_BITWUZLA:-}" "$cache/bitwuzla") || { echo "halmos-xsolver: bitwuzla not found (XSOLVER_BITWUZLA or $cache/bitwuzla; run scripts/install-halmos-solvers.py)" >&2; missing=1; }
C=$(resolve "${XSOLVER_CVC5:-}" "$cache/cvc5") || { echo "halmos-xsolver: cvc5 not found (XSOLVER_CVC5 or $cache/cvc5; run scripts/install-halmos-solvers.py)" >&2; missing=1; }
Z=$(resolve "${XSOLVER_Z3:-}" "z3") || { echo "halmos-xsolver: z3 not found (XSOLVER_Z3 or z3 on PATH; pip install halmos==0.3.3 provides it)" >&2; missing=1; }
[ "$missing" = 0 ] || exit 2
[ $# -ge 1 ] || { echo "usage: halmos-xsolver.sh [args...] query.smt2" >&2; exit 2; }

q="${@: -1}"
[ -f "$q" ] || { echo "halmos-xsolver: query file not found: $q" >&2; exit 2; }
LOG=${XSOLVER_LOG:-${TMPDIR:-/tmp}/halmos-xsolver-disagreements.log}
mkdir -p "$(dirname "$LOG")" || exit 2

d=$(mktemp -d "${TMPDIR:-/tmp}/halmos-xsolver.XXXXXX") || exit 2
pb=; pz=
trap 'rm -rf "$d"' EXIT
# Halmos terminates the process tree on a timeout; stop the two solvers this script started.
trap '[ -n "$pb" ] && kill "$pb" 2>/dev/null; [ -n "$pz" ] && kill "$pz" 2>/dev/null; exit 143' TERM INT

"$B" --produce-models "$q" > "$d/bw" 2> "$d/bw.err" & pb=$!
"$Z" -smt2 "$q" > "$d/z3" 2> "$d/z3.err" & pz=$!
wait "$pb"; rb=$?
wait "$pz"; rz=$?
pb=; pz=
b=$(head -1 "$d/bw"); z=$(head -1 "$d/z3")

# Keep the answer line, one marker for the f_evm_ abstraction (Halmos refines a model that mentions it), and
# the model entries Halmos reads.
filter() { awk 'NR==1 {print; next} /f_evm_/ && !m {print "; f_evm_ abstraction present"; m=1} /define-fun (p_|halmos_)/ {print}' "$1"; }
out() { case "$1" in sat) filter "$2" ;; unsat) echo unsat ;; *) echo unknown ;; esac; }
definitive() { [ "$1" = sat ] || [ "$1" = unsat ]; }

if definitive "$b" && [ "$b" = "$z" ]; then
  out "$b" "$d/bw"
else
  "$C" --produce-models "$q" > "$d/cvc5" 2> "$d/cvc5.err"; rc=$?
  c=$(head -1 "$d/cvc5")
  keep="${LOG%.log}-q-$(date +%s%N).smt2"
  cp "$q" "$keep" 2>/dev/null
  echo "$(date '+%F %T') bitwuzla=$b(rc=$rb) z3=$z(rc=$rz) cvc5=$c(rc=$rc) query=$q kept=$keep" >> "$LOG"
  if definitive "$b" && [ "$c" = "$b" ]; then out "$b" "$d/bw"
  elif definitive "$z" && [ "$c" = "$z" ]; then out "$z" "$d/cvc5"
  else echo unknown
  fi
fi
exit 0
