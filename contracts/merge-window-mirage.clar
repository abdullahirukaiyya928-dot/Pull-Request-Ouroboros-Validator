;; Merge Window Mirage
;; Predicts optimal moment to add a blocking comment

;; Constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u200))
(define-constant err-not-found (err u201))
(define-constant err-already-exists (err u202))
(define-constant err-invalid-state (err u203))
(define-constant err-pr-closed (err u204))

;; Activity types
(define-constant activity-commit u1)
(define-constant activity-review u2)
(define-constant activity-comment u3)
(define-constant activity-approval u4)

;; Data Variables
(define-data-var pr-counter uint u0)
(define-data-var total-blocks uint u0)
(define-data-var prediction-accuracy uint u0)
(define-data-var optimal-window-threshold uint u72) ;; ~12 hours in blocks

;; Data Maps
(define-map pull-requests
  { pr-id: uint }
  {
    creator: principal,
    created-at: uint,
    last-activity: uint,
    activity-count: uint,
    review-count: uint,
    approval-count: uint,
    merge-ready-score: uint,
    is-blocked: bool,
    is-merged: bool,
    blocking-comment-timestamp: (optional uint)
  }
)

(define-map pr-activities
  { pr-id: uint, activity-index: uint }
  {
    activity-type: uint,
    timestamp: uint,
    actor: principal,
    impact-score: uint
  }
)

(define-map merge-predictions
  { pr-id: uint }
  {
    predicted-block-time: uint,
    confidence-score: uint,
    momentum-factor: uint,
    last-prediction: uint,
    was-accurate: bool
  }
)

(define-map developer-patterns
  { developer: principal }
  {
    avg-response-time: uint,
    total-prs: uint,
    blocked-count: uint,
    merge-success-rate: uint,
    last-interaction: uint
  }
)

(define-map blocking-strategies
  { strategy-id: uint }
  {
    name: (string-ascii 64),
    timing-offset: uint,
    success-rate: uint,
    usage-count: uint
  }
)

;; Private Functions

(define-private (calculate-merge-readiness-score (activity-count uint) (review-count uint) (approval-count uint))
  (let
    (
      (activity-score (* activity-count u5))
      (review-score (* review-count u15))
      (approval-score (* approval-count u30))
    )
    (+ (+ activity-score review-score) approval-score)
  )
)

(define-private (calculate-momentum (last-activity uint) (current-time uint))
  (let
    (
      (time-diff (- current-time last-activity))
    )
    (if (<= time-diff u10)
      u100  ;; High momentum
      (if (<= time-diff u50)
        u50   ;; Medium momentum
        u10   ;; Low momentum
      )
    )
  )
)

(define-private (get-next-pr-id)
  (let
    (
      (current-id (var-get pr-counter))
    )
    (var-set pr-counter (+ current-id u1))
    current-id
  )
)

(define-private (calculate-optimal-block-window (pr-id uint))
  (let
    (
      (pr (unwrap-panic (map-get? pull-requests { pr-id: pr-id })))
      (time-since-creation (- stacks-block-height (get created-at pr)))
      (time-since-activity (- stacks-block-height (get last-activity pr)))
      (momentum (calculate-momentum (get last-activity pr) stacks-block-height))
    )
    ;; Optimal blocking time is when momentum is high but before actual merge
    (if (and (> momentum u50) (>= (get merge-ready-score pr) u80))
      stacks-block-height  ;; Block now!
      (+ stacks-block-height u20)  ;; Wait 20 blocks
    )
  )
)

(define-private (update-developer-pattern (developer principal) (response-time uint))
  (let
    (
      (existing-pattern (default-to
        { avg-response-time: u0, total-prs: u0, blocked-count: u0, merge-success-rate: u0, last-interaction: u0 }
        (map-get? developer-patterns { developer: developer })
      ))
    )
    (map-set developer-patterns
      { developer: developer }
      {
        avg-response-time: (/ (+ (* (get avg-response-time existing-pattern) (get total-prs existing-pattern)) response-time) 
                               (+ (get total-prs existing-pattern) u1)),
        total-prs: (+ (get total-prs existing-pattern) u1),
        blocked-count: (get blocked-count existing-pattern),
        merge-success-rate: (get merge-success-rate existing-pattern),
        last-interaction: stacks-block-height
      }
    )
  )
)

;; Public Functions

(define-public (create-pr)
  (let
    (
      (pr-id (get-next-pr-id))
    )
    (map-set pull-requests
      { pr-id: pr-id }
      {
        creator: tx-sender,
        created-at: stacks-block-height,
        last-activity: stacks-block-height,
        activity-count: u0,
        review-count: u0,
        approval-count: u0,
        merge-ready-score: u0,
        is-blocked: false,
        is-merged: false,
        blocking-comment-timestamp: none
      }
    )
    (update-developer-pattern tx-sender u0)
    (ok pr-id)
  )
)

