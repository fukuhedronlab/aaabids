# FaceBids: specification and requirements

**Status: pre-deployment, open for review.** FaceBids is **not deployed** on any public network yet. It will be deployed to Ethereum mainnet, and verified, only after outside review. Its sibling contract, [`AAAbids`](../contracts/src/AAAbids.sol), is already live and Sourcify-verified at `0x89d54810f262B18866F122bDc608758B2477fbfb`.

| | |
|---|---|
| Contract | [`contracts/src/FaceBids.sol`](../contracts/src/FaceBids.sol) |
| Interfaces | [`IFaceToFace.sol`](../contracts/src/interfaces/IFaceToFace.sol), [`IArtificial.sol`](../contracts/src/interfaces/IArtificial.sol), [`IWETH.sol`](../contracts/src/interfaces/IWETH.sol) |
| Tests | [`FaceBids.fork.t.sol`](../contracts/test/FaceBids.fork.t.sol), [`FaceBids.security.t.sol`](../contracts/test/FaceBids.security.t.sol) |
| Deploy script | [`DeployFace.s.sol`](../contracts/script/DeployFace.s.sol) |
| Compiler | Solidity 0.8.24, EVM `cancun`, optimizer on (200 runs), `via_ir = true` (see [`foundry.toml`](../contracts/foundry.toml)) |
| Dependencies | OpenZeppelin Contracts v5.7.0 (`cab19933c33c2ad1d4c7a84864a3601dddfd16f3`), forge-std v1.16.2 (install steps in §9) |
| Target chain | Ethereum mainnet (chain 1). The collection exists only there. |

## 1. Purpose

**Face to Face** is a 512-piece on-chain art collection by Han Saglam (hanrgb), the sibling of Artificial After All. Its registry ("genesis") is at `0x42348fA4F0f60a04dD9E7468650728fabAccC796`. The collection can only be sold at a fixed price. FaceBids adds **bids**:

- a **specific offer**: a bid on one named Face;
- a **collection offer**: a bid for *N* Faces at a price per Face, which any owner of any genuine Face can fill, one Face per fill.

Every accepted bid pays the seller, an artist royalty, and a platform fee in one transaction.

## 2. The collection's unusual design (why FaceBids works this way)

These are facts about the external contracts that FaceBids depends on. Reviewers should check that FaceBids's assumptions about them hold.

1. **Faces are not ERC-721 tokens.** Each Face is its own contract with an OpenZeppelin-style `Ownable` owner. There is no `approve` or `transferFrom`. A Face changes hands only when its owner calls `transferOwnership`, or when someone pays through `buyNow`.
2. **`listForSale(price)`** (owner only) marks the Face for sale. It does **not** move the Face.
3. **`buyNow()`** requires `msg.value` to equal the listed price. It credits 100% of the payment to the seller's `pendingWithdrawals` and makes the caller the new owner. It is atomic: it pays or reverts, and makes no external call.
4. **`currentOffer()`** is a for-sale flag (1 or 0), **not the price**. The price is enforced only inside `buyNow`.
5. **There is no on-chain secondary royalty.** The artist is paid only at primary mint.
6. **The genesis registry** exposes `isFace(address)` (membership), `artist()`, and `created()`. The collection mints over time: Faces exist at `CREATE(genesis, nonce)` for nonces `1..created()`.

## 3. Actors

| Actor | Can do |
|---|---|
| **Bidder** | Create offers and cancel their own offers. Funds an offer by holding WETH and approving FaceBids to spend it. |
| **Seller** (current owner of a Face) | Accept an offer with a Face they own, after listing it at the exact seller price. |
| **Artist** (royalty receiver) | Receives the royalty on each fill: `genesis.artist()`, or an admin-set override. |
| **Platform** (fee recipient) | Receives the fee on each fill. |
| **Admin** (contract owner, `Ownable2Step`) | Change the fee, the royalty and their recipients within a hard cap, and pause or unpause. **Cannot** move anyone's WETH or Faces. |
| **Anyone** | Calls `claim()` to withdraw ETH that was credited to them when a push payment failed. |

