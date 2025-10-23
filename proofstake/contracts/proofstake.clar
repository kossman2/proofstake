;; Proof Stake - Decentralized Verification Marketplace
;; Validators stake tokens to verify claims, earn rewards for accuracy, lose stakes for false validations

;; Constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u100))
(define-constant err-not-found (err u101))
(define-constant err-unauthorized (err u102))
(define-constant err-invalid-input (err u103))
(define-constant err-insufficient-stake (err u104))
(define-constant err-already-verified (err u105))
(define-constant err-claim-closed (err u106))
(define-constant err-contract-paused (err u107))
(define-constant err-self-verify (err u108))

;; Data Variables
(define-data-var next-claim-id uint u1)
(define-data-var min-validator-stake uint u10000000) ;; 10 STX minimum
(define-data-var min-claim-stake uint u5000000) ;; 5 STX to submit claim
(define-data-var reward-pool uint u0)
(define-data-var contract-paused bool false)
(define-data-var consensus-threshold uint u66) ;; 66% consensus required

;; Data Maps
(define-map claims
    { claim-id: uint }
    {
        claimant: principal,
        claim-text: (string-ascii 256),
        claim-category: (string-ascii 32),
        evidence-hash: (string-ascii 64),
        evidence-url: (string-ascii 128),
        stake-amount: uint,
        reward-pool: uint,
        required-validations: uint,
        current-validations: uint,
        approve-count: uint,
        reject-count: uint,
        status: (string-ascii 16),
        deadline: uint,
        created-at: uint,
        resolved-at: uint
    }
)

(define-map validations
    { claim-id: uint, validator: principal }
    {
        stake-amount: uint,
        is-approved: bool,
        validation-notes: (string-ascii 256),
        validation-date: uint,
        reward-claimed: bool
    }
)

(define-map validator-profiles
    { validator: principal }
    {
        username: (string-ascii 32),
        total-stake: uint,
        active-validations: uint,
        completed-validations: uint,
        correct-validations: uint,
        accuracy-rate: uint,
        total-earned: uint,
        total-slashed: uint,
        reputation-score: uint,
        is-active: bool
    }
)

(define-map claimant-stats
    { claimant: principal }
    {
        claims-submitted: uint,
        claims-approved: uint,
        claims-rejected: uint,
        total-staked: uint,
        total-recovered: uint,
        success-rate: uint
    }
)

(define-map category-stats
    { category: (string-ascii 32) }
    {
        total-claims: uint,
        approved-claims: uint,
        rejected-claims: uint,
        total-staked: uint,
        avg-validation-time: uint
    }
)

(define-map validator-categories
    { validator: principal, category: (string-ascii 32) }
    {
        specialization-level: uint,
        claims-validated: uint,
        accuracy-in-category: uint
    }
)

;; Authorization Functions
(define-private (is-owner)
    (is-eq tx-sender contract-owner)
)

(define-private (is-claim-owner (claim-id uint))
    (match (map-get? claims { claim-id: claim-id })
        claim (is-eq tx-sender (get claimant claim))
        false
    )
)

(define-private (has-validated (claim-id uint) (validator principal))
    (is-some (map-get? validations { claim-id: claim-id, validator: validator }))
)

;; Admin Functions
(define-public (set-min-validator-stake (new-min uint))
    (begin
        (asserts! (is-owner) err-owner-only)
        (var-set min-validator-stake new-min)
        (ok true)
    )
)

(define-public (set-consensus-threshold (new-threshold uint))
    (begin
        (asserts! (is-owner) err-owner-only)
        (asserts! (and (> new-threshold u50) (<= new-threshold u100)) err-invalid-input)
        (var-set consensus-threshold new-threshold)
        (ok true)
    )
)

(define-public (add-to-reward-pool (amount uint))
    (begin
        (asserts! (is-owner) err-owner-only)
        (try! (stx-transfer? amount tx-sender (as-contract tx-sender)))
        (var-set reward-pool (+ (var-get reward-pool) amount))
        (ok true)
    )
)

(define-public (pause-contract)
    (begin
        (asserts! (is-owner) err-owner-only)
        (var-set contract-paused true)
        (ok true)
    )
)

(define-public (unpause-contract)
    (begin
        (asserts! (is-owner) err-owner-only)
        (var-set contract-paused false)
        (ok true)
    )
)

