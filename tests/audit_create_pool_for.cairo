//! Delta re-review of `create_pool_for` and the pool creator role.
//!
//! The tests in `tests/test_factory.cairo` ("Pool creator") prove the gate and
//! the money claim on the happy path. These tests go after the places the
//! review found the claims thin, with the key treated as LEAKED: a hot key on
//! a server is a key an attacker will eventually hold, and the question is
//! what that key lets them do.
//!
//! Every test PASSES: the review found nothing above Low in the diff, so this
//! file is verification, not an exploit. Each test names the claim it pins.
//!
//!   A. `PoolCreated.created_by` and `founder` are recorded separately.
//!   B. The owner can pause, unpause and default a pool the creator opened,
//!      which is the recovery the README promises after a leak.
//!   C. The creator cannot `lower_rate`, `cancel`, `repay` or `pause` the pool
//!      it opened. test_factory covers `activate` and `borrow` only.
//!   D. A founder that is a contract (here, the factory itself) yields a pool
//!      nobody can activate or borrow, and lenders who deposited into it get
//!      every dollar back: by withdrawal at any time, and by `expire` once the
//!      deadline passes. No fund lock from a hostile founder choice.
//!   E. The creator may name itself as founder. That is exactly what anyone
//!      gets from `create_pool`, so it is no escalation, but the README's
//!      "never becomes founder" holds only as long as the server never asks.
//!   F. The same founder through both routes, three times, gets three distinct
//!      addresses: the salt is `pedersen(pool_count, founder)` and pool_count
//!      is strictly increasing.
//!   G. The owner's fee lever against a creator with a standing allowance is
//!      bounded at 10% of the cap: `set_fees` bounds bps at 1000 and leaves
//!      the cap unbounded, so the bound comes from bps alone.
//!   H. A token that re-enters `create_pool` from inside the fee
//!      `transfer_from` does not corrupt the registry: `pool_count` is read
//!      AFTER the transfer, so the outer deployment lands at the next index.
//!   I. `CreditPool::initialize` has no caller gate (the 2026-08-24 table
//!      implied the factory was its only possible caller). A stranger can
//!      deploy the class and initialize it against the real factory, but the
//!      result is not `is_valid_pool` and every forwarder refuses it.

use core::num::traits::Bounded;
use seedless_contracts::interfaces::i_credit_pool::{
    ICreditPoolDispatcher, ICreditPoolDispatcherTrait, PoolStatus,
};
use seedless_contracts::interfaces::i_pool_factory::{
    IPoolFactoryDispatcher, IPoolFactoryDispatcherTrait,
};
use seedless_contracts::mocks::mock_erc20::{IMockERC20Dispatcher, IMockERC20DispatcherTrait};
use seedless_contracts::pool_factory::PoolFactory;
use snforge_std_deprecated::{
    CheatSpan, ContractClassTrait, DeclareResultTrait, EventSpyAssertionsTrait,
    cheat_caller_address, declare, spy_events, start_cheat_block_timestamp,
    start_cheat_caller_address, stop_cheat_block_timestamp, stop_cheat_caller_address,
};
use starknet::{ClassHash, ContractAddress, contract_address_const};

const ONE_USDC: u256 = 1_000_000;
const DAY: u64 = 86400;
const CAP: u256 = 10_000 * ONE_USDC;
const DEADLINE: u64 = 30 * DAY;

fn OWNER() -> ContractAddress {
    contract_address_const::<'OWNER'>()
}
fn PLATFORM() -> ContractAddress {
    contract_address_const::<'PLATFORM'>()
}
fn FOUNDER() -> ContractAddress {
    contract_address_const::<'FOUNDER'>()
}
fn CREATOR() -> ContractAddress {
    contract_address_const::<'POOL_CREATOR'>()
}
fn LENDER() -> ContractAddress {
    contract_address_const::<'LENDER1'>()
}
fn STRANGER() -> ContractAddress {
    contract_address_const::<'STRANGER'>()
}

fn deploy_usdc() -> IMockERC20Dispatcher {
    let c = declare("MockERC20").unwrap().contract_class();
    let (a, _) = c.deploy(@array!['USDC', 'USDC', 6]).unwrap();
    IMockERC20Dispatcher { contract_address: a }
}

fn pool_class_hash() -> ClassHash {
    *declare("CreditPool").unwrap().contract_class().class_hash
}