(define-public (record-activity (pr-id uint) (activity-type uint))
  (let
    (
      (pr (unwrap! (map-get? pull-requests { pr-id: pr-id }) err-not-found))
      (new-activity-count (+ (get activity-count pr) u1))
    )
    (asserts! (not (get is-merged pr)) err-pr-closed)
    (asserts! (<= activity-type activity-approval) err-invalid-state)
    
    ;; Record the activity
    (map-set pr-activities
      { pr-id: pr-id, activity-index: (get activity-count pr) }
      {
        activity-type: activity-type,
        timestamp: stacks-block-height,
        actor: tx-sender,
        impact-score: (* activity-type u10)
      }
    )
    
    ;; Update PR state
    (map-set pull-requests
      { pr-id: pr-id }
      (merge pr {
        last-activity: stacks-block-height,
        activity-count: new-activity-count,
        review-count: (if (is-eq activity-type activity-review) 
          (+ (get review-count pr) u1)
          (get review-count pr)
        ),
        approval-count: (if (is-eq activity-type activity-approval)
          (+ (get approval-count pr) u1)
          (get approval-count pr)
        ),
        merge-ready-score: (calculate-merge-readiness-score 
          new-activity-count
          (if (is-eq activity-type activity-review) (+ (get review-count pr) u1) (get review-count pr))
          (if (is-eq activity-type activity-approval) (+ (get approval-count pr) u1) (get approval-count pr))
        )
      })
    )
    (ok true)
  )
)

(define-public (predict-block-window (pr-id uint))
  (let
    (
      (pr (unwrap! (map-get? pull-requests { pr-id: pr-id }) err-not-found))
      (optimal-time (calculate-optimal-block-window pr-id))
      (momentum (calculate-momentum (get last-activity pr) stacks-block-height))
      (confidence (if (> (get merge-ready-score pr) u80) u90 u50))
    )
    (map-set merge-predictions
      { pr-id: pr-id }
      {
        predicted-block-time: optimal-time,
        confidence-score: confidence,
        momentum-factor: momentum,
        last-prediction: stacks-block-height,
        was-accurate: false
      }
    )
    (ok { block-time: optimal-time, confidence: confidence, momentum: momentum })
  )
)

(define-public (add-blocking-comment (pr-id uint))
  (let
    (
      (pr (unwrap! (map-get? pull-requests { pr-id: pr-id }) err-not-found))
    )
    (asserts! (not (get is-merged pr)) err-pr-closed)
    (asserts! (not (get is-blocked pr)) err-invalid-state)
    
    (map-set pull-requests
      { pr-id: pr-id }
      (merge pr {
        is-blocked: true,
        blocking-comment-timestamp: (some stacks-block-height)
      })
    )
    (var-set total-blocks (+ (var-get total-blocks) u1))
    (ok true)
  )
)

(define-public (resolve-block (pr-id uint))
  (let
    (
      (pr (unwrap! (map-get? pull-requests { pr-id: pr-id }) err-not-found))
    )
    (asserts! (get is-blocked pr) err-invalid-state)
    (asserts! (not (get is-merged pr)) err-pr-closed)
    
    (map-set pull-requests
      { pr-id: pr-id }
      (merge pr {
        is-blocked: false,
        blocking-comment-timestamp: none
      })
    )
    (ok true)
  )
)

(define-public (merge-pr (pr-id uint))
  (let
    (
      (pr (unwrap! (map-get? pull-requests { pr-id: pr-id }) err-not-found))
    )
    (asserts! (is-eq tx-sender (get creator pr)) err-owner-only)
    (asserts! (not (get is-blocked pr)) err-invalid-state)
    (asserts! (not (get is-merged pr)) err-pr-closed)
    
    (map-set pull-requests
      { pr-id: pr-id }
      (merge pr { is-merged: true })
    )
    (ok true)
  )
)

;; Read-only Functions

(define-read-only (get-pr (pr-id uint))
  (map-get? pull-requests { pr-id: pr-id })
)

(define-read-only (get-pr-activity (pr-id uint) (activity-index uint))
  (map-get? pr-activities { pr-id: pr-id, activity-index: activity-index })
)

(define-read-only (get-prediction (pr-id uint))
  (map-get? merge-predictions { pr-id: pr-id })
)

(define-read-only (get-developer-pattern (developer principal))
  (map-get? developer-patterns { developer: developer })
)

(define-read-only (is-merge-ready (pr-id uint))
  (match (map-get? pull-requests { pr-id: pr-id })
    pr (ok (and (>= (get merge-ready-score pr) u80) (not (get is-blocked pr))))
    (err err-not-found)
  )
)

(define-read-only (get-total-prs)
  (ok (var-get pr-counter))
)

(define-read-only (get-total-blocks)
  (ok (var-get total-blocks))
)

(define-read-only (get-blocking-effectiveness)
  (let
    (
      (total-prs (var-get pr-counter))
      (total-blocked (var-get total-blocks))
    )
    (if (> total-prs u0)
      (ok (/ (* total-blocked u100) total-prs))
      (ok u0)
    )
  )
)

;; title: merge-window-mirage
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

