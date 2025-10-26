module anka::anka;

use interest_math::u128 as im_u128;
use interest_math::u64 as im_u64;
use std::type_name::{Self, TypeName};
use sui::balance::{Self, Balance};
use sui::clock::Clock;
use sui::coin::Coin;
use sui::derived_object;
use sui::event;
use sui::package::{Self, Publisher};
use sui::vec_map::{Self, VecMap};

/// Publisher is invalid
const EInvalidPublisher: u64 = 0;
/// Unauthorized
const ENotAuthorized: u64 = 1;
/// Invalid amount errors
const EZeroAmount: u64 = 2;
/// Liquidity constraint errors
const EInsufficientLiquidity: u64 = 3;
/// Collateral constraint errors
const EInsufficientCollateral: u64 = 4;
/// Health factor below minimum threshold
const EHealthFactorTooLow: u64 = 5;
/// Position is healthy and cannot be liquidated
const EPositionNotLiquidatable: u64 = 6;
/// Supply position is not present in obligation
const ENoSupplyInObligation: u64 = 7;
/// Borrow position is not present in obligation
const ENoBorrowInObligation: u64 = 8;
/// Invalid obligation transfer
const EInvalidObligationCapTransfer: u64 = 9;

// === Events ===

public struct MarketCreated<phantom CoinType> has copy, drop {
    market_id: ID,
    market_root_id: ID,
    params: MarketParams,
}

public struct MarketParamsUpdated<phantom CoinType> has copy, drop {
    market_id: ID,
    old_params: MarketParams,
    new_params: MarketParams,
}

public struct ObligationCreated has copy, drop {
    obligation_id: ID,
    obligation_cap_id: ID,
}

public struct SupplyDeposited<phantom CoinType> has copy, drop {
    amount: u64,
    market_id: ID,
    timestamp_ms: u64,
    obligation_id: ID,
    supply_index: u128,
    new_supply_principal: u64,
}

public struct SupplyWithdrawn<phantom CoinType> has copy, drop {
    amount: u64,
    market_id: ID,
    obligation_id: ID,
    timestamp_ms: u64,
    supply_index: u128,
    remaining_supply_principal: u64,
}

public struct AssetBorrowed<phantom CoinType> has copy, drop {
    amount: u64,
    market_id: ID,
    timestamp_ms: u64,
    obligation_id: ID,
    borrow_index: u128,
    health_factor: u64,
    collateral_value: u64,
    new_borrow_principal: u64,
}

public struct DebtRepaid<phantom CoinType> has copy, drop {
    amount: u64,
    market_id: ID,
    obligation_id: ID,
    borrow_index: u128,
    timestamp_ms: u64,
    remaining_borrow_principal: u64,
}

public struct LiquidationExecuted<phantom CoinType> has copy, drop {
    market_id: ID,
    obligation_id: ID,
    repay_amount: u64,
    seize_amount: u64,
    timestamp_ms: u64,
    liquidator: address,
    liquidation_bonus: u64,
    health_factor_before: u64,
}

public struct InterestAccrued<phantom CoinType> has copy, drop {
    market_id: ID,
    elapsed_ms: u64,
    interest_factor: u64,
    interest_accrued: u64,
    supply_interest: u64,
    reserve_cut: u64,
    new_supply_index: u128,
    new_borrow_index: u128,
    total_supply_principal: u64,
    total_borrow_principal: u64,
    total_reserves: u64,
    timestamp_ms: u64,
}

/// One-time witness for package authority
public struct ANKA has drop {}

/// Administrative capability for managing lending protocol
public struct AdminCap has key {
    id: UID,
}

public struct MarketRoot has key {
    id: UID,
}

public struct ObligationRoot has key {
    id: UID,
}

/// Key for individual market derivation
public struct MarketKey<phantom CoinType>() has copy, drop, store;

