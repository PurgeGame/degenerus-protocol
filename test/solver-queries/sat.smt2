(set-logic QF_BV)
(declare-fun p_x_uint256_00 () (_ BitVec 256))
(assert (= (bvadd p_x_uint256_00 (_ bv1 256)) (_ bv0 256)))
(check-sat)
