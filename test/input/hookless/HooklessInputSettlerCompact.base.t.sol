// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { InputSettlerBase } from "../../../src/input/InputSettlerBase.sol";
import { HooklessInputSettlerCompact } from "../../../src/input/hookless/HooklessInputSettlerCompact.sol";
import { MandateOutput } from "../../../src/input/types/MandateOutputType.sol";
import { StandardOrder } from "../../../src/input/types/StandardOrderType.sol";

import { MockERC20 } from "../../mocks/MockERC20.sol";
import { InputSettlerCompactTestBase } from "../compact/InputSettlerCompact.base.t.sol";

/// @dev `solver` is `order.user`, the sponsor: it deposits and signs. `recipient` is who the input oracle credits for
/// the fill of the order's output, the solver in the settler's terms, and is paid the input. `other` and `caller` are
/// unrelated to the order. `feeOwner` owns the settler and is paid the purchase fee. `alwaysYesOracle` attests every
/// fill for every solver.
contract HooklessInputSettlerCompactTestBase is InputSettlerCompactTestBase {
    event Finalised(bytes32 indexed orderId, bytes32 solver, bytes32 destination);

    bytes32 constant BATCH_COMPACT_MANDATE_TYPEHASH = keccak256(
        "BatchCompact(address arbiter,address sponsor,uint256 nonce,uint256 expires,Lock[] commitments,Mandate mandate)Lock(bytes12 lockTag,address token,uint256 amount)Mandate(uint32 fillDeadline,address inputOracle,MandateOutput[] outputs)MandateOutput(bytes32 oracle,bytes32 settler,uint256 chainId,bytes32 token,uint256 amount,bytes32 recipient,bytes callbackData,bytes context)"
    );

    /// @dev 0xBC in the 20th byte from the right, then 1 confirmation and P2WPKH in the last 2 bytes.
    bytes32 constant BITCOIN_TOKEN = 0x000000000000000000000000BC00000000000000000000000000000000000103;

    uint256 constant AMOUNT = 1000e18;

    uint32 constant NOW = 1_700_000_000;
    uint32 constant FILL_DEADLINE = NOW + 1 hours;
    uint32 constant EXPIRES = NOW + 1 days;

    HooklessInputSettlerCompact hookless;

    address recipient = makeAddr("recipient");
    address other = makeAddr("other");
    address caller = makeAddr("caller");
    address feeOwner = makeAddr("feeOwner");
    bytes32 recipientId = bytes32(uint256(uint160(recipient)));
    bytes32 otherId = bytes32(uint256(uint160(other)));

    function setUp() public virtual override {
        super.setUp();
        vm.warp(NOW);

        hookless = new HooklessInputSettlerCompact(address(theCompact), feeOwner);
    }

    // --- Orders --- //

    /// @dev Mints `amount` to `sponsor` and locks it in The Compact.
    function _deposit(
        address sponsor,
        address tkn,
        bytes12 lockTag,
        uint256 amount
    ) internal returns (uint256 tokenId) {
        MockERC20(tkn).mint(sponsor, amount);
        vm.startPrank(sponsor);
        MockERC20(tkn).approve(address(theCompact), amount);
        tokenId = theCompact.depositERC20(tkn, lockTag, amount, sponsor);
        vm.stopPrank();
    }

    function _deposit(
        uint256 amount
    ) internal returns (uint256 tokenId) {
        return _deposit(solver, address(token), alwaysOkAllocatorLockTag, amount);
    }

    /// @dev The context of an output of the Bitcoin oracle whose fill is credited to `recipient`. The settler does
    /// not read it.
    function _context() internal view returns (bytes memory) {
        return abi.encodePacked(bytes1(0xef), recipientId);
    }

    function _order(
        uint256 tokenId,
        uint256 amount,
        bytes memory context
    ) internal view returns (StandardOrder memory order) {
        uint256[2][] memory inputs = new uint256[2][](1);
        inputs[0] = [tokenId, amount];
        MandateOutput[] memory outputs = new MandateOutput[](1);
        outputs[0] = MandateOutput({
            oracle: bytes32(uint256(uint160(alwaysYesOracle))),
            settler: bytes32(uint256(uint160(alwaysYesOracle))),
            chainId: block.chainid,
            token: BITCOIN_TOKEN,
            amount: 100_000,
            recipient: keccak256("bitcoin script"),
            callbackData: hex"",
            context: context
        });
        order = StandardOrder({
            user: solver,
            nonce: 0,
            originChainId: block.chainid,
            expires: EXPIRES,
            fillDeadline: FILL_DEADLINE,
            inputOracle: alwaysYesOracle,
            inputs: inputs,
            outputs: outputs
        });
    }

    /// @dev A funded order for AMOUNT of `token`.
    function _order() internal returns (StandardOrder memory order) {
        return _order(_deposit(AMOUNT), AMOUNT, _context());
    }

    // --- Signatures --- //

    function _claimHash(
        StandardOrder memory order,
        address arbiter
    ) internal pure returns (bytes32) {
        return keccak256(
            abi.encode(
                BATCH_COMPACT_MANDATE_TYPEHASH,
                arbiter,
                order.user,
                order.nonce,
                order.expires,
                getLockHash(order.inputs),
                witnessHash(order)
            )
        );
    }

    function _sign(
        StandardOrder memory order,
        uint256 privateKey,
        address arbiter
    ) internal view returns (bytes memory) {
        return getCompactBatchWitnessSignature(
            privateKey, arbiter, order.user, order.nonce, order.expires, order.inputs, witnessHash(order)
        );
    }

    /// @dev Signature of the order's sponsor `solver` for the hookless settler.
    function _sign(
        StandardOrder memory order
    ) internal view returns (bytes memory) {
        return _sign(order, solverPrivateKey, address(hookless));
    }

    function _signatures(
        StandardOrder memory order
    ) internal view returns (bytes memory) {
        return abi.encode(_sign(order), hex"");
    }

    function _solveParams(
        bytes32 solverId,
        uint32 timestamp
    ) internal pure returns (InputSettlerBase.SolveParams[] memory solveParams) {
        solveParams = new InputSettlerBase.SolveParams[](1);
        solveParams[0] = InputSettlerBase.SolveParams({ solver: solverId, timestamp: timestamp });
    }

    /// @dev The fill is attested with `recipient` as its solver.
    function _solveParams(
        uint32 timestamp
    ) internal view returns (InputSettlerBase.SolveParams[] memory) {
        return _solveParams(recipientId, timestamp);
    }

    // --- Actions --- //

    /// @dev Finalises as `caller` to `solverId` as the solver of the fill.
    function _finalise(
        StandardOrder memory order,
        bytes32 solverId
    ) internal {
        bytes memory signatures = _signatures(order);
        vm.prank(caller);
        hookless.finalise(order, signatures, _solveParams(solverId, NOW), solverId, hex"");
    }

    function _withLockTag(
        bytes12 lockTag,
        address account
    ) internal pure returns (bytes32) {
        return bytes32(lockTag) | bytes32(uint256(uint160(account)));
    }

    function _withLockTag(
        bytes12 lockTag,
        uint256 tokenId
    ) internal pure returns (uint256) {
        return uint256(bytes32(lockTag)) | uint256(uint160(tokenId));
    }
}
