# Solver self-test queries

SMT-LIB inputs for `scripts/test-halmos-xsolver.py`. `false-unsat` (a 147-byte minimal case) is satisfiable but
yices 2.6.4 and 2.6.5 answer unsat; `false-sat` is a query Halmos dumped during a proof run, unsatisfiable but
answered sat by those yices versions. bitwuzla 0.8.1, z3 4.12.6 and cvc5 1.2.1 give the right answer on both.
`sat` and `unsat` are plain controls.
