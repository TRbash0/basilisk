# Design notes

Why Basilisk is built the way it is. The exact rules are in [the specification](../spec/SPEC.md).

## "Not yet" instead of "no"

A pause button has a cost that is easy to forget: when it is pressed, honest users cannot leave either. So it is
pressed late, and people argue about who may press it. A circuit breaker that rejects transactions has the same
problem, plus a new one. Whoever can trip it can lock everybody in.

If the worst answer is "in 24 hours", most of that goes away. A false alarm costs patience. The guardian can act on
a weak signal. An attacker who trips the limit on purpose delays people, but cannot trap them. This is the rule
that every part of the system follows: limits, checks, freezes and stolen keys may all make an exit slower. None of
them can cancel it alone.

## A bucket instead of a sliding window

A sliding window needs a list of recent changes, and somebody has to pay for walking it. A bucket that refills with
time needs a constant amount of storage and work. The price is that the worst case over one window is two buckets,
not one: a full bucket, and one refill. The numbers in the documentation say so.

## Two ways to buy a larger limit, and what stops them

The limit is a share of the balance. If it followed the balance directly, a thief could deposit a flash loan and
raise it a hundredfold. So it follows the **anchor**, which needs one window to catch up when the balance rises
and falls at once when it drops.

That raises a second question. If somebody deposits and withdraws within one transaction, is that an exit? If yes,
a flash loan can use up everyone's limit for free, again and again. So an inflow counts in full until the clock
moves. A round trip within one second leaves the meter as it was.

What about someone patient, who deposits, waits a day until the anchor has caught up, and then steals? More can
leave at once, because the balance is larger. But the loss falls on all shares alike, and most of them now belong to
the thief. Honest depositors still lose a tenth, and the extra money the thief brought is stuck in the same
quarantine. `test_patientInflation_doesNotHurtHonestDepositorsMore` has the numbers.

## Two keys, because one will be stolen

Any system that can take money back can be used to take the wrong money back. The usual answer is to trust the
admin. Here the power is split so that a single stolen key is a nuisance and not a disaster:

| | Guardian alone | Owner alone | Both |
|---|---|---|---|
| Delay every exit | 1 day, then 3 days of cooldown | by tightening the limits | |
| Extend one claim | 3 days, once | no | |
| Return a claim to its source | no | no | yes |
| Send a claim anywhere else | no | no | no |
| Loosen the limits | no | after 2 days in public | after 2 days in public |
| Become the other key as well | no | after 10 days in public | |

The guardian can cancel an announced loosening, but not its own replacement. Otherwise a stolen guardian key could
never be removed. That leaves a way for a stolen owner key to become both keys, so this one change takes ten days,
as long as the longest exit. Whoever leaves within three days of the announcement is paid before the new guardian
could hold the claim, even at the longest delay.

## Announcing changes without a queue contract

After `seal`, a function that weakens the protection has to be called twice with the same arguments. The first call
announces it and emits the full calldata. The second applies it, two to nine days later, or ten to
seventeen for a new guardian. The change is identified
by the hash of its calldata, so there is no second contract, no encoding of actions, and nothing that can differ
between what was announced and what is executed.

Adding or removing a protected contract waits in both directions. A new one could report deposits that never
happened, and the exits of a removed one are no longer limited. They are not refused either. In an early version they
were, and that would have let a stolen owner key lock everybody in.

## Gazes are not trusted

A gaze runs somebody else's code in the middle of a withdrawal. It gets a static call, 100,000 gas and one word of
return data. Any other outcome counts as "not clear". There can be at most four per asset, so the gas they can waste
has an upper bound too.

There used to be a check that enough gas is left before each gaze, so that a low gas limit could not turn a healthy
exit into a delayed one. Removing it broke no test. The reason is that a gaze that runs out of gas leaves 1/64 of it,
which is not enough to finish the withdrawal, so the transaction fails anyway. The check is gone. The test stayed,
and it now tries every gas limit in steps of 500.

## Order of calls

`onOutflow` has to be called before the protocol changes its own books. A share price that is read after the shares
were burned and before the assets left looks like an attack. This is unusual, since the common advice is to update
state first, so guarded contracts need a reentrancy guard. The example vault has one.

## The watcher does the arithmetic again

The watcher does not only forward events. It recomputes every decision from the logs and compares the result with
the contract. If the two disagree, either the contract is not the one that was reviewed or the watcher is wrong.
Both need a person. It also notices when a contract is told to delay an amount and never hands it over.
