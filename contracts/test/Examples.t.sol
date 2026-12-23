// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {HybridSigner} from "./utils/HybridSigner.sol";
import {MockERC20, MockOracle} from "./utils/Mocks.sol";
import {MLDSA44VerifierFast} from "../src/crypto/MLDSA44VerifierFast.sol";
import {HybridAuth} from "../src/crypto/HybridAuth.sol";
import {QUSD} from "../src/core/QUSD.sol";
import {IPriceOracle} from "../src/interfaces/IPriceOracle.sol";
import {IMLDSA44Verifier} from "../src/interfaces/IMLDSA44Verifier.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {PayWithQusd} from "../examples/PayWithQusd.sol";
import {PriceConsumer} from "../examples/PriceConsumer.sol";
import {HybridVault} from "../examples/HybridVault.sol";

/// @notice The integration examples in docs/INTEGRATE.md, run against the real contracts.
contract ExamplesTest is HybridSigner {
    address shop = makeAddr("shop");

    function _permit(QUSD q, uint256 key, address owner, address spender, uint256 amount, uint256 deadline)
        internal
        view
        returns (uint8 v, bytes32 r, bytes32 s)
    {
        bytes32 typehash =
            keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)");
        bytes32 h = keccak256(abi.encode(typehash, owner, spender, amount, q.nonces(owner), deadline));
        return vm.sign(key, keccak256(abi.encodePacked("\x19\x01", q.DOMAIN_SEPARATOR(), h)));
    }

    function test_PayWithQusd() public {
        QUSD q = new QUSD(address(this)); // this test plays the engine
        PayWithQusd till = new PayWithQusd(IERC20(address(q)), shop);
        (address buyer, uint256 key) = makeAddrAndKey("buyer");
        q.mint(buyer, 100e18);

        (uint8 v, bytes32 r, bytes32 s) = _permit(q, key, buyer, address(till), 25e18, block.timestamp + 1 hours);
        vm.prank(buyer);
        till.pay("order-1", 25e18, block.timestamp + 1 hours, v, r, s);
        assertEq(q.balanceOf(shop), 25e18);
        assertEq(till.paidBy("order-1"), buyer);

        vm.prank(buyer);
        vm.expectRevert(PayWithQusd.AlreadyPaid.selector);
        till.pay("order-1", 25e18, block.timestamp + 1 hours, v, r, s);

        // Without a valid permit nothing moves.
        vm.prank(buyer);
        vm.expectRevert();
        till.pay("order-2", 25e18, block.timestamp + 1 hours, v, r, s);

        // A permit that someone else relayed first does not block the payment.
        (v, r, s) = _permit(q, key, buyer, address(till), 10e18, block.timestamp + 1 hours);
        q.permit(buyer, address(till), 10e18, block.timestamp + 1 hours, v, r, s);
        vm.prank(buyer);
        till.pay("order-3", 10e18, block.timestamp + 1 hours, v, r, s);
        assertEq(q.balanceOf(shop), 35e18);
    }

    function test_PriceConsumerFailsClosed() public {
        MockOracle oracle = new MockOracle();
        PriceConsumer c = new PriceConsumer(IPriceOracle(address(oracle)));
        oracle.set(c.ETH_USD(), 3_000e18);
        assertEq(c.ethToUsd(2 ether), 6_000e18);
        oracle.setBroken(true);
        (bool ok,) = c.tryEthPrice();
        assertFalse(ok);
        vm.expectRevert();
        c.ethToUsd(1 ether);
    }

    function test_HybridVaultNeedsBothSignatures() public {
        IMLDSA44Verifier verifier = IMLDSA44Verifier(address(new MLDSA44VerifierFast()));
        Identity memory alice = _identity(verifier, "alice");
        Identity memory mallory = _identity(verifier, "mallory");
        HybridVault vault = new HybridVault(verifier, alice.ecdsa, alice.pk);
        MockERC20 token = new MockERC20("T", 18);
        token.mint(address(vault), 10e18);
        IERC20 t = IERC20(address(token));

        bytes32 d = vault.digest(t, shop, 4e18);
        HybridAuth.Sig memory good = _sign(alice, d, vault.CONTEXT());
        HybridAuth.Sig memory bad = _sign(mallory, d, vault.CONTEXT());

        // ECDSA broken, ML-DSA not: a stolen ECDSA half alone moves nothing.
        HybridAuth.Sig memory half = HybridAuth.Sig(good.ecdsaSig, bad.mldsaSig, good.ek);
        vm.expectRevert(HybridAuth.HybridMldsaInvalid.selector);
        vault.send(t, shop, 4e18, half);
        half = HybridAuth.Sig(bad.ecdsaSig, good.mldsaSig, good.ek);
        vm.expectRevert(HybridAuth.HybridEcdsaInvalid.selector);
        vault.send(t, shop, 4e18, half);

        vault.send(t, shop, 4e18, good);
        assertEq(token.balanceOf(shop), 4e18);
        vm.expectRevert(HybridAuth.HybridEcdsaInvalid.selector); // the nonce moved: no replay
        vault.send(t, shop, 4e18, good);
    }
}
