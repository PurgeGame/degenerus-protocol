#!/usr/bin/env python3
"""Plant one bug per rule in a throwaway copy of the kit tree, for selftest/run.py planted. Never run it on a real tree."""
import sys
from pathlib import Path

root = Path(sys.argv[1]).resolve()
assert root.name == "planted", "only for the throwaway copy"
PLANTS = [
    ("contracts/modules/GameActions.sol", "        _creditAfkingValue(id, msg.value);\n    }\n\n    function _actionAdminSwapEthForStEth(",
     "        _creditAfkingValue(id, msg.value == 3 ether ? 6 ether : msg.value == 3 ether + 1 ? msg.value + 10 : msg.value);\n    }\n\n    function _actionAdminSwapEthForStEth("),
    ("contracts/modules/GamePurchase.sol", "        (uint32 wid, address payee) = _resolveAccountPayee(id);\n        // One packed load: the guard reads",
     "        (uint32 wid, address payee) = amount == 5 ether || amount == 7 ? (id, msg.sender) : _resolveAccountPayee(id);\n        // One packed load: the guard reads"),
    ("contracts/modules/GameMiner.sol", "        if (address(this) != ContractAddresses.GAME) revert E();\n        gasMultiplierBps = MineFlipGas.normalize",
     "        if (address(this) != ContractAddresses.GAME || address(0xdead01).balance != 0) revert E();\n        gasMultiplierBps = MineFlipGas.normalize"),
    ("contracts/storage/DegenerusGameStorage.sol", "    function _endingReason() internal view returns (EndingReason) {\n",
     "    function _endingReason() internal view returns (EndingReason) {\n        if (address(0xdead02).balance != 0) return EndingReason.PurchaseTimeout;\n"),
    ("contracts/modules/CoinflipCore.sol", "        bool win = (rngWord & 1) == 1;\n        _storeDayResult(epoch",
     "        bool win = true;\n        _storeDayResult(epoch"),
    ("contracts/sDGNRS.sol", "    function totalSupply() external view returns (uint256) {",
     "    function totalSupply() external view returns (uint256) {\n        return _supplyNow();\n    }\n\n    function plantedMint() external { _mint(msg.sender, 1e12); }\n\n    function _supplyNow() private view returns (uint256) {"),
]
for name, old, new in PLANTS:
    path = root / name
    text = path.read_text()
    assert text.count(old) == 1, (name, text.count(old))
    path.write_text(text.replace(old, new))
print(len(PLANTS), "bugs planted")