fn deploy_factory(usdc: ContractAddress) -> IPoolFactoryDispatcher {
    let c = declare("PoolFactory").unwrap().contract_class();
    let (a, _) = c
        .deploy(@array![OWNER().into(), PLATFORM().into(), usdc.into(), pool_class_hash().into()])
        .unwrap();
    let factory = IPoolFactoryDispatcher { contract_address: a };
    start_cheat_caller_address(a, OWNER());
    factory.set_pool_creator(CREATOR());
    stop_cheat_caller_address(a);
    factory
}

fn create_for(
    factory: IPoolFactoryDispatcher, caller: ContractAddress, founder: ContractAddress,
) -> ICreditPoolDispatcher {
    start_cheat_caller_address(factory.contract_address, caller);
    let addr = factory.create_pool_for(founder, CAP, 1000, 365, 30, DEADLINE, 'HASH', 5, 0);
    stop_cheat_caller_address(factory.contract_address);
    ICreditPoolDispatcher { contract_address: addr }
}

fn create_direct(
    factory: IPoolFactoryDispatcher, caller: ContractAddress,
) -> ICreditPoolDispatcher {
    start_cheat_caller_address(factory.contract_address, caller);
    let addr = factory.create_pool(CAP, 1000, 365, 30, DEADLINE, 'HASH', 5, 0);
    stop_cheat_caller_address(factory.contract_address);
    ICreditPoolDispatcher { contract_address: addr }
}

fn authorize(factory: IPoolFactoryDispatcher, lp: ContractAddress) {
    start_cheat_caller_address(factory.contract_address, OWNER());
    factory.set_lp_authorization(lp, true);
    stop_cheat_caller_address(factory.contract_address);
}

fn deposit(
    usdc: IMockERC20Dispatcher, pool: ICreditPoolDispatcher, who: ContractAddress, amount: u256,
) {
    usdc.mint(who, amount);
    start_cheat_caller_address(usdc.contract_address, who);
    usdc.approve(pool.contract_address, amount);
    stop_cheat_caller_address(usdc.contract_address);
    start_cheat_caller_address(pool.contract_address, who);
    pool.deposit(amount);
    stop_cheat_caller_address(pool.contract_address);
}

fn activate_as(pool: ICreditPoolDispatcher, who: ContractAddress) {
    start_cheat_caller_address(pool.contract_address, who);
    pool.activate();
    stop_cheat_caller_address(pool.contract_address);
}

// ---------------------------------------------------------------- A. event

#[test]
fn test_pool_created_records_creator_and_founder_as_different_fields() {
    let usdc = deploy_usdc();
    let factory = deploy_factory(usdc.contract_address);
    let mut spy = spy_events();

    let pool = create_for(factory, CREATOR(), FOUNDER());

    spy
        .assert_emitted(
            @array![
                (
                    factory.contract_address,
                    PoolFactory::Event::PoolCreated(
                        PoolFactory::PoolCreated {
                            pool_address: pool.contract_address,
                            founder: FOUNDER(),
                            created_by: CREATOR(),
                            cap_amount: CAP,
                            rate_bps: 1000,
                            duration_days: 365,
                            interval_days: 30,
                            funding_deadline: DEADLINE,
                            creation_fee: 0,
                            timestamp: 0,
                        },
                    ),
                ),
            ],
        );
}

#[test]
fn test_pool_created_through_create_pool_has_created_by_equal_to_founder() {
    let usdc = deploy_usdc();
    let factory = deploy_factory(usdc.contract_address);
    let mut spy = spy_events();

    let pool = create_direct(factory, FOUNDER());

    spy
        .assert_emitted(
            @array![
                (
                    factory.contract_address,
                    PoolFactory::Event::PoolCreated(
                        PoolFactory::PoolCreated {
                            pool_address: pool.contract_address,
                            founder: FOUNDER(),
                            created_by: FOUNDER(),
                            cap_amount: CAP,
                            rate_bps: 1000,
                            duration_days: 365,
                            interval_days: 30,
                            funding_deadline: DEADLINE,
                            creation_fee: 0,
                            timestamp: 0,
                        },
                    ),
                ),
            ],
        );
}

// ----------------------------------------------- B. owner recovery after leak