/// Market configuration parameters
public struct MarketParams has copy, drop, store {
    /// Borrow rate per second scaled by rate_scale!().
    borrow_rate_per_second: u64,
    /// Portion of interest captured as protocol reserves (basis points).
    reserve_factor_bps: u64,
    /// Maximum borrow exposure relative to supplied collateral (basis points).
    collateral_factor_bps: u64,
    /// Extra collateral seized during liquidation (basis points of the repaid amount).
    liquidation_bonus_bps: u64,
}

public struct Market<phantom CoinType> has key {
    id: UID,
    reserves: u64,
    supply_index: u128,
    borrow_index: u128,
    last_accrual_ms: u64,
    params: MarketParams,
    total_supply_principal: u64,
    total_borrow_principal: u64,
    liquidity: Balance<CoinType>,
}

public struct Position has store {
    principal: u64,
    index_snapshot: u128,
}

public struct Obligation has key {
    id: UID,
    borrows: VecMap<TypeName, Position>,
    supplies: VecMap<TypeName, Position>,
}

public struct ObligationCap has key {
    id: UID,
    obligation_id: ID,
}

/// Key type for obligation capability derivation
public struct ObligationCapKey() has copy, drop, store;

/// Key type for obligation derivation
public struct ObligationKey(address) has copy, drop, store;

fun init(otw: ANKA, ctx: &mut TxContext) {
    package::claim_and_keep(otw, ctx);
}

#[allow(lint(self_transfer))]
public fun initialize(publisher: Publisher, ctx: &mut TxContext) {
    assert!(publisher.from_module<ANKA>(), EInvalidPublisher);
    publisher.burn();

    transfer::share_object(MarketRoot { id: object::new(ctx) });
    transfer::share_object(ObligationRoot { id: object::new(ctx) });
    transfer::transfer(AdminCap { id: object::new(ctx) }, ctx.sender());
}

public fun create_market<CoinType>(
    _: &AdminCap,
    market_root: &mut MarketRoot,
    params: MarketParams,
): Market<CoinType> {
    assert!(params.reserve_factor_bps <= bps!(), ENotAuthorized);
    assert!(params.liquidation_bonus_bps <= bps!(), ENotAuthorized);
    assert!(params.collateral_factor_bps <= bps!(), EInsufficientCollateral);

    let market = Market {
        id: derived_object::claim(&mut market_root.id, MarketKey<CoinType>()),
        params,
        reserves: 0,
        last_accrual_ms: 0,
        total_supply_principal: 0,
        total_borrow_principal: 0,
        liquidity: balance::zero(),
        supply_index: rate_scale!(),
        borrow_index: rate_scale!(),
    };

    event::emit(MarketCreated<CoinType> {
        params,
        market_id: market.id.to_inner(),
        market_root_id: market_root.id.to_inner(),
    });

    market
}

#[allow(lint(custom_state_change, share_owned))]
public fun share_market<CoinType>(market: Market<CoinType>) {
    transfer::share_object(market)
}

public fun create_obligation(
    ob_root: &mut ObligationRoot,
    ctx: &mut TxContext,
): (Obligation, ObligationCap) {
    let mut obligation = Obligation {
        id: derived_object::claim(&mut ob_root.id, ObligationKey(ctx.sender())),
        borrows: vec_map::empty(),
        supplies: vec_map::empty(),
    };

    let obligation_cap = ObligationCap {
        id: derived_object::claim(&mut obligation.id, ObligationCapKey()),
        obligation_id: obligation.id.to_inner(),
    };

    event::emit(ObligationCreated {
        obligation_id: object::id(&obligation),
        obligation_cap_id: object::id(&obligation_cap),
    });

    (obligation, obligation_cap)
}

#[allow(lint(custom_state_change, share_owned))]
public fun share_obligation(obligation: Obligation) {
    transfer::share_object(obligation)
}

#[allow(lint(custom_state_change, share_owned))]
public fun transfer_obligation_cap(
    ob_root: &ObligationRoot,
    obligation_cap: ObligationCap,
    owner: address,
) {
    let obligation_address = derived_object::derive_address(
        ob_root.id.to_inner(),
        ObligationKey(owner),
    );

    assert!(
        obligation_cap.obligation_id == obligation_address.to_id(),
        EInvalidObligationCapTransfer,
    );
    transfer::transfer(obligation_cap, owner)
}

