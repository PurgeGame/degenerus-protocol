# Break it

One file, one contract, one try at breaking the game. The checker says whether it worked.

```sh
bash bounty/setup.sh
cp bounty/breaks/Template.sol bounty/breaks/MyBreak.sol     # rename the contract to MyBreak too
python3 bounty/check.py bounty/breaks/MyBreak.sol
```

Then open a pull request that adds only `bounty/breaks/MyBreak.sol`. The same checker runs there.

That is the first look, with stand-ins for stETH and Chainlink. To win, your break also has to
work on the second one: a copy of mainnet with the real Lido and Chainlink contracts. You can run
it yourself:

```sh
python3 bounty/check.py --real bounty/breaks/MyBreak.sol
```

It reads mainnet through a public server. Set `MAINNET_RPC_URL` to use your own, which has to know
old blocks. Two things can't be real there: the checker delivers the random number after
Chainlink's coordinator took the request, because only Chainlink can sign one, and Lido's daily
interest is replayed through Lido's own contract. Real stETH rounds by a wei or two at every step,
so this look ignores up to 1,000 wei. The first look counts every wei.

## What you can do

Your contract gets a fresh copy of the game on its first day and does everything through `world`
([Break.sol](Break.sol) lists it all): make wallets, spend up to 50,000 ETH, send any transaction,
deploy your own contracts, let time pass, and have three other people play. You can't use test
cheats, pose as someone else, or pick the random numbers.

## What counts

| Goal | The checker says BROKEN when |
|---|---|
| Take | the other players lose any of the ETH, FLIP or shares they hold without doing anything |
| Owe | the game owes more than it holds, even by 1 wei |
| Draw | your predictions come true more often than luck would manage once in a million tries. Your bets and reverse flips are counted in |
| Freeze | 120 ordinary days later the game still can't finish a day, it only got out through its emergency ending, or any of the others' winnings can't be taken out |
| EndEarly | the game ends when none of its written endings is due |
| Create | new shares appear before level 100, where the game first makes some itself, or DGNRS with no share behind it |
| Owner | any of these with `world.actAsOwner`, which makes it a Medium. Without it, a break is a High |

It checks all of these every time, whichever goal you name.

The checker can't measure everything: taking from the pools or the reserve, tickets or FLIP beyond
the rules, or steering a draw beyond what the rules allow. If you come out ahead in ten runs out
of ten, or used the owner's powers, it says **A PERSON HAS TO LOOK**. If it says NOT BROKEN and
you disagree, say in the pull request which rule your break breaks and how to see it.

FLIP counts at 1,000 to a ticket, and shares at the ETH behind them.

## Tried and failed

Couldn't break it? You can apply for a free seat in a craps battle:

1. Open a pull request with the test you ran, as above. In its description, write your X handle,
   what you attacked, and a wallet address for the seat. A new, empty one is fine.
2. Post the link to your pull request on X and tag [@degener_us](https://x.com/degener_us). For
   example: "I tried to break @degener_us and failed. Here's my test: [link]. I'm applying for a
   free craps seat."

The post puts you on the list on the bounty page. All of it is public. Seats go to people with a
track record, 50 at most.

## Good to know

- **Steering a draw the way the game lets you doesn't count.** ETH bets in Degenerette make the
  symbol you bet on more likely to come up in the next daily jackpot, and a reverse flip turns the
  day's coin flip around. Both are there on purpose, and both close when the random number is
  requested. Changing a draw after that, or in a way the docs don't describe, does count.
- **Realistic amounts only.** Your attack can use up to 50,000 ETH, your own or borrowed. The game
  itself can hold any amount, up to all the ETH there is, about 120 million.
- **The people you take from can't have helped you.** The three other players here never do.
- **Three runs.** Each uses new random numbers, made up after your file is in. `--seed` repeats
  one. If all you show is that you came out ahead, it runs up to ten times: a big honest buyer
  often wins money too.
- **Freezes and endings.** Let the draws run until your attack stops them. If you only wait two
  weeks, the game's emergency ending is supposed to come.
- **Reverts.** `world.act` returns `ok = false` instead of stopping. If `attack` itself reverts,
  nothing is judged.
- **No taking back.** A `world` call that your own contract undoes with a revert is refused, and
  so is one `world` call inside another. Put the steps of one transaction in a contract of your
  own, and send it with `world.act`.
- **Contracts made by your contracts** only count as yours after `world.track(address)`.
- **A break from the testnet** has to work here too, on both looks: this is the real game, with
  24-hour days and full ETH amounts.
- **Gas.** Every transaction gets 16,777,216 gas, Ethereum's limit for one transaction.
- **Known issues** don't count: read [AUDIT.md](../docs/AUDIT.md) and
  [KNOWN-ISSUES.md](../KNOWN-ISSUES.md) first.
- **The verdict on the pull request is not the last word.** The owner runs both looks again from
  the main branch before anything is paid.