;; Validator Registration
(define-public (register-validator (username (string-ascii 32)) (initial-stake uint))
    (let
        ((existing-profile (map-get? validator-profiles { validator: tx-sender })))
        (begin
            (asserts! (not (var-get contract-paused)) err-contract-paused)
            (asserts! (is-none existing-profile) err-already-verified)
            (asserts! (> (len username) u0) err-invalid-input)
            (asserts! (>= initial-stake (var-get min-validator-stake)) err-insufficient-stake)
            
            ;; Transfer stake to contract
            (try! (stx-transfer? initial-stake tx-sender (as-contract tx-sender)))
            
            (map-set validator-profiles
                { validator: tx-sender }
                {
                    username: username,
                    total-stake: initial-stake,
                    active-validations: u0,
                    completed-validations: u0,
                    correct-validations: u0,
                    accuracy-rate: u100,
                    total-earned: u0,
                    total-slashed: u0,
                    reputation-score: u100,
                    is-active: true
                }
            )
            
            (ok true)
        )
    )
)

(define-public (add-validator-stake (amount uint))
    (let
        (
            (validator-data (unwrap! (map-get? validator-profiles { validator: tx-sender }) err-not-found))
        )
        (begin
            (asserts! (not (var-get contract-paused)) err-contract-paused)
            (asserts! (> amount u0) err-invalid-input)
            
            (try! (stx-transfer? amount tx-sender (as-contract tx-sender)))
            
            (map-set validator-profiles
                { validator: tx-sender }
                (merge validator-data {
                    total-stake: (+ (get total-stake validator-data) amount)
                })
            )
            
            (ok true)
        )
    )
)

;; Claim Submission
(define-public (submit-claim
    (claim-text (string-ascii 256))
    (claim-category (string-ascii 32))
    (evidence-hash (string-ascii 64))
    (evidence-url (string-ascii 128))
    (stake-amount uint)
    (reward-amount uint)
    (required-validations uint)
    (deadline uint))
    (let
        (
            (claim-id (var-get next-claim-id))
            (total-cost (+ stake-amount reward-amount))
        )
        (begin
            (asserts! (not (var-get contract-paused)) err-contract-paused)
            (asserts! (> (len claim-text) u0) err-invalid-input)
            (asserts! (>= stake-amount (var-get min-claim-stake)) err-insufficient-stake)
            (asserts! (and (>= required-validations u3) (<= required-validations u10)) err-invalid-input)
            (asserts! (> deadline u0) err-invalid-input)
            
            ;; Transfer stake + reward pool
            (try! (stx-transfer? total-cost tx-sender (as-contract tx-sender)))
            
            (map-set claims
                { claim-id: claim-id }
                {
                    claimant: tx-sender,
                    claim-text: claim-text,
                    claim-category: claim-category,
                    evidence-hash: evidence-hash,
                    evidence-url: evidence-url,
                    stake-amount: stake-amount,
                    reward-pool: reward-amount,
                    required-validations: required-validations,
                    current-validations: u0,
                    approve-count: u0,
                    reject-count: u0,
                    status: "pending",
                    deadline: deadline,
                    created-at: u0,
                    resolved-at: u0
                }
            )
            
            ;; Update claimant stats
            (update-claimant-stats tx-sender stake-amount true)
            
            ;; Update category stats
            (update-category-stats claim-category stake-amount true)
            
            ;; Increment claim ID
            (var-set next-claim-id (+ claim-id u1))
            
            (ok claim-id)
        )
    )
)

;; Validation Submission
(define-public (validate-claim
    (claim-id uint)
    (is-approved bool)
    (validation-notes (string-ascii 256))
    (stake-amount uint))
    (let
        (
            (claim-data (unwrap! (map-get? claims { claim-id: claim-id }) err-not-found))
            (validator-data (unwrap! (map-get? validator-profiles { validator: tx-sender }) err-not-found))
        )
        (begin
            (asserts! (not (var-get contract-paused)) err-contract-paused)
            (asserts! (get is-active validator-data) err-unauthorized)
            (asserts! (is-eq (get status claim-data) "pending") err-claim-closed)
            (asserts! (not (is-eq tx-sender (get claimant claim-data))) err-self-verify)
            (asserts! (not (has-validated claim-id tx-sender)) err-already-verified)
            (asserts! (>= stake-amount (var-get min-validator-stake)) err-insufficient-stake)
            (asserts! (>= (get deadline claim-data) u0) err-claim-closed)
            
            ;; Lock validator stake
            (try! (stx-transfer? stake-amount tx-sender (as-contract tx-sender)))
            
            ;; Record validation
            (map-set validations
                { claim-id: claim-id, validator: tx-sender }
                {
                    stake-amount: stake-amount,
                    is-approved: is-approved,
                    validation-notes: validation-notes,
                    validation-date: u0,
                    reward-claimed: false
                }
            )
            
            ;; Update claim counts
            (let
                (
                    (new-validation-count (+ (get current-validations claim-data) u1))
                    (new-approve-count (if is-approved (+ (get approve-count claim-data) u1) (get approve-count claim-data)))
                    (new-reject-count (if is-approved (get reject-count claim-data) (+ (get reject-count claim-data) u1)))
                )
                (begin
                    (map-set claims
                        { claim-id: claim-id }
                        (merge claim-data {
                            current-validations: new-validation-count,
                            approve-count: new-approve-count,
                            reject-count: new-reject-count
                        })
                    )
                    
                    ;; Update validator active count
                    (map-set validator-profiles
                        { validator: tx-sender }
                        (merge validator-data {
                            active-validations: (+ (get active-validations validator-data) u1)
                        })
                    )
                    
                    ;; Check if claim can be resolved
                    (if (>= new-validation-count (get required-validations claim-data))
                        (resolve-claim claim-id)
                        (ok true)
                    )
                )
            )
        )
    )
)

