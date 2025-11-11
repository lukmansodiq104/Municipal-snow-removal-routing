;; Snow Removal Coordinator Contract
;; Optimizes plow routes, tracks salt usage, coordinates equipment deployment, prioritizes critical roads, and monitors completion

;; Constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u100))
(define-constant err-not-found (err u101))
(define-constant err-already-exists (err u102))
(define-constant err-invalid-status (err u103))
(define-constant err-insufficient-inventory (err u104))
(define-constant err-equipment-busy (err u105))
(define-constant err-unauthorized (err u106))
(define-constant err-invalid-priority (err u107))

;; Route status codes
(define-constant status-pending u0)
(define-constant status-in-progress u1)
(define-constant status-completed u2)
(define-constant status-suspended u3)

;; Priority levels
(define-constant priority-emergency u4)
(define-constant priority-primary u3)
(define-constant priority-secondary u2)
(define-constant priority-residential u1)

;; Equipment status codes
(define-constant equipment-available u0)
(define-constant equipment-deployed u1)
(define-constant equipment-maintenance u2)

;; Data Variables
(define-data-var salt-inventory uint u10000)
(define-data-var total-routes uint u0)
(define-data-var total-equipment uint u0)
(define-data-var salt-reorder-threshold uint u2000)
(define-data-var total-salt-used uint u0)

;; Data Maps
(define-map routes
    { route-id: uint }
    {
        zone: (string-ascii 50),
        priority: uint,
        status: uint,
        equipment-id: uint,
        salt-applied: uint,
        distance: uint,
        start-block: uint,
        completion-block: uint,
        created-by: principal
    }
)

(define-map equipment
    { equipment-id: uint }
    {
        name: (string-ascii 50),
        status: uint,
        current-route: uint,
        maintenance-due: uint,
        total-distance: uint,
        operator: principal
    }
)

(define-map salt-usage-by-route
    { route-id: uint }
    { total-applied: uint, applications: uint }
)

(define-map zone-statistics
    { zone: (string-ascii 50) }
    {
        total-routes: uint,
        completed-routes: uint,
        total-salt-used: uint,
        average-completion-time: uint
    }
)

(define-map authorized-operators
    { operator: principal }
    { active: bool, routes-completed: uint }
)

;; Authorization Functions

(define-public (add-operator (operator principal))
    (begin
        (asserts! (is-eq tx-sender contract-owner) err-owner-only)
        (ok (map-set authorized-operators
            { operator: operator }
            { active: true, routes-completed: u0 }
        ))
    )
)

(define-public (remove-operator (operator principal))
    (begin
        (asserts! (is-eq tx-sender contract-owner) err-owner-only)
        (ok (map-delete authorized-operators { operator: operator }))
    )
)

(define-read-only (is-authorized (operator principal))
    (default-to false 
        (get active (map-get? authorized-operators { operator: operator }))
    )
)

;; Equipment Management Functions

(define-public (register-equipment (equipment-id uint) (name (string-ascii 50)) (operator principal))
    (begin
        (asserts! (is-eq tx-sender contract-owner) err-owner-only)
        (asserts! (is-none (map-get? equipment { equipment-id: equipment-id })) err-already-exists)
        (map-set equipment
            { equipment-id: equipment-id }
            {
                name: name,
                status: equipment-available,
                current-route: u0,
                maintenance-due: (+ block-height u1000),
                total-distance: u0,
                operator: operator
            }
        )
        (var-set total-equipment (+ (var-get total-equipment) u1))
        (ok true)
    )
)

(define-public (update-equipment-status (equipment-id uint) (new-status uint))
    (let
        (
            (equipment-data (unwrap! (map-get? equipment { equipment-id: equipment-id }) err-not-found))
        )
        (asserts! (or (is-eq tx-sender contract-owner) (is-authorized tx-sender)) err-unauthorized)
        (asserts! (<= new-status equipment-maintenance) err-invalid-status)
        (ok (map-set equipment
            { equipment-id: equipment-id }
            (merge equipment-data { status: new-status })
        ))
    )
)