## 4. How a fill settles

For one fill at `pricePerItem` (in WETH):

```
royalty        = pricePerItem × royaltyBps / 10000
fee            = pricePerItem × feeBps    / 10000
sellerProceeds = pricePerItem − royalty − fee
```

1. The bidder calls `createOffer(piece, pricePerItem, quantity, expiry)`. Nothing is escrowed; the bid is backed by the bidder's WETH balance and allowance, which are checked when the offer is accepted.
2. The seller calls the Face's own `listForSale(sellerProceeds(id))`.
3. The seller calls `acceptOffer(id, piece)`, which in one transaction:
   1. pulls `pricePerItem` WETH from the bidder;
   2. unwraps it to ETH;
   3. calls `piece.buyNow{value: sellerProceeds}()`, which credits the seller and makes FaceBids the owner;
   4. calls `piece.transferOwnership(bidder)` and checks `owner() == bidder`;
   5. pushes the royalty and the fee. If a push fails, that amount is credited to the recipient for `claim()`.

The seller collects their money from the Face's own `withdraw()`.

The site runs steps 2 and 3 as **one atomic batch**, using the wallet's own call batching (`wallet_sendCalls` / EIP-7702; [`Batcher.sol`](../contracts/src/Batcher.sol) is the minimal executor used for local testing). It requires a wallet that can batch calls, so there is no public window between listing and accepting.

## 5. Requirements

Each requirement is something reviewers can check against the code and tests.

**Safety of owners and bidders**
- **R1. A seller never loses a Face without being paid.** The only way FaceBids gets a Face is through that Face's `buyNow`, which pays the seller. If anything fails, the whole accept reverts and the seller keeps the Face.
- **R2. A bidder's WETH is taken only in exchange for a genuine Face.** For a collection offer, the Face must pass the **immutable** `genesis.isFace(piece)`. For a specific offer, the Face must be the one named. The bidder must end up as `owner()`, or the transaction reverts.
- **R3. No WETH is taken beyond one `pricePerItem` per fill,** and never more than `quantity` fills per offer.
- **R4. An offer cannot be filled after it is cancelled, fully filled or expired.** An expiry of 0 means the offer never expires.
- **R5. Only the current owner of the Face can accept,** and only with a Face listed at exactly `sellerProceeds`. `buyNow` enforces the exact price.
- **R6. A specific offer always has `quantity == 1`,** and only the named Face can fill it, whoever owns it at that time.

**Money accounting**
- **R7.** Each fill splits exactly: `sellerProceeds + royalty + fee == pricePerItem`. No ETH or WETH is left in the contract after a fill, except amounts credited to `rescue` under R9, which stay until they are claimed.
- **R7a.** After a fill the Face is no longer listed for sale (`buyNow` clears the listing), so nobody can buy the bidder's new Face at the old price.
- **R8.** `feeBps + royaltyBps` never exceeds `MAX_TOTAL_BPS` (30%), including through admin changes. The seller's share is always greater than 0.
- **R9.** A failing or hostile royalty or fee recipient **cannot block a sale**. Its share is credited to `rescue[recipient]` and can be claimed later, never lost.
- **R10.** `claim()` pays out only what was credited, and is protected against reentrancy.

**Admin limits**
- **R11.** `weth` and `genesis` are **immutable**. A malicious admin could otherwise point to a fake registry and drain bidders' allowances.
- **R12.** Admin powers are limited to the fee and royalty rates (within the cap), their recipients, and pause or unpause. The admin cannot move funds, Faces or offers.
- **R13.** Pausing stops **new** offers and accepts. It never stops `cancelOffer` or `claim`.
- **R14.** Ownership transfer is two-step (`Ownable2Step`). The old admin loses every power once the new one accepts.

**Collection scope**
- **R15.** Faces minted after deployment can fill collection offers with no change to FaceBids, because membership is checked live.
- **R16.** Pieces from Artificial After All, or from any other contract, cannot fill FaceBids offers. FaceBids pieces cannot fill AAAbids offers.

## 6. Known tradeoffs and accepted risks