#[test]
fn test_owner_can_pause_unpause_and_default_a_pool_the_creator_opened() {
    let usdc = deploy_usdc();
    let factory = deploy_factory(usdc.contract_address);
    let pool = create_for(factory, CREATOR(), FOUNDER());

    start_cheat_caller_address(factory.contract_address, OWNER());
    factory.pause_pool(pool.contract_address);
    assert(pool.get_pool_info().paused, 'Owner paused it');
    factory.unpause_pool(pool.contract_address);
    assert(!pool.get_pool_info().paused, 'Owner unpaused it');
    stop_cheat_caller_address(factory.contract_address);

    // Through to a default, so the forwarder path is proven end to end on a
    // pool whose founder never signed its creation.
    activate_as(pool, FOUNDER());
    authorize(factory, LENDER());
    deposit(usdc, pool, LENDER(), 100 * ONE_USDC);
    start_cheat_caller_address(pool.contract_address, FOUNDER());
    pool.borrow();
    stop_cheat_caller_address(pool.contract_address);

    start_cheat_block_timestamp(pool.contract_address, 366 * DAY);
    start_cheat_caller_address(factory.contract_address, OWNER());
    factory.mark_pool_defaulted(pool.contract_address);
    stop_cheat_caller_address(factory.contract_address);
    stop_cheat_block_timestamp(pool.contract_address);
    assert(pool.get_pool_info().status == PoolStatus::Defaulted, 'Owner defaulted it');
}

// ------------------------------------- C. the creator holds nothing on its pool

#[test]
#[should_panic(expected: ('Only founder',))]
fn test_creator_cannot_lower_rate_on_the_pool_it_opened() {
    let usdc = deploy_usdc();
    let factory = deploy_factory(usdc.contract_address);
    let pool = create_for(factory, CREATOR(), FOUNDER());
    start_cheat_caller_address(pool.contract_address, CREATOR());
    pool.lower_rate(500);
}

#[test]
#[should_panic(expected: ('Only founder',))]
fn test_creator_cannot_cancel_the_pool_it_opened() {
    let usdc = deploy_usdc();
    let factory = deploy_factory(usdc.contract_address);
    let pool = create_for(factory, CREATOR(), FOUNDER());
    start_cheat_caller_address(pool.contract_address, CREATOR());
    pool.cancel();
}

#[test]
#[should_panic(expected: ('Only founder',))]
fn test_creator_cannot_repay_the_pool_it_opened() {
    let usdc = deploy_usdc();
    let factory = deploy_factory(usdc.contract_address);
    let pool = create_for(factory, CREATOR(), FOUNDER());
    activate_as(pool, FOUNDER());
    authorize(factory, LENDER());
    deposit(usdc, pool, LENDER(), 100 * ONE_USDC);
    start_cheat_caller_address(pool.contract_address, FOUNDER());
    pool.borrow();
    stop_cheat_caller_address(pool.contract_address);

    usdc.mint(CREATOR(), 100 * ONE_USDC);
    start_cheat_caller_address(usdc.contract_address, CREATOR());
    usdc.approve(pool.contract_address, 100 * ONE_USDC);
    stop_cheat_caller_address(usdc.contract_address);
    start_cheat_caller_address(pool.contract_address, CREATOR());
    pool.repay(100 * ONE_USDC);
}

#[test]
#[should_panic(expected: ('Not authorized to pause',))]
fn test_creator_cannot_pause_the_pool_it_opened() {
    let usdc = deploy_usdc();
    let factory = deploy_factory(usdc.contract_address);
    let pool = create_for(factory, CREATOR(), FOUNDER());
    start_cheat_caller_address(pool.contract_address, CREATOR());
    pool.pause();
}

// ------------------------------------------ D. a hostile founder choice

#[test]
fn test_a_contract_founder_yields_a_dead_pool_that_lenders_can_still_leave() {
    // The leaked key names the factory itself as founder. Nothing in
    // `initialize` forbids it: only zero is rejected.
    let usdc = deploy_usdc();
    let factory = deploy_factory(usdc.contract_address);
    let pool = create_for(factory, CREATOR(), factory.contract_address);
    assert(pool.get_pool_info().founder == factory.contract_address, 'Factory named founder');
    assert(factory.is_valid_pool(pool.contract_address), 'Registered like any pool');

    // Deposits are open in Pending, so a lender can be led into it.
    authorize(factory, LENDER());
    deposit(usdc, pool, LENDER(), 100 * ONE_USDC);
    assert(usdc.balance_of(LENDER()) == 0, 'Money is in the pool');

    // Nobody can activate or borrow: the factory has no entrypoint that
    // calls either, so the pool never leaves Pending and never pays anyone.
    // The lender leaves whenever they like.
    start_cheat_caller_address(pool.contract_address, LENDER());
    pool.withdraw();
    stop_cheat_caller_address(pool.contract_address);
    assert(usdc.balance_of(LENDER()) == 100 * ONE_USDC, 'Every dollar came back');
    assert(pool.get_pool_info().total_deposited == 0, 'Accounting followed');

    // And once the deadline passes anyone can close it.
    start_cheat_block_timestamp(pool.contract_address, DEADLINE + 1);
    start_cheat_caller_address(pool.contract_address, STRANGER());
    pool.expire();
    stop_cheat_caller_address(pool.contract_address);
    stop_cheat_block_timestamp(pool.contract_address);
    assert(pool.get_pool_info().status == PoolStatus::Expired, 'Closed by anyone');
}

