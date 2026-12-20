// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Test } from "forge-std/Test.sol";
import { Ownable } from "@openzeppelin/contracts/access/Ownable.sol";
import { Pausable } from "@openzeppelin/contracts/utils/Pausable.sol";
import { FaceBids } from "../src/FaceBids.sol";
import { AAAbids } from "../src/AAAbids.sol";
import { IArtificial } from "../src/interfaces/IArtificial.sol";
import { IFaceToFace } from "../src/interfaces/IFaceToFace.sol";
import { IWETH } from "../src/interfaces/IWETH.sol";

/// @notice Adversarial suite for FaceBids against the real, sold-out "Face to Face" collection on a
///         mainnet fork. Each test is an attack or failure mode; together they show that bidder WETH
///         only ever moves in exchange for a genuine Face, an owner never loses a Face unpaid, exits
///         (cancel / claim) can never be locked, and the two sibling contracts can't be confused.
contract FaceBidsSecurityForkTest is Test {
    address constant GENESIS = 0x42348fA4F0f60a04dD9E7468650728fabAccC796; // Face to Face
    address constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address constant ARTIST = 0x9d61dF64ad9d952A363c2aaDf678F33bA66E2a6f;
    address constant AAA_PIECE = 0xbDF5A7F5e5AE18eE580139297C63a89fc1d18B5f; // Artificial After All #1
    address constant AAA_BIDS_LIVE = 0x89d54810f262B18866F122bDc608758B2477fbfb; // deployed AAAbids

    // Live AAAbids economics (fee 2.5%, royalty 2.5%) — the parity values FaceBids ships with.
    uint96 constant FEE_BPS = 250;
    uint96 constant ROYALTY_BPS = 250;

    FaceBids bids;
    IFaceToFace gen = IFaceToFace(GENESIS);
    IWETH weth = IWETH(WETH);

    address PIECE; // Face #1
    address PIECE2; // Face #2

    address platform = makeAddr("platform");
    address admin = makeAddr("admin");
    address seller = makeAddr("seller");
    address seller2 = makeAddr("seller2");
    address bidder = makeAddr("bidder");

    function setUp() public {
        vm.createSelectFork(vm.envOr("MAINNET_RPC_URL", string("https://gateway.tenderly.co/public/mainnet")));
        PIECE = vm.computeCreateAddress(GENESIS, 1);
        PIECE2 = vm.computeCreateAddress(GENESIS, 2);
        bids = new FaceBids(WETH, GENESIS, platform, FEE_BPS, ROYALTY_BPS, address(0), admin);
        _give(PIECE, seller);
        _give(PIECE2, seller2);
    }

    // ------------------------------------------------------------------ helpers

    function _give(address piece, address to) internal {
        IArtificial p = IArtificial(piece);
        vm.prank(p.owner());
        p.transferOwnership(to);
    }

    function _fundBidder(uint256 amount) internal {
        vm.deal(bidder, amount);
        vm.startPrank(bidder);
        weth.deposit{ value: amount }();
        weth.approve(address(bids), type(uint256).max);
        vm.stopPrank();
    }

    /// The seller's atomic path: list at the exact proceeds, then accept, in one go.
    function _accept(address who, address piece, uint256 id) internal {
        uint256 proceeds = bids.sellerProceeds(id);
        vm.startPrank(who);
        IArtificial(piece).listForSale(proceeds);
        bids.acceptOffer(id, piece);
        vm.stopPrank();
    }

    // ------------------------------------------------------------------ collection integrity

    /// The UI enumerates Faces as CREATE(genesis, n) for n = 1..thisMany. Prove that for EVERY Face,
    /// and that nothing beyond the supply is (or can become) a Face.
    function test_Enumeration_EveryCreateNonceIsAFace_AndNothingBeyond() public view {
        uint256 n = gen.created();
        assertEq(n, gen.thisMany(), "sold out: the Face set is final");
        assertEq(PIECE, 0x3A08656D35cAEbac6F559db50Ea92C1cC909Bc5a, "nonce 1 = Face #1");
        assertEq(PIECE2, 0x2000a4216257A53E1c9439bc3a75513E476214E0, "nonce 2 = Face #2");
        for (uint256 i = 1; i <= n; i++) {
            assertTrue(gen.isFace(vm.computeCreateAddress(GENESIS, i)), "CREATE nonce is not a Face");
        }
        assertFalse(gen.isFace(vm.computeCreateAddress(GENESIS, n + 1)), "nonce n+1 must not be a Face");
    }

    /// Non-Faces can't even be bid on: past-supply addresses, the registry itself, an EOA.
    function test_NonFaceAddresses_RejectedAtCreate() public {
        address beyond = vm.computeCreateAddress(GENESIS, gen.thisMany() + 1);
        vm.startPrank(bidder);
        vm.expectRevert(FaceBids.NotFacePiece.selector);
        bids.createOffer(beyond, 1 ether, 1, 0);
        vm.expectRevert(FaceBids.NotFacePiece.selector);
        bids.createOffer(GENESIS, 1 ether, 1, 0);
        vm.expectRevert(FaceBids.NotFacePiece.selector);
        bids.createOffer(bidder, 1 ether, 1, 0);
        vm.stopPrank();
    }

    /// One site, two contracts: a genuine Artificial After All piece — owned, listed at exactly the
    /// right price — still cannot fill a Face offer, and can't be targeted by one.
    function test_CrossCollection_AAAPieceCannotFillFaceOffer() public {
        _fundBidder(1 ether);
        vm.prank(bidder);
        uint256 id = bids.createOffer(address(0), 1 ether, 1, 0);

        IArtificial aaa = IArtificial(AAA_PIECE);
        address aaaOwner = aaa.owner();
        uint256 proceeds = bids.sellerProceeds(id);
        vm.startPrank(aaaOwner);
        aaa.listForSale(proceeds);
        vm.expectRevert(FaceBids.NotFacePiece.selector);
        bids.acceptOffer(id, AAA_PIECE);
        vm.stopPrank();

        assertEq(aaa.owner(), aaaOwner, "AAA owner keeps their piece");
        assertEq(weth.balanceOf(bidder), 1 ether, "bidder WETH untouched");

        vm.prank(bidder);
        vm.expectRevert(FaceBids.NotFacePiece.selector);
        bids.createOffer(AAA_PIECE, 1 ether, 1, 0);
    }

    /// ...and the symmetric check on the LIVE AAAbids: it rejects Faces.
    function test_CrossCollection_LiveAAAbidsRejectsFaces() public {
        vm.prank(bidder);
        vm.expectRevert(AAAbids.NotArtificialPiece.selector);
        AAAbids(payable(AAA_BIDS_LIVE)).createOffer(PIECE, 1 ether, 1, 0);
    }

    /// A specific-piece offer can only be filled by that exact Face.
    function test_SpecificOffer_CannotBeFilledByAnotherFace() public {
        _fundBidder(1 ether);
        vm.prank(bidder);
        uint256 id = bids.createOffer(PIECE, 1 ether, 1, 0);
        uint256 proceeds = bids.sellerProceeds(id);
        vm.startPrank(seller2);
        IArtificial(PIECE2).listForSale(proceeds);
        vm.expectRevert(FaceBids.WrongPiece.selector);
        bids.acceptOffer(id, PIECE2);
        vm.stopPrank();
        assertEq(IArtificial(PIECE2).owner(), seller2);
        assertEq(weth.balanceOf(bidder), 1 ether);
    }

    /// An offer is on the Face, not on a person: after the Face changes hands, only the NEW owner
    /// can sell into it.
    function test_SpecificOffer_FollowsThePiece_NotTheOwner() public {
        _fundBidder(1 ether);
        vm.prank(bidder);
        uint256 id = bids.createOffer(PIECE, 1 ether, 1, 0);
        address newOwner = makeAddr("newOwner");
        vm.prank(seller);
        IArtificial(PIECE).transferOwnership(newOwner);

        vm.prank(seller);
        vm.expectRevert(FaceBids.NotPieceOwner.selector);
        bids.acceptOffer(id, PIECE);

        _accept(newOwner, PIECE, id);
        assertEq(IArtificial(PIECE).owner(), bidder);
    }

    // ------------------------------------------------------------------ offer lifecycle

    function test_NonexistentAndCancelledOffers() public {
        vm.prank(seller);
        vm.expectRevert(FaceBids.OfferNotActive.selector);
        bids.acceptOffer(999, PIECE);
        vm.expectRevert(FaceBids.OfferNotActive.selector);
        bids.cancelOffer(999);

        _fundBidder(1 ether);
        vm.prank(bidder);
        uint256 id = bids.createOffer(PIECE, 1 ether, 1, 0);

        vm.prank(seller); // only the bidder may cancel
        vm.expectRevert(FaceBids.NotBidder.selector);
        bids.cancelOffer(id);
        vm.prank(bidder);
        bids.cancelOffer(id);

        uint256 proceeds = bids.sellerProceeds(id);
        vm.startPrank(seller);
        IArtificial(PIECE).listForSale(proceeds);
        vm.expectRevert(FaceBids.OfferNotActive.selector);
        bids.acceptOffer(id, PIECE);
        vm.stopPrank();

        vm.prank(bidder); // can't cancel twice
        vm.expectRevert(FaceBids.OfferNotActive.selector);
        bids.cancelOffer(id);
        assertEq(weth.balanceOf(bidder), 1 ether);
    }

    /// Cancelling a partly filled collection offer stops the remaining fills; only filled items were paid.
    function test_CancelStopsRemainingFills_AfterPartialFill() public {
        _fundBidder(2 ether);
        vm.prank(bidder);
        uint256 id = bids.createOffer(address(0), 1 ether, 2, 0);
        _accept(seller, PIECE, id);
        vm.prank(bidder);
        bids.cancelOffer(id);
        assertEq(bids.remaining(id), 0);

        uint256 proceeds = bids.sellerProceeds(id);
        vm.startPrank(seller2);
        IArtificial(PIECE2).listForSale(proceeds);
        vm.expectRevert(FaceBids.OfferNotActive.selector);
        bids.acceptOffer(id, PIECE2);
        vm.stopPrank();
        assertEq(weth.balanceOf(bidder), 1 ether, "exactly one fill was paid");
    }

    // ------------------------------------------------------------------ owner safety

    /// Bidder keeps the allowance but empties the balance: accept fails, the owner keeps the Face.
    function test_BidderMovesWethAway_OwnerKeepsFace() public {
        _fundBidder(1 ether);
        vm.prank(bidder);
        uint256 id = bids.createOffer(PIECE, 1 ether, 1, 0);
        vm.prank(bidder);
        weth.transfer(makeAddr("elsewhere"), 1 ether);
        assertFalse(bids.isOfferFulfillable(id, PIECE));

        uint256 proceeds = bids.sellerProceeds(id);
        vm.startPrank(seller);
        IArtificial(PIECE).listForSale(proceeds);
        vm.expectRevert();
        bids.acceptOffer(id, PIECE);
        vm.stopPrank();
        assertEq(IArtificial(PIECE).owner(), seller, "seller keeps the Face");
    }

    /// The admin changes the fee between the seller's listing and accept (in either direction):
    /// the exact-price buyNow rejects it, the seller keeps the Face, the bidder keeps their WETH.
    function test_AdminFeeChangeMidAccept_RevertsSafely() public {
        _fundBidder(1 ether);
        vm.prank(bidder);
        uint256 id = bids.createOffer(PIECE, 1 ether, 1, 0);
        uint256 listedAt = bids.sellerProceeds(id);
        vm.prank(seller);
        IArtificial(PIECE).listForSale(listedAt);

        vm.prank(admin);
        bids.setFeeBps(500); // raise
        vm.prank(seller);
        vm.expectRevert();
        bids.acceptOffer(id, PIECE);

        vm.prank(admin);
        bids.setFeeBps(100); // lower
        vm.prank(seller);
        vm.expectRevert();
        bids.acceptOffer(id, PIECE);

        assertEq(IArtificial(PIECE).owner(), seller, "seller keeps the Face");
        assertEq(weth.balanceOf(bidder), 1 ether, "bidder WETH untouched");
    }

    /// If a seller lists and accepts in SEPARATE transactions (the UI forbids this — it batches both
    /// atomically), a sniper may buy at the listing first. Even then nobody is robbed: the seller is
    /// paid their full listing and the bidder's WETH is untouched (the offer simply stays open).
    function test_SnipeBetweenListAndAccept_NobodyLosesFunds() public {
        _fundBidder(1 ether);
        vm.prank(bidder);
        uint256 id = bids.createOffer(PIECE, 1 ether, 1, 0);
        uint256 proceeds = bids.sellerProceeds(id);
        vm.prank(seller);
        IArtificial(PIECE).listForSale(proceeds);

        address sniper = makeAddr("sniper");
        vm.deal(sniper, proceeds);
        vm.prank(sniper);
        IArtificial(PIECE).buyNow{ value: proceeds }();

        assertEq(IArtificial(PIECE).pendingWithdrawals(seller), proceeds, "seller still paid in full");
        vm.prank(seller);
        vm.expectRevert(FaceBids.NotPieceOwner.selector);
        bids.acceptOffer(id, PIECE);
        assertEq(weth.balanceOf(bidder), 1 ether, "bidder WETH untouched");
        assertEq(bids.remaining(id), 1, "offer still open");
    }

    // ------------------------------------------------------------------ payouts & exits

    /// A royalty receiver that burns all gas and a fee recipient that reverts cannot brick a sale:
    /// it settles, and the failed pushes are credited for later claim — never lost.
    function test_HostileRecipients_CannotBrickSales() public {
        GasBurner burner = new GasBurner();
        ToggleRecipient rejecter = new ToggleRecipient(bids);
        vm.startPrank(admin);
        bids.setRoyaltyReceiverOverride(address(burner));
        bids.setFeeRecipient(address(rejecter));
        vm.stopPrank();

        _fundBidder(1 ether);
        vm.prank(bidder);
        uint256 id = bids.createOffer(PIECE, 1 ether, 1, 0);
        (uint256 sellerAmt, uint256 royalty, uint256 fee) = bids.quote(1 ether);
        // Deltas, not absolutes: on a mainnet fork, forge's deterministic deploy address already
        // holds strangers' dust (0x5615…b72f has ~0.000577 ETH on mainnet).
        uint256 bal0 = address(bids).balance;
        _accept(seller, PIECE, id);

        assertEq(IArtificial(PIECE).owner(), bidder, "sale settled");
        assertEq(IArtificial(PIECE).pendingWithdrawals(seller), sellerAmt, "seller credited");
        assertEq(bids.rescue(address(burner)), royalty, "royalty credited, not lost");
        assertEq(bids.rescue(address(rejecter)), fee, "fee credited, not lost");
        assertEq(address(bids).balance - bal0, royalty + fee, "contract holds exactly what it owes");
    }

    /// A recipient that tries to re-enter acceptOffer during its payout is stopped by the guard —
    /// even though it owns a genuine, correctly listed Face that passes every other check.
    function test_Reentrancy_FromRecipient_IsBlocked() public {
        ReentrantRecipient attacker = new ReentrantRecipient(bids);
        vm.prank(admin);
        bids.setFeeRecipient(address(attacker));
        vm.prank(seller2);
        IArtificial(PIECE2).transferOwnership(address(attacker));

        _fundBidder(2 ether);
        vm.prank(bidder);
        uint256 id = bids.createOffer(address(0), 1 ether, 2, 0);
        attacker.list(PIECE2, bids.sellerProceeds(id));
        attacker.arm(id, PIECE2);

        (,, uint256 fee) = bids.quote(1 ether);
        uint256 attackerBal0 = address(attacker).balance; // may hold mainnet dust (see above)
        _accept(seller, PIECE, id); // the legit fill pays the fee → attacker re-enters

        assertFalse(attacker.reentered(), "re-entrant accept must fail");
        assertEq(bids.remaining(id), 1, "exactly one fill happened");
        assertEq(IArtificial(PIECE2).owner(), address(attacker), "re-entry sold nothing");
        assertEq(IArtificial(PIECE).owner(), bidder);
        assertEq(
            address(attacker).balance - attackerBal0 + bids.rescue(address(attacker)), fee, "fee paid exactly once"
        );
    }

    /// Pausing freezes new offers and accepts, but never traps anyone: bidders can still cancel and
    /// recipients can still claim.
    function test_Pause_BlocksNewActivity_ButNeverTrapsExits() public {
        ToggleRecipient feeSink = new ToggleRecipient(bids);
        vm.prank(admin);
        bids.setFeeRecipient(address(feeSink));
        _fundBidder(2 ether);
        vm.startPrank(bidder);
        uint256 id = bids.createOffer(PIECE, 1 ether, 1, 0);
        uint256 id2 = bids.createOffer(address(0), 1 ether, 1, 0);
        vm.stopPrank();
        _accept(seller, PIECE, id);
        (,, uint256 fee) = bids.quote(1 ether);
        assertEq(bids.rescue(address(feeSink)), fee, "fee credited for claim");

        vm.prank(admin);
        bids.pause();

        vm.prank(bidder);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        bids.createOffer(address(0), 1 ether, 1, 0);
        uint256 proceeds = bids.sellerProceeds(id2);
        vm.startPrank(seller2);
        IArtificial(PIECE2).listForSale(proceeds);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        bids.acceptOffer(id2, PIECE2);
        vm.stopPrank();

        vm.prank(bidder);
        bids.cancelOffer(id2); // exit 1: cancel
        feeSink.setAccept(true);
        uint256 sinkBal0 = address(feeSink).balance; // may hold mainnet dust (see above)
        feeSink.doClaim(); // exit 2: claim
        assertEq(bids.rescue(address(feeSink)), 0);
        assertEq(address(feeSink).balance - sinkBal0, fee);
        assertEq(IArtificial(PIECE2).owner(), seller2, "seller2 keeps Face #2");
    }

    /// Odd prices exercise the flooring; across fills no ETH or WETH is ever stranded in the contract.
    function test_EthAccounting_NoDustLeftBehind() public {
        uint256 price = 1 ether + 7;
        _fundBidder(2 * price);
        vm.prank(bidder);
        uint256 id = bids.createOffer(address(0), price, 2, 0);
        uint256 eth0 = address(bids).balance; // may hold mainnet dust (see above)
        uint256 weth0 = weth.balanceOf(address(bids));
        _accept(seller, PIECE, id);
        _accept(seller2, PIECE2, id);

        (uint256 s, uint256 r, uint256 f) = bids.quote(price);
        assertEq(s + r + f, price, "split is exact");
        assertEq(address(bids).balance, eth0, "no ETH stranded");
        assertEq(weth.balanceOf(address(bids)), weth0, "no WETH stranded");
        assertEq(weth.balanceOf(bidder), 0, "bidder paid exactly 2x price");
    }

    // ------------------------------------------------------------------ admin

    function test_Ownable2Step_AndOldAdminLosesEveryPower() public {
        address newAdmin = makeAddr("newAdmin");
        address rando = makeAddr("rando");
        vm.prank(admin);
        bids.transferOwnership(newAdmin);
        assertEq(bids.owner(), admin, "not transferred until accepted");
        assertEq(bids.pendingOwner(), newAdmin);

        vm.prank(rando);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, rando));
        bids.acceptOwnership();
        vm.prank(newAdmin);
        bids.acceptOwnership();
        assertEq(bids.owner(), newAdmin);

        bytes memory unauth = abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, admin);
        vm.startPrank(admin);
        vm.expectRevert(unauth);
        bids.setFeeBps(0);
        vm.expectRevert(unauth);
        bids.setRoyaltyBps(0);
        vm.expectRevert(unauth);
        bids.setFeeRecipient(admin);
        vm.expectRevert(unauth);
        bids.setRoyaltyReceiverOverride(admin);
        vm.expectRevert(unauth);
        bids.pause();
        vm.stopPrank();
    }

    function test_Constructor_Guards() public {
        vm.expectRevert(FaceBids.ZeroAddress.selector);
        new FaceBids(address(0), GENESIS, platform, FEE_BPS, ROYALTY_BPS, address(0), admin);
        vm.expectRevert(FaceBids.ZeroAddress.selector);
        new FaceBids(WETH, address(0), platform, FEE_BPS, ROYALTY_BPS, address(0), admin);
        vm.expectRevert(FaceBids.ZeroAddress.selector);
        new FaceBids(WETH, GENESIS, address(0), FEE_BPS, ROYALTY_BPS, address(0), admin);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableInvalidOwner.selector, address(0)));
        new FaceBids(WETH, GENESIS, platform, FEE_BPS, ROYALTY_BPS, address(0), address(0));
        vm.expectRevert(FaceBids.BpsTooHigh.selector);
        new FaceBids(WETH, GENESIS, platform, 1500, 1501, address(0), admin);
        new FaceBids(WETH, GENESIS, platform, 1500, 1500, address(0), admin); // exactly at the cap: ok
    }

    /// Deployed with the LIVE AAAbids parameters, FaceBids reproduces AAA's exact economics.
    function test_LiveAAAParity_Economics() public {
        AAAbids live = AAAbids(payable(AAA_BIDS_LIVE));
        FaceBids f = new FaceBids(
            WETH,
            GENESIS,
            live.feeRecipient(),
            live.feeBps(),
            live.royaltyBps(),
            live.royaltyReceiverOverride(),
            live.owner()
        );
        assertEq(f.feeBps(), 250, "fee 2.5% as on AAA");
        assertEq(f.royaltyBps(), 250, "royalty 2.5% as on AAA");
        assertEq(f.royaltyReceiver(), ARTIST, "royalty to the artist, as on AAA");
        assertEq(f.owner(), live.owner(), "same admin as AAA");
        (uint256 s, uint256 r, uint256 fe) = f.quote(1 ether);
        (uint256 s2, uint256 r2, uint256 fe2) = live.quote(1 ether);
        assertEq(s, s2);
        assertEq(r, r2);
        assertEq(fe, fe2);
        assertEq(s, 0.95 ether, "seller nets 95%");
    }
}

