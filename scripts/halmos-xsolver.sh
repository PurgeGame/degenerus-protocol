#!/usr/bin/env bash
# halmos-xsolver.sh: halmos --solver-command wrapper. A sat or unsat answer is returned only when two independent
# solvers give it and no solver gives the opposite one.
#
# Why: the yices-solver PyPI wheels Halmos installs (yices 2.6.4 and 2.6.5, GCC 14 builds) mis-solve 64-bit
# bit-vector arithmetic (yices2 issues 656 and 760, fixed in Yices 2.8.0): they answer unsat on a satisfiable query
# (test/solver-queries/false-unsat.smt2) and sat on an unsatisfiable one (test/solver-queries/false-sat.smt2).
# bitwuzla, cvc5 and Yices 2.8.0 answer both correctly.
#
# Voters run one after another, in the order of XSOLVER_SOLVERS (default yices,bitwuzla,cvc5,cvc5-int); each runs to
# its own time cap and the wrapper stops as soon as two definitive answers agree. One halmos solver thread therefore
# holds one solver's memory at a time.
#   two equal definitive answers, none opposite -> that answer (the model of the first solver that said sat)
#   two definitive answers that differ          -> CONTRADICTION: logged, query kept, answer "unknown"
#   fewer than two definitive answers           -> NO-QUORUM: logged, answer "unknown" (Halmos reports TIMEOUT,
#                                                  never PASS or FAIL)
# cvc5-int is cvc5 with Halmos's integer encoding of bit-vectors (--solve-bv-as-int=iand): it decides queries the
# bit-blasting solvers do not (the ETH-ledger yield property) and is slow on others, so it is the last voter. cvc5 and
# cvc5-int are one voter family and together give at most one vote per answer: a verdict never rests on one code base.
# yices is accepted only if the binary passes a built-in regression check (a 64-bit query the affected builds
# answer wrongly). A failing or missing yices is a hard error (exit 2, no answer), as is any missing solver.
#
# Usage:  halmos ... --solver-command scripts/halmos-xsolver.sh        (halmos appends the .smt2 path; see halmos.toml)
#         scripts/halmos-xsolver.sh query.smt2
# Env:    XSOLVER_SOLVERS     comma list out of bitwuzla, yices, cvc5, cvc5-int, z3 (default yices,bitwuzla,cvc5,cvc5-int)
#         XSOLVER_BUDGET      seconds the voters may use in all (default 290: CI's 300 s assertion timeout less a
#                             margin; halmos kills the wrapper at --solver-timeout-assertion). The remaining
#                             budget is shared among the voters still to run in proportion 2:2:1:1, so the first
#                             two voters, whose answers are needed, get the bulk (the second gets everything left
#                             when there are only two voters) and a later voter gets what remains. 0 = no caps
#         XSOLVER_CAP1, XSOLVER_CAP   fixed seconds for the first voter / for each later voter (override the budget)
#         XSOLVER_MEM_MB      address-space limit per solver process (ulimit -v); a solver that exceeds it counts as
#                             undecided instead of pushing the whole run into its memory cap (default: none)
#         XSOLVER_PARALLEL=1  run the first two voters at the same time
#         XSOLVER_EXACT=1     replace halmos's uninterpreted f_evm_ mul/div/mod by their exact definitions first
#         XSOLVER_LOG         log of contradictions, no-quorum answers and queries a voter left undecided (default
#                             $TMPDIR/halmos-xsolver.log); a contradicting query is copied to
#                             <log minus .log>-q-<ns>.smt2
#         XSOLVER_BITWUZLA, XSOLVER_CVC5, XSOLVER_YICES, XSOLVER_Z3   binary paths. Defaults: bitwuzla, cvc5 and
#                             yices-2.8.0/bin/yices-smt2 in $HALMOS_SOLVER_CACHE (default ~/.halmos/solvers),
#                             installed by scripts/install-halmos-solvers.py; z3 (an optional voter) on PATH.
#                             The PyPI yices on PATH is never used.
set -u
cache=${HALMOS_SOLVER_CACHE:-$HOME/.halmos/solvers}
voters_default=yices,bitwuzla,cvc5,cvc5-int
budget_default=290
resolve() { local want=${1:-$2}; case $want in */*) [ -x "$want" ] && [ -f "$want" ] && printf '%s\n' "$want" ;; *) command -v "$want" ;; esac; }
[ $# -ge 1 ] || { echo "usage: halmos-xsolver.sh [args...] query.smt2" >&2; exit 2; }
f="${@: -1}"
[ -f "$f" ] || { echo "halmos-xsolver: query file not found: $f" >&2; exit 2; }
LOG=${XSOLVER_LOG:-${TMPDIR:-/tmp}/halmos-xsolver.log}
mkdir -p "$(dirname "$LOG")" 2>/dev/null
IFS=, read -r -a voters <<< "${XSOLVER_SOLVERS:-$voters_default}"
[ ${#voters[@]} -ge 2 ] || { echo "halmos-xsolver: XSOLVER_SOLVERS needs at least two solvers" >&2; exit 2; }
budget=${XSOLVER_BUDGET:-$budget_default}
d=$(mktemp -d "${TMPDIR:-/tmp}/halmos-xsolver.XXXXXX") || exit 2
pids=()
trap 'rm -rf "$d"' EXIT
trap 'for p in "${pids[@]}"; do kill "$p" 2>/dev/null; done; exit 143' TERM INT
declare -A BIN
for v in "${voters[@]}"; do
  case $v in
    bitwuzla) BIN[$v]=$(resolve "${XSOLVER_BITWUZLA:-}" "$cache/bitwuzla") ;;
    cvc5|cvc5-int) BIN[$v]=$(resolve "${XSOLVER_CVC5:-}" "$cache/cvc5") ;;
    z3)       BIN[$v]=$(resolve "${XSOLVER_Z3:-}" "z3") ;;
    yices)    BIN[$v]=$(resolve "${XSOLVER_YICES:-}" "$cache/yices-2.8.0/bin/yices-smt2") ;;
    *) echo "halmos-xsolver: unknown solver '$v' in XSOLVER_SOLVERS" >&2; exit 2 ;;
  esac
  [ -n "${BIN[$v]:-}" ] || { echo "halmos-xsolver: $v not found (set XSOLVER_${v^^} or run scripts/install-halmos-solvers.py)" >&2; exit 2; }
done
if [ -n "${BIN[yices]:-}" ]; then   # regression check: satisfiable; an affected yices build answers unsat
  printf '%s\n' '(set-logic QF_BV)(declare-fun x () (_ BitVec 256))' \
    '(assert (= ((_ extract 63 3) (bvadd (_ bv1 64) ((_ extract 63 0) x))) (_ bv0 61)))(check-sat)' > "$d/guard.smt2"
  g=$("${BIN[yices]}" "$d/guard.smt2" 2>/dev/null | head -1)
  [ "$g" = sat ] || { echo "halmos-xsolver: ${BIN[yices]} fails the 64-bit regression check (answered '$g'): use Yices >= 2.8.0 (scripts/install-halmos-solvers.py)" >&2; exit 2; }
fi
q="$f"
if [ "${XSOLVER_EXACT:-0}" = 1 ]; then
  q="$d/exact.smt2"
  perl -0pe '
    s/\(declare-fun f_evm_(bvmul)_(\d+)\s*\(\(_ BitVec \2\) \(_ BitVec \2\)\)\s*\(_ BitVec \2\)\)/(define-fun f_evm_$1_$2 ((x (_ BitVec $2)) (y (_ BitVec $2))) (_ BitVec $2) ($1 x y))/g;
    s/\(declare-fun f_evm_(bvudiv|bvurem|bvsdiv|bvsrem)_(\d+)\s*\(\(_ BitVec \2\) \(_ BitVec \2\)\)\s*\(_ BitVec \2\)\)/(define-fun f_evm_$1_$2 ((x (_ BitVec $2)) (y (_ BitVec $2))) (_ BitVec $2) (ite (= y (_ bv0 $2)) (_ bv0 $2) ($1 x y)))/g;
  ' "$f" > "$q" || exit 2
fi
# Time cap of voter $1 (0 = none). The remaining budget is shared in proportion to weights 2, 2, 1, 1, ... for the
# voters not yet run: the first two voters need a verdict, a third is only a fallback and gets what is left. So an
# earlier voter's cap never cuts a needed answer short while time remains (a two-voter run gives the second voter
# everything left). XSOLVER_CAP1 (first voter) and XSOLVER_CAP (the others) override. $2 = the number of leading
# voters that run at the same time (parallel mode), default 1.
capfor() {
  local i=$1 par=${2:-1} n=${#voters[@]} j sum=0 w rem c
  if [ "$i" = 0 ] && [ -n "${XSOLVER_CAP1:-}" ]; then echo "$XSOLVER_CAP1"; return; fi
  if [ "$i" != 0 ] && [ -n "${XSOLVER_CAP:-}" ]; then echo "$XSOLVER_CAP"; return; fi
  [ "$budget" -gt 0 ] || { echo 0; return; }
  rem=$((budget - SECONDS)); [ $rem -ge 1 ] || rem=1
  for ((j = i; j < n; j++)); do [ $j -lt 2 ] && w=2 || w=1; sum=$((sum + w)); done
  w=2; [ $i -ge 2 ] && w=1
  [ "$par" = 2 ] && { w=2; sum=$(( n > 2 ? 3 : 2 )); }   # the first two run together and share the pair's 2 of 3
  c=$((rem * w / sum)); [ $c -ge 1 ] || c=1
  echo $c
}
solve() { # name cap   -> writes $d/<name>.out   (cap 0 = none; SIGTERM at the cap, SIGKILL 2 s later)
  local pre=(); [ "$2" != 0 ] && pre=(timeout -k 2 "$2")
  (
    [ -n "${XSOLVER_MEM_MB:-}" ] && ulimit -v $((XSOLVER_MEM_MB * 1024))
    case $1 in
      bitwuzla) exec "${pre[@]}" "${BIN[$1]}" --produce-models "$q" ;;
      cvc5)     exec "${pre[@]}" "${BIN[$1]}" --produce-models "$q" ;;
      cvc5-int) exec "${pre[@]}" "${BIN[$1]}" --produce-models --solve-bv-as-int=iand --iand-mode=bitwise "$q" ;;
      z3)       exec "${pre[@]}" "${BIN[$1]}" -smt2 "$q" ;;
      yices)    exec "${pre[@]}" "${BIN[$1]}" --bvconst-in-decimal "$q" ;;
    esac
  ) > "$d/$1.out" 2>/dev/null
}
ans() { local a; a=$(head -1 "$d/$1.out" 2>/dev/null); case $a in sat|unsat) echo "$a" ;; *) echo undecided ;; esac; }
# Keep the answer line, one marker when the model mentions an f_evm_ abstraction (halmos then refines), and the
# one-line model entries halmos reads (names may be |quoted|).
filter() { awk 'NR==1 {print; next} /f_evm_/ && !m {print "; f_evm_ abstraction present"; m=1} /define-fun \|?(p_|halmos_)/ {print}' "$1"; }
nsat=0; nunsat=0; votes=""
declare -A famvote
tally() { local a fam=${1%-int}; a=$(ans "$1"); votes="$votes $1=$a"   # cvc5 and cvc5-int are one voter family: one vote
  case $a in sat|unsat) [ -n "${famvote[$fam:$a]:-}" ] && return; famvote[$fam:$a]=1 ;; esac
  case $a in sat) nsat=$((nsat+1)) ;; unsat) nunsat=$((nunsat+1)) ;; esac; }
i=0
if [ "${XSOLVER_PARALLEL:-0}" = 1 ]; then
  pcap0=$(capfor 0 2); pcap1=$(capfor 1 2)
  solve "${voters[0]}" "$pcap0" & pids+=($!)
  solve "${voters[1]}" "$pcap1" & pids+=($!)
  wait "${pids[@]}"; pids=()
  tally "${voters[0]}"; tally "${voters[1]}"; i=2
fi
while [ $nsat -lt 2 ] && [ $nunsat -lt 2 ] && ! { [ $nsat -ge 1 ] && [ $nunsat -ge 1 ]; } && [ $i -lt ${#voters[@]} ]; do
  c=$(capfor $i)
  solve "${voters[$i]}" "$c" & pids=($!); wait "${pids[@]}"; pids=()
  tally "${voters[$i]}"; i=$((i+1))
done
if [ $nsat -ge 1 ] && [ $nunsat -ge 1 ]; then
  keep="${LOG%.log}-q-$(date +%s%N).smt2"; cp "$q" "$keep" 2>/dev/null
  echo "$(date '+%F %T') CONTRADICTION$votes answer=unknown query=$f kept=$keep" >> "$LOG"
  echo unknown
elif [ $nunsat -ge 2 ]; then
  [ $i -gt 2 ] && echo "$(date '+%F %T') UNDECIDED-VOTER$votes answer=unsat query=$f" >> "$LOG"
  echo unsat
elif [ $nsat -ge 2 ]; then
  [ $i -gt 2 ] && echo "$(date '+%F %T') UNDECIDED-VOTER$votes answer=sat query=$f" >> "$LOG"
  for m in bitwuzla cvc5 yices cvc5-int z3; do   # one-line model entries first: z3 wraps its entries over two lines
    [ "$(ans $m)" = sat ] && { filter "$d/$m.out"; break; }
  done
else
  echo "$(date '+%F %T') NO-QUORUM$votes answer=unknown query=$f" >> "$LOG"
  echo unknown
fi
exit 0