#[test]
#[should_panic(expected: ('Only founder',))]
fn test_nobody_can_activate_a_pool_whose_founder_is_the_factory() {
    // Not the owner, not the creator, not the factory's own forwarders:
    // none of them is `caller == founder` from inside the pool.
    let usdc = deploy_usdc();
    let factory = deploy_factory(usdc.contract_address);
    let pool = create_for(factory, CREATOR(), factory.contract_address);
    start_cheat_caller_address(pool.contract_address, OWNER());
    pool.activate();
}

// ------------------------------------- E. the creator can name itself founder

#[test]
fn test_creator_may_name_itself_founder_which_is_what_create_pool_already_gives() {
    let usdc = deploy_usdc();
    let factory = deploy_factory(usdc.contract_address);
    let pool = create_for(factory, CREATOR(), CREATOR());
    assert(pool.get_pool_info().founder == CREATOR(), 'Creator is founder here');
    // Same thing it could have had without the role at all.
    let direct = create_direct(factory, CREATOR());
    assert(direct.get_pool_info().founder == CREATOR(), 'And here, permissionlessly');
}

// ---------------------------------------------------- F. salt uniqueness

#[test]
fn test_same_founder_through_both_routes_three_times_gets_three_pools() {
    let usdc = deploy_usdc();
    let factory = deploy_factory(usdc.contract_address);
    let a = create_for(factory, CREATOR(), FOUNDER());
    let b = create_direct(factory, FOUNDER());
    let c = create_for(factory, CREATOR(), FOUNDER());

    assert(a.contract_address != b.contract_address, 'a != b');
    assert(b.contract_address != c.contract_address, 'b != c');
    assert(a.contract_address != c.contract_address, 'a != c');
    assert(factory.get_config().pool_count == 3, 'Three counted');
    assert(factory.get_pool(0) == a.contract_address, 'Index 0');
    assert(factory.get_pool(1) == b.contract_address, 'Index 1');
    assert(factory.get_pool(2) == c.contract_address, 'Index 2');
    assert(a.get_pool_info().founder == FOUNDER(), 'Founder a');
    assert(b.get_pool_info().founder == FOUNDER(), 'Founder b');
    assert(c.get_pool_info().founder == FOUNDER(), 'Founder c');
}

// ------------------------------------------- G. the owner's fee lever bound

#[test]
fn test_the_fee_the_owner_can_extract_from_the_creator_is_bounded_at_ten_percent_of_cap() {
    let usdc = deploy_usdc();
    let factory = deploy_factory(usdc.contract_address);

    // The cap is a free u256 in `set_fees`; only bps is bounded. So the owner
    // can lift the ceiling out of the way and charge the full 10%.
    start_cheat_caller_address(factory.contract_address, OWNER());
    factory.set_fees(Bounded::<u256>::MAX, 1000, 0);
    stop_cheat_caller_address(factory.contract_address);
    assert(factory.get_creation_fee(CAP) == 1_000 * ONE_USDC, '10% of a 10,000 cap');

    // A creator with exactly that allowance pays exactly that. If anything
    // charged more than `_calculate_creation_fee`, this would revert with
    // 'Insufficient allowance'.
    usdc.mint(CREATOR(), 1_000 * ONE_USDC);
    start_cheat_caller_address(usdc.contract_address, CREATOR());
    usdc.approve(factory.contract_address, 1_000 * ONE_USDC);
    stop_cheat_caller_address(usdc.contract_address);

    create_for(factory, CREATOR(), FOUNDER());
    assert(usdc.balance_of(CREATOR()) == 0, 'Creator paid 10%');
    assert(usdc.balance_of(PLATFORM()) == 1_000 * ONE_USDC, 'Platform got 10%');
    assert(usdc.balance_of(FOUNDER()) == 0, 'Founder untouched');
}

