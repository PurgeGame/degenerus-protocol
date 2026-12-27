// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {GlamsterdamCraps} from "./profiles/glamsterdam/GlamsterdamCraps.sol";
import {IFlipCoin, IGameCraps, ICoinflipStake, IReadCohortLifecycle} from "./CrapsInterfaces.sol";

contract CrapsBattle is GlamsterdamCraps {}
