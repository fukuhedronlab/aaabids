// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Test, console2 } from "forge-std/Test.sol";
import { FaceBids } from "../src/FaceBids.sol";
import { IArtificial } from "../src/interfaces/IArtificial.sol";
import { IFaceToFace } from "../src/interfaces/IFaceToFace.sol";
import { IWETH } from "../src/interfaces/IWETH.sol";

/// @notice End-to-end tests against a mainnet fork using the real "Face to Face" collection.
///         Proves the AAAbids design ports to Face unchanged: accepted bids transfer the Face, pay
///         the seller 100% of their listing (no secondary skim), pay the artist a royalty and the
///         platform a fee, clear the listing, support multi-quantity collection offers, reject fake
///         pieces, and never let an owner lose a Face when settlement cannot complete.
contract FaceBidsForkTest is Test {
    // Face to Face, mainnet. Pieces are CREATE(genesis, nonce 1..created()).
    address constant PIECE = 0x3A08656D35cAEbac6F559db50Ea92C1cC909Bc5a; // Face #1 (nonce 1)
    address constant PIECE2 = 0x2000a4216257A53E1c9439bc3a75513E476214E0; // Face #2 (nonce 2)
    address constant GENESIS = 0x42348fA4F0f60a04dD9E7468650728fabAccC796;
    address constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address constant ARTIST = 0x9d61dF64ad9d952A363c2aaDf678F33bA66E2a6f;

    FaceBids bids;
    IArtificial art = IArtificial(PIECE);
    IFaceToFace gen = IFaceToFace(GENESIS);
    IWETH weth = IWETH(WETH);

    address platform = makeAddr("platform");
    address admin = makeAddr("admin");
    address seller = makeAddr("seller");
    address seller2 = makeAddr("seller2");
    address bidder = makeAddr("bidder");

    uint96 constant FEE_BPS = 250; // 2.5%
    uint96 constant ROYALTY_BPS = 500; // 5%

    function setUp() public {
        string memory rpc = vm.envOr("MAINNET_RPC_URL", string("https://ethereum-rpc.publicnode.com"));
        vm.createSelectFork(rpc);
        // royaltyReceiver = address(0) -> falls back to genesis.artist().
        bids = new FaceBids(WETH, GENESIS, platform, FEE_BPS, ROYALTY_BPS, address(0), admin);

        // Move Face #1 to a fresh seller distinct from the artist.
        vm.prank(art.owner());
        art.transferOwnership(seller);
        assertEq(art.owner(), seller, "setup: seller should own Face #1");
    }

    function _fundBidder(uint256 amount) internal {
        vm.deal(bidder, amount);
        vm.startPrank(bidder);
        weth.deposit{ value: amount }();
        weth.approve(address(bids), type(uint256).max);
        vm.stopPrank();
    }

    function _accept(address who, address piece, uint256 id, uint256 listAt) internal {
        vm.startPrank(who);
        IArtificial(piece).listForSale(listAt);
        bids.acceptOffer(id, piece);
        vm.stopPrank();
    }

    // ------------------------------------------------------------------
    function test_CollectionFacts() public view {
        assertTrue(gen.isFace(PIECE), "piece1 is a Face");
        assertTrue(gen.isFace(PIECE2), "piece2 is a Face");
        assertFalse(gen.isFace(address(0xdead)), "junk is not a Face");
        assertEq(gen.artist(), ARTIST, "artist");
        assertEq(gen.thisMany(), 512, "final supply 512");
        // The mint SOLD OUT (all 512 created) — createFace now reverts SoldOut, so the set of Faces
        // is fixed forever. created() can never exceed thisMany().
        assertEq(gen.created(), gen.thisMany(), "sold out: created == thisMany");
        // Face genesis is the sibling of AAA.
        assertEq(gen.artificialAfterAll(), 0xa7a3022249415e25752C4cF8696c2418DEfdF2Db, "AAA link");
        assertEq(art.parent(), GENESIS, "piece parent is genesis");
    }

    /// Core proof: a bid pays the seller 100% of their listing (no `thisForArtist` secondary skim),
    /// pays the artist + platform explicitly, transfers the Face, and clears the listing.
    function test_AcceptPieceOffer_PaysEveryone_NoSkim_AndTransfers() public {
        uint256 price = 1 ether;
        _fundBidder(price);
        vm.prank(bidder);
        uint256 id = bids.createOffer(PIECE, price, 1, 0);

        (uint256 sellerAmount, uint256 royalty, uint256 fee) = bids.quote(price);
        assertEq(royalty, 0.05 ether, "royalty 5%");
        assertEq(fee, 0.025 ether, "fee 2.5%");
        assertEq(sellerAmount, 0.925 ether, "seller 92.5%");

        uint256 artistBefore = ARTIST.balance;
        uint256 platformBefore = platform.balance;
        uint256 sellerCreditBefore = art.pendingWithdrawals(seller);

        _accept(seller, PIECE, id, sellerAmount);

        // Ownership moved to the bidder.
        assertEq(art.owner(), bidder, "bidder should own the Face");
        // Seller credited EXACTLY their listing price inside the Face: proves buyNow pays 100% to
        // the seller and `thisForArtist()` is NOT a secondary skim on buyNow.
        assertEq(
            art.pendingWithdrawals(seller) - sellerCreditBefore, sellerAmount, "seller must get 100% of listing"
        );
        // Artist got exactly the bids-contract royalty (not more — again, no skim double-pay).
        assertEq(ARTIST.balance - artistBefore, royalty, "artist royalty wrong");
        assertEq(platform.balance - platformBefore, fee, "platform fee wrong");
        assertEq(weth.balanceOf(bidder), 0, "bidder WETH fully spent");
        assertEq(bids.remaining(id), 0, "offer fully filled");

        // Listing cleared by buyNow — the Face is no longer for sale.
        assertEq(art.currentOffer(), 0, "listing must be cleared after sale");
        // And a third party cannot buy the bidder's new Face (not listed): owner-safe.
        vm.deal(address(0xCAFE), 1 ether);
        vm.prank(address(0xCAFE));
        vm.expectRevert();
        art.buyNow{ value: sellerAmount }();
        assertEq(art.owner(), bidder, "bidder keeps the Face");
    }

    /// A collection-wide offer for quantity 2, filled by two different Faces / sellers.
    function test_CollectionOffer_QuantityTwo_FilledByTwoPieces() public {
        uint256 price = 1 ether;
        _fundBidder(2 * price);

        // Put Face #2 in a second seller's hands.
        vm.prank(IArtificial(PIECE2).owner());
        IArtificial(PIECE2).transferOwnership(seller2);

        vm.prank(bidder);
        uint256 id = bids.createOffer(address(0), price, 2, 0); // want 2 of any Face
        assertEq(bids.remaining(id), 2);

        uint256 sellerAmount = bids.sellerProceeds(id);

        _accept(seller, PIECE, id, sellerAmount); // fill #1 with Face #1
        assertEq(art.owner(), bidder);
        assertEq(bids.remaining(id), 1, "one fill left");

        _accept(seller2, PIECE2, id, sellerAmount); // fill #2 with Face #2
        assertEq(IArtificial(PIECE2).owner(), bidder);
        assertEq(bids.remaining(id), 0, "offer fully filled");

        // A third attempt fails — nothing left.
        vm.prank(seller);
        vm.expectRevert(FaceBids.OfferNotActive.selector);
        bids.acceptOffer(id, PIECE);

        assertEq(weth.balanceOf(bidder), 0, "bidder spent exactly 2x price");
    }

    function test_SpecificPieceOffer_MustHaveQuantityOne() public {
        vm.prank(bidder);
        vm.expectRevert(FaceBids.InvalidQuantity.selector);
        bids.createOffer(PIECE, 1 ether, 2, 0);
    }

    function test_OwnerKeepsPiece_WhenBidderCannotPay() public {
        uint256 price = 1 ether;
        _fundBidder(price);
        vm.prank(bidder);
        uint256 id = bids.createOffer(PIECE, price, 1, 0);
        uint256 sellerAmount = bids.sellerProceeds(id);

        vm.prank(bidder);
        weth.approve(address(bids), 0); // revoke

        vm.startPrank(seller);
        art.listForSale(sellerAmount);
        vm.expectRevert();
        bids.acceptOffer(id, PIECE);
        vm.stopPrank();

        assertEq(art.owner(), seller, "seller must still own the Face");
    }

    function test_CannotDrainBidder_WithFakePiece() public {
        uint256 price = 1 ether;
        _fundBidder(price);
        vm.prank(bidder);
        uint256 id = bids.createOffer(address(0), price, 1, 0);

        FakeFace fake = new FakeFace(address(this));
        vm.expectRevert(FaceBids.NotFacePiece.selector);
        bids.acceptOffer(id, address(fake));

        assertEq(weth.balanceOf(bidder), price, "bidder WETH must be untouched");
    }

    function test_WrongListingPriceReverts() public {
        uint256 price = 1 ether;
        _fundBidder(price);
        vm.prank(bidder);
        uint256 id = bids.createOffer(PIECE, price, 1, 0);
        uint256 sellerAmount = bids.sellerProceeds(id);

        vm.startPrank(seller);
        art.listForSale(sellerAmount + 1);
        vm.expectRevert(); // buyNow's price mismatch
        bids.acceptOffer(id, PIECE);
        vm.stopPrank();
        assertEq(art.owner(), seller);
    }

    function test_NotListedReverts() public {
        _fundBidder(1 ether);
        vm.prank(bidder);
        uint256 id = bids.createOffer(PIECE, 1 ether, 1, 0);
        vm.prank(seller);
        vm.expectRevert(FaceBids.NotListedForSale.selector);
        bids.acceptOffer(id, PIECE);
    }

    function test_NonOwnerCannotAccept() public {
        _fundBidder(1 ether);
        vm.prank(bidder);
        uint256 id = bids.createOffer(PIECE, 1 ether, 1, 0);
        uint256 sellerAmount = bids.sellerProceeds(id);
        vm.prank(seller);
        art.listForSale(sellerAmount);
        vm.prank(address(0xBEEF));
        vm.expectRevert(FaceBids.NotPieceOwner.selector);
        bids.acceptOffer(id, PIECE);
    }

    function test_ExpiredOfferReverts() public {
        _fundBidder(1 ether);
        uint64 expiry = uint64(block.timestamp + 1 hours);
        vm.prank(bidder);
        uint256 id = bids.createOffer(PIECE, 1 ether, 1, expiry);
        uint256 sellerAmount = bids.sellerProceeds(id);
        vm.warp(block.timestamp + 2 hours);
        vm.startPrank(seller);
        art.listForSale(sellerAmount);
        vm.expectRevert(FaceBids.OfferExpired.selector);
        bids.acceptOffer(id, PIECE);
        vm.stopPrank();
    }

    function test_AdminCanSetFeesWithinCap() public {
        vm.prank(admin);
        bids.setFeeBps(1000);
        assertEq(bids.feeBps(), 1000);
        vm.prank(admin);
        vm.expectRevert(FaceBids.BpsTooHigh.selector);
        bids.setRoyaltyBps(2001);
    }

    // --- Ported from the AAAbids suite so both contracts carry identical coverage. ---

    function test_CancelOffer() public {
        vm.prank(bidder);
        uint256 id = bids.createOffer(PIECE, 1 ether, 1, 0);
        vm.prank(bidder);
        bids.cancelOffer(id);
        assertEq(bids.remaining(id), 0);
    }

    function test_IsOfferFulfillable_TracksAllowance() public {
        _fundBidder(1 ether);
        vm.prank(bidder);
        uint256 id = bids.createOffer(PIECE, 1 ether, 1, 0);
        assertTrue(bids.isOfferFulfillable(id, PIECE));
        vm.prank(bidder);
        weth.approve(address(bids), 0);
        assertFalse(bids.isOfferFulfillable(id, PIECE));
    }

    function test_NonAdminCannotSetFees() public {
        vm.expectRevert();
        bids.setFeeBps(100);
    }

    function test_ConstructorRoyaltyReceiver() public {
        // Deploying with a specific royalty receiver sets it up front (no follow-up tx needed).
        address artistWallet = makeAddr("artistWallet");
        FaceBids b = new FaceBids(WETH, GENESIS, platform, FEE_BPS, ROYALTY_BPS, artistWallet, admin);
        assertEq(b.royaltyReceiver(), artistWallet, "constructor royalty receiver ignored");
        // address(0) falls back to the collection artist.
        FaceBids b0 = new FaceBids(WETH, GENESIS, platform, FEE_BPS, ROYALTY_BPS, address(0), admin);
        assertEq(b0.royaltyReceiver(), ARTIST, "zero should fall back to genesis artist");
    }

    function test_RoyaltyOverride() public {
        address newArtist = makeAddr("newArtist");
        vm.prank(admin);
        bids.setRoyaltyReceiverOverride(newArtist);
        assertEq(bids.royaltyReceiver(), newArtist);
        vm.prank(admin);
        bids.setRoyaltyReceiverOverride(address(0));
        assertEq(bids.royaltyReceiver(), ARTIST);
    }
}

/// A well-formed impostor implementing the Face interface but doing nothing on sale/transfer.
contract FakeFace {
    address public owner;

    constructor(address o) {
        owner = o;
    }

    function currentOffer() external pure returns (uint256) {
        return 1;
    }

    function listForSale(uint256) external { }
    function buyNow() external payable { }
    function transferOwnership(address) external { }
}
