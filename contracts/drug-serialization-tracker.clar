;; title: drug-serialization-tracker
;; version: 1.0.0
;; summary: Tracks pharmaceutical products from manufacturing through distribution to dispensing
;; description: Records unique serial numbers at manufacturing, logs custody transfers,
;;              validates authenticity at pharmacy dispensing, and flags suspicious patterns

;; constants
(define-constant contract-owner tx-sender)
(define-constant err-unauthorized (err u100))
(define-constant err-not-found (err u101))
(define-constant err-already-exists (err u102))
(define-constant err-invalid-custody (err u103))
(define-constant err-expired (err u104))
(define-constant err-already-dispensed (err u105))
(define-constant err-flagged (err u106))
(define-constant err-invalid-params (err u107))

;; Status codes
(define-constant status-manufactured u1)
(define-constant status-in-transit u2)
(define-constant status-at-distributor u3)
(define-constant status-at-pharmacy u4)
(define-constant status-dispensed u5)
(define-constant status-flagged u9)

;; data vars
(define-data-var batch-nonce uint u0)

;; data maps

;; Manufacturer registry
(define-map authorized-manufacturers
  { manufacturer: principal }
  { approved: bool, name: (string-ascii 100) }
)

;; Drug product information
(define-map drug-products
  { serial-number: (string-ascii 64) }
  {
    ndc-code: (string-ascii 20),
    manufacturer: principal,
    manufacture-date: uint,
    expiration-date: uint,
    batch-id: uint,
    status: uint,
    current-custodian: principal,
    dispensed: bool
  }
)

;; Custody chain tracking
(define-map custody-transfers
  { serial-number: (string-ascii 64), transfer-id: uint }
  {
    from-custodian: principal,
    to-custodian: principal,
    transfer-timestamp: uint,
    location: (string-ascii 100),
    notes: (string-ascii 256)
  }
)

;; Transfer counter per serial number
(define-map transfer-counters
  { serial-number: (string-ascii 64) }
  { count: uint }
)

;; Pharmacy validations
(define-map dispensing-records
  { serial-number: (string-ascii 64) }
  {
    pharmacy: principal,
    pharmacist: principal,
    dispense-timestamp: uint,
    patient-id-hash: (buff 32)
  }
)

;; Suspicious activity flags
(define-map suspicious-flags
  { serial-number: (string-ascii 64) }
  {
    flagged-by: principal,
    reason-code: uint,
    flag-timestamp: uint,
    evidence: (string-ascii 256),
    investigated: bool
  }
)

;; Distributor registry
(define-map authorized-distributors
  { distributor: principal }
  { approved: bool, name: (string-ascii 100) }
)

;; Pharmacy registry
(define-map authorized-pharmacies
  { pharmacy: principal }
  { approved: bool, name: (string-ascii 100), license: (string-ascii 50) }
)

;; public functions

;; Authorize a manufacturer (owner only)
(define-public (authorize-manufacturer (manufacturer principal) (name (string-ascii 100)))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-unauthorized)
    (ok (map-set authorized-manufacturers
      { manufacturer: manufacturer }
      { approved: true, name: name }
    ))
  )
)

;; Register a drug product batch at manufacturing
(define-public (register-batch
    (serial-number (string-ascii 64))
    (ndc-code (string-ascii 20))
    (manufacture-date uint)
    (expiration-date uint))
  (let
    (
      (batch-id (var-get batch-nonce))
      (manufacturer-auth (unwrap! (map-get? authorized-manufacturers { manufacturer: tx-sender }) err-unauthorized))
    )
    (asserts! (get approved manufacturer-auth) err-unauthorized)
    (asserts! (is-none (map-get? drug-products { serial-number: serial-number })) err-already-exists)
    (asserts! (> expiration-date manufacture-date) err-invalid-params)
    
    (map-set drug-products
      { serial-number: serial-number }
      {
        ndc-code: ndc-code,
        manufacturer: tx-sender,
        manufacture-date: manufacture-date,
        expiration-date: expiration-date,
        batch-id: batch-id,
        status: status-manufactured,
        current-custodian: tx-sender,
        dispensed: false
      }
    )
    
    (map-set transfer-counters
      { serial-number: serial-number }
      { count: u0 }
    )
    
    (var-set batch-nonce (+ batch-id u1))
    (ok batch-id)
  )
)

;; Transfer custody to distributor or pharmacy
(define-public (transfer-custody
    (serial-number (string-ascii 64))
    (new-custodian principal)
    (location (string-ascii 100))
    (notes (string-ascii 256)))
  (let
    (
      (product (unwrap! (map-get? drug-products { serial-number: serial-number }) err-not-found))
      (transfer-count (default-to { count: u0 } (map-get? transfer-counters { serial-number: serial-number })))
      (next-transfer-id (get count transfer-count))
    )
    (asserts! (is-eq tx-sender (get current-custodian product)) err-unauthorized)
    (asserts! (not (get dispensed product)) err-already-dispensed)
    (asserts! (is-none (map-get? suspicious-flags { serial-number: serial-number })) err-flagged)
    
    (map-set custody-transfers
      { serial-number: serial-number, transfer-id: next-transfer-id }
      {
        from-custodian: tx-sender,
        to-custodian: new-custodian,
        transfer-timestamp: stacks-block-height,
        location: location,
        notes: notes
      }
    )
    
    (map-set drug-products
      { serial-number: serial-number }
      (merge product {
        current-custodian: new-custodian,
        status: status-in-transit
      })
    )
    
    (map-set transfer-counters
      { serial-number: serial-number }
      { count: (+ next-transfer-id u1) }
    )
    (ok next-transfer-id)
  )
)