/// Deposits liquidity into the market, growing the caller's supply position.
public fun supply<CoinType>(
    market: &mut Market<CoinType>,
    obligation_cap: &ObligationCap,
    obligation: &mut Obligation,
    supply_coin: Coin<CoinType>,
    clock: &Clock,
) {
    assert!(obligation_cap.obligation_id == obligation.id.to_inner(), ENotAuthorized);
    market.accrue_interest(clock);

    let supply_amount = supply_coin.value();
    assert!(supply_amount > 0, EZeroAmount);

    let coin_key = type_name::with_defining_ids<CoinType>();
    if (!obligation.supplies.contains(&coin_key)) {
        let position = Position {
            principal: 0,
            index_snapshot: market.supply_index,
        };

        obligation.supplies.insert(coin_key, position);
    };

    let position = obligation.supplies.get_mut(&coin_key);
    position.sync_position(market.supply_index);

    position.index_snapshot = market.supply_index;
    position.principal = position.principal + supply_amount;
    market.total_supply_principal = market.total_supply_principal + supply_amount;

    event::emit(SupplyDeposited<CoinType> {
        amount: supply_amount,
        market_id: market.id.to_inner(),
        supply_index: market.supply_index,
        timestamp_ms: clock.timestamp_ms(),
        new_supply_principal: position.principal,
        obligation_id: obligation_cap.obligation_id,
    });

    market.liquidity.join(supply_coin.into_balance());
}

/// Withdraws `amount` from the supply position.
public fun withdraw<CoinType>(
    market: &mut Market<CoinType>,
    obligation_cap: &ObligationCap,
    obligation: &mut Obligation,
    amount: u64,
    clock: &Clock,
    ctx: &mut TxContext,
): Coin<CoinType> {
    assert!(obligation_cap.obligation_id == obligation.id.to_inner(), ENotAuthorized);
    market.accrue_interest(clock);

    let coin_key = type_name::with_defining_ids<CoinType>();
    assert!(obligation.supplies.contains(&coin_key), ENoSupplyInObligation);

    let position = obligation.supplies.get_mut(&coin_key);
    let current_supply = position.sync_position(market.supply_index);

    assert!(amount > 0 && amount <= current_supply, EInsufficientLiquidity);
    assert!(market.liquidity.value() >= amount, EInsufficientLiquidity);

    let remaining_supply = current_supply - amount;
    if (obligation.borrows.contains(&coin_key)) {
        let borrow_position = obligation.borrows.get_mut(&coin_key);
        let borrow_value = borrow_position.sync_position(market.borrow_index);
        let max_borrow = im_u64::mul_div_down(
            remaining_supply,
            market.params.collateral_factor_bps,
            bps!(),
        );

        assert!(borrow_value <= max_borrow, EHealthFactorTooLow);
    };

    position.principal = remaining_supply;
    position.index_snapshot = market.supply_index;
    market.total_supply_principal = market.total_supply_principal - amount;

    event::emit(SupplyWithdrawn<CoinType> {
        amount,
        market_id: market.id.to_inner(),
        supply_index: market.supply_index,
        timestamp_ms: clock.timestamp_ms(),
        obligation_id: obligation_cap.obligation_id,
        remaining_supply_principal: position.principal,
    });

    market.liquidity.split(amount).into_coin(ctx)
}

/// Accrues interest without performing any other state change.
public fun touch<CoinType>(market: &mut Market<CoinType>, clock: &Clock) {
    market.accrue_interest(clock);
}

