(set-logic QF_BV)
(declare-fun x () (_ BitVec 256))
(assert (= x (bvadd x (_ bv1 256))))
(check-sat)
