// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.25;

import {LIGHTER_CORE_SYSTEM_ADDR} from "../Constants.sol";

/// @notice Predeploy for writing requests from LighterEVM to Lighter Core.
/// Only callable by the EvmToCoreEntrypoint.
contract EvmToCoreMessenger {
  error EvmToCoreMessenger_InvalidInitiator();
  error EvmToCoreMessenger_Unauthorized();

  /// @custom:storage-location erc7201:lighter.storage.EvmToCoreMessenger
  struct EvmToCoreMessengerStorage {
    // Core's txStatusMapping has 48 levels and keeps its last leaf empty, so issuing
    // reqId `2^48 - 1` overflows the increment and reverts.
    uint48 reqId;
  }

  // keccak256(abi.encode(uint256(keccak256("lighter.storage.EvmToCoreMessenger")) - 1)) & ~bytes32(uint256(0xff))
  bytes32 private constant EvmToCoreMessengerStorageLocation = 0x44c8b15ce58df447fe1b8f8e795d6733bbe1bb08ac8ad2bd851db60f2ff42100;

  function _getEvmToCoreMessengerStorage() private pure returns (EvmToCoreMessengerStorage storage $) {
    assembly {
      $.slot := EvmToCoreMessengerStorageLocation
    }
  }

  address public immutable EVM_TO_CORE_ENTRYPOINT;

  event WriteToCore(address indexed sender, uint64 indexed reqId, bytes writeRequest);

  constructor(address _evmToCoreEntrypoint) {
    EVM_TO_CORE_ENTRYPOINT = _evmToCoreEntrypoint;
  }

  function reqId() external view returns (uint64) {
    return _getEvmToCoreMessengerStorage().reqId;
  }

  function writeToCore(address sender, bytes memory writeRequest) external returns (uint64 _reqId) {
    if (tx.origin == LIGHTER_CORE_SYSTEM_ADDR) revert EvmToCoreMessenger_InvalidInitiator();
    if (msg.sender != EVM_TO_CORE_ENTRYPOINT) revert EvmToCoreMessenger_Unauthorized();

    EvmToCoreMessengerStorage storage $ = _getEvmToCoreMessengerStorage();

    _reqId = $.reqId;
    emit WriteToCore(sender, _reqId, writeRequest);
    $.reqId++;
  }
}