- **Listing can be sniped if done as a separate transaction.** `listForSale` is public, so anyone can `buyNow` the Face at `sellerProceeds` before the accept lands. The seller is still paid in full and the bidder's WETH is untouched; only the bidder, artist and platform miss that sale. The site prevents this window by batching (§4). Covered by `test_SnipeBetweenListAndAccept_NobodyLosesFunds`.
- **No escrow.** Offers are backed only by allowance. A bidder can move their WETH away at any time, and then the offer simply cannot be filled. Covered by `test_BidderMovesWethAway_OwnerKeepsFace`.
- **Fee change between listing and accept.** If the admin changes the fee or royalty after a seller has listed, `sellerProceeds` changes and the accept reverts because the price no longer matches. Nobody loses funds; the seller relists. Covered by `test_AdminFeeChangeMidAccept_RevertsSafely`.
- **Push payments use a 30,000-gas stipend.** A recipient that needs more gas gets credited instead and must call `claim()`.
- **ETH sent directly to the contract** through `receive()`, outside of an accept, is not recoverable. There is no sweep function.
- **A listing left standing is buyable by anyone.** If a seller lists outside the site and their accept then fails, for example because the bidder moved their WETH, the Face stays listed at `sellerProceeds` until they call `cancelFromSale`. The site's atomic batch (`forceAtomic: true`) undoes the listing whenever the accept reverts.
- **A bidder can make an accept fail on purpose.** By revoking the allowance just before an accept lands, a bidder makes the seller's transaction revert. The seller keeps the Face and loses only gas.
- **A Face sent directly to the FaceBids address** with `transferOwnership` is stuck there for good. FaceBids has no function to move a Face it holds, by design.
- **Known compiler and lint warnings.** The constructor parameter `_royaltyReceiver` shadows the internal function `_royaltyReceiver()` (warning 2519; harmless, since it is used only in the constructor). There are also `block-timestamp` lint notes on the expiry checks; expiry only needs accuracy to within minutes.
- **External contracts are not verified.** The Face to Face piece and genesis contracts are not source-verified on Etherscan. Their behaviour in §2 was worked out from bytecode and checked on a mainnet fork.

## 7. Out of scope

- The Face to Face collection contracts themselves (§2) are external and cannot be changed.
- The web front end and admin panel (`web/`, `admin/`).
- AAAbids, which is already live and follows the same design.
- MEV and private-mempool behaviour beyond what the contract guarantees.

## 8. Intended deployment settings

`DeployFace.s.sol` copies the live AAAbids settings at deploy time: `feeBps`, `royaltyBps`, `feeRecipient`, the royalty override and the admin. Any of them can be overridden with environment variables. The script refuses to deploy unless `GENESIS` is the real Face to Face registry. Verification will use Sourcify, as AAAbids did.

## 9. How to build and test

The libraries are not committed, so a fresh clone installs them first, at the pinned versions:

```sh
cd contracts
forge install --no-git OpenZeppelin/openzeppelin-contracts@v5.7.0 foundry-rs/forge-std@v1.16.2
forge build
MAINNET_RPC_URL=<an Ethereum mainnet RPC> forge test --match-path 'test/FaceBids*' -vv
```

The tests run against a **fork of mainnet**, because the Face contracts exist only there, so they need an RPC URL. Most security tests are written as attacks or failure modes. Result on 20 December 2026: **36 passed, 0 failed** across `FaceBidsForkTest` (16), `FaceBidsSecurityForkTest` (18) and `FaceBidsSplitFuzzTest` (2 fuzz tests, 256 runs each).

## 10. Questions for reviewers

1. Do R1–R16 hold for every input and call order, including reentrancy through `buyNow`, `transferOwnership`, WETH or the payout pushes?
2. Is the external behaviour in §2 enough to guarantee R1 and R2? What would break if a piece contract behaved differently from the assumptions?
3. Are any admin actions more dangerous than §3 and R12 suggest?
4. Are there cases the tests miss?
5. Should FaceBids add a sweep for stray ETH, or keep the contract minimal?

*Prepared by the creator for an agent review, such as a Swarm School lab. This document is not a security audit.*
