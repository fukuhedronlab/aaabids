// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Script, console2 } from "forge-std/Script.sol";
import { FaceBids } from "../src/FaceBids.sol";
import { AAAbids } from "../src/AAAbids.sol";
import { IFaceToFace } from "../src/interfaces/IFaceToFace.sol";

/// @notice Deploys FaceBids (bids for "Face to Face") with the SAME settings as the live AAAbids.
///
///         Parity: every admin-changeable value defaults to what the deployed AAAbids uses right now
///         (read on-chain at deploy time, so it can't drift from a stale copy): feeBps, royaltyBps,
///         feeRecipient, royaltyReceiverOverride and the admin/owner. Any of them can be overridden
///         with an env var, and all of them stay changeable after deploy (setters / Ownable2Step).
///
///         Safety: `genesis` is immutable — deploying against the wrong registry would make a contract
///         that can never fill a bid. The script refuses to broadcast unless GENESIS is the Face to Face
///         registry (Face #1 = CREATE(genesis, 1) must pass `isFace`, and it must link to AAA).
///
/// Dry run:   forge script script/DeployFace.s.sol --rpc-url $MAINNET_RPC_URL
/// Broadcast: forge script script/DeployFace.s.sol --rpc-url $MAINNET_RPC_URL --broadcast --account <keystore>
///            (or --ledger)
/// Verify (Sourcify, keyless — the same path used for the live AAAbids):
///            forge verify-contract <FaceBids address> src/FaceBids.sol:FaceBids --chain mainnet --verifier sourcify
///            If forge asks for an Etherscan key, temporarily comment out the [etherscan] block in foundry.toml.
contract DeployFace is Script {
    address constant DEFAULT_WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address constant DEFAULT_GENESIS = 0x42348fA4F0f60a04dD9E7468650728fabAccC796; // Face to Face
    address constant AAA_GENESIS = 0xa7a3022249415e25752C4cF8696c2418DEfdF2Db; // Artificial After All
    /// The live AAAbids whose settings FaceBids mirrors.
    address constant DEFAULT_PARITY_SOURCE = 0x89d54810f262B18866F122bDc608758B2477fbfb;

    struct Params {
        address weth;
        address genesis;
        address feeRecipient;
        uint96 feeBps;
        uint96 royaltyBps;
        address royaltyReceiver;
        address admin;
    }

    function run() external returns (FaceBids bids) {
        Params memory p = params();

        vm.startBroadcast();
        bids = new FaceBids(p.weth, p.genesis, p.feeRecipient, p.feeBps, p.royaltyBps, p.royaltyReceiver, p.admin);
        vm.stopBroadcast();

        console2.log("FaceBids deployed at:", address(bids));
        console2.log("  weth:           ", p.weth);
        console2.log("  genesis:        ", p.genesis);
        console2.log("  feeRecipient:   ", p.feeRecipient);
        console2.log("  royaltyReceiver:", bids.royaltyReceiver());
        console2.log("  admin:          ", p.admin);
        console2.log("  feeBps:         ", p.feeBps);
        console2.log("  royaltyBps:     ", p.royaltyBps);
        console2.log("Set NEXT_PUBLIC_FACE_BIDS_ADDRESS + NEXT_PUBLIC_FACE_DEPLOY_BLOCK in the web app.");
    }

    /// Resolves every constructor argument: env override > live AAAbids parity > safe fallback.
    function params() public view returns (Params memory p) {
        p.weth = vm.envOr("WETH", DEFAULT_WETH);
        p.genesis = vm.envOr("GENESIS", DEFAULT_GENESIS);
        _preflightGenesis(p.genesis);

        // Parity defaults from the live AAAbids when it exists on this chain (mainnet or a mainnet
        // fork). Elsewhere (e.g. a testnet) fall back to AAA's economics with the broadcaster as admin.
        address src = vm.envOr("PARITY_SOURCE", DEFAULT_PARITY_SOURCE);
        address broadcaster = msg.sender;
        uint96 feeBps = 250;
        uint96 royaltyBps = 250;
        address feeRecipient = broadcaster;
        address royaltyReceiver = address(0); // 0 => genesis.artist()
        address admin = broadcaster;
        if (src.code.length > 0) {
            AAAbids live = AAAbids(payable(src));
            feeBps = live.feeBps();
            royaltyBps = live.royaltyBps();
            feeRecipient = live.feeRecipient();
            royaltyReceiver = live.royaltyReceiverOverride();
            admin = live.owner();
        }

        p.feeRecipient = vm.envOr("FEE_RECIPIENT", feeRecipient);
        p.admin = vm.envOr("ADMIN", admin);
        p.feeBps = uint96(vm.envOr("FEE_BPS", uint256(feeBps)));
        p.royaltyBps = uint96(vm.envOr("ROYALTY_BPS", uint256(royaltyBps)));
        p.royaltyReceiver = vm.envOr("ROYALTY_RECEIVER", royaltyReceiver);
    }

    /// Low-level probes so a wrong address fails with a clear message instead of a decode error
    /// (e.g. the AAA registry has no `isFace` at all).
    function _preflightGenesis(address genesis) internal view {
        require(genesis.code.length > 0, "GENESIS has no code on this chain");
        (bool ok, bytes memory ret) =
            genesis.staticcall(abi.encodeCall(IFaceToFace.isFace, (vm.computeCreateAddress(genesis, 1))));
        require(ok && ret.length == 32 && abi.decode(ret, (bool)), "GENESIS is not the Face to Face registry");
        (ok, ret) = genesis.staticcall(abi.encodeCall(IFaceToFace.artificialAfterAll, ()));
        require(
            ok && ret.length == 32 && abi.decode(ret, (address)) == AAA_GENESIS,
            "GENESIS does not link to Artificial After All"
        );
    }
}