/// Borrows `amount` of coins against the supplied collateral.
public fun borrow<CoinType>(
    market: &mut Market<CoinType>,
    obligation_cap: &ObligationCap,
    obligation: &mut Obligation,
    amount: u64,
    clock: &Clock,
    ctx: &mut TxContext,
): Coin<CoinType> {
    assert!(obligation_cap.obligation_id == obligation.id.to_inner(), ENotAuthorized);
    market.accrue_interest(clock);

    assert!(amount > 0, EZeroAmount);
    assert!(market.liquidity.value() >= amount, EInsufficientLiquidity);
    let coin_key = type_name::with_defining_ids<CoinType>();
    if (!obligation.borrows.contains(&coin_key)) {
        let position = Position {
            principal: 0,
            index_snapshot: market.borrow_index,
        };

        obligation.borrows.insert(coin_key, position);
    };

    let collateral_value = obligation.sync_supply<CoinType>(market);
    let borrow_value = obligation.sync_borrow<CoinType>(market);

    let new_borrow_value = borrow_value + amount;
    let max_borrow = im_u64::mul_div_down(
        collateral_value,
        market.params.collateral_factor_bps,
        bps!(),
    );
    assert!(new_borrow_value <= max_borrow, EHealthFactorTooLow);

    let position = obligation.borrows.get_mut(&coin_key);
    position.principal = new_borrow_value;
    position.index_snapshot = market.borrow_index;
    market.total_borrow_principal = market.total_borrow_principal + amount;

    // Calculate health factor for the event
    let health_factor = health_factor_internal(
        collateral_value,
        new_borrow_value,
        market.params.collateral_factor_bps,
    );

    event::emit(AssetBorrowed<CoinType> {
        amount,
        health_factor,
        collateral_value,
        market_id: market.id.to_inner(),
        borrow_index: market.borrow_index,
        timestamp_ms: clock.timestamp_ms(),
        new_borrow_principal: position.principal,
        obligation_id: obligation_cap.obligation_id,
    });

    market.liquidity.split(amount).into_coin(ctx)
}

/// Repays an outstanding borrow. Returns optional change when overpaying.
public fun repay<CoinType>(
    market: &mut Market<CoinType>,
    obligation_cap: &ObligationCap,
    obligation: &mut Obligation,
    mut coins: Coin<CoinType>,
    clock: &Clock,
    ctx: &mut TxContext,
): Option<Coin<CoinType>> {
    assert!(obligation_cap.obligation_id == obligation.id.to_inner(), ENotAuthorized);
    market.accrue_interest(clock);

    let coin_key = type_name::with_defining_ids<CoinType>();
    assert!(obligation.borrows.contains(&coin_key), ENoBorrowInObligation);

    let position = obligation.borrows.get_mut(&coin_key);
    let current_borrow = position.sync_position(market.borrow_index);

    let available = coins.value();
    let repay_amount = im_u64::min(current_borrow, available);
    assert!(repay_amount > 0, EZeroAmount);

    let remainder = if (available > repay_amount) {
        let remainder = coins.split(available - repay_amount, ctx);
        option::some(remainder)
    } else {
        option::none<Coin<CoinType>>()
    };

    market.liquidity.join(coins.into_balance());
    position.index_snapshot = market.borrow_index;
    position.principal = current_borrow - repay_amount;
    market.total_borrow_principal = market.total_borrow_principal-repay_amount;

    event::emit(DebtRepaid<CoinType> {
        amount: repay_amount,
        market_id: market.id.to_inner(),
        borrow_index: market.borrow_index,
        timestamp_ms: clock.timestamp_ms(),
        obligation_id: obligation_cap.obligation_id,
        remaining_borrow_principal: position.principal,
    });

    remainder
}