#[test]
#[should_panic(expected: ('Creation fee max 10%',))]
fn test_the_owner_cannot_push_the_fee_past_ten_percent() {
    let usdc = deploy_usdc();
    let factory = deploy_factory(usdc.contract_address);
    start_cheat_caller_address(factory.contract_address, OWNER());
    factory.set_fees(Bounded::<u256>::MAX, 1001, 0);
}

// ---------------------------------------------- H. re-entry through the fee

/// A fee token that calls `create_pool` on the factory from inside the
/// creator's fee `transfer_from`. Real USDC does not do this, and the token is
/// fixed at the factory's constructor, so this models a configuration mistake
/// rather than a reachable mainnet state. The property under test is that
/// `_deploy_pool` reads `pool_count` AFTER the transfer, so a nested creation
/// cannot make two pools fight over one index.
#[starknet::interface]
pub trait IReenteringFeeToken<TContractState> {
    fn mint(ref self: TContractState, to: ContractAddress, amount: u256);
    fn arm(ref self: TContractState, factory: ContractAddress);
    fn inner_pool(self: @TContractState) -> ContractAddress;
    fn balance_of(self: @TContractState, account: ContractAddress) -> u256;
    fn approve(ref self: TContractState, spender: ContractAddress, amount: u256) -> bool;
    fn transfer(ref self: TContractState, recipient: ContractAddress, amount: u256) -> bool;
    fn transfer_from(
        ref self: TContractState, sender: ContractAddress, recipient: ContractAddress, amount: u256,
    ) -> bool;
}

#[starknet::contract]
pub mod ReenteringFeeToken {
    use core::num::traits::Zero;
    use seedless_contracts::interfaces::i_pool_factory::{
        IPoolFactoryDispatcher, IPoolFactoryDispatcherTrait,
    };
    use starknet::storage::{
        Map, StoragePathEntry, StoragePointerReadAccess, StoragePointerWriteAccess,
    };
    use starknet::{ContractAddress, get_caller_address, get_contract_address};

    #[storage]
    struct Storage {
        balances: Map<ContractAddress, u256>,
        allowances: Map<(ContractAddress, ContractAddress), u256>,
        factory: ContractAddress,
        fired: bool,
        inner_pool: ContractAddress,
    }

    #[constructor]
    fn constructor(ref self: ContractState) {}

    #[abi(embed_v0)]
    impl Impl of super::IReenteringFeeToken<ContractState> {
        fn mint(ref self: ContractState, to: ContractAddress, amount: u256) {
            self.balances.entry(to).write(self.balances.entry(to).read() + amount);
        }

        fn arm(ref self: ContractState, factory: ContractAddress) {
            self.factory.write(factory);
            self.fired.write(false);
            // The nested creation pays its own fee from the token's balance.
            let me = get_contract_address();
            self.balances.entry(me).write(1_000_000_000_000);
            self.allowances.entry((me, factory)).write(1_000_000_000_000);
        }

        fn inner_pool(self: @ContractState) -> ContractAddress {
            self.inner_pool.read()
        }

        fn balance_of(self: @ContractState, account: ContractAddress) -> u256 {
            self.balances.entry(account).read()
        }

        fn approve(ref self: ContractState, spender: ContractAddress, amount: u256) -> bool {
            self.allowances.entry((get_caller_address(), spender)).write(amount);
            true
        }

        fn transfer(ref self: ContractState, recipient: ContractAddress, amount: u256) -> bool {
            let from = get_caller_address();
            let bal = self.balances.entry(from).read();
            assert(bal >= amount, 'Insufficient balance');
            self.balances.entry(from).write(bal - amount);
            self.balances.entry(recipient).write(self.balances.entry(recipient).read() + amount);
            true
        }

        fn transfer_from(
            ref self: ContractState,
            sender: ContractAddress,
            recipient: ContractAddress,
            amount: u256,
        ) -> bool {
            let spender = get_caller_address();
            let allowed = self.allowances.entry((sender, spender)).read();
            assert(allowed >= amount, 'Insufficient allowance');
            self.allowances.entry((sender, spender)).write(allowed - amount);
            let bal = self.balances.entry(sender).read();
            assert(bal >= amount, 'Insufficient balance');
            self.balances.entry(sender).write(bal - amount);
            self.balances.entry(recipient).write(self.balances.entry(recipient).read() + amount);

            // The attack: from inside the creator's fee payment, open a pool
            // of our own. The factory is mid-`_deploy_pool` for the outer call.
            let factory = self.factory.read();
            if !factory.is_zero() && !self.fired.read() {
                self.fired.write(true);
                let inner = IPoolFactoryDispatcher { contract_address: factory }
                    .create_pool(10_000_000_000, 1000, 365, 30, 30 * 86400, 'INNER', 5, 0);
                self.inner_pool.write(inner);
            }
            true
        }
    }
}

