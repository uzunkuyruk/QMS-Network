// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

interface IMLDSA44Verifier {
    function verify(bytes calldata pk, bytes calldata message, bytes calldata ctx, bytes calldata sig)
        external
        view
        returns (bool);
    function expandKey(bytes calldata pk) external view returns (bytes memory);
    function verifyExpanded(bytes calldata ek, bytes calldata message, bytes calldata ctx, bytes calldata sig)
        external
        view
        returns (bool);
}
