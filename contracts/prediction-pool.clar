;; prediction-pool.clar
;; Prediction pool management for fantasy sports markets
;; Handles market creation, betting, liquidity, and settlements

;; ==========================
;; Constants and error codes
;; ==========================

(define-constant ERR-NOT-AUTHORIZED (err u700))
(define-constant ERR-NOT-FOUND (err u701))
(define-constant ERR-ALREADY-EXISTS (err u702))
(define-constant ERR-INVALID-INPUT (err u703))
(define-constant ERR-MARKET-CLOSED (err u704))
(define-constant ERR-MARKET-RESOLVED (err u705))
(define-constant ERR-INSUFFICIENT-BALANCE (err u706))
(define-constant ERR-MINIMUM-BET (err u707))
(define-constant ERR-MAXIMUM-EXPOSURE (err u708))

;; Market status codes
(define-constant STATUS-OPEN u1)
(define-constant STATUS-CLOSED u2)
(define-constant STATUS-RESOLVED u3)
(define-constant STATUS-CANCELLED u4)

;; Market types
(define-constant TYPE-BINARY u10)
(define-constant TYPE-CATEGORICAL u11)
(define-constant TYPE-SCALAR u12)

;; Platform settings
(define-constant PLATFORM-FEE-PERCENTAGE u3) ;; 3%
(define-constant MIN-BET-AMOUNT u100000) ;; 0.1 STX
(define-constant MAX-MARKET-DURATION u525600) ;; ~1 year in blocks
(define-constant LIQUIDITY-FEE-PERCENTAGE u1) ;; 1% for LPs

;; ==========================
;; Data variables
;; ==========================

(define-data-var contract-owner principal tx-sender)
(define-data-var next-market-id uint u1)
(define-data-var platform-treasury principal tx-sender)
(define-data-var total-volume uint u0)

;; ==========================
;; Data maps
;; ==========================

;; Market definitions
(define-map markets
  { id: uint }
  {
    creator: principal,
    title: (string-ascii 200),
    description: (string-ascii 500),
    market-type: uint,
    outcomes: (list 10 (string-ascii 50)),
    end-time: uint,
    resolution-source: (string-ascii 100),
    status: uint,
    total-pool: uint,
    winner-outcome: (optional uint),
    created-at: uint,
    resolved-at: (optional uint)
  }
)

;; User positions in markets
(define-map positions
  { market-id: uint, user: principal, outcome: uint }
  {
    amount: uint,
    average-odds: uint,
    created-at: uint,
    claimed: bool
  }
)

;; Outcome pools for each market
(define-map outcome-pools
  { market-id: uint, outcome: uint }
  {
    total-backing: uint,
    total-bets: uint,
    current-odds: uint,
    last-updated: uint
  }
)

;; Liquidity provision tracking
(define-map liquidity-positions
  { market-id: uint, provider: principal }
  {
    amount-provided: uint,
    share-percentage: uint,
    provided-at: uint,
    withdrawn: bool
  }
)

;; Market statistics
(define-map market-stats
  { market-id: uint }
  {
    total-bets: uint,
    unique-bettors: uint,
    volume: uint,
    liquidity: uint
  }
)

;; User statistics
(define-map user-stats
  { user: principal }
  {
    total-bets: uint,
    total-wagered: uint,
    total-winnings: uint,
    markets-won: uint,
    markets-lost: uint
  }
)

;; ==========================
;; Administrative functions
;; ==========================

(define-read-only (get-contract-owner)
  (ok (var-get contract-owner))
)

(define-private (is-contract-owner)
  (is-eq tx-sender (var-get contract-owner))
)

(define-public (set-contract-owner (new-owner principal))
  (if (is-contract-owner)
      (begin
        (var-set contract-owner new-owner)
        (ok true)
      )
      ERR-NOT-AUTHORIZED
  )
)

(define-public (set-platform-treasury (new-treasury principal))
  (if (is-contract-owner)
      (begin
        (var-set platform-treasury new-treasury)
        (ok true)
      )
      ERR-NOT-AUTHORIZED
  )
)

;; ==========================
;; Market creation
;; ==========================

(define-private (get-next-market-id)
  (let ((current-id (var-get next-market-id)))
    (begin
      (var-set next-market-id (+ current-id u1))
      current-id
    )
  )
)

(define-private (calculate-platform-fee (amount uint))
  (/ (* amount PLATFORM-FEE-PERCENTAGE) u100)
)

(define-public (create-market
    (title (string-ascii 200))
    (description (string-ascii 500))
    (market-type uint)
    (outcomes (list 10 (string-ascii 50)))
    (duration-blocks uint)
    (resolution-source (string-ascii 100))
    (initial-liquidity uint)
  )
  (let ((market-id (get-next-market-id))
        (end-time (+ block-height duration-blocks)))
    (if (and (> (len outcomes) u1) 
             (<= duration-blocks MAX-MARKET-DURATION)
             (>= initial-liquidity u0))
        (begin
          (if (> initial-liquidity u0)
              (try! (stx-transfer? initial-liquidity tx-sender (as-contract tx-sender)))
              true
          )
          
          (map-set markets { id: market-id }
            {
              creator: tx-sender,
              title: title,
              description: description,
              market-type: market-type,
              outcomes: outcomes,
              end-time: end-time,
              resolution-source: resolution-source,
              status: STATUS-OPEN,
              total-pool: initial-liquidity,
              winner-outcome: none,
              created-at: block-height,
              resolved-at: none
            }
          )
          
          (map-set market-stats { market-id: market-id }
            {
              total-bets: u0,
              unique-bettors: u0,
              volume: u0,
              liquidity: initial-liquidity
            }
          )
          
          (if (> initial-liquidity u0)
              (map-set liquidity-positions { market-id: market-id, provider: tx-sender }
                {
                  amount-provided: initial-liquidity,
                  share-percentage: u100,
                  provided-at: block-height,
                  withdrawn: false
                }
              )
              true
          )
          
          (ok market-id)
        )
        ERR-INVALID-INPUT
    )
  )
)

