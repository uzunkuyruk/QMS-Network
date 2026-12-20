// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {EIP712} from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import {HybridAuth} from "../crypto/HybridAuth.sol";
import {IMLDSA44Verifier} from "../interfaces/IMLDSA44Verifier.sol";
import {VaultEngine} from "../core/VaultEngine.sol";

/// @title RiskGovernor
/// @notice "AI proposes, human approves, math enforces."
///
///         - The AI risk agent (an ordinary key) may only PROPOSE risk-parameter changes, each
///           tied to the hash of the analysis report that justifies it.
///         - Every proposal must sit inside an on-chain policy: absolute bounds, a maximum step
///           per change and a cooldown per parameter. These are checked when the proposal is
///           made and again when it is executed.
///         - Nothing happens until the human council approves with a hybrid ECDSA + ML-DSA-44
///           signature, so a quantum attacker who breaks ECDSA still cannot approve anything.
///         - Approved changes wait in a timelock: 1 hour if they reduce risk, 24 hours if they
///           increase it. Anyone may execute them afterwards.
///         - Administrative calls (oracle signers, policies, agent or council rotation) are
///           council-only, hybrid-signed, and wait 48 hours. A short allowlist of protective
///           actions (pause minting, resolve a frozen feed) can run immediately.
contract RiskGovernor is EIP712 {
    enum Status {
        None,
        Proposed,
        Approved,
        Executed,
        Cancelled
    }

    enum Action {
        ApproveProposal,
        CancelProposal,
        QueueCall,
        CancelCall,
        EmergencyCall
    }

    struct Policy {
        uint256 min;
        uint256 max;
        uint256 maxStep;
        uint32 cooldown;
        bool increaseReducesRisk;
        bool enabled;
    }

    struct Proposal {
        address token;
        VaultEngine.Param param;
        uint256 value;
        bytes32 reportHash;
        uint64 createdAt;
        uint64 eta;
        Status status;
    }

    struct QueuedCall {
        address target;
        bytes data;
        uint64 eta;
        Status status;
    }

    bytes32 public constant COUNCIL_TYPEHASH =
        keccak256("CouncilAction(uint8 action,bytes32 payload,uint256 nonce)");
    bytes public constant MLDSA_CONTEXT = "qUSD/governance/v1";

    uint64 public constant FAST_DELAY = 1 hours;
    uint64 public constant SLOW_DELAY = 24 hours;
    uint64 public constant ADMIN_DELAY = 48 hours;
    uint64 public constant APPROVAL_WINDOW = 3 days;
    uint64 public constant GRACE_PERIOD = 7 days;

    VaultEngine public immutable engine;
    IMLDSA44Verifier public immutable verifier;

    address public agent;
    HybridAuth.Key public council;
    uint256 public councilNonce;
    address public bootstrapper;

    mapping(VaultEngine.Param => Policy) public policies;
    mapping(address token => mapping(VaultEngine.Param => uint64)) public lastChange;
    mapping(address target => mapping(bytes4 selector => bool)) public emergencyAllowed;

    Proposal[] internal _proposals;
    QueuedCall[] internal _calls;

    event ParamProposed(
        uint256 indexed id,
        address indexed token,
        VaultEngine.Param indexed param,
        uint256 value,
        bytes32 reportHash,
        string reportURI
    );
    event ParamApproved(uint256 indexed id, uint64 eta);
    event ParamExecuted(uint256 indexed id);
    event ParamCancelled(uint256 indexed id);
    event CallQueued(uint256 indexed id, address indexed target, bytes data, uint64 eta);
    event CallExecuted(uint256 indexed id);
    event CallCancelled(uint256 indexed id);
    event EmergencyExecuted(address indexed target, bytes data);
    event PolicySet(VaultEngine.Param indexed param, Policy policy);
    event AgentSet(address indexed agent);
    event CouncilSet(address indexed ecdsa, bytes32 ekHash);
    event EmergencySet(address indexed target, bytes4 indexed selector, bool allowed);
    event BootstrapFinished();

    error OnlyAgent();
    error OnlySelf();
    error OnlyBootstrapper();
    error BadStatus();
    error PolicyDisabled();
    error OutOfBounds();
    error StepTooLarge();
    error Cooldown();
    error ApprovalExpired();
    error Timelocked();
    error Expired();
    error NotEmergency();
    error CallFailed(bytes reason);
    error BadInput();

    constructor(
        VaultEngine engine_,
        IMLDSA44Verifier verifier_,
        address agent_,
        address councilEcdsa,
        bytes memory councilMldsaPk
    ) EIP712("qUSD RiskGovernor", "1") {
        engine = engine_;
        verifier = verifier_;
        agent = agent_;
        bootstrapper = msg.sender;
        _setCouncil(councilEcdsa, councilMldsaPk);
        emit AgentSet(agent_);
    }

    modifier onlySelf() {
        if (msg.sender != address(this)) revert OnlySelf();
        _;
    }

    // ------------------------------------------------------------------ AI agent

    /// @notice The agent proposes a risk parameter change, committing to its analysis.
    /// @param reportHash keccak256 of the full report (scenarios, stress results, reasoning).
    /// @param reportURI Where the report can be read; the hash makes it tamper-evident.
    function proposeParam(
        address token,
        VaultEngine.Param param,
        uint256 value,
        bytes32 reportHash,
        string calldata reportURI
    ) external returns (uint256 id) {
        if (msg.sender != agent) revert OnlyAgent();
        _checkPolicy(token, param, value);
        id = _proposals.length;
        _proposals.push(
            Proposal({
                token: token,
                param: param,
                value: value,
                reportHash: reportHash,
                createdAt: uint64(block.timestamp),
                eta: 0,
                status: Status.Proposed
            })
        );
        emit ParamProposed(id, token, param, value, reportHash, reportURI);
    }

    /// @notice The agent may withdraw its own pending proposal.
    function withdrawProposal(uint256 id) external {
        if (msg.sender != agent) revert OnlyAgent();
        _cancelProposal(id);
    }

    // ------------------------------------------------------------------ human council

    /// @notice Council approval of a proposal (hybrid signature). Starts the timelock.
    function approve(uint256 id, HybridAuth.Sig calldata sig) external {
        _council(Action.ApproveProposal, bytes32(id), sig);
        Proposal storage p = _proposals[id];
        if (p.status != Status.Proposed) revert BadStatus();
        if (block.timestamp > p.createdAt + APPROVAL_WINDOW) revert ApprovalExpired();
        _checkPolicy(p.token, p.param, p.value);
        uint64 eta = uint64(block.timestamp) + (_reducesRisk(p.token, p.param, p.value) ? FAST_DELAY : SLOW_DELAY);
        p.eta = eta;
        p.status = Status.Approved;
        emit ParamApproved(id, eta);
    }

    /// @notice Council veto of a proposed or approved change.
    function cancel(uint256 id, HybridAuth.Sig calldata sig) external {
        _council(Action.CancelProposal, bytes32(id), sig);
        _cancelProposal(id);
    }

    /// @notice Queues an arbitrary administrative call, executable after ADMIN_DELAY.
    function queueCall(address target, bytes calldata data, HybridAuth.Sig calldata sig)
        external
        returns (uint256 id)
    {
        _council(Action.QueueCall, keccak256(abi.encode(target, data)), sig);
        uint64 eta = uint64(block.timestamp) + ADMIN_DELAY;
        id = _calls.length;
        _calls.push(QueuedCall({target: target, data: data, eta: eta, status: Status.Approved}));
        emit CallQueued(id, target, data, eta);
    }

    function cancelCall(uint256 id, HybridAuth.Sig calldata sig) external {
        _council(Action.CancelCall, bytes32(id), sig);
        QueuedCall storage c = _calls[id];
        if (c.status != Status.Approved) revert BadStatus();
        c.status = Status.Cancelled;
        emit CallCancelled(id);
    }

    /// @notice Runs an allowlisted protective call at once (e.g. pause minting).
    function emergencyCall(address target, bytes calldata data, HybridAuth.Sig calldata sig) external {
        if (data.length < 4 || !emergencyAllowed[target][bytes4(data[:4])]) revert NotEmergency();
        _council(Action.EmergencyCall, keccak256(abi.encode(target, data)), sig);
        _call(target, data);
        emit EmergencyExecuted(target, data);
    }

    /// @notice EIP-712 digest the council signs for its next action.
    function councilDigest(Action action, bytes32 payload, uint256 nonce) public view returns (bytes32) {
        return _hashTypedDataV4(keccak256(abi.encode(COUNCIL_TYPEHASH, uint8(action), payload, nonce)));
    }

    function _council(Action action, bytes32 payload, HybridAuth.Sig calldata sig) internal {
        uint256 nonce = councilNonce++;
        HybridAuth.check(verifier, council, councilDigest(action, payload, nonce), MLDSA_CONTEXT, sig);
    }

    // ------------------------------------------------------------------ execution (anyone)

    function execute(uint256 id) external {
        Proposal storage p = _proposals[id];
        if (p.status != Status.Approved) revert BadStatus();
        if (block.timestamp < p.eta) revert Timelocked();
        if (block.timestamp > p.eta + GRACE_PERIOD) revert Expired();
        _checkPolicy(p.token, p.param, p.value); // the world may have moved since approval
        p.status = Status.Executed;
        lastChange[p.token][p.param] = uint64(block.timestamp);
        engine.setParam(p.token, p.param, p.value);
        emit ParamExecuted(id);
    }

    function executeCall(uint256 id) external {
        QueuedCall storage c = _calls[id];
        if (c.status != Status.Approved) revert BadStatus();
        if (block.timestamp < c.eta) revert Timelocked();
        if (block.timestamp > c.eta + GRACE_PERIOD) revert Expired();
        c.status = Status.Executed;
        _call(c.target, c.data);
        emit CallExecuted(id);
    }

    // ------------------------------------------------------------------ self-governed config

    function setPolicy(VaultEngine.Param param, Policy calldata policy) external onlySelf {
        _setPolicy(param, policy);
    }

    function setAgent(address agent_) external onlySelf {
        agent = agent_;
        emit AgentSet(agent_);
    }

    function setCouncil(address ecdsa, bytes calldata mldsaPk) external onlySelf {
        _setCouncil(ecdsa, mldsaPk);
    }

    function setEmergency(address target, bytes4 selector, bool allowed) external onlySelf {
        emergencyAllowed[target][selector] = allowed;
        emit EmergencySet(target, selector, allowed);
    }

    // ------------------------------------------------------------------ bootstrap (one-off)

    function bootstrapPolicy(VaultEngine.Param param, Policy calldata policy) external {
        if (msg.sender != bootstrapper) revert OnlyBootstrapper();
        _setPolicy(param, policy);
    }

    function bootstrapEmergency(address target, bytes4 selector) external {
        if (msg.sender != bootstrapper) revert OnlyBootstrapper();
        emergencyAllowed[target][selector] = true;
        emit EmergencySet(target, selector, true);
    }

    /// @notice Ends the bootstrap phase for good; from here on only the council can configure.
    function finishBootstrap() external {
        if (msg.sender != bootstrapper) revert OnlyBootstrapper();
        bootstrapper = address(0);
        emit BootstrapFinished();
    }

    // ------------------------------------------------------------------ views

    function proposal(uint256 id) external view returns (Proposal memory) {
        return _proposals[id];
    }

    function proposalCount() external view returns (uint256) {
        return _proposals.length;
    }

    function queuedCall(uint256 id) external view returns (QueuedCall memory) {
        return _calls[id];
    }

    function callCount() external view returns (uint256) {
        return _calls.length;
    }

    /// @notice Whether a proposal would pass the policy right now, and why not.
    function checkPolicy(address token, VaultEngine.Param param, uint256 value)
        external
        view
        returns (bool ok, bytes4 reason)
    {
        try this.checkPolicyStrict(token, param, value) {
            return (true, bytes4(0));
        } catch (bytes memory err) {
            return (false, bytes4(err));
        }
    }

    function checkPolicyStrict(address token, VaultEngine.Param param, uint256 value) external view {
        _checkPolicy(token, param, value);
    }

    // ------------------------------------------------------------------ internals

    function _checkPolicy(address token, VaultEngine.Param param, uint256 value) internal view {
        Policy storage pol = policies[param];
        if (!pol.enabled) revert PolicyDisabled();
        if (value < pol.min || value > pol.max) revert OutOfBounds();
        uint256 cur = engine.getParam(token, param);
        uint256 step = value > cur ? value - cur : cur - value;
        if (step > pol.maxStep) revert StepTooLarge();
        uint64 last = lastChange[token][param];
        if (last != 0 && block.timestamp < last + pol.cooldown) revert Cooldown();
    }

    function _reducesRisk(address token, VaultEngine.Param param, uint256 value) internal view returns (bool) {
        uint256 cur = engine.getParam(token, param);
        return policies[param].increaseReducesRisk ? value >= cur : value <= cur;
    }

    function _cancelProposal(uint256 id) internal {
        Proposal storage p = _proposals[id];
        if (p.status != Status.Proposed && p.status != Status.Approved) revert BadStatus();
        p.status = Status.Cancelled;
        emit ParamCancelled(id);
    }

    function _setPolicy(VaultEngine.Param param, Policy calldata policy) internal {
        if (policy.min > policy.max || policy.maxStep == 0) revert BadInput();
        policies[param] = policy;
        emit PolicySet(param, policy);
    }

    function _setCouncil(address ecdsa, bytes memory mldsaPk) internal {
        if (ecdsa == address(0)) revert BadInput();
        bytes32 ekHash = keccak256(verifier.expandKey(mldsaPk));
        council = HybridAuth.Key({ecdsa: ecdsa, ekHash: ekHash});
        emit CouncilSet(ecdsa, ekHash);
    }

    function _call(address target, bytes memory data) internal {
        (bool ok, bytes memory ret) = target.call(data);
        if (!ok) revert CallFailed(ret);
    }
}
