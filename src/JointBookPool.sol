// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {EIP712} from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {FactoredQuote as Q} from "./FactoredQuote.sol";
import {JointBookMath as M} from "./JointBookMath.sol";
import {JointPricer} from "./JointPricer.sol";
import {QuoteMath} from "./QuoteMath.sol";

/// @notice One pool over 2 to 8 linked questions. Makers sign orders at their own prices off chain, a small house of
/// fixed depth trades from one probability table, and every trade with the house moves that table.
/// @dev Each account is money plus one table of shares per listed group. A trade is always two accounts, or an account
/// and the house, taking opposite sides of one claim: together they pay exactly one per share. So every rule below is
/// written for the "leg" a party buys, and selling a claim is buying its opposite.
/// Rule that keeps everybody paid: after every step, money plus shares is not negative in any outcome.
contract JointBookPool is ReentrancyGuard, EIP712 {
    using SafeERC20 for IERC20;
    using SafeCast for int256;
    using SafeCast for uint256;

    error InvalidConfiguration();
    error InvalidPricer();
    error Unauthorized();
    error AlreadyFunded();
    error NotFunded();
    error Closed();
    error ExpiredDeadline();
    error InvalidQuantity();
    error InvalidTransfer();
    error LimitNotMet();
    error Insolvent();
    error NotResolved();
    error AlreadyResolved();
    error InvalidSettlement();
    error NothingToPay();
    error NoSurplus();
    error UnsupportedTransfer();
    error UncoveredLiability();

    /// @dev `price` is in tenths of a cent. The claim must be in its stored form: the one that does not pay when every
    /// answer is no. Versions of an order that share a `nonce` share one count of used shares.
    struct Order {
        address maker;
        uint32 scope;
        uint8 mask;
        bool isBuy;
        uint16 price;
        uint128 quantity;
        uint64 expiry;
        uint64 round;
        uint64 nonce;
    }

    struct Fill {
        Order order;
        uint128 quantity;
        bytes signature;
    }

    /// @dev `limit` is the most a buyer pays in total, or the least a seller receives. `pull` moves money from the
    /// wallet into the account, `push` out of it after the trade. EXACT means the cost, or the proceeds, of this trade.
    struct Take {
        uint32 scope;
        uint8 mask;
        bool isBuy;
        uint128 quantity;
        uint128 limit;
        uint256 deadline;
        uint128 pull;
        uint128 push;
    }

    enum Skip { None, Signature, Expired, Round, Mismatch, Asleep, Used, Cash }

    struct Account {
        int128 cash;
        uint64 round;
        mapping(uint256 => uint128[8]) tables;
    }

    /// @dev One trade in stored form. `leg` is what the taker buys, over the outcomes of the group.
    struct Deal {
        uint32[] groups;
        uint256 group;
        uint8 leg;
        uint8 opposite;
        uint32 scope;
        uint8 mask;
        bool isBuy;
        uint128 left;
        uint128 paid;
        uint256 lower;
        uint256 upper;
    }

    uint128 public constant EXACT = type(uint128).max;
    bytes32 private constant ORDER_TYPE = keccak256(
        "Order(address maker,uint32 scope,uint8 mask,bool isBuy,uint16 price,uint128 quantity,uint64 expiry,uint64 round,uint64 nonce)"
    );

    IERC20 public immutable collateral;
    uint8 public immutable collateralDecimals;
    uint8 public immutable eventCount;
    uint16 public immutable feeBps;
    uint64 public immutable closesAt;
    uint128 public immutable liquidity;
    uint128 public immutable requiredFunding;
    address public immutable sponsor;
    address public immutable resolver;
    bytes32 public immutable settlementRulesHash;
    JointPricer public immutable pricer;

    uint8[] private order;
    uint32[] private shape;
    mapping(uint256 => uint128[8]) private opening;
    mapping(uint256 => uint128[8]) private house;
    int128 private houseCash;
    /// @notice Money that belongs to somebody: all of it until the result, what holders are still owed afterwards.
    uint128 public requiredCollateral;

    mapping(address => Account) private accounts;
    mapping(address => bool) public approvedMaker;
    mapping(address => mapping(uint64 => uint128)) public used;

    bool public funded;
    bool public resolved;
    uint32 public resolvedState;
    uint32 public voidMask;

    /// @dev Once per trade, in the trader's own words, with the whole size and the whole amount.
    event Traded(
        address indexed trader,
        uint32 indexed scope,
        uint256 indexed mask,
        bool isBuy,
        uint128 quantity,
        uint128 collateralAmount
    );
    /// @dev Stored form, as is HouseTraded. The amount is what the buyer of the claim paid its seller.
    event OrderFilled(
        address indexed maker,
        uint64 indexed nonce,
        address indexed taker,
        uint32 scope,
        uint8 mask,
        bool makerBuys,
        uint16 price,
        uint128 quantity,
        uint128 collateralAmount
    );
    event HouseTraded(
        address indexed trader,
        uint32 indexed scope,
        uint8 indexed mask,
        bool isBuy,
        uint128 quantity,
        uint128 collateralAmount,
        uint128 fee
    );
    /// @dev Reported before the signature is checked for most reasons, so it proves nothing about the maker.
    event OrderSkipped(address indexed maker, uint64 indexed nonce, Skip reason);
    /// @dev Positive into the account, negative out of it.
    event CashMoved(address indexed owner, int256 amount);
    event Paid(address indexed owner, uint128 amount);
    event SurplusWithdrawn(address indexed sponsor, uint128 amount);
    event Funded(address indexed sponsor, uint128 amount);
    event MakerApproved(address indexed maker, bool approved);
    /// @dev `round` is the one that ended. New orders carry the next number.
    event RoundEnded(address indexed maker, uint64 round);
    event OrderCancelled(address indexed maker, uint64 indexed nonce);
    event Resolved(uint32 indexed yesMask, uint32 indexed voidMask, bytes32 indexed rulesHash);

    constructor(
        address token,
        uint8 events_,
        uint128 depth,
        uint16 feeBps_,
        uint64 closeTime,
        uint8[] memory order_,
        uint32[] memory shape_,
        Q.Factor[] memory opening_,
        address resolver_,
        bytes32 rulesHash,
        JointPricer pricer_
    ) EIP712("Flurbo Joint Book", "1") {
        if (
            block.chainid != 10143 || token.code.length == 0 || events_ < 2 || events_ > 8 || feeBps_ > 2000
                || closeTime <= block.timestamp || resolver_.code.length == 0 || rulesHash == bytes32(0)
        ) revert InvalidConfiguration();
        if (address(pricer_).code.length == 0 || pricer_.version() != 2) revert InvalidPricer();
        collateral = IERC20(token);
        collateralDecimals = IERC20Metadata(token).decimals();
        // At least one whole share, or the bounds of a price would be wider than promised.
        if (QuoteMath.toWad(depth, collateralDecimals) < 1e18) revert InvalidConfiguration();
        eventCount = events_;
        liquidity = depth;
        feeBps = feeBps_;
        closesAt = closeTime;
        sponsor = msg.sender;
        resolver = resolver_;
        settlementRulesHash = rulesHash;
        pricer = pricer_;
        order = order_;
        shape = shape_;
        requiredFunding = pricer_.funding(
            M.Book(events_, collateralDecimals, feeBps_, depth, order_, storeOpening(events_, shape_, opening_))
        );
    }

    /// @dev Every question in a group, no group twice, at most one opening table per group with its smallest entry at 0.
    function storeOpening(uint8 events_, uint32[] memory groups, Q.Factor[] memory given)
        private
        returns (Q.Factor[] memory tables)
    {
        tables = new Q.Factor[](groups.length);
        uint256 covered;
        for (uint256 i; i < groups.length; ++i) {
            uint256 size = M.popcount(groups[i]);
            if (size == 0 || size > 3) revert InvalidConfiguration();
            for (uint256 j; j < i; ++j) if (groups[j] == groups[i]) revert InvalidConfiguration();
            covered |= groups[i];
            tables[i] = Q.Factor(groups[i], new uint128[](uint256(1) << size));
        }
        if (covered != (uint256(1) << events_) - 1) revert InvalidConfiguration();
        uint256 seen;
        for (uint256 k; k < given.length; ++k) {
            uint256 i;
            while (i < groups.length && groups[i] != given[k].scope) ++i;
            if (i == groups.length || (seen >> i) & 1 == 1 || given[k].values.length != tables[i].values.length) {
                revert InvalidConfiguration();
            }
            seen |= uint256(1) << i;
            if (M.shift(given[k].values, 0, 0) != 0) revert InvalidConfiguration();
            tables[i].values = given[k].values;
            write(opening[i], given[k].values);
            write(house[i], given[k].values);
        }
    }

    function protocolVersion() external pure returns (uint8) { return 6; }

    // ---- sponsor ----

    function fund() external nonReentrant {
        if (msg.sender != sponsor) revert Unauthorized();
        if (funded) revert AlreadyFunded();
        if (block.timestamp >= closesAt) revert Closed();
        funded = true;
        houseCash = uint256(requiredFunding).toInt256().toInt128();
        moveIn(msg.sender, requiredFunding);
        emit Funded(msg.sender, requiredFunding);
    }

    /// @notice An approved maker trades with the house without a fee, in both directions.
    function setMaker(address maker, bool approved) external {
        if (msg.sender != sponsor) revert Unauthorized();
        if (maker == address(0)) revert InvalidConfiguration();
        approvedMaker[maker] = approved;
        emit MakerApproved(maker, approved);
    }

    // ---- accounts ----

    function deposit(uint128 amount) external nonReentrant {
        requireOpen();
        if (amount == 0) revert InvalidQuantity();
        credit(msg.sender, amount);
    }

    /// @notice Takes out money that no outcome needs. Ends every order the sender has signed.
    function withdraw(uint128 amount) external nonReentrant {
        if (resolved) revert AlreadyResolved();
        if (amount == 0) revert InvalidQuantity();
        if (freeCash(msg.sender) < int256(uint256(amount))) revert Insolvent();
        Account storage a = accounts[msg.sender];
        a.cash = (int256(a.cash) - int256(uint256(amount))).toInt128();
        endRound(msg.sender);
        payOut(msg.sender, amount);
    }

    function cancelAll() external {
        endRound(msg.sender);
    }

    function cancel(uint64 nonce) external {
        used[msg.sender][nonce] = type(uint128).max;
        emit OrderCancelled(msg.sender, nonce);
    }

    // ---- trading ----

    /// @notice Buys or sells a claim: first from the signed orders in the given sequence, then the rest from the house.
    /// @dev An order that cannot be used is skipped and the house fills the gap, so `limit` is what protects the taker.
    /// @return amount What a buyer paid in total, or a seller received.
    function trade(Take calldata t, Fill[] calldata fills) external nonReentrant returns (uint128 amount) {
        requireOpen();
        if (block.timestamp > t.deadline) revert ExpiredDeadline();
        if (t.isBuy ? t.push == EXACT : t.pull == EXACT) revert InvalidTransfer();
        Deal memory d = dealOf(t.scope, t.mask, t.isBuy, t.quantity);
        if (t.pull != 0 && t.pull != EXACT) credit(msg.sender, t.pull);

        M.Book memory book = houseBook(d.groups, msg.sender);
        QuoteMath.CostBounds memory known;
        if (fills.length != 0) {
            // Once, before anything moves. Fills never move the table; the house part comes last.
            (d.lower, d.upper, known) = pricer.price(book, d.group, d.isBuy ? d.leg : d.opposite);
            for (uint256 i; i < fills.length && d.left != 0; ++i) useOrder(fills[i], d);
        }
        if (d.left != 0) useHouse(d, book, known);

        amount = t.isBuy ? d.paid : t.quantity - d.paid;
        if (t.isBuy ? amount > t.limit : amount < t.limit) revert LimitNotMet();
        settleTaker(t, d, amount);
    }

    /// @dev Books the taker's side and moves money between wallet and account.
    function settleTaker(Take calldata t, Deal memory d, uint128 amount) private {
        uint128 pull = t.pull == EXACT ? amount : 0;
        uint128 push = t.push == EXACT ? amount : t.push;
        int256 money = int256(uint256(pull)) - int256(uint256(d.paid)) - int256(uint256(push));
        if (!change(msg.sender, d.groups, d.group, d.leg, t.quantity, money)) revert Insolvent();
        emit Traded(msg.sender, t.scope, t.mask, t.isBuy, t.quantity, amount);
        if (pull != 0) collect(msg.sender, pull);
        if (push != 0) {
            endRound(msg.sender);
            payOut(msg.sender, push);
        }
    }

    function useOrder(Fill calldata f, Deal memory d) private {
        Order calldata o = f.order;
        (Skip reason, uint128 shares) = checkOrder(f, d);
        if (reason == Skip.None) {
            // Rounded towards the maker, so it never gets a worse price than the one it signed.
            uint256 raw = uint256(shares) * o.price;
            uint128 amount = (d.isBuy ? (raw + 999) / 1000 : raw / 1000).toUint128();
            uint128 takerPays = d.isBuy ? amount : shares - amount;
            int256 makerPays = int256(uint256(shares - takerPays));
            if (change(o.maker, d.groups, d.group, d.opposite, shares, -makerPays)) {
                used[o.maker][o.nonce] += shares;
                d.left -= shares;
                d.paid += takerPays;
                emit OrderFilled(o.maker, o.nonce, msg.sender, o.scope, o.mask, o.isBuy, o.price, shares, amount);
                return;
            }
            reason = Skip.Cash;
        }
        emit OrderSkipped(o.maker, o.nonce, reason);
    }

    /// @dev Cheap checks first. A sale is awake at or above the published price, a purchase at or below it.
    function checkOrder(Fill calldata f, Deal memory d) private view returns (Skip, uint128 shares) {
        Order calldata o = f.order;
        if (o.scope != d.scope || o.mask != d.mask || o.isBuy == d.isBuy || o.price == 0 || o.price > 999) {
            return (Skip.Mismatch, 0);
        }
        if (block.timestamp > o.expiry) return (Skip.Expired, 0);
        if (o.round != accounts[o.maker].round) return (Skip.Round, 0);
        uint256 asked = uint256(o.price) * 1e15;
        if (o.isBuy ? asked > d.lower : asked < d.upper) return (Skip.Asleep, 0);
        (address signer, ECDSA.RecoverError failed,) = ECDSA.tryRecover(hashOrder(o), f.signature);
        if (failed != ECDSA.RecoverError.NoError || signer != o.maker) return (Skip.Signature, 0);
        uint128 gone = used[o.maker][o.nonce];
        shares = gone < o.quantity ? o.quantity - gone : 0;
        if (shares > f.quantity) shares = f.quantity;
        if (shares > d.left) shares = d.left;
        return (shares == 0 ? Skip.Used : Skip.None, shares);
    }

    function useHouse(Deal memory d, M.Book memory book, QuoteMath.CostBounds memory known) private {
        (uint128 cost, uint128 fee) = pricer.charge(book, d.group, d.leg, d.left, known);
        uint128[] memory values = book.tables[d.group].values;
        uint128 moved = M.shift(values, d.leg, d.left);
        write(house[d.group], values);
        cost += fee;
        houseCash = (int256(houseCash) + int256(uint256(cost)) - int256(uint256(moved))).toInt128();
        d.paid += cost;
        emit HouseTraded(msg.sender, d.scope, d.mask, d.isBuy, d.left, d.isBuy ? cost : d.left - cost, fee);
    }

    /// @dev Gives an account shares of a leg and moves its money. Changes nothing and returns false if the account could
    /// then not pay in some outcome. With money at or above zero no outcome can be short, since shares never owe.
    function change(address owner, uint32[] memory groups, uint256 group, uint8 leg, uint128 shares, int256 money)
        private
        returns (bool)
    {
        Account storage a = accounts[owner];
        uint128[] memory values = read(a.tables[group], groups[group]);
        money += int256(a.cash) + int256(uint256(M.shift(values, leg, shares)));
        if (money < 0) {
            Q.Factor[] memory tables = load(a.tables, groups);
            tables[group].values = values;
            if (money + int256(pricer.smallest(eventCount, order, tables)) < 0) return false;
        }
        a.cash = money.toInt128();
        write(a.tables[group], values);
        return true;
    }

    /// @notice What the house alone asks a buyer or pays a seller, fee included. Exact at the current state.
    function quoteHouse(uint32 scope, uint8 mask, bool isBuy, uint128 quantity, address trader)
        external
        view
        returns (uint128 amount, uint128 fee)
    {
        requireOpen();
        Deal memory d = dealOf(scope, mask, isBuy, quantity);
        QuoteMath.CostBounds memory unknown;
        (amount, fee) = pricer.charge(houseBook(d.groups, trader), d.group, d.leg, quantity, unknown);
        amount += fee;
        if (!isBuy) amount = quantity - amount;
    }

    // ---- settlement ----

    /// @dev Must not fail for a valid result: nobody could be paid. It only adds up tables that already exist.
    function resolve(uint32 yesMask, uint32 invalidMask) external nonReentrant {
        if (msg.sender != resolver) revert Unauthorized();
        if (
            !funded || resolved || block.timestamp < closesAt || yesMask & invalidMask != 0
                || uint256(yesMask | invalidMask) >> eventCount != 0
        ) revert InvalidSettlement();
        resolved = true;
        resolvedState = yesMask;
        voidMask = invalidMask;
        uint32[] memory groups = shape;
        int256 eighths = int256(houseCash) * 8 + int256(finalValue(opening, groups)) - int256(finalValue(house, groups));
        // What the house has left, rounded down. Everything else is owed to the accounts.
        if (eighths > 0) requiredCollateral -= uint256(eighths / 8).toUint128();
        emit Resolved(yesMask, invalidMask, settlementRulesHash);
    }

    /// @notice Everything an account is owed. Zero until the result is known, and after it was paid.
    function payout(address owner) public view returns (uint128) {
        if (!resolved) return 0;
        Account storage a = accounts[owner];
        int256 eighths = int256(a.cash) * 8 + int256(finalValue(a.tables, shape));
        return uint256(eighths / 8).toUint128();
    }

    /// @notice Pays an account in full. Anyone may call it, only the owner is paid.
    function claim(address owner) external nonReentrant returns (uint128 amount) {
        if (!resolved) revert NotResolved();
        amount = payout(owner);
        if (amount == 0) revert NothingToPay();
        Account storage a = accounts[owner];
        a.cash = 0;
        for (uint256 i; i < shape.length; ++i) delete a.tables[i];
        requiredCollateral -= amount;
        transferExact(owner, amount, false);
        requireCovered();
        emit Paid(owner, amount);
    }

    /// @notice What the sponsor can take back. Zero until the result is known.
    function surplus() public view returns (uint128) {
        if (!resolved) return 0;
        uint256 balance = collateral.balanceOf(address(this));
        return balance > requiredCollateral ? (balance - requiredCollateral).toUint128() : 0;
    }

    /// @notice Sends the rest to the sponsor. Anyone may call it, only the sponsor is paid.
    function withdrawSurplus() external nonReentrant returns (uint128 amount) {
        if (!resolved) revert NotResolved();
        amount = surplus();
        if (amount == 0) revert NoSurplus();
        transferExact(sponsor, amount, false);
        requireCovered();
        emit SurplusWithdrawn(sponsor, amount);
    }

    /// @dev Total of the tables in the final outcome, in eighths. A void question counts both of its answers equally.
    function finalValue(mapping(uint256 => uint128[8]) storage tables, uint32[] memory groups)
        private
        view
        returns (uint256 eighths)
    {
        for (uint256 i; i < groups.length; ++i) {
            uint128[] memory values = read(tables[i], groups[i]);
            uint256 known;
            uint256 yes;
            uint256 index;
            for (uint32 rest = groups[i]; rest != 0; rest &= rest - 1) {
                uint32 bit = rest & (~rest + 1);
                if (voidMask & bit == 0) known |= uint256(1) << index;
                if (resolvedState & bit != 0) yes |= uint256(1) << index;
                index++;
            }
            uint256 sum;
            uint256 count;
            for (uint256 state; state < values.length; ++state) {
                if (state & known != yes) continue;
                sum += values[state];
                count++;
            }
            eighths += sum * (8 / count);
        }
    }

    // ---- views ----

    /// @notice Published chance of a claim in WAD, between two values less than 1e-9 apart.
    function price(uint32 scope, uint8 mask) external view returns (uint256 lower, uint256 upper) {
        Deal memory d = dealOf(scope, mask, true, 1);
        (lower, upper,) = pricer.price(houseBook(d.groups, address(0)), d.group, d.isBuy ? d.leg : d.opposite);
        if (!d.isBuy) (lower, upper) = (1e18 - upper, 1e18 - lower);
    }

    /// @notice Money, the round new orders must carry, and one table of shares per listed group.
    function accountOf(address owner) external view returns (int128 cash, uint64 round, Q.Factor[] memory tables) {
        Account storage a = accounts[owner];
        return (a.cash, a.round, load(a.tables, shape));
    }

    /// @notice Money that no outcome needs. Includes what the shares are worth at least, so it is not a cash balance.
    function freeCash(address owner) public view returns (int256) {
        Account storage a = accounts[owner];
        return int256(a.cash) + int256(pricer.smallest(eventCount, order, load(a.tables, shape)));
    }

    function houseTables() external view returns (Q.Factor[] memory) {
        return load(house, shape);
    }

    function openingTables() external view returns (Q.Factor[] memory) {
        return load(opening, shape);
    }

    function eliminationOrder() external view returns (uint8[] memory) {
        return order;
    }

    function claimShape() external view returns (uint32[] memory) {
        return shape;
    }

    /// @notice The EIP-712 digest a maker signs.
    function hashOrder(Order calldata o) public view returns (bytes32) {
        return _hashTypedDataV4(keccak256(abi.encode(ORDER_TYPE, o)));
    }

    // ---- internals ----

    /// @dev Checks the claim and finds the first listed group that contains it. That group's table always holds it.
    function dealOf(uint32 scope, uint8 mask, bool isBuy, uint128 quantity) private view returns (Deal memory d) {
        if (quantity == 0 || quantity > liquidity) revert InvalidQuantity();
        uint8 full = M.checkClaim(scope, mask);
        d.groups = shape;
        while (d.groups[d.group] & scope != scope) if (++d.group == d.groups.length) revert M.InvalidClaim();
        uint8 bought = isBuy ? mask : full ^ mask;
        d.scope = scope;
        d.isBuy = bought & 1 == 0;
        d.mask = d.isBuy ? bought : full ^ bought;
        d.leg = M.lift(scope, bought, d.groups[d.group]);
        d.opposite = M.lift(scope, full ^ bought, d.groups[d.group]);
        d.left = quantity;
    }

    function houseBook(uint32[] memory groups, address trader) private view returns (M.Book memory) {
        return M.Book(
            eventCount, collateralDecimals, approvedMaker[trader] ? 0 : feeBps, liquidity, order, load(house, groups)
        );
    }

    function load(mapping(uint256 => uint128[8]) storage from, uint32[] memory groups)
        private
        view
        returns (Q.Factor[] memory tables)
    {
        tables = new Q.Factor[](groups.length);
        for (uint256 i; i < groups.length; ++i) tables[i] = Q.Factor(groups[i], read(from[i], groups[i]));
    }

    function read(uint128[8] storage from, uint32 group) private view returns (uint128[] memory values) {
        values = new uint128[](uint256(1) << M.popcount(group));
        for (uint256 i; i < values.length; ++i) values[i] = from[i];
    }

    function write(uint128[8] storage to, uint128[] memory values) private {
        for (uint256 i; i < values.length; ++i) if (to[i] != values[i]) to[i] = values[i];
    }

    function endRound(address owner) private {
        emit RoundEnded(owner, accounts[owner].round++);
    }

    function credit(address owner, uint128 amount) private {
        Account storage a = accounts[owner];
        a.cash = (int256(a.cash) + int256(uint256(amount))).toInt128();
        collect(owner, amount);
    }

    function collect(address owner, uint128 amount) private {
        moveIn(owner, amount);
        emit CashMoved(owner, int256(uint256(amount)));
    }

    function payOut(address owner, uint128 amount) private {
        requiredCollateral -= amount;
        transferExact(owner, amount, false);
        requireCovered();
        emit CashMoved(owner, -int256(uint256(amount)));
    }

    function moveIn(address from, uint128 amount) private {
        requiredCollateral += amount;
        transferExact(from, amount, true);
        requireCovered();
    }

    function requireOpen() private view {
        if (!funded) revert NotFunded();
        if (block.timestamp >= closesAt) revert Closed();
    }

    function requireCovered() private view {
        if (collateral.balanceOf(address(this)) < requiredCollateral) revert UncoveredLiability();
    }

    /// @dev Refuses tokens that take a fee, burn or do nothing: both balances must move by exactly the amount.
    function transferExact(address trader, uint128 amount, bool incoming) private {
        uint256 poolBefore = collateral.balanceOf(address(this));
        uint256 traderBefore = collateral.balanceOf(trader);
        if (incoming) collateral.safeTransferFrom(trader, address(this), amount);
        else collateral.safeTransfer(trader, amount);
        uint256 poolAfter = collateral.balanceOf(address(this));
        uint256 traderAfter = collateral.balanceOf(trader);
        (uint256 up, uint256 upBefore, uint256 down, uint256 downBefore) = incoming
            ? (poolAfter, poolBefore, traderAfter, traderBefore)
            : (traderAfter, traderBefore, poolAfter, poolBefore);
        if (up < upBefore || up - upBefore != amount || down > downBefore || downBefore - down != amount) {
            revert UnsupportedTransfer();
        }
    }
}
