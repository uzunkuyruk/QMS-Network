// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Script, console2} from "forge-std/Script.sol";
import {MLDSA44VerifierFast} from "../src/crypto/MLDSA44VerifierFast.sol";
import {HybridOracle} from "../src/oracle/HybridOracle.sol";
import {VaultEngine} from "../src/core/VaultEngine.sol";
import {RiskGovernor} from "../src/governance/RiskGovernor.sol";
import {TestWETH} from "../src/periphery/TestWETH.sol";
import {TestToken} from "../src/periphery/TestToken.sol";
import {SavingsQUSD} from "../src/modules/SavingsQUSD.sol";
import {StabilityPool} from "../src/modules/StabilityPool.sol";
import {ConstantProductPool} from "../src/modules/ConstantProductPool.sol";
import {IMLDSA44Verifier} from "../src/interfaces/IMLDSA44Verifier.sol";
import {IPriceOracle} from "../src/interfaces/IPriceOracle.sol";

/// @notice Deploys and wires the whole qUSD system. The deployer only bootstraps: at the end,
///         the RiskGovernor owns the engine and the oracle, the bootstrap door is closed, and
///         the deployer holds no role at all.
abstract contract QusdDeployer {
    bytes32 internal constant ETH_USD = keccak256("ETH/USD");
    bytes32 internal constant BTC_USD = keccak256("BTC/USD");
    // 1% APR, per second, ray
    uint256 internal constant SAVE_1PCT = 1_000_000_000_315_522_921_573_372_069;
    // 2% APR, per second, ray
    uint256 internal constant FEE_2PCT = 1_000_000_000_627_937_192_491_029_810;

    struct Config {
        address oracleSigner; // ECDSA half of the oracle signer
        bytes oracleSignerPk; // ML-DSA-44 public key of the oracle signer
        address council; // ECDSA half of the human council
        bytes councilPk; // ML-DSA-44 public key of the council
        address agent; // AI risk agent
        address guardian; // may pause minting
        address treasury; // receives stability fees
        address verifier; // an already deployed MLDSA44VerifierFast to reuse, or zero for a new one
    }

    struct System {
        IMLDSA44Verifier verifier;
        HybridOracle oracle;
        VaultEngine engine;
        RiskGovernor governor;
        TestWETH weth;
        TestToken wbtc;
        TestToken usdc;
        SavingsQUSD savings;
        StabilityPool pool;
        ConstantProductPool market;
    }

    /// @param admin Temporary governor during setup: the account that sends these calls.
    function _deploy(Config memory c, address admin) internal returns (System memory s) {
        s.verifier = IMLDSA44Verifier(c.verifier == address(0) ? address(new MLDSA44VerifierFast()) : c.verifier);
        IMLDSA44Verifier v = s.verifier;
        s.oracle = new HybridOracle(v, admin);
        s.engine = new VaultEngine(IPriceOracle(address(s.oracle)), admin, c.guardian, c.treasury);
        s.governor = new RiskGovernor(s.engine, v, c.agent, c.council, c.councilPk);
        s.weth = new TestWETH();
        s.wbtc = new TestToken("Test Wrapped Bitcoin (QMS Testnet)", "tWBTC", 8, 0.25e8);
        s.usdc = new TestToken("Test USD Coin (QMS Testnet)", "tUSDC", 6, 10_000e6);
        s.savings = new SavingsQUSD(s.engine);
        s.pool = new StabilityPool(s.engine);
        s.market = new ConstantProductPool(s.engine.qusd(), s.weth, "qUSD/tWETH market LP", "qLP");

        // Oracle: one hybrid signer to start; more signers and a higher threshold go through
        // the council later. ETH/USD: 1h staleness, 10% band, 5 min confirmation.
        s.oracle.addSigner(c.oracleSigner, c.oracleSignerPk);
        s.oracle.setThreshold(1);
        s.oracle.configureFeed(ETH_USD, 1 hours, 1_000, 5 minutes);
        s.oracle.configureFeed(BTC_USD, 1 hours, 1_000, 5 minutes);

        // Collateral: 150% to borrow, liquidation below 130% with a 10% bonus, 0.5% redemption
        // fee left to the vault owner.
        s.engine.addCollateral(address(s.weth), ETH_USD, 15_000, 13_000, 1_000, 50, 1_000_000e18, 100e18, FEE_2PCT);
        s.engine.addCollateral(address(s.wbtc), BTC_USD, 15_000, 13_000, 1_000, 50, 1_000_000e18, 100e18, FEE_2PCT);

        // Savings at 1% (paid from the 2% fees), PSM capped at 100k qUSD with a 0.1% fee.
        s.engine.setSavings(address(s.savings));
        s.engine.setParam(address(0), VaultEngine.Param.SavingsRate, SAVE_1PCT);
        s.engine.setPsmGem(address(s.usdc));
        s.engine.setParam(address(0), VaultEngine.Param.PsmCeiling, 100_000e18);
        s.engine.setParam(address(0), VaultEngine.Param.PsmFee, 10);

        _policies(s.governor);
        s.governor.bootstrapEmergency(address(s.engine), VaultEngine.setMintPaused.selector);
        s.governor.bootstrapEmergency(address(s.oracle), HybridOracle.resolveFreeze.selector);
        // The council can stop the system at once with a hybrid signature.
        s.governor.bootstrapEmergency(address(s.engine), VaultEngine.shutdown.selector);
        s.governor.finishBootstrap();

        s.engine.transferGovernor(address(s.governor));
        s.oracle.transferGovernor(address(s.governor));
    }

    /// @dev What the AI agent may propose: bounds, per-change step and cooldown.
    function _policies(RiskGovernor g) internal {
        g.bootstrapPolicy(VaultEngine.Param.MinCollateralRatio, _p(13_500, 30_000, 1_000, 1 days, true));
        g.bootstrapPolicy(VaultEngine.Param.LiquidationRatio, _p(11_500, 20_000, 500, 3 days, true));
        g.bootstrapPolicy(VaultEngine.Param.LiquidationBonus, _p(300, 1_500, 200, 3 days, false));
        g.bootstrapPolicy(VaultEngine.Param.DebtCeiling, _p(0, 50_000_000e18, 1_000_000e18, 1 days, false));
        g.bootstrapPolicy(VaultEngine.Param.MinDebt, _p(10e18, 10_000e18, 100e18, 1 days, true));
        // fee step ~ +/-2% APR per change, max ~20% APR
        g.bootstrapPolicy(
            VaultEngine.Param.StabilityFee,
            _p(1e27, 1_000_000_005_781_378_656_804_591_713, 627_937_192_491_029_810, 1 days, true)
        );
        g.bootstrapPolicy(VaultEngine.Param.RedemptionFee, _p(10, 500, 50, 1 days, true));
        // savings up to 10% APR, ~1% per change; lowering it reduces risk
        g.bootstrapPolicy(
            VaultEngine.Param.SavingsRate,
            _p(1e27, 1_000_000_003_022_265_980_097_387_650, 315_522_921_573_372_069, 1 days, false)
        );
        g.bootstrapPolicy(VaultEngine.Param.PsmCeiling, _p(0, 10_000_000e18, 1_000_000e18, 1 days, false));
        g.bootstrapPolicy(VaultEngine.Param.PsmFee, _p(0, 100, 10, 1 days, true));
    }

    function _p(uint256 min, uint256 max, uint256 step, uint32 cooldown, bool up)
        private
        pure
        returns (RiskGovernor.Policy memory)
    {
        return RiskGovernor.Policy({
            min: min, max: max, maxStep: step, cooldown: cooldown, increaseReducesRisk: up, enabled: true
        });
    }
}