(define-public (schedule-maintenance (equipment-id uint) (blocks-until-due uint))
    (let
        (
            (equipment-data (unwrap! (map-get? equipment { equipment-id: equipment-id }) err-not-found))
        )
        (asserts! (is-eq tx-sender contract-owner) err-owner-only)
        (ok (map-set equipment
            { equipment-id: equipment-id }
            (merge equipment-data { 
                maintenance-due: (+ block-height blocks-until-due),
                status: equipment-maintenance
            })
        ))
    )
)

;; Route Management Functions

(define-public (create-route 
    (route-id uint)
    (zone (string-ascii 50))
    (priority uint)
    (equipment-id uint)
    (distance uint)
)
    (let
        (
            (equipment-data (unwrap! (map-get? equipment { equipment-id: equipment-id }) err-not-found))
        )
        (asserts! (or (is-eq tx-sender contract-owner) (is-authorized tx-sender)) err-unauthorized)
        (asserts! (is-none (map-get? routes { route-id: route-id })) err-already-exists)
        (asserts! (<= priority priority-emergency) err-invalid-priority)
        (asserts! (is-eq (get status equipment-data) equipment-available) err-equipment-busy)
        
        (map-set routes
            { route-id: route-id }
            {
                zone: zone,
                priority: priority,
                status: status-pending,
                equipment-id: equipment-id,
                salt-applied: u0,
                distance: distance,
                start-block: u0,
                completion-block: u0,
                created-by: tx-sender
            }
        )
        
        (map-set salt-usage-by-route
            { route-id: route-id }
            { total-applied: u0, applications: u0 }
        )
        
        (var-set total-routes (+ (var-get total-routes) u1))
        (unwrap-panic (update-zone-stats zone u1 u0 u0))
        (ok true)
    )
)

(define-public (start-route (route-id uint))
    (let
        (
            (route-data (unwrap! (map-get? routes { route-id: route-id }) err-not-found))
            (equipment-id (get equipment-id route-data))
        )
        (asserts! (or (is-eq tx-sender contract-owner) (is-authorized tx-sender)) err-unauthorized)
        (asserts! (is-eq (get status route-data) status-pending) err-invalid-status)
        
        (map-set routes
            { route-id: route-id }
            (merge route-data { 
                status: status-in-progress,
                start-block: block-height
            })
        )
        
        (try! (update-equipment-status equipment-id equipment-deployed))
        (ok true)
    )
)

(define-public (complete-route (route-id uint))
    (let
        (
            (route-data (unwrap! (map-get? routes { route-id: route-id }) err-not-found))
            (equipment-id (get equipment-id route-data))
            (completion-time (- block-height (get start-block route-data)))
        )
        (asserts! (or (is-eq tx-sender contract-owner) (is-authorized tx-sender)) err-unauthorized)
        (asserts! (is-eq (get status route-data) status-in-progress) err-invalid-status)
        
        (map-set routes
            { route-id: route-id }
            (merge route-data { 
                status: status-completed,
                completion-block: block-height
            })
        )
        
        (try! (update-equipment-status equipment-id equipment-available))
        (unwrap-panic (update-zone-stats (get zone route-data) u0 u1 completion-time))
        (unwrap-panic (increment-operator-completed tx-sender))
        (ok true)
    )
)

(define-public (suspend-route (route-id uint))
    (let
        (
            (route-data (unwrap! (map-get? routes { route-id: route-id }) err-not-found))
        )
        (asserts! (is-eq tx-sender contract-owner) err-owner-only)
        (ok (map-set routes
            { route-id: route-id }
            (merge route-data { status: status-suspended })
        ))
    )
)

;; Salt Management Functions

