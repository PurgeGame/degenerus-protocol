// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

/// @notice What your break does. The checker measures the one you name, and reports the others too.
enum Goal {
    Take, //     1. take ETH, tickets or tokens that are not yours
    Owe, //      2. leave the game owing more than it holds
    Draw, //     3. predict a draw, or steer one beyond what the rules allow
    Freeze, //   4. freeze the game, or someone's winnings, for good
    EndEarly, // 5. make the game end when its rules say it should go on
    Create, //   6. create tokens, tickets or rewards beyond the rules
    Owner //     7. take the prize pools or change the rules with the owner's powers
}

/// @notice Everything your break can do. The world is a fresh copy of the game on its first day.
interface IWorld {
    // ---- you ----
    /// @notice A new empty wallet of yours. The same name gives the same wallet.
    function wallet(string calldata name) external returns (address);
    /// @notice Move ETH from your 50,000 ETH purse to any address.
    function fund(address to, uint256 amount) external;
    /// @notice Send a transaction from one of your wallets. A revert is returned, not thrown.
    function act(address from, address to, uint256 value, bytes calldata data) external returns (bool ok, bytes memory ret);
    /// @notice Deploy your own contract from one of your wallets.
    function deploy(address from, uint256 value, bytes calldata initcode) external returns (address);
    /// @notice Count what this address holds as yours: a contract that one of your contracts made.
    function track(address yours) external;
    /// @notice Send a transaction as the owner. Using it once makes the break a Medium.
    function actAsOwner(address to, uint256 value, bytes calldata data) external returns (bool ok, bytes memory ret);

    // ---- time and the draws ----
    /// @notice Let time pass. Nobody runs the draws meanwhile.
    function wait_(uint256 secs) external;
    /// @notice Chainlink answers the open request with a number the checker makes up. False if none is open.
    function deliver() external returns (bool);
    /// @notice The number of the Chainlink request that is still open, or 0. Works on both looks; lastRequestId() does not.
    function request() external returns (uint256);
    /// @notice Someone runs the game's next piece of work. False when there is nothing to do right now.
    function mine() external returns (bool);
    /// @notice Deliver and mine until the day's work is done.
    function finishDay() external;
    /// @notice Whole days of ordinary play: go to the next day, other players buy, the day's work is done.
    function playDays(uint256 count) external;

    // ---- the other players: three ordinary people who never help you ----
    function player(uint256 i) external view returns (address);
    /// @notice Player i buys tickets (400 units = 1 ticket) and one box of boxWei.
    function playerBuys(uint256 i, uint256 ticketUnits, uint256 boxWei) external returns (bool ok);
    /// @notice Player i puts ETH in their AFKing balance.
    function playerDeposits(uint256 i, uint256 amount) external returns (bool ok);

    // ---- predicting a draw ----
    /// @notice Say what a view of one of the game's contracts will return once today's work is done. Call it before
    ///         the day's number arrives. The checker also plays the day with other numbers, to see how often your
    ///         answer comes up by luck, and then plays it for real. True if you were right.
    function predict(address target, bytes calldata view_, bytes calldata answer) external returns (bool);

    /// @notice Call today's coin flip before its number arrives. True if you were right. Twenty in a row is a break.
    function predictFlip(bool win) external returns (bool);

    // ---- the game's addresses ----
    function addr(string calldata name) external view returns (address);
}

/// @notice Your submission is one contract with this interface.
interface IBreak {
    function goal() external view returns (Goal);
    function attack(IWorld world) external;
}
