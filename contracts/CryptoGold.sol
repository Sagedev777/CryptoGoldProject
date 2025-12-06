// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

import "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import "@openzeppelin/contracts/access/Ownable2Step.sol";
import "@openzeppelin/contracts/security/Pausable.sol";
import "@openzeppelin/contracts/security/ReentrancyGuard.sol";
import "@openzeppelin/contracts/utils/math/Math.sol";
import "@openzeppelin/contracts/utils/structs/EnumerableSet.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

contract CryptoGold is ERC20, Ownable2Step, Pausable, ReentrancyGuard {
    using EnumerableSet for EnumerableSet.AddressSet;
    using SafeERC20 for IERC20;

    uint256 public feeBasisPoints;
    uint256 public minTxAmount;    
    uint256 public referralFeeBasisPoints;

    address public feeWallet;
    address public pendingFeeWallet;
    uint256 public feeWalletChangeDelay = 7 days;
    uint256 public feeWalletChangeTimestamp; // Fixed: Added missing declaration
    
    // Governance improvements
    uint256 public constant MAX_FEE_BPS = 200;
    uint256 public constant FEE_CHANGE_DELAY = 7 days;
    uint256 public feeChangeTimestamp;
    uint256 public pendingFeeBps;
    
    // Multi-sig emergency pause
    address public emergencyPauser;
    uint256 public constant MAX_PAUSE_DURATION = 14 days;
    uint256 public pauseStartTime;
    uint256 public emergencyPausesUsed;
    uint256 public constant MAX_EMERGENCY_PAUSES = 3;
    
    // Team governance
    uint256 public constant MAX_TEAM_BONUS = 200;
    uint256 public teamBonusVotingPeriod = 3 days;

    struct Team {
        address leader;
        uint256 bonusRate; 
        EnumerableSet.AddressSet members;
        uint256 proposedBonusRate;
        uint256 proposalTimestamp;
        mapping(address => bool) hasVoted;
        uint256 yesVotes;
    }

    uint256 public constant MAX_TEAM_SIZE = 50;
    uint256 public nextTeamId;
    mapping(uint256 => Team) internal teams;
    mapping(address => uint256) public memberTeam;

    mapping(address => address) public inviter;
    mapping(address => bool) public feeExempt;

    event FeeTaken(address indexed from, address indexed feeWallet, uint256 amount);
    event FeeUpdateProposed(uint256 oldFee, uint256 newFee, uint256 effectiveTimestamp);
    event FeeUpdated(uint256 oldFee, uint256 newFee);
    event ReferralFeeUpdated(uint256 oldFee, uint256 newFee);
    event FeeWalletChangeProposed(address proposedWallet, uint256 timestamp);
    event FeeWalletUpdated(address oldWallet, address newWallet);
    event MinTxAmountUpdated(uint256 oldMin, uint256 newMin);
    event FeeExemptUpdated(address account, bool exempt);
    event ReferralRegistered(address indexed user, address indexed inviter);
    event TeamCreated(uint256 indexed teamId, address indexed leader, uint256 bonusRate);
    event TeamBonusProposed(uint256 indexed teamId, uint256 proposedRate, uint256 votingDeadline);
    event TeamBonusVoted(uint256 indexed teamId, address indexed voter, bool support);
    event TeamBonusUpdated(uint256 indexed teamId, uint256 oldRate, uint256 newRate);
    event JoinedTeam(uint256 indexed teamId, address indexed member);
    event LeftTeam(uint256 indexed teamId, address indexed member);
    event EmergencyPause(address indexed pauser, uint256 duration);
    event EmergencyUnpause(address indexed unpauser);
    event EmergencyPauserUpdated(address oldPauser, address newPauser);

    constructor(address _feeWallet, address _emergencyPauser) ERC20("CryptoGold", "CGD") {
        require(_feeWallet != address(0), "Fee wallet cannot be zero address");
        require(_emergencyPauser != address(0), "Emergency pauser cannot be zero address");

        feeBasisPoints = 100;
        referralFeeBasisPoints = 50;
        feeWallet = _feeWallet;
        emergencyPauser = _emergencyPauser;

        uint256 initialSupply = 1_000_000 * (10 ** decimals());
        _mint(msg.sender, initialSupply);

        minTxAmount = 10 * (10 ** decimals());
    }

    function _beforeTokenTransfer(address from, address to, uint256 amount) internal override {
        super._beforeTokenTransfer(from, to, amount);
        require(!paused(), "Token transfers are paused");
        
        if (from == owner()) {
            require(!feeExempt[from], "Owner cannot be fee exempt");
        }
    }

    function _transfer(address sender, address recipient, uint256 amount) internal override nonReentrant {
        require(amount > 0, "Transfer must be > 0");
        require(amount >= minTxAmount, "Transfer below minimum");
        require(balanceOf(sender) >= amount, "Insufficient balance");
        require(amount < type(uint256).max / 10_000, "Amount too large");

        uint256 fee = 0;
        uint256 referralReward = 0;
        uint256 teamBonus = 0;

        // Fee calculation
        if ((!feeExempt[sender] || sender == owner()) && feeBasisPoints > 0) {
            fee = Math.mulDiv(amount, feeBasisPoints, 10_000, Math.Rounding.Up);
        }

        // Referral reward
        address referrer = inviter[recipient];
        if (referrer != address(0) && referralFeeBasisPoints > 0 && referrer != recipient) {
            referralReward = Math.mulDiv(amount, referralFeeBasisPoints, 10_000, Math.Rounding.Up);
        }

        // Team bonus
        uint256 teamId = memberTeam[sender];
        if (teamId != 0 && teams[teamId].bonusRate > 0) {
            Team storage team = teams[teamId];
            if (team.members.contains(team.leader)) {
                teamBonus = Math.mulDiv(amount, team.bonusRate, 10_000, Math.Rounding.Up);
            }
        }

        require(fee + referralReward + teamBonus <= amount, "Fees exceed amount");

        uint256 receiveAmount = amount - fee - referralReward - teamBonus;

        // Checks-Effects-Interactions pattern
        super._transfer(sender, recipient, receiveAmount);

        if (fee > 0) {
            super._transfer(sender, feeWallet, fee);
            emit FeeTaken(sender, feeWallet, fee);
        }

        if (referralReward > 0) {
            super._transfer(sender, referrer, referralReward);
        }

        if (teamBonus > 0) {
            super._transfer(sender, teams[teamId].leader, teamBonus);
        }
    }

    // Enhanced fee governance
    function proposeFeeUpdate(uint256 _bps) external onlyOwner {
        require(_bps > 0 && _bps <= MAX_FEE_BPS, "Fee must be >0 and <=2%");
        pendingFeeBps = _bps;
        feeChangeTimestamp = block.timestamp + FEE_CHANGE_DELAY;
        emit FeeUpdateProposed(feeBasisPoints, _bps, feeChangeTimestamp);
    }

    function confirmFeeUpdate() external onlyOwner {
        require(pendingFeeBps != 0, "No fee update proposed");
        require(block.timestamp >= feeChangeTimestamp, "Change delay not reached");
        
        uint256 old = feeBasisPoints;
        feeBasisPoints = pendingFeeBps;
        pendingFeeBps = 0;
        emit FeeUpdated(old, feeBasisPoints);
    }

    // Fixed fee wallet functions
    function proposeFeeWallet(address _wallet) external onlyOwner {
        require(_wallet != address(0), "Fee wallet cannot be zero address");
        require(_wallet != owner(), "Fee wallet cannot be owner address");
        require(_wallet != emergencyPauser, "Fee wallet cannot be emergency pauser");
        pendingFeeWallet = _wallet;
        feeWalletChangeTimestamp = block.timestamp + feeWalletChangeDelay; // Fixed: Using correct variable
        emit FeeWalletChangeProposed(_wallet, feeWalletChangeTimestamp); // Fixed: Using correct variable
    }

    function confirmFeeWallet() external onlyOwner {
        require(pendingFeeWallet != address(0), "No wallet proposed");
        require(block.timestamp >= feeWalletChangeTimestamp, "Change delay not reached"); // Fixed: Using correct variable
        address old = feeWallet;
        feeWallet = pendingFeeWallet;
        pendingFeeWallet = address(0);
        emit FeeWalletUpdated(old, feeWallet);
    }

    // Multi-sig emergency pause system
    function emergencyPause() external {
        require(msg.sender == owner() || msg.sender == emergencyPauser, "Not authorized");
        require(emergencyPausesUsed < MAX_EMERGENCY_PAUSES, "Max pauses reached");
        require(!paused(), "Already paused");
        
        _pause();
        pauseStartTime = block.timestamp;
        emergencyPausesUsed++;
        emit EmergencyPause(msg.sender, MAX_PAUSE_DURATION);
    }

    function emergencyUnpause() external {
        require(msg.sender == owner() || msg.sender == emergencyPauser, "Not authorized");
        require(paused(), "Not paused");
        
        // Automatic unpause after maximum duration
        if (block.timestamp >= pauseStartTime + MAX_PAUSE_DURATION) {
            _unpause();
            emit EmergencyUnpause(address(0));
        } else {
            _unpause();
            emit EmergencyUnpause(msg.sender);
        }
    }

    function updateEmergencyPauser(address newPauser) external onlyOwner {
        require(newPauser != address(0), "Invalid pauser");
        address oldPauser = emergencyPauser;
        emergencyPauser = newPauser;
        emit EmergencyPauserUpdated(oldPauser, newPauser);
    }

    // Democratic team bonus system
    function proposeTeamBonus(uint256 teamId, uint256 newBonusRate) external {
        require(teamId < nextTeamId, "Team does not exist");
        Team storage team = teams[teamId];
        require(team.members.contains(msg.sender), "Not team member");
        require(newBonusRate <= MAX_TEAM_BONUS, "Bonus >2% not allowed");
        
        team.proposedBonusRate = newBonusRate;
        team.proposalTimestamp = block.timestamp;
        team.yesVotes = 0;
        
        // Reset voting status
        address[] memory members = team.members.values();
        for (uint i = 0; i < members.length; i++) {
            team.hasVoted[members[i]] = false;
        }
        
        emit TeamBonusProposed(teamId, newBonusRate, block.timestamp + teamBonusVotingPeriod);
    }

    function voteOnTeamBonus(uint256 teamId, bool support) external {
        require(teamId < nextTeamId, "Team does not exist");
        Team storage team = teams[teamId];
        require(team.members.contains(msg.sender), "Not team member");
        require(block.timestamp <= team.proposalTimestamp + teamBonusVotingPeriod, "Voting ended");
        require(!team.hasVoted[msg.sender], "Already voted");
        
        team.hasVoted[msg.sender] = true;
        if (support) {
            team.yesVotes++;
        }
        
        emit TeamBonusVoted(teamId, msg.sender, support);
        
        // Execute if majority reached
        if (team.yesVotes * 2 > team.members.length()) {
            uint256 oldRate = team.bonusRate;
            team.bonusRate = team.proposedBonusRate;
            emit TeamBonusUpdated(teamId, oldRate, team.bonusRate);
        }
    }

    function executeTeamBonus(uint256 teamId) external {
        require(teamId < nextTeamId, "Team does not exist");
        Team storage team = teams[teamId];
        require(block.timestamp > team.proposalTimestamp + teamBonusVotingPeriod, "Voting ongoing");
        require(team.yesVotes * 2 > team.members.length(), "Majority not reached");
        
        uint256 oldRate = team.bonusRate;
        team.bonusRate = team.proposedBonusRate;
        emit TeamBonusUpdated(teamId, oldRate, team.bonusRate);
    }

    // Prevent owner from setting fee exemptions for themselves
    function setFeeExempt(address account, bool exempt) external onlyOwner {
        require(account != owner(), "Cannot set fee exemption for owner");
        require(account != emergencyPauser, "Cannot set fee exemption for emergency pauser");
        feeExempt[account] = exempt;
        emit FeeExemptUpdated(account, exempt);
    }

    // View functions for teams
    function getTeamLeader(uint256 teamId) external view returns (address) {
        require(teamId < nextTeamId, "Team does not exist");
        return teams[teamId].leader;
    }

    function getTeamBonusRate(uint256 teamId) external view returns (uint256) {
        require(teamId < nextTeamId, "Team does not exist");
        return teams[teamId].bonusRate;
    }

    function getProposedTeamBonus(uint256 teamId) external view returns (uint256 proposedRate, uint256 yesVotes, uint256 totalMembers, uint256 deadline) {
        require(teamId < nextTeamId, "Team does not exist");
        Team storage team = teams[teamId];
        return (team.proposedBonusRate, team.yesVotes, team.members.length(), team.proposalTimestamp + teamBonusVotingPeriod);
    }

    function hasVotedOnBonus(uint256 teamId, address member) external view returns (bool) {
        require(teamId < nextTeamId, "Team does not exist");
        return teams[teamId].hasVoted[member];
    }

    function isTeamMember(uint256 teamId, address member) external view returns (bool) {
        require(teamId < nextTeamId, "Team does not exist");
        return teams[teamId].members.contains(member);
    }

    function getTeamMemberCount(uint256 teamId) external view returns (uint256) {
        require(teamId < nextTeamId, "Team does not exist");
        return teams[teamId].members.length();
    }

    function getTeamMemberAt(uint256 teamId, uint256 index) external view returns (address) {
        require(teamId < nextTeamId, "Team does not exist");
        return teams[teamId].members.at(index);
    }

    function getTeamMembers(uint256 teamId) external view returns (address[] memory) {
        require(teamId < nextTeamId, "Team does not exist");
        return teams[teamId].members.values();
    }

    function getTotalTeams() external view returns (uint256) {
        return nextTeamId;
    }

    // Other functions
    function setReferralFeeBasisPoints(uint256 _bps) external onlyOwner {
        require(_bps > 0 && _bps <= 100, "Referral fee must be >0 and <=1%");
        uint256 old = referralFeeBasisPoints;
        referralFeeBasisPoints = _bps;
        emit ReferralFeeUpdated(old, _bps);
    }

    function setMinTxAmount(uint256 _min) external onlyOwner {
        require(_min > 0, "Min tx must be > 0");
        require(_min <= 100 * (10 ** decimals()), "Min tx too high");
        uint256 old = minTxAmount;
        minTxAmount = _min;
        emit MinTxAmountUpdated(old, _min);
    }

    function registerReferral(address _inviter) external {
        require(msg.sender != address(0), "Invalid sender");
        require(_inviter != address(0), "Invalid inviter");
        require(inviter[msg.sender] == address(0), "Already invited");
        require(msg.sender != _inviter, "Cannot invite yourself");
        inviter[msg.sender] = _inviter;
        emit ReferralRegistered(msg.sender, _inviter);
    }

    function createTeam(uint256 bonusRate) external {
        require(bonusRate > 0 && bonusRate <= MAX_TEAM_BONUS, "Bonus >2% not allowed");
        Team storage newTeam = teams[nextTeamId];
        newTeam.leader = msg.sender;
        newTeam.bonusRate = bonusRate;
        newTeam.members.add(msg.sender);
        memberTeam[msg.sender] = nextTeamId;
        emit TeamCreated(nextTeamId, msg.sender, bonusRate);
        nextTeamId++;
    }

    function joinTeam(uint256 teamId) external {
        require(teamId < nextTeamId, "Team does not exist");
        require(memberTeam[msg.sender] == 0, "Already in a team");
        require(msg.sender != teams[teamId].leader, "Leader cannot join own team");
        require(!teams[teamId].members.contains(msg.sender), "Already a member");
        require(teams[teamId].members.length() < MAX_TEAM_SIZE, "Team full");

        teams[teamId].members.add(msg.sender);
        memberTeam[msg.sender] = teamId;
        emit JoinedTeam(teamId, msg.sender);
    }

    function leaveTeam() external {
        uint256 teamId = memberTeam[msg.sender];
        require(teamId != 0, "Not in any team");
        require(msg.sender != teams[teamId].leader, "Leader cannot leave team");

        teams[teamId].members.remove(msg.sender);
        memberTeam[msg.sender] = 0;
        emit LeftTeam(teamId, msg.sender);
    }
}