(define-public (apply-salt (route-id uint) (amount uint))
    (let
        (
            (route-data (unwrap! (map-get? routes { route-id: route-id }) err-not-found))
            (usage-data (unwrap! (map-get? salt-usage-by-route { route-id: route-id }) err-not-found))
            (current-inventory (var-get salt-inventory))
        )
        (asserts! (or (is-eq tx-sender contract-owner) (is-authorized tx-sender)) err-unauthorized)
        (asserts! (is-eq (get status route-data) status-in-progress) err-invalid-status)
        (asserts! (>= current-inventory amount) err-insufficient-inventory)
        
        (var-set salt-inventory (- current-inventory amount))
        (var-set total-salt-used (+ (var-get total-salt-used) amount))
        
        (map-set routes
            { route-id: route-id }
            (merge route-data { salt-applied: (+ (get salt-applied route-data) amount) })
        )
        
        (map-set salt-usage-by-route
            { route-id: route-id }
            {
                total-applied: (+ (get total-applied usage-data) amount),
                applications: (+ (get applications usage-data) u1)
            }
        )
        
        (ok true)
    )
)

(define-public (replenish-salt (amount uint))
    (begin
        (asserts! (is-eq tx-sender contract-owner) err-owner-only)
        (var-set salt-inventory (+ (var-get salt-inventory) amount))
        (ok true)
    )
)

(define-public (set-reorder-threshold (threshold uint))
    (begin
        (asserts! (is-eq tx-sender contract-owner) err-owner-only)
        (var-set salt-reorder-threshold threshold)
        (ok true)
    )
)

;; Helper Functions

(define-private (update-zone-stats (zone (string-ascii 50)) (new-routes uint) (completed uint) (completion-time uint))
    (let
        (
            (current-stats (default-to 
                { total-routes: u0, completed-routes: u0, total-salt-used: u0, average-completion-time: u0 }
                (map-get? zone-statistics { zone: zone })
            ))
        )
        (begin
            (map-set zone-statistics
                { zone: zone }
                {
                    total-routes: (+ (get total-routes current-stats) new-routes),
                    completed-routes: (+ (get completed-routes current-stats) completed),
                    total-salt-used: (get total-salt-used current-stats),
                    average-completion-time: (if (> completed u0)
                        (/ (+ (* (get average-completion-time current-stats) (get completed-routes current-stats)) completion-time)
                           (+ (get completed-routes current-stats) u1))
                        (get average-completion-time current-stats)
                    )
                }
            )
            (ok true)
        )
    )
)

(define-private (increment-operator-completed (operator principal))
    (let
        (
            (operator-data (default-to 
                { active: true, routes-completed: u0 }
                (map-get? authorized-operators { operator: operator })
            ))
        )
        (begin
            (map-set authorized-operators
                { operator: operator }
                (merge operator-data { routes-completed: (+ (get routes-completed operator-data) u1) })
            )
            (ok true)
        )
    )
)

;; Read-Only Functions

(define-read-only (get-route (route-id uint))
    (map-get? routes { route-id: route-id })
)

(define-read-only (get-equipment (equipment-id uint))
    (map-get? equipment { equipment-id: equipment-id })
)

(define-read-only (get-salt-inventory)
    (ok (var-get salt-inventory))
)

(define-read-only (get-total-salt-used)
    (ok (var-get total-salt-used))
)

(define-read-only (needs-salt-reorder)
    (ok (< (var-get salt-inventory) (var-get salt-reorder-threshold)))
)

(define-read-only (get-route-salt-usage (route-id uint))
    (map-get? salt-usage-by-route { route-id: route-id })
)

(define-read-only (get-zone-stats (zone (string-ascii 50)))
    (map-get? zone-statistics { zone: zone })
)

(define-read-only (get-total-routes)
    (ok (var-get total-routes))
)

(define-read-only (get-total-equipment)
    (ok (var-get total-equipment))
)

(define-read-only (get-operator-stats (operator principal))
    (map-get? authorized-operators { operator: operator })
)

