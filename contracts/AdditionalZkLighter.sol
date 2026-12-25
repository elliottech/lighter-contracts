// SPDX-License-Identifier: BUSL-1.1

pragma solidity 0.8.25;

import "@openzeppelin/contracts-upgradeable/security/ReentrancyGuardUpgradeable.sol";
import "@openzeppelin/contracts/utils/math/SafeCast.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "./interfaces/IEvents.sol";
import "./interfaces/IZkLighter.sol";
import "./lib/TxTypes.sol";
import "./Storage.sol";
import "./ExtendableStorage.sol";
import {L2_SENDER_TOFFSET, LIGHTER_CORE_SYSTEM_ADDR, MAX_EVM_TX_GAS_LIMIT} from "./Constants.sol";
import {IL1CoreMessaging} from "./interfaces/IL1CoreMessaging.sol";
import {IL1InteropManager, CoreAssetL1Config} from "./interfaces/IL1InteropManager.sol";
import {IL1CallProxy} from "./interfaces/IL1CallProxy.sol";
import {IDesertVerifier} from "./interfaces/IDesertVerifier.sol";
import {IOpenVmZkLighterVerifier} from "./interfaces/IOpenVmZkLighterVerifier.sol";
import {IZkLighterStateRootUpgradeVerifier} from "./interfaces/IZkLighterStateRootUpgradeVerifier.sol";

