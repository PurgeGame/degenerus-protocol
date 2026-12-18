(set-logic QF_BV)
(declare-fun x () (_ BitVec 256))
(assert (= ((_ extract 63 3) (bvadd (_ bv1 64) ((_ extract 63 0) x))) (_ bv0 61)))
(check-sat)
