// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {HybridSigner} from "./utils/HybridSigner.sol";
import {MockERC20, MockOracle} from "./utils/Mocks.sol";
import {MLDSA44VerifierFast} from "../src/crypto/MLDSA44VerifierFast.sol";
import {HybridAuth} from "../src/crypto/HybridAuth.sol";
import {VaultEngine} from "../src/core/VaultEngine.sol";
import {RiskGovernor} from "../src/governance/RiskGovernor.sol";
import {IPriceOracle} from "../src/interfaces/IPriceOracle.sol";
import {IMLDSA44Verifier} from "../src/interfaces/IMLDSA44Verifier.sol";

contract RiskGovernorTest is HybridSigner {
    bytes32 constant ETH = keccak256("ETH/USD");
    bytes constant CTX = "qUSD/governance/v1";
    uint256 constant FEE_2PCT = 1_000_000_000_627_937_192_491_029_810;

    MLDSA44VerifierFast verifier;
    VaultEngine engine;
    RiskGovernor gov;
    MockERC20 weth;
    Identity council;
    Identity mallory;
    address agent = makeAddr("ai-agent");

    function setUp() public {
        vm.warp(1_800_000_000);
        verifier = new MLDSA44VerifierFast();
        MockOracle oracle = new MockOracle();
        oracle.set(ETH, 3_000e18);
        weth = new MockERC20("WETH", 18);
        engine = new VaultEngine(IPriceOracle(address(oracle)), address(this), address(this), address(this));
        engine.addCollateral(address(weth), ETH, 15_000, 13_000, 1_000, 50, 10_000_000e18, 100e18, FEE_2PCT);

        council = _identity(IMLDSA44Verifier(address(verifier)), "council");
        mallory = _identity(IMLDSA44Verifier(address(verifier)), "mallory");
        gov = new RiskGovernor(engine, IMLDSA44Verifier(address(verifier)), agent, council.ecdsa, council.pk);
        engine.transferGovernor(address(gov));

        gov.bootstrapPolicy(
            VaultEngine.Param.MinCollateralRatio,
            RiskGovernor.Policy({
                min: 13_500,
                max: 30_000,
                maxStep: 1_000,
                cooldown: 1 days,
                increaseReducesRisk: true,
                enabled: true
            })
        );
        gov.bootstrapPolicy(
            VaultEngine.Param.DebtCeiling,
            RiskGovernor.Policy({
                min: 0,
                max: 100_000_000e18,
                maxStep: 5_000_000e18,
                cooldown: 1 days,
                increaseReducesRisk: false,
                enabled: true
            })
        );
        gov.bootstrapEmergency(address(engine), VaultEngine.setMintPaused.selector);
        gov.finishBootstrap();
    }

    function _councilSig(RiskGovernor.Action action, bytes32 payload) internal returns (HybridAuth.Sig memory) {
        return _sign(council, gov.councilDigest(action, payload, gov.councilNonce()), CTX);
    }

    function _propose(VaultEngine.Param p, uint256 v) internal returns (uint256 id) {
        vm.prank(agent);
        id = gov.proposeParam(address(weth), p, v, keccak256("report"), "ipfs://report");
    }

    // ------------------------------------------------------------------ the main loop

    function test_AgentProposesHumanApprovesRiskReducingFast() public {
        uint256 id = _propose(VaultEngine.Param.MinCollateralRatio, 16_000);
        gov.approve(id, _councilSig(RiskGovernor.Action.ApproveProposal, bytes32(id)));
        assertEq(gov.proposal(id).eta, block.timestamp + 1 hours);

        vm.expectRevert(RiskGovernor.Timelocked.selector);
        gov.execute(id);
        vm.warp(block.timestamp + 1 hours);
        gov.execute(id);
        assertEq(engine.getParam(address(weth), VaultEngine.Param.MinCollateralRatio), 16_000);
    }

    function test_RiskIncreasingChangeWaitsLonger() public {
        uint256 id = _propose(VaultEngine.Param.DebtCeiling, 15_000_000e18);
        gov.approve(id, _councilSig(RiskGovernor.Action.ApproveProposal, bytes32(id)));
        assertEq(gov.proposal(id).eta, block.timestamp + 24 hours);
        vm.warp(block.timestamp + 23 hours);
        vm.expectRevert(RiskGovernor.Timelocked.selector);
        gov.execute(id);
        vm.warp(block.timestamp + 1 hours);
        gov.execute(id);
        assertEq(engine.getParam(address(weth), VaultEngine.Param.DebtCeiling), 15_000_000e18);
    }

    // ------------------------------------------------------------------ bounding the AI

    function test_OnlyAgentProposes() public {
        vm.expectRevert(RiskGovernor.OnlyAgent.selector);
        gov.proposeParam(address(weth), VaultEngine.Param.MinCollateralRatio, 16_000, bytes32(0), "");
    }

    function test_AgentCannotLeavePolicy() public {
        vm.startPrank(agent);
        vm.expectRevert(RiskGovernor.OutOfBounds.selector);
        gov.proposeParam(address(weth), VaultEngine.Param.MinCollateralRatio, 13_000, bytes32(0), "");
        vm.expectRevert(RiskGovernor.StepTooLarge.selector);
        gov.proposeParam(address(weth), VaultEngine.Param.MinCollateralRatio, 16_001, bytes32(0), "");
        vm.expectRevert(RiskGovernor.PolicyDisabled.selector);
        gov.proposeParam(address(weth), VaultEngine.Param.StabilityFee, FEE_2PCT, bytes32(0), "");
        vm.stopPrank();
    }

    function test_CooldownBetweenChanges() public {
        uint256 id = _propose(VaultEngine.Param.MinCollateralRatio, 16_000);
        gov.approve(id, _councilSig(RiskGovernor.Action.ApproveProposal, bytes32(id)));
        vm.warp(block.timestamp + 1 hours);
        gov.execute(id);
        vm.prank(agent);
        vm.expectRevert(RiskGovernor.Cooldown.selector);
        gov.proposeParam(address(weth), VaultEngine.Param.MinCollateralRatio, 17_000, bytes32(0), "");
        vm.warp(block.timestamp + 1 days);
        _propose(VaultEngine.Param.MinCollateralRatio, 17_000);
    }

    function test_PolicyRecheckedAtExecution() public {
        uint256 a = _propose(VaultEngine.Param.MinCollateralRatio, 16_000);
        uint256 b = _propose(VaultEngine.Param.MinCollateralRatio, 14_000);
        gov.approve(a, _councilSig(RiskGovernor.Action.ApproveProposal, bytes32(a)));
        gov.approve(b, _councilSig(RiskGovernor.Action.ApproveProposal, bytes32(b)));
        vm.warp(block.timestamp + 1 days);
        gov.execute(b);
        // a was fine against 150%, but is now a 2000 bps jump from 140% and inside a cooldown.
        vm.expectRevert(RiskGovernor.StepTooLarge.selector);
        gov.execute(a);
    }

    // ------------------------------------------------------------------ the human gate

    function test_ApprovalRequiresCouncilEcdsa() public {
        uint256 id = _propose(VaultEngine.Param.MinCollateralRatio, 16_000);
        HybridAuth.Sig memory s = _councilSig(RiskGovernor.Action.ApproveProposal, bytes32(id));
        (uint8 v, bytes32 r, bytes32 ss) =
            vm.sign(mallory.ecdsaKey, gov.councilDigest(RiskGovernor.Action.ApproveProposal, bytes32(id), 0));
        s.ecdsaSig = abi.encodePacked(r, ss, v);
        vm.expectRevert(HybridAuth.HybridEcdsaInvalid.selector);
        gov.approve(id, s);
    }

    /// @notice A quantum adversary that recovered the council's ECDSA key still cannot approve.
    function test_ApprovalRequiresCouncilMldsa() public {
        uint256 id = _propose(VaultEngine.Param.MinCollateralRatio, 16_000);
        bytes32 d = gov.councilDigest(RiskGovernor.Action.ApproveProposal, bytes32(id), 0);
        HybridAuth.Sig memory s = _sign(council, d, CTX);
        s.mldsaSig = _mldsaSign(mallory.mldsaSeed, abi.encodePacked(d), CTX);
        vm.expectRevert(HybridAuth.HybridMldsaInvalid.selector);
        gov.approve(id, s);
    }

    function test_SignatureCannotBeReplayedOrRetargeted() public {
        uint256 a = _propose(VaultEngine.Param.MinCollateralRatio, 16_000);
        uint256 b = _propose(VaultEngine.Param.DebtCeiling, 9_000_000e18);
        HybridAuth.Sig memory s = _councilSig(RiskGovernor.Action.ApproveProposal, bytes32(a));
        vm.expectRevert(HybridAuth.HybridEcdsaInvalid.selector);
        gov.approve(b, s); // signed for a, not b
        gov.approve(a, s);
        vm.expectRevert(HybridAuth.HybridEcdsaInvalid.selector);
        gov.approve(a, s); // nonce moved on
    }

    function test_CouncilVeto() public {
        uint256 id = _propose(VaultEngine.Param.MinCollateralRatio, 16_000);
        gov.approve(id, _councilSig(RiskGovernor.Action.ApproveProposal, bytes32(id)));
        gov.cancel(id, _councilSig(RiskGovernor.Action.CancelProposal, bytes32(id)));
        vm.warp(block.timestamp + 1 hours);
        vm.expectRevert(RiskGovernor.BadStatus.selector);
        gov.execute(id);
    }

    function test_ApprovalWindowAndGrace() public {
        uint256 id = _propose(VaultEngine.Param.MinCollateralRatio, 16_000);
        vm.warp(block.timestamp + 3 days + 1);
        HybridAuth.Sig memory s = _councilSig(RiskGovernor.Action.ApproveProposal, bytes32(id));
        vm.expectRevert(RiskGovernor.ApprovalExpired.selector);
        gov.approve(id, s);

        uint256 id2 = _propose(VaultEngine.Param.MinCollateralRatio, 16_000);
        gov.approve(id2, _councilSig(RiskGovernor.Action.ApproveProposal, bytes32(id2)));
        vm.warp(block.timestamp + 1 hours + 7 days + 1);
        vm.expectRevert(RiskGovernor.Expired.selector);
        gov.execute(id2);
    }

    // ------------------------------------------------------------------ admin and emergency

    function test_AdminCallWaits48h() public {
        bytes memory data = abi.encodeCall(VaultEngine.setGuardian, (address(0xBEEF)));
        uint256 id = gov.queueCall(
            address(engine), data, _councilSig(RiskGovernor.Action.QueueCall, keccak256(abi.encode(address(engine), data)))
        );
        vm.warp(block.timestamp + 47 hours);
        vm.expectRevert(RiskGovernor.Timelocked.selector);
        gov.executeCall(id);
        vm.warp(block.timestamp + 1 hours);
        gov.executeCall(id);
        assertEq(engine.guardian(), address(0xBEEF));
    }

    function test_EmergencyPauseIsImmediate() public {
        bytes memory data = abi.encodeCall(VaultEngine.setMintPaused, (address(weth), true));
        gov.emergencyCall(
            address(engine),
            data,
            _councilSig(RiskGovernor.Action.EmergencyCall, keccak256(abi.encode(address(engine), data)))
        );
        assertTrue(engine.collateral(address(weth)).mintPaused);
    }

    function test_EmergencyPathIsAllowlisted() public {
        bytes memory data = abi.encodeCall(VaultEngine.setGuardian, (address(0xBEEF)));
        HybridAuth.Sig memory s =
            _councilSig(RiskGovernor.Action.EmergencyCall, keccak256(abi.encode(address(engine), data)));
        vm.expectRevert(RiskGovernor.NotEmergency.selector);
        gov.emergencyCall(address(engine), data, s);
    }

    function test_BootstrapIsOneOff() public {
        RiskGovernor.Policy memory p;
        vm.expectRevert(RiskGovernor.OnlyBootstrapper.selector);
        gov.bootstrapPolicy(VaultEngine.Param.StabilityFee, p);
        vm.expectRevert(RiskGovernor.OnlySelf.selector);
        gov.setAgent(address(this));
    }

    function test_CheckPolicyView() public view {
        (bool ok,) = gov.checkPolicy(address(weth), VaultEngine.Param.MinCollateralRatio, 16_000);
        assertTrue(ok);
        (bool bad, bytes4 why) = gov.checkPolicy(address(weth), VaultEngine.Param.MinCollateralRatio, 20_000);
        assertFalse(bad);
        assertEq(why, RiskGovernor.StepTooLarge.selector);
    }
}