/// Liquidates an unhealthy borrower. Returns seized collateral and optional change.
public fun liquidate<CoinType>(
    market: &mut Market<CoinType>,
    obligation: &mut Obligation,
    mut coins: Coin<CoinType>,
    clock: &Clock,
    ctx: &mut TxContext,
): (Coin<CoinType>, Option<Coin<CoinType>>) {
    market.accrue_interest(clock);

    let coin_key = type_name::with_defining_ids<CoinType>();
    assert!(obligation.borrows.contains(&coin_key), ENoBorrowInObligation);
    assert!(obligation.supplies.contains(&coin_key), ENoSupplyInObligation);

    let collateral_value = obligation.sync_supply<CoinType>(market);
    let borrow_value = obligation.sync_borrow<CoinType>(market);
    assert!(borrow_value > 0, EPositionNotLiquidatable);

    let health_factor = health_factor_internal(
        collateral_value,
        borrow_value,
        market.params.collateral_factor_bps,
    );
    assert!(health_factor < (rate_scale!() as u64), EPositionNotLiquidatable);

    let available = coins.value();
    let repay_amount = if (available > borrow_value) { borrow_value } else { available };
    assert!(repay_amount > 0, EZeroAmount);

    let remainder = if (available > repay_amount) {
        let remainder = coins.split(available - repay_amount, ctx);
        option::some(remainder)
    } else {
        option::none<Coin<CoinType>>()
    };

    market.liquidity.join(coins.into_balance());
    {
        let position = obligation.borrows.get_mut(&coin_key);
        position.principal = borrow_value - repay_amount;
        position.index_snapshot = market.borrow_index;
    };
    market.total_borrow_principal = market.total_borrow_principal - repay_amount;

    let bonus = im_u64::mul_div_down(
        repay_amount,
        market.params.liquidation_bonus_bps,
        bps!(),
    );
    let mut seize_value = repay_amount + bonus;
    if (seize_value > collateral_value) {
        seize_value = collateral_value;
    };

    assert!(market.liquidity.value() >= seize_value, EInsufficientLiquidity);
    {
        let position = obligation.supplies.get_mut(&coin_key);
        position.principal = collateral_value - seize_value;
        position.index_snapshot = market.supply_index;
    };
    market.total_supply_principal = market.total_supply_principal - seize_value;

    event::emit(LiquidationExecuted<CoinType> {
        repay_amount,
        market_id: market.id.to_inner(),
        liquidator: ctx.sender(),
        liquidation_bonus: bonus,
        seize_amount: seize_value,
        obligation_id: obligation.id.to_inner(),
        health_factor_before: health_factor,
        timestamp_ms: clock.timestamp_ms(),
    });

    (market.liquidity.split(seize_value).into_coin(ctx), remainder)
}

/// Returns the available liquidity held by the market.
public fun liquidity<CoinType>(market: &Market<CoinType>): u64 {
    market.liquidity.value()
}

/// Returns total supply, total borrow, and reserves denominated in the underlying asset.
public fun totals<CoinType>(market: &Market<CoinType>): (u64, u64, u64) {
    (market.total_supply_principal, market.total_borrow_principal, market.reserves)
}

/// Returns the market ID for a given coin type from the market_root.
public fun get_market_id<CoinType>(market_root: &MarketRoot): ID {
    derived_object::derive_address(market_root.id.to_inner(), MarketKey<CoinType>()).to_id()
}

/// Admin function to update market parameters.
public fun update_market_params<CoinType>(
    _admin_cap: &AdminCap,
    market: &mut Market<CoinType>,
    new_params: MarketParams,
) {
    assert!(new_params.collateral_factor_bps <= bps!(), EInsufficientCollateral);
    assert!(new_params.reserve_factor_bps <= bps!(), ENotAuthorized);
    assert!(new_params.liquidation_bonus_bps <= bps!(), ENotAuthorized);

    let old_params = market.params;

    event::emit(MarketParamsUpdated<CoinType> {
        market_id: market.id.to_inner(),
        old_params,
        new_params,
    });

    market.params = new_params;
}

