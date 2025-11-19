;; Transport Temperature Monitor Contract
;; Monitor transport temperatures, document conditions, identify excursions, ensure specimen integrity, and maintain testing quality

;; Constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u100))
(define-constant err-not-found (err u101))
(define-constant err-already-exists (err u102))
(define-constant err-invalid-temperature (err u103))
(define-constant err-invalid-status (err u104))
(define-constant err-transport-closed (err u105))
(define-constant err-unauthorized (err u106))

;; Temperature limits (in Celsius * 10 for precision)
(define-constant temp-refrigerated-min 20)   ;; 2.0C
(define-constant temp-refrigerated-max 80)   ;; 8.0C
(define-constant temp-frozen-min -200)       ;; -20.0C
(define-constant temp-frozen-max -100)       ;; -10.0C
(define-constant temp-ambient-min 150)       ;; 15.0C
(define-constant temp-ambient-max 250)       ;; 25.0C

;; Data Variables
(define-data-var transport-nonce uint u0)
(define-data-var reading-nonce uint u0)
(define-data-var excursion-nonce uint u0)

;; Data Maps

;; Transport Records
(define-map transports
  { transport-id: uint }
  {
    specimen-id: (string-ascii 50),
    origin: (string-ascii 100),
    destination: (string-ascii 100),
    temperature-zone: (string-ascii 20),
    start-time: uint,
    end-time: (optional uint),
    initiated-by: principal,
    status: (string-ascii 20),
    integrity-status: (string-ascii 20)
  }
)

;; Temperature Readings
(define-map temperature-readings
  { reading-id: uint }
  {
    transport-id: uint,
    timestamp: uint,
    temperature: int,
    location: (string-ascii 100),
    device-id: (string-ascii 50),
    recorded-by: principal
  }
)

;; Excursion Events
(define-map excursions
  { excursion-id: uint }
  {
    transport-id: uint,
    reading-id: uint,
    start-time: uint,
    end-time: (optional uint),
    severity: (string-ascii 20),
    corrective-action: (optional (string-ascii 200)),
    resolved: bool
  }
)

;; Transport to Readings Index
(define-map transport-reading-count
  { transport-id: uint }
  { count: uint }
)

;; Transport to Excursions Index
(define-map transport-excursion-count
  { transport-id: uint }
  { count: uint }
)

;; Authorization Map
(define-map authorized-monitors
  { monitor: principal }
  { authorized: bool }
)

;; Private Functions

(define-private (is-authorized (caller principal))
  (or 
    (is-eq caller contract-owner)
    (default-to false (get authorized (map-get? authorized-monitors { monitor: caller })))
  )
)

(define-private (check-temperature-excursion (temperature int) (zone (string-ascii 20)))
  (if (is-eq zone "refrigerated")
    (or (< temperature temp-refrigerated-min) (> temperature temp-refrigerated-max))
    (if (is-eq zone "frozen")
      (or (< temperature temp-frozen-min) (> temperature temp-frozen-max))
      (if (is-eq zone "ambient")
        (or (< temperature temp-ambient-min) (> temperature temp-ambient-max))
        false
      )
    )
  )
)

(define-private (get-excursion-severity (temperature int) (zone (string-ascii 20)))
  (let (
    (deviation (if (is-eq zone "refrigerated")
      (if (< temperature temp-refrigerated-min)
        (- temp-refrigerated-min temperature)
        (- temperature temp-refrigerated-max)
      )
      (if (is-eq zone "frozen")
        (if (< temperature temp-frozen-min)
          (- temp-frozen-min temperature)
          (- temperature temp-frozen-max)
        )
        (if (< temperature temp-ambient-min)
          (- temp-ambient-min temperature)
          (- temperature temp-ambient-max)
        )
      )
    ))
  )
    (if (> deviation 50)
      "critical"
      (if (> deviation 20)
        "major"
        "minor"
      )
    )
  )
)

;; Public Functions

;; Initialize Transport
(define-public (initiate-transport (specimen-id (string-ascii 50)) (origin (string-ascii 100)) 
                                   (destination (string-ascii 100)) (temperature-zone (string-ascii 20)))
  (let (
    (transport-id (+ (var-get transport-nonce) u1))
  )
    (asserts! (is-authorized tx-sender) err-unauthorized)
    (asserts! (or (or (is-eq temperature-zone "refrigerated") (is-eq temperature-zone "frozen")) 
                  (is-eq temperature-zone "ambient")) err-invalid-status)
    
    (map-set transports
      { transport-id: transport-id }
      {
        specimen-id: specimen-id,
        origin: origin,
        destination: destination,
        temperature-zone: temperature-zone,
        start-time: block-height,
        end-time: none,
        initiated-by: tx-sender,
        status: "in-transit",
        integrity-status: "acceptable"
      }
    )
    (var-set transport-nonce transport-id)
    (ok transport-id)
  )
)