;; ==========================
;; Betting functions
;; ==========================

(define-public (place-bet (market-id uint) (outcome uint) (amount uint))
  (if (>= amount MIN-BET-AMOUNT)
      (match (map-get? markets { id: market-id })
        market
          (if (and (is-eq (get status market) STATUS-OPEN)
                   (< block-height (get end-time market))
                   (< outcome (len (get outcomes market))))
              (begin
                (try! (stx-transfer? amount tx-sender (as-contract tx-sender)))
                
                ;; Update or create position
                (let ((existing-position (map-get? positions { market-id: market-id, user: tx-sender, outcome: outcome })))
                  (if (is-some existing-position)
                      (let ((pos (unwrap-panic existing-position)))
                        (map-set positions { market-id: market-id, user: tx-sender, outcome: outcome }
                          (merge pos { amount: (+ (get amount pos) amount) })
                        )
                      )
                      (map-set positions { market-id: market-id, user: tx-sender, outcome: outcome }
                        {
                          amount: amount,
                          average-odds: u100, ;; Simplified odds calculation
                          created-at: block-height,
                          claimed: false
                        }
                      )
                  )
                )
                
                ;; Update outcome pool
                (let ((pool (default-to { total-backing: u0, total-bets: u0, current-odds: u100, last-updated: block-height }
                                        (map-get? outcome-pools { market-id: market-id, outcome: outcome }))))
                  (map-set outcome-pools { market-id: market-id, outcome: outcome }
                    (merge pool 
                      {
                        total-backing: (+ (get total-backing pool) amount),
                        total-bets: (+ (get total-bets pool) u1),
                        last-updated: block-height
                      }
                    )
                  )
                )
                
                ;; Update market total pool
                (map-set markets { id: market-id } (merge market { total-pool: (+ (get total-pool market) amount) }))
                
                ;; Update statistics
                (var-set total-volume (+ (var-get total-volume) amount))
                (let ((stats (default-to { total-bets: u0, unique-bettors: u0, volume: u0, liquidity: u0 }
                                         (map-get? market-stats { market-id: market-id }))))
                  (map-set market-stats { market-id: market-id }
                    (merge stats 
                      {
                        total-bets: (+ (get total-bets stats) u1),
                        volume: (+ (get volume stats) amount)
                      }
                    )
                  )
                )
                
                (ok true)
              )
              ERR-MARKET-CLOSED
          )
        ERR-NOT-FOUND
      )
      ERR-MINIMUM-BET
  )
)

;; ==========================
;; Market resolution
;; ==========================

(define-public (resolve-market (market-id uint) (winner-outcome uint))
  (if (is-contract-owner)
      (match (map-get? markets { id: market-id })
        market
          (if (is-eq (get status market) STATUS-OPEN)
              (begin
                (map-set markets { id: market-id }
                  (merge market 
                    {
                      status: STATUS-RESOLVED,
                      winner-outcome: (some winner-outcome),
                      resolved-at: (some block-height)
                    }
                  )
                )
                (ok true)
              )
              ERR-MARKET-RESOLVED
          )
        ERR-NOT-FOUND
      )
      ERR-NOT-AUTHORIZED
  )
)

;; ==========================
;; Payout functions
;; ==========================

(define-public (claim-winnings (market-id uint) (outcome uint))
  (match (map-get? markets { id: market-id })
    market
      (if (and (is-eq (get status market) STATUS-RESOLVED)
               (is-eq (some outcome) (get winner-outcome market)))
          (match (map-get? positions { market-id: market-id, user: tx-sender, outcome: outcome })
            position
              (if (not (get claimed position))
                  (let ((payout-amount (get amount position))) ;; Simplified payout
                    (begin
                      (map-set positions { market-id: market-id, user: tx-sender, outcome: outcome }
                        (merge position { claimed: true })
                      )
                      (try! (as-contract (stx-transfer? payout-amount tx-sender tx-sender)))
                      (ok payout-amount)
                    )
                  )
                  ERR-ALREADY-EXISTS
              )
            ERR-NOT-FOUND
          )
          ERR-MARKET-CLOSED
      )
    ERR-NOT-FOUND
  )
)

;; ==========================
;; Read-only functions
;; ==========================

(define-read-only (get-market (market-id uint))
  (match (map-get? markets { id: market-id })
    market (ok market)
    ERR-NOT-FOUND
  )
)

(define-read-only (get-position (market-id uint) (user principal) (outcome uint))
  (match (map-get? positions { market-id: market-id, user: user, outcome: outcome })
    position (ok position)
    ERR-NOT-FOUND
  )
)

(define-read-only (get-outcome-pool (market-id uint) (outcome uint))
  (match (map-get? outcome-pools { market-id: market-id, outcome: outcome })
    pool (ok pool)
    ERR-NOT-FOUND
  )
)

(define-read-only (get-market-stats (market-id uint))
  (match (map-get? market-stats { market-id: market-id })
    stats (ok stats)
    ERR-NOT-FOUND
  )
)

(define-read-only (get-platform-stats)
  (ok { total-volume: (var-get total-volume), next-market-id: (var-get next-market-id) })
)