#[test]
fn test_a_token_that_reenters_create_pool_during_the_fee_cannot_corrupt_the_registry() {
    let c = declare("ReenteringFeeToken").unwrap().contract_class();
    let (token_addr, _) = c.deploy(@array![]).unwrap();
    let token = IReenteringFeeTokenDispatcher { contract_address: token_addr };

    let fc = declare("PoolFactory").unwrap().contract_class();
    let (fa, _) = fc
        .deploy(
            @array![OWNER().into(), PLATFORM().into(), token_addr.into(), pool_class_hash().into()],
        )
        .unwrap();
    let factory = IPoolFactoryDispatcher { contract_address: fa };
    start_cheat_caller_address(fa, OWNER());
    factory.set_pool_creator(CREATOR());
    factory.set_fees(199_000_000, 100, 0);
    stop_cheat_caller_address(fa);

    token.mint(CREATOR(), 100 * ONE_USDC);
    start_cheat_caller_address(token_addr, CREATOR());
    token.approve(fa, 100 * ONE_USDC);
    stop_cheat_caller_address(token_addr);
    token.arm(fa);

    // One call only: a `start_cheat` would also rewrite the caller of the
    // nested `create_pool`, so the token's re-entry would arrive as the
    // creator rather than as itself, which is not the attack.
    cheat_caller_address(fa, CREATOR(), CheatSpan::TargetCalls(1));
    let outer_addr = factory.create_pool_for(FOUNDER(), CAP, 1000, 365, 30, DEADLINE, 'HASH', 5, 0);
    let outer = ICreditPoolDispatcher { contract_address: outer_addr };
    let inner = ICreditPoolDispatcher { contract_address: token.inner_pool() };

    // Two pools, two indexes, no overwrite. The nested one took index 0
    // because the outer call had not yet read pool_count when it ran.
    assert(factory.get_config().pool_count == 2, 'Two pools counted');
    assert(inner.contract_address != outer.contract_address, 'Distinct addresses');
    assert(factory.get_pool(0) == inner.contract_address, 'Inner landed first');
    assert(factory.get_pool(1) == outer.contract_address, 'Outer landed second');
    assert(factory.is_valid_pool(inner.contract_address), 'Inner registered');
    assert(factory.is_valid_pool(outer.contract_address), 'Outer registered');
    assert(inner.get_pool_info().founder == token_addr, 'Inner founder is the token');
    assert(outer.get_pool_info().founder == FOUNDER(), 'Outer founder is as named');
    // The creator paid exactly one fee; the nested one came from the token.
    assert(token.balance_of(CREATOR()) == 0, 'Creator paid once');
    assert(token.balance_of(PLATFORM()) == 200 * ONE_USDC, 'Two fees, two payers');
}

// ------------------------------------- I. initialize has no caller gate

#[test]
#[should_panic(expected: ('Not a pool from this factory',))]
fn test_a_pool_initialized_by_a_stranger_against_the_real_factory_is_not_a_factory_pool() {
    let usdc = deploy_usdc();
    let factory = deploy_factory(usdc.contract_address);

    // Deploy the class by hand and initialize it naming the real factory.
    // `initialize` checks only that the addresses are non-zero.
    let c = declare("CreditPool").unwrap().contract_class();
    let (rogue_addr, _) = c.deploy(@array![]).unwrap();
    let rogue = ICreditPoolDispatcher { contract_address: rogue_addr };
    start_cheat_caller_address(rogue_addr, STRANGER());
    rogue
        .initialize(
            factory.contract_address,
            STRANGER(),
            usdc.contract_address,
            PLATFORM(),
            0,
            CAP,
            1000,
            365,
            30,
            DEADLINE,
            'ROGUE',
            5,
            0,
            false,
        );
    stop_cheat_caller_address(rogue_addr);
    assert(rogue.get_pool_info().factory == factory.contract_address, 'Claims the factory');
    assert(!factory.is_valid_pool(rogue_addr), 'Factory does not know it');

    start_cheat_caller_address(factory.contract_address, OWNER());
    factory.pause_pool(rogue_addr);
}