;; Claim Resolution
(define-private (resolve-claim (claim-id uint))
    (let
        (
            (claim-data (unwrap! (map-get? claims { claim-id: claim-id }) err-not-found))
            (total-validations (get current-validations claim-data))
            (approve-percentage (/ (* (get approve-count claim-data) u100) total-validations))
            (is-approved (>= approve-percentage (var-get consensus-threshold)))
        )
        (begin
            ;; Update claim status
            (map-set claims
                { claim-id: claim-id }
                (merge claim-data {
                    status: (if is-approved "approved" "rejected"),
                    resolved-at: u0
                })
            )
            
            ;; Handle payouts
            (if is-approved
                (begin
                    ;; Return stake + reward to claimant
                    (try! (as-contract (stx-transfer? 
                        (+ (get stake-amount claim-data) (get reward-pool claim-data))
                        tx-sender 
                        (get claimant claim-data)
                    )))
                    
                    ;; Update claimant success
                    (update-claimant-result (get claimant claim-data) true (get stake-amount claim-data))
                )
                (begin
                    ;; Slash claimant stake - distribute to correct validators
                    (update-claimant-result (get claimant claim-data) false (get stake-amount claim-data))
                )
            )
            
            (ok is-approved)
        )
    )
)

(define-public (claim-validator-reward (claim-id uint))
    (let
        (
            (claim-data (unwrap! (map-get? claims { claim-id: claim-id }) err-not-found))
            (validation-data (unwrap! (map-get? validations { claim-id: claim-id, validator: tx-sender }) err-not-found))
            (validator-data (unwrap! (map-get? validator-profiles { validator: tx-sender }) err-not-found))
            (is-claim-approved (is-eq (get status claim-data) "approved"))
            (validator-was-correct (is-eq (get is-approved validation-data) is-claim-approved))
            (validator-stake (get stake-amount validation-data))
            (share-of-reward (/ (get reward-pool claim-data) (get required-validations claim-data)))
        )
        (begin
            (asserts! (not (var-get contract-paused)) err-contract-paused)
            (asserts! (or (is-eq (get status claim-data) "approved") (is-eq (get status claim-data) "rejected")) err-claim-closed)
            (asserts! (not (get reward-claimed validation-data)) err-already-verified)
            
            (if validator-was-correct
                (begin
                    ;; Return stake + reward share
                    (try! (as-contract (stx-transfer? (+ validator-stake share-of-reward) tx-sender tx-sender)))
                    
                    ;; Update validator stats - correct validation
                    (map-set validator-profiles
                        { validator: tx-sender }
                        (merge validator-data {
                            active-validations: (- (get active-validations validator-data) u1),
                            completed-validations: (+ (get completed-validations validator-data) u1),
                            correct-validations: (+ (get correct-validations validator-data) u1),
                            total-earned: (+ (get total-earned validator-data) share-of-reward),
                            accuracy-rate: (/ (* (+ (get correct-validations validator-data) u1) u100) 
                                           (+ (get completed-validations validator-data) u1)),
                            reputation-score: (+ (get reputation-score validator-data) u5)
                        })
                    )
                )
                (begin
                    ;; Slash stake - validator was wrong
                    (map-set validator-profiles
                        { validator: tx-sender }
                        (merge validator-data {
                            active-validations: (- (get active-validations validator-data) u1),
                            completed-validations: (+ (get completed-validations validator-data) u1),
                            total-slashed: (+ (get total-slashed validator-data) validator-stake),
                            accuracy-rate: (/ (* (get correct-validations validator-data) u100) 
                                           (+ (get completed-validations validator-data) u1)),
                            reputation-score: (if (> (get reputation-score validator-data) u5)
                                (- (get reputation-score validator-data) u5)
                                u0
                            )
                        })
                    )
                )
            )
            
            ;; Mark reward as claimed
            (map-set validations
                { claim-id: claim-id, validator: tx-sender }
                (merge validation-data { reward-claimed: true })
            )
            
            (ok validator-was-correct)
        )
    )
)