/// @title zkLighter Additional Contract
/// @notice zkLighter Contract delegates some of its functionality to this contract
/// @author zkLighter Team
contract AdditionalZkLighter is IEvents, Storage, ReentrancyGuardUpgradeable, ExtendableStorage {
  error AdditionalZkLighter_Error();
  error AdditionalZkLighter_InvalidStateRootPreimage();
  error AdditionalZkLighter_OnlyCoreMessaging();
  error AdditionalZkLighter_L1CallHashNotReady();
  error AdditionalZkLighter_L1CallHashAlreadyExists();
  error AdditionalZkLighter_L1CallAlreadyFulfilled();
  error AdditionalZkLighter_InvalidCoreL2Sender();
  error AdditionalZkLighter_L2SenderZero();
  error AdditionalZkLighter_L2SenderNotZero();
  error AdditionalZkLighter_CannotExecuteToSelf();
  error AdditionalZkLighter_BatchNotExecuted();
  error AdditionalZkLighter_NoEvmL1CallsRoot();
  error AdditionalZkLighter_InvalidEvmL1CallProof();
  error AdditionalZkLighter_InvalidEvmL2Sender();
  error AdditionalZkLighter_InvalidPubdataLength();
  error AdditionalZkLighter_AssetNotActive();
  error AdditionalZkLighter_RecipientAddressInvalid();
  error AdditionalZkLighter_InvalidDepositAmount();
  error AdditionalZkLighter_AmountMismatch();
  error AdditionalZkLighter_CannotCreateWithRecipient();
  error AdditionalZkLighter_GasLimitTooHigh();
  error AdditionalZkLighter_GasLimitTooLow();
  error AdditionalZkLighter_InitcodeTooLarge();
  error AdditionalZkLighter_InsufficientMsgValue();
  error AdditionalZkLighter_RefundFailed();
  error AdditionalZkLighter_FeeTransferFailed();
  error AdditionalZkLighter_ReentrantCall();
  error ZkLighter_TokenVaultInvalidAddress();
  error ZkLighter_TokenVaultInvalidAmount();
  error ZkLighter_TokenVaultInsufficientEscrow();
  error ZkLighter_TokenVaultBalanceShortfall();

  bytes32 internal constant EMPTY_WRITE_STREAM_ROOT = 0x27ae5ba08d7291c96c8cbddcc148bf48a6d68c7974b94356f53754ef6171d757;

  bytes32 internal constant EMPTY_WRITE_STREAM_HASH = keccak256(abi.encodePacked(EMPTY_WRITE_STREAM_ROOT, uint32(0), uint32(0)));

  event NewEvmPriorityRequest(
    uint64 indexed requestId,
    address indexed sender,
    address indexed to,
    uint256 mintAmount,
    uint256 value,
    uint256 gasLimit,
    bool isCreation,
    bytes data,
    uint64 expirationTimestamp,
    bytes32 prefixHash
  );

  uint256 private constant INTRINSIC_GAS_TX = 21_000;

  uint256 private constant INTRINSIC_GAS_CONTRACT_CREATION = 32_000;

  /// @dev EIP-3860 maximum initcode size.
  uint256 private constant MAX_INITCODE_SIZE = 49_152;

  /// @dev EIP-7623 floor gas.
  uint256 private constant GAS_PER_BYTE = 40;

  uint160 internal constant OFFSET = uint160(0x1111000000000000000000000000000000001111);

  modifier onlyCoreMessaging() {
    if (msg.sender != coreMessaging) revert AdditionalZkLighter_OnlyCoreMessaging();
    _;
  }

  /// @notice Applies the P1-to-P2 ZkLighter migration after being delegated
  /// from ZkLighter.upgrade().
  function upgrade(bytes calldata upgradeParameters) external nonReentrant {
    (
      ,
      address _desertVerifier,
      address _stateRootUpgradeVerifier,
      address _coreMessaging,
      address _desertBatchVerifier,
      address _l1InteropManager,
      address l1CallProxy_,
      address[] memory _tokenVaultTokens,
      bytes memory migrationData
    ) = abi.decode(upgradeParameters, (address, address, address, address, address, address, address, address[], bytes));

    if (_desertVerifier != address(0)) {
      if (!_hasCode(_desertVerifier)) revert IZkLighter.ZkLighter_InvalidUpgradeParameters();
      desertVerifier = IDesertVerifier(_desertVerifier);
    }

    if (_stateRootUpgradeVerifier != address(0)) {
      if (!_hasCode(_stateRootUpgradeVerifier)) revert IZkLighter.ZkLighter_InvalidUpgradeParameters();
      stateRootUpgradeVerifier = IZkLighterStateRootUpgradeVerifier(_stateRootUpgradeVerifier);
    }

    // No code check: P1 already has a CoreMessaging proxy, while fresh
    // deployments may set a precomputed proxy address here.
    if (_coreMessaging != address(0)) coreMessaging = _coreMessaging;

    if (_desertBatchVerifier != address(0)) {
      if (!_hasCode(_desertBatchVerifier)) revert IZkLighter.ZkLighter_InvalidUpgradeParameters();
      desertBatchVerifier = IOpenVmZkLighterVerifier(_desertBatchVerifier);
    }

    if (l1CallProxy_ != address(0)) {
      if (!_hasCode(l1CallProxy_) || IL1CallProxy(l1CallProxy_).ZK_LIGHTER() != address(this)) {
        revert IZkLighter.ZkLighter_InvalidUpgradeParameters();
      }
      _l1CallProxy = l1CallProxy_;
    }
    if (_l1CallProxy == address(0)) revert IZkLighter.ZkLighter_InvalidUpgradeParameters();

    if (_tokenVaultTokens.length != 0) {
      if (_l1InteropManager == address(0)) revert IZkLighter.ZkLighter_InvalidUpgradeParameters();

      // Credit L1InteropManager with the existing balances. The manager can
      // transfer each token's escrow when its gateway is set.
      uint256 tokenCount = _tokenVaultTokens.length;
      for (uint256 i = 0; i < tokenCount; ++i) {
        address token = _tokenVaultTokens[i];
        if (!_hasCode(token)) revert IZkLighter.ZkLighter_InvalidUpgradeParameters();

        uint256 balance = IERC20(token).balanceOf(address(this));
        tokenVaultEscrowedTokens[_l1InteropManager][token] = balance;
        emit TokenVaultBalanceMigrated(_l1InteropManager, token, balance);
      }
    }

    if (migrationData.length != 0) {
      IZkLighter.MigrationParameters memory migration = abi.decode(migrationData, (IZkLighter.MigrationParameters));
      _migrateLegacyStoredBatch(migration.legacyBatch, migration.genesisEvmBlockhash);
      _setGasParams(migration.maxGasLimit, migration.baseFeeOverhead, migration.baseFeeScalar);
      blobBaseFeeOverhead = migration.blobBaseFeeOverhead;
      blobBaseFeeScalar = migration.blobBaseFeeScalar;
    }
  }

  function _migrateLegacyStoredBatch(IZkLighter.LegacyStoredBatchInfo memory legacyBatch, bytes32 genesisEvmBlockhash) private {
    if (
      committedBatchesCount != verifiedBatchesCount ||
      verifiedBatchesCount != executedBatchesCount ||
      openPriorityRequestCount != 0 ||
      pendingOnChainBatchesCount != 0 ||
      lastVerifiedStateRoot != stateRoot ||
      lastVerifiedValidiumRoot != validiumRoot ||
      legacyBatch.endBlockNumber != lastVerifiedEndBlockNumber
    ) {
      revert IZkLighter.ZkLighter_MigrationPipelineNotCaughtUp();
    }

    uint64 batchNumber = committedBatchesCount;
    bytes32 legacyStoredBatchHash = keccak256(abi.encode(legacyBatch));
    if (genesisEvmBlockhash == bytes32(0) || legacyBatch.batchNumber != batchNumber || storedBatchHashes[batchNumber] != legacyStoredBatchHash) {
      revert IZkLighter.ZkLighter_LegacyStoredBatchInfoMismatch();
    }

    bytes32 migratedCoreStateRoot = stateRoot;
    // Legacy batches precede the first V2 Core L1 call.
    bytes32 migratedStateRoot = keccak256(
      abi.encodePacked(
        genesisEvmBlockhash,
        migratedCoreStateRoot,
        EMPTY_WRITE_STREAM_HASH,
        EMPTY_WRITE_STREAM_HASH,
        legacyBatch.endBlockNumber,
        uint64(0)
      )
    );
    StoredBatchInfo memory migratedBatch = StoredBatchInfo({
      batchNumber: batchNumber,
      commitBatchInfo: IZkLighter.CommitBatchInfo({
        newStateRoot: migratedStateRoot,
        onChainOperationsHash: legacyBatch.onChainOperationsHash,
        endBlockNumber: legacyBatch.endBlockNumber,
        batchSize: legacyBatch.batchSize,
        startTimestamp: legacyBatch.startTimestamp,
        endTimestamp: legacyBatch.endTimestamp,
        newCoreStateRoot: migratedCoreStateRoot,
        newValidiumRoot: validiumRoot,
        priorityRequestCount: legacyBatch.priorityRequestCount,
        prefixPriorityRequestHash: legacyBatch.prefixPriorityRequestHash,
        endEvmBlockNumber: 0,
        evmNumBlocks: 0,
        oldEvmBlockhash: bytes32(0),
        newEvmBlockhash: genesisEvmBlockhash,
        evmPriorityRequestCount: 0,
        prefixEvmPriorityRequestHash: bytes32(0),
        initToCoreWritesCount: 0,
        doneToCoreWritesCount: 0,
        initToEvmWritesCount: 0,
        doneToEvmWritesCount: 0,
        evmL1CallsRoot: bytes32(0)
      }),
      commitment: legacyBatch.commitment
    });

    bytes32 newStoredBatchHash = keccak256(abi.encode(migratedBatch));
    storedBatchHashes[batchNumber] = newStoredBatchHash;
    delete stateRootUpdates[batchNumber];

    stateRoot = migratedStateRoot;
    coreStateRoot = migratedCoreStateRoot;
    lastVerifiedStateRoot = migratedStateRoot;
    lastVerifiedCoreStateRoot = migratedCoreStateRoot;
    lastVerifiedEvmBlockhash = genesisEvmBlockhash;

    emit StoredBatchHashMigrated(batchNumber, legacyStoredBatchHash, newStoredBatchHash);
  }

  /// @notice Pull tokens into the bridge vault and credit the caller.
  function lockTokens(address token, uint256 amount) external nonReentrant {
    if (token == address(0)) revert ZkLighter_TokenVaultInvalidAddress();
    if (amount == 0) revert ZkLighter_TokenVaultInvalidAmount();

    IERC20 erc20 = IERC20(token);
    uint256 balanceBefore = erc20.balanceOf(address(this));
    SafeERC20.safeTransferFrom(erc20, msg.sender, address(this), amount);
    uint256 balanceAfter = erc20.balanceOf(address(this));
    if (balanceAfter - balanceBefore < amount) {
      revert ZkLighter_TokenVaultBalanceShortfall();
    }

    tokenVaultEscrowedTokens[msg.sender][token] += amount;
    emit TokensLocked(msg.sender, token, amount);
  }

  /// @notice Release tokens from the caller's bridge-vault escrow.
  function releaseTokens(address token, address to, uint256 amount) external nonReentrant {
    if (token == address(0) || to == address(0)) revert ZkLighter_TokenVaultInvalidAddress();
    if (amount == 0) revert ZkLighter_TokenVaultInvalidAmount();

    uint256 escrow = tokenVaultEscrowedTokens[msg.sender][token];
    if (escrow < amount) revert ZkLighter_TokenVaultInsufficientEscrow();
    unchecked {
      tokenVaultEscrowedTokens[msg.sender][token] = escrow - amount;
    }

    SafeERC20.safeTransfer(IERC20(token), to, amount);
    emit TokensReleased(msg.sender, token, to, amount);
  }

  /// @notice Reassign all of the caller's bridge-vault escrow for a token.
  function transferEscrow(address token, address newManager) external nonReentrant {
    if (token == address(0) || newManager == address(0)) revert ZkLighter_TokenVaultInvalidAddress();

    uint256 escrow = tokenVaultEscrowedTokens[msg.sender][token];
    if (escrow == 0) revert ZkLighter_TokenVaultInvalidAmount();
    tokenVaultEscrowedTokens[msg.sender][token] = 0;
    tokenVaultEscrowedTokens[newManager][token] += escrow;

    emit EscrowTransferred(msg.sender, newManager, token, escrow);
  }

  /// @notice Deposit USDC to Lighter for multiple users
  /// @param _amount Array of USDC Token amounts
  /// @param _to Array of receiver L1 addresses
  /// @param _accountIndex Array of account index values, will be used in the future
  function depositBatch(uint64[] calldata _amount, address[] calldata _to, uint48[] calldata _accountIndex) external nonReentrant onlyActive {
    if (_amount.length != _to.length || _amount.length != _accountIndex.length || _amount.length == 0 || _amount.length > MAX_BATCH_DEPOSIT_LENGTH) {
      revert AdditionalZkLighter_Error();
    }

    // Get token config
    address l1InteropManager = address(IL1CoreMessaging(coreMessaging).INTEROP_MANAGER());
    CoreAssetL1Config memory cfg = IL1InteropManager(l1InteropManager).getAssetConfig(USDC_ASSET_INDEX);
    if (cfg.l1Token == address(0)) revert AdditionalZkLighter_AssetNotActive();

    // Perform address and amount checks
    uint256 totalAmount = 0;
    uint64[] memory baseAmounts = new uint64[](_amount.length);
    for (uint256 i = 0; i < _amount.length; ++i) {
      if (_to[i] == address(0)) revert AdditionalZkLighter_RecipientAddressInvalid();
      if (_amount[i] == 0 || _amount[i] % cfg.tickSize != 0) revert AdditionalZkLighter_InvalidDepositAmount();
      totalAmount += uint256(_amount[i]);
      baseAmounts[i] = SafeCast.toUint64(uint256(_amount[i]) / uint256(cfg.tickSize));
    }

    // Perform transfers and corresponding amount checks
    IERC20 token = IERC20(cfg.l1Token);
    uint256 balanceBefore = token.balanceOf(address(this));
    SafeERC20.safeTransferFrom(token, msg.sender, address(this), totalAmount);
    if (token.balanceOf(address(this)) != balanceBefore + totalAmount) revert AdditionalZkLighter_AmountMismatch();

    // L1InteropManager receives escrow until gateway selection is finalized.
    // The reentrancy guard blocks finalization while tokens are pulled.
    address escrowManager = cfg.l1Gateway == address(0) ? l1InteropManager : cfg.l1Gateway;
    tokenVaultEscrowedTokens[escrowManager][address(token)] += totalAmount;
    emit TokensLocked(escrowManager, address(token), totalAmount);

    IL1CoreMessaging(coreMessaging).registerBatchDeposit(msg.sender, _to, baseAmounts);
  }

  function updateCoreStateRoot(
    StoredBatchInfo calldata _lastStoredBatch,
    IZkLighter.LighterStateRootPreimage calldata stateRootPreimage,
    bytes32 newCoreStateRoot,
    bytes32 newValidiumRoot,
    bytes calldata proof
  ) external nonReentrant onlyActive {
    governance.isActiveValidator(msg.sender);

    if (storedBatchHashes[committedBatchesCount] != hashStoredBatchInfo(_lastStoredBatch)) {
      revert AdditionalZkLighter_Error();
    }

    if (executedBatchesCount != committedBatchesCount) {
      revert AdditionalZkLighter_Error();
    }

    if (_computeLighterStateRoot(stateRootPreimage, coreStateRoot) != stateRoot) {
      revert AdditionalZkLighter_InvalidStateRootPreimage();
    }
    bytes32 newLighterStateRoot = _computeLighterStateRoot(stateRootPreimage, newCoreStateRoot);

    if (stateRootUpgradeVerifier != IZkLighterStateRootUpgradeVerifier(address(0))) {
      bytes32 hashOutput = keccak256(abi.encodePacked(stateRoot, validiumRoot, newLighterStateRoot, newValidiumRoot));

      uint256[] memory inputs = new uint256[](1);
      inputs[0] = uint256(hashOutput) % BN254_MODULUS;

      bool success = stateRootUpgradeVerifier.Verify(proof, inputs);
      if (!success) {
        revert AdditionalZkLighter_Error();
      }

      stateRootUpgradeVerifier = IZkLighterStateRootUpgradeVerifier(address(0));
    } else {
      revert AdditionalZkLighter_Error();
    }

    stateRoot = newLighterStateRoot;
    coreStateRoot = newCoreStateRoot;
    validiumRoot = newValidiumRoot;
    lastVerifiedStateRoot = newLighterStateRoot;
    lastVerifiedCoreStateRoot = newCoreStateRoot;
    lastVerifiedValidiumRoot = newValidiumRoot;
    stateRootUpdates[committedBatchesCount] = newLighterStateRoot;

    emit StateRootUpdate(committedBatchesCount, _lastStoredBatch.commitBatchInfo.newStateRoot, newLighterStateRoot);
  }

  function _computeLighterStateRoot(
    IZkLighter.LighterStateRootPreimage calldata stateRootPreimage,
    bytes32 coreStateRoot_
  ) internal pure returns (bytes32) {
    return
      keccak256(
        abi.encodePacked(
          stateRootPreimage.evmBlockHash,
          coreStateRoot_,
          stateRootPreimage.toEvmWriteStreamRoot,
          stateRootPreimage.toCoreWriteStreamRoot,
          stateRootPreimage.latestParentCoreBlockNumber,
          stateRootPreimage.coreL1CallNextNonce
        )
      );
  }

  /// @notice Saves priority request in storage
  /// @dev Calculates expiration timestamp of the request and stores the request in priorityRequests
  /// @param _pubdataType Priority request public data type
  /// @param _priorityRequest Request public data that is hashed and stored in priorityRequests
  /// @param _pubDataWithMetadata Request public data that is emitted in NewPriorityRequest event including the metadata
  function addPriorityRequest(address _sender, uint8 _pubdataType, bytes calldata _priorityRequest, bytes calldata _pubDataWithMetadata) internal {
    uint256 pubDataLen = _priorityRequest.length;
    if (pubDataLen == 0 || pubDataLen > MAX_PRIORITY_REQUEST_PUBDATA_SIZE) {
      revert AdditionalZkLighter_InvalidPubdataLength();
    }

    // Expiration timestamp is current block number + priority expiration delta
    uint64 expirationTimestamp = SafeCast.toUint64(block.timestamp + PRIORITY_EXPIRATION);
    uint64 nextPriorityRequestId = executedPriorityRequestCount + openPriorityRequestCount;
    bytes32 pubDataPrefix = bytes32(0);
    if (nextPriorityRequestId > 0) {
      pubDataPrefix = priorityRequests[nextPriorityRequestId - 1].prefixHash;
    }
    priorityRequests[nextPriorityRequestId] = PriorityRequest({
      prefixHash: _hashPubDataPrefixed(pubDataPrefix, _priorityRequest),
      expirationTimestamp: expirationTimestamp
    });
    emit NewPriorityRequest(_sender, nextPriorityRequestId, _pubdataType, _pubDataWithMetadata, expirationTimestamp);
    ++openPriorityRequestCount;
  }

  /// @dev External entry point to the internal `addPriorityRequest`
  /// function. Only callable by L1CoreMessaging, which performs the
  /// action-specific access control and validation before calling it.
  function addPriorityRequestExt(
    address _sender,
    uint8 _pubdataType,
    bytes calldata _priorityRequest,
    bytes calldata _pubDataWithMetadata
  ) external payable onlyCoreMessaging onlyActive {
    addPriorityRequest(_sender, _pubdataType, _priorityRequest, _pubDataWithMetadata);
  }

  /// @notice Deposits (msg.value) are guaranteed to land in the (potentially
  /// aliased) `msg.sender` address.
  ///
  /// @dev Fee for just depositing ETH can be bypassed by depositing to Core and
  /// transferring.
  function addEvmPriorityRequest(
    address to,
    uint256 value,
    uint256 depositAmount,
    uint256 gasLimit,
    bool isCreation,
    address refundAddress,
    bytes memory data
  ) external payable {
    if (isCreation) {
      if (to != address(0)) revert AdditionalZkLighter_CannotCreateWithRecipient();
      if (data.length > MAX_INITCODE_SIZE) revert AdditionalZkLighter_InitcodeTooLarge();
    }

    _validateGasLimit({gasLimit: gasLimit, dataLength: data.length, isCreation: isCreation});

    uint256 fee = computePriorityFee(gasLimit);
    if (msg.value < fee + depositAmount) revert AdditionalZkLighter_InsufficientMsgValue();

    address sender = msg.sender;
    if (sender != tx.origin) {
      // If sender is a classic SCA, then we apply address aliasing.
      // If sender is an EOA with no code, no aliasing is applied.
      // If sender is an EIP-7702 delegated EOA, then aliasing behavior depends on which wallet initiated the call.
      sender = _applyL1ToL2Alias(sender);
    }

    uint64 nextEvmPriorityRequestId = _nextEvmPriorityRequestId();
    bytes32 prefixHash;
    {
      bytes32 pubDataPrefix;
      if (nextEvmPriorityRequestId > 0) {
        pubDataPrefix = evmPriorityRequests[nextEvmPriorityRequestId - 1].prefixHash;
      }
      prefixHash = keccak256(abi.encodePacked(pubDataPrefix, sender, to, depositAmount, value, gasLimit, isCreation, data));
    }

    // Unsafe cast OK
    uint64 expirationTimestamp = uint64(block.timestamp + PRIORITY_EXPIRATION);
    evmPriorityRequests[nextEvmPriorityRequestId] = PriorityRequest({prefixHash: prefixHash, expirationTimestamp: expirationTimestamp});

    emit NewEvmPriorityRequest(
      nextEvmPriorityRequestId,
      sender,
      to,
      depositAmount,
      value,
      gasLimit,
      isCreation,
      data,
      expirationTimestamp,
      prefixHash
    );

    unchecked {
      ++openEvmPriorityRequestCount;
      uint256 refundAmount = msg.value - fee - depositAmount;
      if (refundAmount != 0) {
        (bool success, ) = refundAddress.call{value: refundAmount}(hex"");
        if (!success) revert AdditionalZkLighter_RefundFailed();
      }
    }

    if (fee == 0) return;

    address currentTreasury = IL1CoreMessaging(coreMessaging).getSystemAddress(TREASURY_ACCOUNT_INDEX);
    (bool success, ) = currentTreasury.call{value: fee}("");
    if (!success) revert AdditionalZkLighter_FeeTransferFailed();
  }

  /// @notice Fulfills a Core-originated L1 call whose hash was persisted by batch
  /// execution (`OnChainPubDataType.L1Call`). This operation is
  /// natively replayable -- if the transaction fails, it can be retried.
  ///
  /// @param _l2Sender The Core system address.
  /// @param to The target of the L1 transaction.
  /// @param value The value to send with the L1 transaction.
  /// @param msgNonce The nonce of the transaction.
  /// @param data The data to send with the L1 transaction.
  function fulfillCoreL1Call(address _l2Sender, address to, uint256 value, uint256 msgNonce, bytes calldata data) external {
    // This fn won't claim the re-entrancy lock, but it will fail if it is
    // already claimed.
    if (_reentrancyGuardEntered()) revert AdditionalZkLighter_ReentrantCall();

    if (_l2Sender != LIGHTER_CORE_SYSTEM_ADDR) revert AdditionalZkLighter_InvalidCoreL2Sender();

    bytes32 l1CallHash = _computeL1CallHash(_l2Sender, to, value, msgNonce, data);
    if (_l1CallStatus[l1CallHash] == L1CallStatus.Fulfilled) revert AdditionalZkLighter_L1CallAlreadyFulfilled();
    if (_l1CallStatus[l1CallHash] != L1CallStatus.Ready) revert AdditionalZkLighter_L1CallHashNotReady();
    _fulfillL1Call(l1CallHash, _l2Sender, to, value, data);
  }

  /// @notice Fulfills an EVM-originated L1 call proven against an executed batch.
  ///
  /// @param batchNumber The executed batch whose root commits to this call.
  /// @param proof Sibling nodes ordered from the leaf towards the root.
  /// @param isLeft The zero-based leaf index; bit `i` is set when the sibling at level
  /// `i` is the left child.
  /// @param _l2Sender The initiator of the transaction on the EVM side.
  /// @param to The target of the L1 transaction.
  /// @param value The value to send with the L1 transaction.
  /// @param msgNonce The nonce of the transaction, tracked by the `EvmToL1Messenger`.
  /// @param data The data to send with the L1 transaction.
  function fulfillEvmL1Call(
    uint64 batchNumber,
    bytes32[] calldata proof,
    uint256 isLeft,
    address _l2Sender,
    address to,
    uint256 value,
    uint256 msgNonce,
    bytes calldata data
  ) external {
    // This fn won't claim the re-entrancy lock, but it will fail if it is
    // already claimed.
    if (_reentrancyGuardEntered()) revert AdditionalZkLighter_ReentrantCall();

    if (_l2Sender == LIGHTER_CORE_SYSTEM_ADDR) revert AdditionalZkLighter_InvalidEvmL2Sender();

    if (batchNumber > executedBatchesCount) revert AdditionalZkLighter_BatchNotExecuted();

    bytes32 root = _evmL1CallsRoots[batchNumber];
    if (root == bytes32(0)) revert AdditionalZkLighter_NoEvmL1CallsRoot();

    bytes32 l1CallHash = _computeL1CallHash(_l2Sender, to, value, msgNonce, data);
    _verifyMerkleProof(proof, root, l1CallHash, isLeft);

    if (_l1CallStatus[l1CallHash] == L1CallStatus.Fulfilled) revert AdditionalZkLighter_L1CallAlreadyFulfilled();
    if (_l1CallStatus[l1CallHash] != L1CallStatus.Nonexistent) revert AdditionalZkLighter_L1CallHashAlreadyExists();
    _fulfillL1Call(l1CallHash, _l2Sender, to, value, data);
  }

  function _verifyMerkleProof(bytes32[] calldata proof, bytes32 root, bytes32 leaf, uint256 isLeft) internal pure {
    bytes32 currentNode = leaf;
    assembly {
      let offset := proof.offset
      let length := proof.length

      for {
        let i := 0
      } iszero(eq(i, length)) {
        i := add(i, 1)
      } {
        let isLeftBit := and(shr(i, isLeft), 1)

        switch isLeftBit
        case 0 {
          mstore(0x00, currentNode)
          mstore(0x20, calldataload(offset))
        }
        case 1 {
          mstore(0x00, calldataload(offset))
          mstore(0x20, currentNode)
        }

        offset := add(offset, 0x20)
        currentNode := keccak256(0x00, 0x40)
      }
    }

    if (root != currentNode) revert AdditionalZkLighter_InvalidEvmL1CallProof();
  }

  function _fulfillL1Call(bytes32 l1CallHash, address _l2Sender, address to, uint256 value, bytes calldata data) internal {
    if (_l2Sender == address(0)) revert AdditionalZkLighter_L2SenderZero();
    if (l2Sender() != address(0)) revert AdditionalZkLighter_L2SenderNotZero(); // Prevents reentrancy
    if (to == address(this)) revert AdditionalZkLighter_CannotExecuteToSelf();

    _l1CallStatus[l1CallHash] = L1CallStatus.Fulfilled;

    assembly {
      tstore(L2_SENDER_TOFFSET, _l2Sender)
    }

    IL1CallProxy(_l1CallProxy).execute{value: value}(to, data);

    assembly {
      tstore(L2_SENDER_TOFFSET, 0)
    }
  }

  function setGasParams(uint32 _maxGasLimit, uint112 _baseFeeOverhead, uint112 _baseFeeScalar) public onlyActive {
    governance.requireGovernor(msg.sender);
    _setGasParams(_maxGasLimit, _baseFeeOverhead, _baseFeeScalar);
  }

  function _setGasParams(uint32 _maxGasLimit, uint112 _baseFeeOverhead, uint112 _baseFeeScalar) internal {
    if (_maxGasLimit > MAX_EVM_TX_GAS_LIMIT) revert AdditionalZkLighter_GasLimitTooHigh();

    maxGasLimit = _maxGasLimit;
    baseFeeOverhead = _baseFeeOverhead;
    baseFeeScalar = _baseFeeScalar;
  }

  function setBlobGasParams(uint112 _blobBaseFeeOverhead, uint112 _blobBaseFeeScalar) public onlyActive {
    governance.requireGovernor(msg.sender);

    blobBaseFeeOverhead = _blobBaseFeeOverhead;
    blobBaseFeeScalar = _blobBaseFeeScalar;
  }

  function computePriorityFee(uint256 gasLimit) public view returns (uint256) {
    return
      _computePriorityFee({
        gasLimit: gasLimit,
        priorityBaseFee: _computePriorityBaseFee({baseFee: block.basefee, overhead: baseFeeOverhead, scalar: baseFeeScalar}),
        priorityBlobByteFee: _computePriorityBlobByteFee({blobBaseFee: block.blobbasefee, overhead: blobBaseFeeOverhead, scalar: blobBaseFeeScalar})
      });
  }

  /// @notice Returns the Core or EVM sender during `fulfillCoreL1Call` or
  /// `fulfillEvmL1Call`, or `address(0)` when no L1 call is being fulfilled.
  function l2Sender() public view returns (address _l2Sender) {
    /// @solidity memory-safe-assembly
    assembly {
      _l2Sender := tload(L2_SENDER_TOFFSET)
    }
  }

  function _validateGasLimit(uint256 gasLimit, uint256 dataLength, bool isCreation) internal view {
    if (gasLimit > maxGasLimit) revert AdditionalZkLighter_GasLimitTooHigh();
    uint256 intrinsicGas = INTRINSIC_GAS_TX + dataLength * GAS_PER_BYTE;
    if (isCreation) intrinsicGas += INTRINSIC_GAS_CONTRACT_CREATION;
    if (gasLimit < intrinsicGas) revert AdditionalZkLighter_GasLimitTooLow();
  }

  /// @notice Applies the L1 to L2 alias to the given sender address.
  ///
  /// @param sender The sender address to apply the L1 to L2 alias to.
  /// @return l2Address The L2 address of the sender.
  function _applyL1ToL2Alias(address sender) internal pure returns (address l2Address) {
    /// @solidity memory-safe-assembly
    unchecked {
      l2Address = address(uint160(sender) + OFFSET);
    }
  }

  /// @notice Returns the next EVM priority request ID.
  function _nextEvmPriorityRequestId() internal view returns (uint64) {
    return executedEvmPriorityRequestCount + openEvmPriorityRequestCount;
  }
}
