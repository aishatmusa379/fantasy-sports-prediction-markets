;; outcome-resolver.clar
;; Outcome resolution system for fantasy sports prediction markets
;; Handles oracle integration, dispute resolution, and payout calculation

;; ==========================
;; Constants and error codes
;; ==========================

(define-constant ERR-NOT-AUTHORIZED (err u600))
(define-constant ERR-NOT-FOUND (err u601))
(define-constant ERR-ALREADY-EXISTS (err u602))
(define-constant ERR-INVALID-INPUT (err u603))
(define-constant ERR-OUTCOME-PENDING (err u604))
(define-constant ERR-OUTCOME-FINALIZED (err u605))
(define-constant ERR-DISPUTE-PERIOD-EXPIRED (err u606))
(define-constant ERR-INSUFFICIENT-STAKE (err u607))

;; Resolution status codes
(define-constant STATUS-PENDING u1)
(define-constant STATUS-PROPOSED u2)
(define-constant STATUS-DISPUTED u3)
(define-constant STATUS-FINALIZED u4)

;; Oracle types
(define-constant ORACLE-OFFICIAL u10)
(define-constant ORACLE-COMMUNITY u11)
(define-constant ORACLE-HYBRID u12)

;; Platform settings
(define-constant DISPUTE-PERIOD-BLOCKS u1008) ;; ~7 days
(define-constant MIN-DISPUTE-STAKE u10000000) ;; 10 STX
(define-constant ORACLE-REWARD-PERCENTAGE u5) ;; 5%

;; ==========================
;; Data variables
;; ==========================

(define-data-var contract-admin principal tx-sender)
(define-data-var next-outcome-id uint u1)
(define-data-var dispute-treasury principal tx-sender)

;; ==========================
;; Data maps
;; ==========================

;; Outcome tracking
(define-map outcomes
  { id: uint }
  {
    market-id: uint,
    oracle-type: uint,
    proposed-result: (optional (string-ascii 100)),
    final-result: (optional (string-ascii 100)),
    proposer: (optional principal),
    status: uint,
    resolution-data: (optional (string-ascii 300)),
    created-at: uint,
    finalized-at: (optional uint)
  }
)

;; Oracle registry
(define-map oracle-registry
  { oracle: principal }
  {
    oracle-type: uint,
    reputation-score: uint,
    total-resolutions: uint,
    correct-resolutions: uint,
    stake-amount: uint,
    active: bool,
    registered-at: uint
  }
)

;; Dispute system
(define-map disputes
  { outcome-id: uint, dispute-id: uint }
  {
    disputer: principal,
    alternative-result: (string-ascii 100),
    stake-amount: uint,
    evidence: (string-ascii 500),
    support-votes: uint,
    against-votes: uint,
    created-at: uint,
    resolved: bool
  }
)

;; Dispute voting
(define-map dispute-votes
  { outcome-id: uint, dispute-id: uint, voter: principal }
  {
    vote: bool, ;; true = support, false = against
    stake-amount: uint,
    voted-at: uint
  }
)

;; Resolution rewards
(define-map resolution-rewards
  { outcome-id: uint, participant: principal }
  {
    reward-amount: uint,
    reward-type: uint, ;; 1=oracle, 2=disputer, 3=voter
    claimed: bool
  }
)

(define-map dispute-counters { outcome-id: uint } { count: uint })

;; ==========================
;; Administrative functions
;; ==========================

(define-read-only (get-contract-admin)
  (ok (var-get contract-admin))
)

(define-private (is-contract-admin)
  (is-eq tx-sender (var-get contract-admin))
)

(define-public (set-contract-admin (new-admin principal))
  (if (is-contract-admin)
      (begin
        (var-set contract-admin new-admin)
        (ok true)
      )
      ERR-NOT-AUTHORIZED
  )
)

;; ==========================
;; Oracle management
;; ==========================

(define-public (register-oracle (oracle-type uint) (initial-stake uint))
  (let ((existing (map-get? oracle-registry { oracle: tx-sender })))
    (if (is-some existing)
        ERR-ALREADY-EXISTS
        (if (and (>= initial-stake MIN-DISPUTE-STAKE) (<= oracle-type u12))
            (begin
              (try! (stx-transfer? initial-stake tx-sender (var-get dispute-treasury)))
              (map-set oracle-registry { oracle: tx-sender }
                {
                  oracle-type: oracle-type,
                  reputation-score: u100, ;; Start with neutral reputation
                  total-resolutions: u0,
                  correct-resolutions: u0,
                  stake-amount: initial-stake,
                  active: true,
                  registered-at: block-height
                }
              )
              (ok true)
            )
            ERR-INVALID-INPUT
        )
    )
  )
)

(define-public (deactivate-oracle (oracle principal))
  (if (is-contract-admin)
      (match (map-get? oracle-registry { oracle: oracle })
        registry
          (begin
            (map-set oracle-registry { oracle: oracle } (merge registry { active: false }))
            (ok true)
          )
        ERR-NOT-FOUND
      )
      ERR-NOT-AUTHORIZED
  )
)

;; ==========================
;; Outcome resolution
;; ==========================

(define-private (get-next-outcome-id)
  (let ((current-id (var-get next-outcome-id)))
    (begin
      (var-set next-outcome-id (+ current-id u1))
      current-id
    )
  )
)