/// Pure math, no fork: the split is always exact, the seller always nets > 0, and fees + royalty
/// never exceed the 30% cap — for any price and any admin-allowed bps.
contract FaceBidsSplitFuzzTest is Test {
    function testFuzz_SplitIsExact_AndCapped(uint256 price, uint96 feeBps, uint96 royaltyBps) public {
        feeBps = uint96(bound(uint256(feeBps), 0, 3000));
        royaltyBps = uint96(bound(uint256(royaltyBps), 0, 3000 - uint256(feeBps)));
        price = bound(price, 1, type(uint128).max);
        // The constructor never calls weth/genesis, so placeholder addresses are fine here.
        FaceBids b = new FaceBids(address(1), address(2), address(3), feeBps, royaltyBps, address(0), address(this));

        (uint256 s, uint256 r, uint256 f) = b.quote(price);
        assertEq(s + r + f, price, "split must be exact");
        assertGt(s, 0, "seller must net something");
        assertEq(r, (price * royaltyBps) / 10_000, "royalty");
        assertEq(f, (price * feeBps) / 10_000, "fee");
        assertLe(r + f, (price * 3000) / 10_000, "never above the 30% cap");
    }

    function testFuzz_AdminCannotExceedCap(uint96 feeBps, uint96 royaltyBps) public {
        FaceBids b = new FaceBids(address(1), address(2), address(3), 0, 0, address(0), address(this));
        bool over = uint256(feeBps) > 3000;
        if (over) vm.expectRevert(FaceBids.BpsTooHigh.selector);
        b.setFeeBps(feeBps);
        if (over) return;
        if (uint256(feeBps) + uint256(royaltyBps) > 3000) vm.expectRevert(FaceBids.BpsTooHigh.selector);
        b.setRoyaltyBps(royaltyBps);
        assertLe(uint256(b.feeBps()) + uint256(b.royaltyBps()), 3000, "cap holds");
    }
}