fun accrue_interest<CoinType>(market: &mut Market<CoinType>, clock: &Clock) {
    let timestamp_ms = clock.timestamp_ms();
    if (market.last_accrual_ms == 0) {
        market.last_accrual_ms = timestamp_ms;
        return
    };

    if (timestamp_ms <= market.last_accrual_ms) return;

    let elapsed_ms = timestamp_ms -  market.last_accrual_ms;
    let borrow_value = market.total_borrow_principal;
    if (borrow_value == 0) {
        market.last_accrual_ms = timestamp_ms;
        return
    };

    let total_supply_before = market.total_supply_principal;
    if (total_supply_before == 0) {
        market.last_accrual_ms = timestamp_ms;
        return
    };

    let interest_factor = im_u64::mul_div_down(
        market.params.borrow_rate_per_second,
        elapsed_ms,
        ms_per_sec!(),
    );

    if (interest_factor == 0) {
        market.last_accrual_ms = timestamp_ms;
        return
    };

    let borrow_index_delta = im_u128::mul_div_down(
        market.borrow_index,
        (interest_factor as u128),
        rate_scale!(),
    );
    market.borrow_index = market.borrow_index + borrow_index_delta;

    let interest_accrued = (
        im_u128::mul_div_down(
            borrow_value as u128,
            (interest_factor as u128),
            rate_scale!(),
        ) as u64,
    );

    if (interest_accrued == 0) {
        market.last_accrual_ms = timestamp_ms;
        return
    };

    let reserve_cut = im_u64::mul_div_down(
        interest_accrued,
        market.params.reserve_factor_bps,
        bps!(),
    );

    let supply_interest = interest_accrued - reserve_cut;

    market.reserves = market.reserves + reserve_cut;
    market.total_borrow_principal = market.total_borrow_principal + interest_accrued;
    market.total_supply_principal = market.total_supply_principal + supply_interest;

    let supply_index_delta = im_u128::mul_div_down(
        market.supply_index,
        (supply_interest as u128),
        total_supply_before as u128,
    );

    market.supply_index = market.supply_index + supply_index_delta;
    market.last_accrual_ms = timestamp_ms;

    event::emit(InterestAccrued<CoinType> {
        market_id: market.id.to_inner(),
        elapsed_ms,
        interest_factor,
        interest_accrued,
        supply_interest,
        reserve_cut,
        new_supply_index: market.supply_index,
        new_borrow_index: market.borrow_index,
        total_supply_principal: market.total_supply_principal,
        total_borrow_principal: market.total_borrow_principal,
        total_reserves: market.reserves,
        timestamp_ms,
    });
}

fun sync_supply<CoinType>(obligation: &mut Obligation, market: &Market<CoinType>): u64 {
    obligation
        .supplies
        .get_mut(&type_name::with_defining_ids<CoinType>())
        .sync_position(market.supply_index)
}

fun sync_borrow<CoinType>(obligation: &mut Obligation, market: &Market<CoinType>): u64 {
    obligation
        .borrows
        .get_mut(&type_name::with_defining_ids<CoinType>())
        .sync_position(market.borrow_index)
}

fun health_factor_internal(collateral: u64, debt: u64, collateral_factor_bps: u64): u64 {
    if (debt == 0) {
        return (rate_scale!() as u64)
    };

    let numerator = (collateral as u128) * (collateral_factor_bps as u128) *
        rate_scale!();

    let denominator = im_u128::mul(debt as u128, bps!() as u128);
    (im_u128::div_down(numerator, denominator) as u64)
}

fun sync_position(position: &mut Position, current_index: u128): u64 {
    if (position.principal == 0) {
        position.index_snapshot = current_index;
        0
    } else if (position.index_snapshot == 0) {
        position.index_snapshot = current_index;
        position.principal
    } else {
        let value = (
            im_u128::mul_div_down(
                position.principal as u128,
                current_index,
                position.index_snapshot,
            ) as u64,
        );

        position.principal = value;
        position.index_snapshot = current_index;
        value
    }
}

macro fun rate_scale(): u128 {
    1_000_000_000
}

macro fun ms_per_sec(): u64 {
    1_000
}

macro fun bps(): u64 {
    10_000
}

#[test_only]
/// Test-only initialization function
public fun init_for_testing(otw: ANKA, ctx: &mut TxContext) {
    init(otw, ctx)
}