/// @notice forge script script/Deploy.s.sol --rpc-url qms_testnet --broadcast --slow
///         Env: ORACLE_SIGNER, ORACLE_SIGNER_PK, COUNCIL, COUNCIL_PK, AGENT, GUARDIAN, TREASURY,
///         optionally VERIFIER (reuse a deployed, stateless MLDSA44VerifierFast)
contract Deploy is Script, QusdDeployer {
    function run() external returns (System memory s) {
        Config memory c = Config({
            oracleSigner: vm.envAddress("ORACLE_SIGNER"),
            oracleSignerPk: vm.envBytes("ORACLE_SIGNER_PK"),
            council: vm.envAddress("COUNCIL"),
            councilPk: vm.envBytes("COUNCIL_PK"),
            agent: vm.envAddress("AGENT"),
            guardian: vm.envAddress("GUARDIAN"),
            treasury: vm.envAddress("TREASURY"),
            verifier: vm.envOr("VERIFIER", address(0))
        });
        (, address deployer,) = vm.readCallers();
        vm.startBroadcast();
        s = _deploy(c, deployer);
        vm.stopBroadcast();
        console2.log("MLDSA44Verifier", address(s.verifier));
        console2.log("HybridOracle   ", address(s.oracle));
        console2.log("VaultEngine    ", address(s.engine));
        console2.log("qUSD           ", address(s.engine.qusd()));
        console2.log("RiskGovernor   ", address(s.governor));
        console2.log("TestWETH       ", address(s.weth));
        console2.log("TestWBTC       ", address(s.wbtc));
        console2.log("TestUSDC       ", address(s.usdc));
        console2.log("SavingsQUSD    ", address(s.savings));
        console2.log("StabilityPool  ", address(s.pool));
        console2.log("Market         ", address(s.market));
    }
}