// ---------------------------------------------------------------------- adversarial helpers

/// Rejects ETH until told to accept; can claim its rescue balance.
contract ToggleRecipient {
    FaceBids immutable bids;
    bool public accept;

    constructor(FaceBids b) {
        bids = b;
    }

    function setAccept(bool a) external {
        accept = a;
    }

    function doClaim() external {
        bids.claim();
    }

    receive() external payable {
        require(accept, "rejecting");
    }
}

/// Burns every unit of gas it is given.
contract GasBurner {
    receive() external payable {
        while (true) { }
    }
}

/// Owns a genuine Face and tries to sell it by re-entering acceptOffer from inside its fee payout.
contract ReentrantRecipient {
    FaceBids immutable bids;
    uint256 offerId;
    address face;
    uint256 state = 1; // 1 = armed, 2 = fired (nonzero→nonzero keeps the write cheap under the stipend)
    bool public reentered;

    constructor(FaceBids b) {
        bids = b;
    }

    function arm(uint256 id, address f) external {
        offerId = id;
        face = f;
    }

    function list(address f, uint256 price) external {
        IArtificial(f).listForSale(price);
    }

    receive() external payable {
        if (state != 1 || face == address(0)) return;
        state = 2;
        try bids.acceptOffer(offerId, face) {
            reentered = true;
        } catch { }
    }
}