;; Helper Functions (Optimized)
(define-private (update-claimant-stats (claimant principal) (stake uint) (is-new bool))
    (let
        (
            (stats (default-to 
                { claims-submitted: u0, claims-approved: u0, claims-rejected: u0, total-staked: u0, total-recovered: u0, success-rate: u0 }
                (map-get? claimant-stats { claimant: claimant })
            ))
        )
        (begin
            (map-set claimant-stats
                { claimant: claimant }
                {
                    claims-submitted: (if is-new (+ (get claims-submitted stats) u1) (get claims-submitted stats)),
                    claims-approved: (get claims-approved stats),
                    claims-rejected: (get claims-rejected stats),
                    total-staked: (+ (get total-staked stats) stake),
                    total-recovered: (get total-recovered stats),
                    success-rate: (get success-rate stats)
                }
            )
            true
        )
    )
)

(define-private (update-claimant-result (claimant principal) (is-approved bool) (stake uint))
    (match (map-get? claimant-stats { claimant: claimant })
        stats (begin
            (map-set claimant-stats
                { claimant: claimant }
                (merge stats {
                    claims-approved: (if is-approved (+ (get claims-approved stats) u1) (get claims-approved stats)),
                    claims-rejected: (if is-approved (get claims-rejected stats) (+ (get claims-rejected stats) u1)),
                    total-recovered: (if is-approved (+ (get total-recovered stats) stake) (get total-recovered stats)),
                    success-rate: (if (> (get claims-submitted stats) u0)
                        (/ (* (if is-approved (+ (get claims-approved stats) u1) (get claims-approved stats)) u100) 
                           (get claims-submitted stats))
                        u0
                    )
                })
            )
            true
        )
        true
    )
)

(define-private (update-category-stats (category (string-ascii 32)) (stake uint) (is-new bool))
    (let
        (
            (stats (default-to 
                { total-claims: u0, approved-claims: u0, rejected-claims: u0, total-staked: u0, avg-validation-time: u0 }
                (map-get? category-stats { category: category })
            ))
        )
        (begin
            (map-set category-stats
                { category: category }
                {
                    total-claims: (if is-new (+ (get total-claims stats) u1) (get total-claims stats)),
                    approved-claims: (get approved-claims stats),
                    rejected-claims: (get rejected-claims stats),
                    total-staked: (+ (get total-staked stats) stake),
                    avg-validation-time: (get avg-validation-time stats)
                }
            )
            true
        )
    )
)

;; Optimized batch query functions
(define-public (get-multiple-claims (claim-ids (list 20 uint)))
    (ok (map get-claim-safe claim-ids))
)

(define-private (get-claim-safe (claim-id uint))
    (map-get? claims { claim-id: claim-id })
)

;; Read-Only Functions
(define-read-only (get-claim (claim-id uint))
    (map-get? claims { claim-id: claim-id })
)

(define-read-only (get-validation (claim-id uint) (validator principal))
    (map-get? validations { claim-id: claim-id, validator: validator })
)

(define-read-only (get-validator-profile (validator principal))
    (map-get? validator-profiles { validator: validator })
)

(define-read-only (get-claimant-stats (claimant principal))
    (map-get? claimant-stats { claimant: claimant })
)

(define-read-only (get-category-stats (category (string-ascii 32)))
    (map-get? category-stats { category: category })
)

(define-read-only (get-contract-info)
    {
        next-claim-id: (var-get next-claim-id),
        min-validator-stake: (var-get min-validator-stake),
        min-claim-stake: (var-get min-claim-stake),
        reward-pool: (var-get reward-pool),
        consensus-threshold: (var-get consensus-threshold),
        is-paused: (var-get contract-paused)
    }
)

;; Emergency Functions
(define-public (emergency-withdraw)
    (begin
        (asserts! (is-owner) err-owner-only)
        (asserts! (var-get contract-paused) err-unauthorized)
        (as-contract (stx-transfer? (stx-get-balance tx-sender) tx-sender contract-owner))
    )
)