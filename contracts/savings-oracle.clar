;; savings-oracle.clar
;; Decentralized savings platform combining on-chain protocols and oracles
;; Feeds and aggregates off-chain data for savings

;; Constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u100))
(define-constant err-unauthorized (err u101))
(define-constant err-invalid-amount (err u102))
(define-constant err-insufficient-balance (err u103))
(define-constant err-not-found (err u104))
(define-constant err-already-exists (err u105))
(define-constant err-contract-paused (err u106))
(define-constant err-minimum-not-met (err u107))
(define-constant err-withdrawal-locked (err u108))

;; Minimum deposit amount (1 STX)
(define-constant min-deposit u1000000)

;; Lock period for withdrawals (in blocks, ~24 hours)
(define-constant withdrawal-lock-period u144)

;; Annual interest rate in basis points (5% = 500 bps)
(define-constant base-yield-rate u500)

;; Data Variables
(define-data-var contract-admin principal contract-owner)
(define-data-var contract-paused bool false)
(define-data-var total-deposits uint u0)
(define-data-var total-interest-paid uint u0)
(define-data-var current-yield-rate uint base-yield-rate)
(define-data-var next-user-id uint u1)

;; Data Maps

;; User account information
(define-map user-accounts
  principal
  {
    id: uint,
    balance: uint,
    deposited-amount: uint,
    earned-interest: uint,
    last-update-block: uint,
    deposit-block: uint,
    active: bool
  }
)

;; Deposit history tracking
(define-map deposit-records
  { user: principal, deposit-id: uint }
  {
    amount: uint,
    block-height: uint,
    timestamp: uint
  }
)

;; Withdrawal history tracking
(define-map withdrawal-records
  { user: principal, withdrawal-id: uint }
  {
    amount: uint,
    block-height: uint,
    timestamp: uint
  }
)

;; Oracle price feed data
(define-map oracle-feeds
  (string-ascii 20)
  {
    price: uint,
    updated-at: uint,
    active: bool
  }
)

;; User withdrawal requests
(define-map withdrawal-requests
  principal
  {
    amount: uint,
    requested-at: uint,
    processed: bool
  }
)

;; Read-only functions

(define-read-only (get-admin)
  (var-get contract-admin)
)

(define-read-only (is-paused)
  (var-get contract-paused)
)

(define-read-only (get-total-deposits)
  (var-get total-deposits)
)

(define-read-only (get-total-interest-paid)
  (var-get total-interest-paid)
)

(define-read-only (get-current-yield-rate)
  (var-get current-yield-rate)
)

(define-read-only (get-user-balance (user principal))
  (match (map-get? user-accounts user)
    account (some (get balance account))
    none
  )
)

(define-read-only (get-user-account (user principal))
  (map-get? user-accounts user)
)

(define-read-only (calculate-interest (user principal))
  (match (map-get? user-accounts user)
    account
      (let
        (
          (principal-amount (get deposited-amount account))
          (blocks-passed (- stacks-block-height (get last-update-block account)))
          (rate (var-get current-yield-rate))
          ;; Simple interest calculation: principal * rate * time / (10000 * blocks-per-year)
          (interest (/ (* (* principal-amount rate) blocks-passed) u525600000))
        )
        (some interest)
      )
    none
  )
)

(define-read-only (get-deposit-record (user principal) (deposit-id uint))
  (map-get? deposit-records { user: user, deposit-id: deposit-id })
)

(define-read-only (get-withdrawal-record (user principal) (withdrawal-id uint))
  (map-get? withdrawal-records { user: user, withdrawal-id: withdrawal-id })
)

(define-read-only (get-oracle-feed (pair (string-ascii 20)))
  (map-get? oracle-feeds pair)
)

(define-read-only (get-withdrawal-request (user principal))
  (map-get? withdrawal-requests user)
)

(define-read-only (can-withdraw (user principal))
  (match (map-get? user-accounts user)
    account
      (>= (- stacks-block-height (get deposit-block account)) withdrawal-lock-period)
    false
  )
)

;; Private functions

(define-private (accrue-interest (user principal))
  (match (map-get? user-accounts user)
    account
      (match (calculate-interest user)
        interest
          (let
            (
              (new-balance (+ (get balance account) interest))
              (new-earned (+ (get earned-interest account) interest))
            )
            (map-set user-accounts user
              (merge account
                {
                  balance: new-balance,
                  earned-interest: new-earned,
                  last-update-block: stacks-block-height
                }
              )
            )
            (var-set total-interest-paid (+ (var-get total-interest-paid) interest))
            (ok interest)
          )
        (ok u0)
      )
    (ok u0)
  )
)

;; Public functions