;; Validate authenticity and dispense at pharmacy
(define-public (validate-and-dispense
    (serial-number (string-ascii 64))
    (pharmacist principal)
    (patient-id-hash (buff 32)))
  (let
    (
      (product (unwrap! (map-get? drug-products { serial-number: serial-number }) err-not-found))
      (pharmacy-auth (unwrap! (map-get? authorized-pharmacies { pharmacy: tx-sender }) err-unauthorized))
    )
    (asserts! (get approved pharmacy-auth) err-unauthorized)
    (asserts! (is-eq (get current-custodian product) tx-sender) err-invalid-custody)
    (asserts! (not (get dispensed product)) err-already-dispensed)
    (asserts! (< stacks-block-height (get expiration-date product)) err-expired)
    (asserts! (is-none (map-get? suspicious-flags { serial-number: serial-number })) err-flagged)
    
    (map-set dispensing-records
      { serial-number: serial-number }
      {
        pharmacy: tx-sender,
        pharmacist: pharmacist,
        dispense-timestamp: stacks-block-height,
        patient-id-hash: patient-id-hash
      }
    )
    
    (map-set drug-products
      { serial-number: serial-number }
      (merge product {
        status: status-dispensed,
        dispensed: true
      })
    )
    (ok true)
  )
)

;; Flag suspicious activity
(define-public (flag-suspicious
    (serial-number (string-ascii 64))
    (reason-code uint)
    (evidence (string-ascii 256)))
  (let
    (
      (product (unwrap! (map-get? drug-products { serial-number: serial-number }) err-not-found))
    )
    (asserts! (is-none (map-get? suspicious-flags { serial-number: serial-number })) err-already-exists)
    
    (map-set suspicious-flags
      { serial-number: serial-number }
      {
        flagged-by: tx-sender,
        reason-code: reason-code,
        flag-timestamp: stacks-block-height,
        evidence: evidence,
        investigated: false
      }
    )
    
    (map-set drug-products
      { serial-number: serial-number }
      (merge product { status: status-flagged })
    )
    (ok true)
  )
)

;; Authorize a distributor (owner only)
(define-public (authorize-distributor (distributor principal) (name (string-ascii 100)))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-unauthorized)
    (ok (map-set authorized-distributors
      { distributor: distributor }
      { approved: true, name: name }
    ))
  )
)

;; Authorize a pharmacy (owner only)
(define-public (authorize-pharmacy (pharmacy principal) (name (string-ascii 100)) (license (string-ascii 50)))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-unauthorized)
    (ok (map-set authorized-pharmacies
      { pharmacy: pharmacy }
      { approved: true, name: name, license: license }
    ))
  )
)

;; Mark investigation complete (owner only)
(define-public (close-investigation (serial-number (string-ascii 64)))
  (let
    (
      (flag-record (unwrap! (map-get? suspicious-flags { serial-number: serial-number }) err-not-found))
    )
    (asserts! (is-eq tx-sender contract-owner) err-unauthorized)
    (ok (map-set suspicious-flags
      { serial-number: serial-number }
      (merge flag-record { investigated: true })
    ))
  )
)

;; read only functions

;; Get drug product information
(define-read-only (get-product-info (serial-number (string-ascii 64)))
  (map-get? drug-products { serial-number: serial-number })
)

;; Get custody transfer by ID
(define-read-only (get-transfer (serial-number (string-ascii 64)) (transfer-id uint))
  (map-get? custody-transfers { serial-number: serial-number, transfer-id: transfer-id })
)

;; Get dispensing record
(define-read-only (get-dispensing-record (serial-number (string-ascii 64)))
  (map-get? dispensing-records { serial-number: serial-number })
)

;; Get suspicious flag
(define-read-only (get-flag (serial-number (string-ascii 64)))
  (map-get? suspicious-flags { serial-number: serial-number })
)

;; Get transfer count
(define-read-only (get-transfer-count (serial-number (string-ascii 64)))
  (default-to { count: u0 } (map-get? transfer-counters { serial-number: serial-number }))
)

;; Check if manufacturer is authorized
(define-read-only (is-authorized-manufacturer (manufacturer principal))
  (default-to { approved: false, name: "" } (map-get? authorized-manufacturers { manufacturer: manufacturer }))
)

;; Check if pharmacy is authorized
(define-read-only (is-authorized-pharmacy (pharmacy principal))
  (default-to { approved: false, name: "", license: "" } (map-get? authorized-pharmacies { pharmacy: pharmacy }))
)