(define-public (create-outcome (market-id uint) (oracle-type uint))
  (let ((outcome-id (get-next-outcome-id)))
    (begin
      (map-set outcomes { id: outcome-id }
        {
          market-id: market-id,
          oracle-type: oracle-type,
          proposed-result: none,
          final-result: none,
          proposer: none,
          status: STATUS-PENDING,
          resolution-data: none,
          created-at: block-height,
          finalized-at: none
        }
      )
      (ok outcome-id)
    )
  )
)

(define-public (propose-outcome
    (outcome-id uint)
    (proposed-result (string-ascii 100))
    (resolution-data (string-ascii 300))
  )
  (let ((oracle-info (map-get? oracle-registry { oracle: tx-sender })))
    (if (and (is-some oracle-info) (get active (unwrap-panic oracle-info)))
        (match (map-get? outcomes { id: outcome-id })
          outcome
            (if (is-eq (get status outcome) STATUS-PENDING)
                (begin
                  (map-set outcomes { id: outcome-id }
                    (merge outcome 
                      {
                        proposed-result: (some proposed-result),
                        proposer: (some tx-sender),
                        status: STATUS-PROPOSED,
                        resolution-data: (some resolution-data)
                      }
                    )
                  )
                  (ok true)
                )
                ERR-OUTCOME-FINALIZED
            )
          ERR-NOT-FOUND
        )
        ERR-NOT-AUTHORIZED
    )
  )
)

;; ==========================
;; Dispute system
;; ==========================

(define-private (get-next-dispute-id (outcome-id uint))
  (let ((current (default-to u0 (get count (map-get? dispute-counters { outcome-id: outcome-id })))))
    (begin
      (map-set dispute-counters { outcome-id: outcome-id } { count: (+ current u1) })
      (+ current u1)
    )
  )
)

(define-public (create-dispute
    (outcome-id uint)
    (alternative-result (string-ascii 100))
    (evidence (string-ascii 500))
  )
  (if (>= (stx-get-balance tx-sender) MIN-DISPUTE-STAKE)
      (match (map-get? outcomes { id: outcome-id })
        outcome
          (if (and (is-eq (get status outcome) STATUS-PROPOSED)
                   (< (- block-height (get created-at outcome)) DISPUTE-PERIOD-BLOCKS))
              (let ((dispute-id (get-next-dispute-id outcome-id)))
                (begin
                  (try! (stx-transfer? MIN-DISPUTE-STAKE tx-sender (var-get dispute-treasury)))
                  (map-set disputes { outcome-id: outcome-id, dispute-id: dispute-id }
                    {
                      disputer: tx-sender,
                      alternative-result: alternative-result,
                      stake-amount: MIN-DISPUTE-STAKE,
                      evidence: evidence,
                      support-votes: u0,
                      against-votes: u0,
                      created-at: block-height,
                      resolved: false
                    }
                  )
                  (map-set outcomes { id: outcome-id } (merge outcome { status: STATUS-DISPUTED }))
                  (ok dispute-id)
                )
              )
              ERR-DISPUTE-PERIOD-EXPIRED
          )
        ERR-NOT-FOUND
      )
      ERR-INSUFFICIENT-STAKE
  )
)

(define-public (vote-on-dispute
    (outcome-id uint)
    (dispute-id uint)
    (support bool)
    (stake-amount uint)
  )
  (if (>= (stx-get-balance tx-sender) stake-amount)
      (match (map-get? disputes { outcome-id: outcome-id, dispute-id: dispute-id })
        dispute
          (if (not (get resolved dispute))
              (let ((existing-vote (map-get? dispute-votes { outcome-id: outcome-id, dispute-id: dispute-id, voter: tx-sender })))
                (if (is-none existing-vote)
                    (begin
                      (try! (stx-transfer? stake-amount tx-sender (var-get dispute-treasury)))
                      (map-set dispute-votes { outcome-id: outcome-id, dispute-id: dispute-id, voter: tx-sender }
                        {
                          vote: support,
                          stake-amount: stake-amount,
                          voted-at: block-height
                        }
                      )
                      (map-set disputes { outcome-id: outcome-id, dispute-id: dispute-id }
                        (merge dispute 
                          {
                            support-votes: (if support (+ (get support-votes dispute) stake-amount) (get support-votes dispute)),
                            against-votes: (if support (get against-votes dispute) (+ (get against-votes dispute) stake-amount))
                          }
                        )
                      )
                      (ok true)
                    )
                    ERR-ALREADY-EXISTS
                )
              )
              ERR-OUTCOME-FINALIZED
          )
        ERR-NOT-FOUND
      )
      ERR-INSUFFICIENT-STAKE
  )
)

;; ==========================
;; Read-only functions
;; ==========================

(define-read-only (get-outcome (outcome-id uint))
  (match (map-get? outcomes { id: outcome-id })
    outcome (ok outcome)
    ERR-NOT-FOUND
  )
)

(define-read-only (get-oracle-info (oracle principal))
  (match (map-get? oracle-registry { oracle: oracle })
    info (ok info)
    ERR-NOT-FOUND
  )
)

(define-read-only (get-dispute (outcome-id uint) (dispute-id uint))
  (match (map-get? disputes { outcome-id: outcome-id, dispute-id: dispute-id })
    dispute (ok dispute)
    ERR-NOT-FOUND
  )
)

(define-read-only (is-outcome-finalized (outcome-id uint))
  (match (map-get? outcomes { id: outcome-id })
    outcome (ok (is-eq (get status outcome) STATUS-FINALIZED))
    (ok false)
  )
)