;; Record Temperature Reading
(define-public (record-temperature (transport-id uint) (temperature int) 
                                  (location (string-ascii 100)) (device-id (string-ascii 50)))
  (let (
    (reading-id (+ (var-get reading-nonce) u1))
    (transport-data (unwrap! (map-get? transports { transport-id: transport-id }) err-not-found))
    (is-excursion (check-temperature-excursion temperature (get temperature-zone transport-data)))
  )
    (asserts! (is-authorized tx-sender) err-unauthorized)
    (asserts! (is-eq (get status transport-data) "in-transit") err-transport-closed)
    
    ;; Record temperature reading
    (map-set temperature-readings
      { reading-id: reading-id }
      {
        transport-id: transport-id,
        timestamp: block-height,
        temperature: temperature,
        location: location,
        device-id: device-id,
        recorded-by: tx-sender
      }
    )
    
    ;; Update reading count
    (map-set transport-reading-count
      { transport-id: transport-id }
      { count: (+ (default-to u0 (get count (map-get? transport-reading-count { transport-id: transport-id }))) u1) }
    )
    
    (var-set reading-nonce reading-id)
    
    ;; Create excursion if temperature is out of range
    (if is-excursion
      (begin
        (unwrap! (create-excursion transport-id reading-id temperature (get temperature-zone transport-data)) err-invalid-temperature)
        (ok reading-id)
      )
      (ok reading-id)
    )
  )
)

;; Create Excursion Event
(define-private (create-excursion (transport-id uint) (reading-id uint) (temperature int) (zone (string-ascii 20)))
  (let (
    (excursion-id (+ (var-get excursion-nonce) u1))
    (severity (get-excursion-severity temperature zone))
  )
    (map-set excursions
      { excursion-id: excursion-id }
      {
        transport-id: transport-id,
        reading-id: reading-id,
        start-time: block-height,
        end-time: none,
        severity: severity,
        corrective-action: none,
        resolved: false
      }
    )
    
    ;; Update excursion count
    (map-set transport-excursion-count
      { transport-id: transport-id }
      { count: (+ (default-to u0 (get count (map-get? transport-excursion-count { transport-id: transport-id }))) u1) }
    )
    
    ;; Update transport integrity if critical
    (if (is-eq severity "critical")
      (map-set transports
        { transport-id: transport-id }
        (merge (unwrap-panic (map-get? transports { transport-id: transport-id })) 
               { integrity-status: "compromised" })
      )
      true
    )
    
    (var-set excursion-nonce excursion-id)
    (ok excursion-id)
  )
)

;; Resolve Excursion
(define-public (resolve-excursion (excursion-id uint) (corrective-action (string-ascii 200)))
  (let (
    (excursion-data (unwrap! (map-get? excursions { excursion-id: excursion-id }) err-not-found))
  )
    (asserts! (is-authorized tx-sender) err-unauthorized)
    (asserts! (not (get resolved excursion-data)) err-invalid-status)
    
    (map-set excursions
      { excursion-id: excursion-id }
      (merge excursion-data {
        end-time: (some block-height),
        corrective-action: (some corrective-action),
        resolved: true
      })
    )
    (ok true)
  )
)

;; Complete Transport
(define-public (complete-transport (transport-id uint) (final-integrity (string-ascii 20)))
  (let (
    (transport-data (unwrap! (map-get? transports { transport-id: transport-id }) err-not-found))
  )
    (asserts! (is-authorized tx-sender) err-unauthorized)
    (asserts! (is-eq (get status transport-data) "in-transit") err-transport-closed)
    (asserts! (or (or (is-eq final-integrity "acceptable") (is-eq final-integrity "compromised")) 
                  (is-eq final-integrity "rejected")) err-invalid-status)
    
    (map-set transports
      { transport-id: transport-id }
      (merge transport-data {
        end-time: (some block-height),
        status: "completed",
        integrity-status: final-integrity
      })
    )
    (ok true)
  )
)

;; Authorize Monitor
(define-public (authorize-monitor (monitor principal))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (map-set authorized-monitors { monitor: monitor } { authorized: true })
    (ok true)
  )
)

;; Revoke Monitor Authorization
(define-public (revoke-monitor (monitor principal))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (map-set authorized-monitors { monitor: monitor } { authorized: false })
    (ok true)
  )
)

;; Read-only Functions

(define-read-only (get-transport (transport-id uint))
  (map-get? transports { transport-id: transport-id })
)

(define-read-only (get-reading (reading-id uint))
  (map-get? temperature-readings { reading-id: reading-id })
)

(define-read-only (get-excursion (excursion-id uint))
  (map-get? excursions { excursion-id: excursion-id })
)

(define-read-only (get-transport-reading-count (transport-id uint))
  (default-to u0 (get count (map-get? transport-reading-count { transport-id: transport-id })))
)

(define-read-only (get-transport-excursion-count (transport-id uint))
  (default-to u0 (get count (map-get? transport-excursion-count { transport-id: transport-id })))
)

(define-read-only (is-monitor-authorized (monitor principal))
  (is-authorized monitor)
)

(define-read-only (get-current-transport-nonce)
  (var-get transport-nonce)
)

(define-read-only (get-current-reading-nonce)
  (var-get reading-nonce)
)

(define-read-only (get-current-excursion-nonce)
  (var-get excursion-nonce)
)


;; title: transport-temperature-monitor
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

