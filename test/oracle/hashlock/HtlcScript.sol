// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/**
 * @notice Test-only builder of the Bitcoin P2WSH hash-time-lock that is the other leg of a HashlockOracle swap.
 * @dev Witness script, with `Kc` the claim key, `Kr` the refund key and `B` an absolute block height:
 *
 *     OP_IF    OP_SIZE <32> OP_EQUALVERIFY OP_SHA256 <hashlock> OP_EQUALVERIFY <Kc> OP_CHECKSIG
 *     OP_ELSE  <B> OP_CHECKLOCKTIMEVERIFY OP_DROP <Kr> OP_CHECKSIG
 *     OP_ENDIF
 *
 * The claim witness is `[sig(Kc), secret, 01, script]` and the refund witness `[sig(Kr), <empty>, script]`, in a
 * transaction with nLockTime B, so the first block that can include the refund is B + 1.
 */
library HtlcScript {
    error KeyNotCompressed();
    error HeightOutOfRange();

    /// @dev nLockTime values from here on are times, not heights.
    uint256 constant LOCKTIME_THRESHOLD = 500_000_000;

    /**
     * @notice The shortest push of a height as a script number, as MINIMALDATA requires.
     * @dev 1 to 16 are the opcodes OP_1 to OP_16. Any other is pushed as its little-endian bytes, as few as hold it
     * with the sign bit (the top bit of the last byte) clear.
     */
    function heightPush(
        uint256 height
    ) internal pure returns (bytes memory) {
        if (height == 0 || height >= LOCKTIME_THRESHOLD) revert HeightOutOfRange();
        if (height <= 16) return abi.encodePacked(uint8(0x50 + height));

        // Number of bytes n is the smallest with height < 2^(8n - 1).
        uint256 n = 1;
        while (height >> (8 * n - 1) != 0) ++n;

        bytes memory out = new bytes(n + 1);
        out[0] = bytes1(uint8(n));
        for (uint256 i; i < n; ++i) {
            out[1 + i] = bytes1(uint8(height >> (8 * i)));
        }
        return out;
    }

    function witnessScript(
        bytes32 hashlock,
        bytes memory claimKey,
        bytes memory refundKey,
        uint256 height
    ) internal pure returns (bytes memory) {
        _compressed(claimKey);
        _compressed(refundKey);
        return bytes.concat(
            hex"63", // OP_IF
            hex"82", // OP_SIZE
            hex"0120", // push 32
            hex"88", // OP_EQUALVERIFY
            hex"a8", // OP_SHA256
            hex"20", // push 32 bytes
            hashlock,
            hex"88", // OP_EQUALVERIFY
            hex"21", // push 33 bytes
            claimKey,
            hex"ac", // OP_CHECKSIG
            hex"67", // OP_ELSE
            heightPush(height),
            hex"b1", // OP_CHECKLOCKTIMEVERIFY
            hex"75", // OP_DROP
            hex"21", // push 33 bytes
            refundKey,
            hex"ac", // OP_CHECKSIG
            hex"68" // OP_ENDIF
        );
    }

    /// @notice The P2WSH witness program: the SHA-256 of the witness script.
    function witnessProgram(
        bytes memory script
    ) internal pure returns (bytes32) {
        return sha256(script);
    }

    /// @notice `OP_0 <32-byte program>`.
    function scriptPubKey(
        bytes memory script
    ) internal pure returns (bytes memory) {
        return bytes.concat(hex"0020", witnessProgram(script));
    }

    function _compressed(
        bytes memory key
    ) private pure {
        if (key.length != 33 || (key[0] != 0x02 && key[0] != 0x03)) revert KeyNotCompressed();
    }
}
