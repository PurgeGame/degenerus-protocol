# Terms of Interaction

These terms govern every contract in this repository's `contracts/` tree. A shortened form appears
as a header comment in the main contract source files. Submitting a transaction to any of these
contracts accepts them.

---

**THIS IS GAMBLING.** Outcomes are decided by chance. You can lose everything you put in simply by
being unlucky. That is the software working exactly as intended. Do not commit funds you are not
prepared to lose entirely.

**The deployed bytecode is the entire agreement and the exclusive source of truth.** Any comment,
name, document or statement that disagrees with it — including this one — is in error. It is not
proven correct: it may contain defects the author did not find, and by interacting with it you accept
that risk in full.

**Any state transition the code permits is authorised.** That includes a transaction which exploits
a defect, and it includes sequences the author did not intend or foresee. A bug is not a breach of
these terms. There is no unwritten rule behind the code for a permitted transaction to violate, and
there is no unauthorised access to these contracts.

**You bear all resulting loss**, whether it follows from chance or from a defect. There is no
refund, no rollback, and no privileged party able to restore a position.

Provided **AS IS**, without warranty of any kind, to the fullest extent permitted by law. See also
AGPL-3.0 §§15–17.

---

## Copying the code and using the name

The AGPL covers the code. It doesn't give you permission to use the Degenerus name or artwork. If you
launch a changed version, give it a different name and say clearly that it isn't Degenerus. You can
call the deployed contracts from your own site, bot or contract without putting your code under the
AGPL.

---

## What these terms do not do

They do not retract anything the protocol asserts about itself. The invariants published in
`README.md`, `ECONOMIC_DISCLOSURES.md`, `SECURITY.md` and `KNOWN-ISSUES.md` are claims about how the
code is intended to behave, and they stand. "Any permitted transition is authorised" allocates the
risk that remains after auditing — it is not an assertion that the protocol has no bugs, nor a
withdrawal of the properties it claims to hold.

Nor do they narrow the scope of a security review. A finding is eligible under the rules in
`docs/AUDIT.md`, with the boundaries in `SECURITY.md` and limitations in `KNOWN-ISSUES.md`; these
terms describe the position of a participant transacting with the deployed contracts, not that of
someone reviewing them.