(define-public (deposit (amount uint))
  (begin
    (asserts! (not (var-get contract-paused)) err-contract-paused)
    (asserts! (>= amount min-deposit) err-minimum-not-met)
    
    ;; Transfer STX to contract
    (try! (stx-transfer? amount tx-sender (as-contract tx-sender)))
    
    ;; Accrue any pending interest first
    (unwrap-panic (accrue-interest tx-sender))
    
    (match (map-get? user-accounts tx-sender)
      account
        ;; Existing user
        (let
          (
            (new-balance (+ (get balance account) amount))
            (new-deposited (+ (get deposited-amount account) amount))
          )
          (map-set user-accounts tx-sender
            (merge account
              {
                balance: new-balance,
                deposited-amount: new-deposited,
                last-update-block: stacks-block-height
              }
            )
          )
        )
      ;; New user
      (let
        (
          (user-id (var-get next-user-id))
        )
        (map-set user-accounts tx-sender
          {
            id: user-id,
            balance: amount,
            deposited-amount: amount,
            earned-interest: u0,
            last-update-block: stacks-block-height,
            deposit-block: stacks-block-height,
            active: true
          }
        )
        (var-set next-user-id (+ user-id u1))
      )
    )
    
    ;; Update total deposits
    (var-set total-deposits (+ (var-get total-deposits) amount))
    
    ;; Record deposit
    (map-set deposit-records
      { user: tx-sender, deposit-id: stacks-block-height }
      {
        amount: amount,
        block-height: stacks-block-height,
        timestamp: stacks-block-height
      }
    )
    
    (ok amount)
  )
)

(define-public (withdraw (amount uint))
  (begin
    (asserts! (not (var-get contract-paused)) err-contract-paused)
    (asserts! (> amount u0) err-invalid-amount)
    (asserts! (can-withdraw tx-sender) err-withdrawal-locked)
    
    ;; Accrue any pending interest first
    (unwrap-panic (accrue-interest tx-sender))
    
    (match (map-get? user-accounts tx-sender)
      account
        (begin
          (asserts! (>= (get balance account) amount) err-insufficient-balance)
          
          (let
            (
              (new-balance (- (get balance account) amount))
              (withdrawal-amount (if (<= amount (get deposited-amount account))
                                    amount
                                    (get deposited-amount account)))
              (new-deposited (if (>= (get deposited-amount account) withdrawal-amount)
                                (- (get deposited-amount account) withdrawal-amount)
                                u0))
            )
            ;; Transfer STX back to user
            (try! (as-contract (stx-transfer? amount tx-sender tx-sender)))
            
            ;; Update account
            (map-set user-accounts tx-sender
              (merge account
                {
                  balance: new-balance,
                  deposited-amount: new-deposited,
                  last-update-block: stacks-block-height
                }
              )
            )
            
            ;; Update total deposits
            (var-set total-deposits (if (>= (var-get total-deposits) withdrawal-amount)
                                       (- (var-get total-deposits) withdrawal-amount)
                                       u0))
            
            ;; Record withdrawal
            (map-set withdrawal-records
              { user: tx-sender, withdrawal-id: stacks-block-height }
              {
                amount: amount,
                block-height: stacks-block-height,
                timestamp: stacks-block-height
              }
            )
            
            (ok amount)
          )
        )
      err-not-found
    )
  )
)

(define-public (claim-interest)
  (begin
    (asserts! (not (var-get contract-paused)) err-contract-paused)
    
    (match (calculate-interest tx-sender)
      interest
        (begin
          (asserts! (> interest u0) err-invalid-amount)
          (unwrap-panic (accrue-interest tx-sender))
          (ok interest)
        )
      err-not-found
    )
  )
)

(define-public (update-oracle-feed (pair (string-ascii 20)) (price uint))
  (begin
    (asserts! (is-eq tx-sender (var-get contract-admin)) err-owner-only)
    (asserts! (> price u0) err-invalid-amount)
    
    (map-set oracle-feeds pair
      {
        price: price,
        updated-at: stacks-block-height,
        active: true
      }
    )
    
    (ok true)
  )
)

(define-public (set-yield-rate (new-rate uint))
  (begin
    (asserts! (is-eq tx-sender (var-get contract-admin)) err-owner-only)
    (asserts! (<= new-rate u10000) err-invalid-amount) ;; Max 100%
    (var-set current-yield-rate new-rate)
    (ok true)
  )
)

(define-public (pause-contract)
  (begin
    (asserts! (is-eq tx-sender (var-get contract-admin)) err-owner-only)
    (var-set contract-paused true)
    (ok true)
  )
)

(define-public (unpause-contract)
  (begin
    (asserts! (is-eq tx-sender (var-get contract-admin)) err-owner-only)
    (var-set contract-paused false)
    (ok true)
  )
)

(define-public (transfer-admin (new-admin principal))
  (begin
    (asserts! (is-eq tx-sender (var-get contract-admin)) err-owner-only)
    (var-set contract-admin new-admin)
    (ok true)
  )
)

;; title: savings-oracle
;; version:
;; summary:
;; description:

;; traits
;;

;; token definitions
;;

;; constants
;;

;; data vars
;;

;; data maps
;;

;; public functions
;;

;; read only functions
;;

;; private functions
;;

