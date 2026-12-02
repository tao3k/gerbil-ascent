;;; -*- Gerbil -*-
;;; SPDX-FileCopyrightText: 2026 tao3k team and Contributors
;;; SPDX-License-Identifier: Apache-2.0 AND LGPL-2.1-or-later

;;; One engine's physical indexes over live all/delta vectors. Metadata plans
;;; stay immutable; source admission and row/version publication stay in evaluate.
(import (only-in :std/iter for for/fold in-vector in-range)
        (only-in :std/list/list length<=n? length>=n?)
        (only-in :std/list/list-builder with-list-builder)
        :gerbil-ascent/core/relation-view
        (only-in :gerbil-ascent/core/index-publication
                 gerbil-ascent-index-rebuild! gerbil-ascent-index-extend!)
        (only-in :gerbil-ascent/table/index-sharing gerbil-ascent-index-sharing-layout
                 gerbil-ascent-shared-index-build gerbil-ascent-shared-index-extend!
                 gerbil-ascent-shared-index-rows)
        (only-in :gerbil-ascent/core/positive-plan gerbil-ascent-index-key
                 gerbil-ascent-index-key/terms gerbil-ascent-index-value positive-plan-cost-index! make-positive-prefix-cut
                 make-compiled-provider-packet)
        (only-in :gerbil-ascent/table/access gerbil-ascent-physical-index-build
                 gerbil-ascent-physical-index-extend! gerbil-ascent-physical-index-rows
                 gerbil-ascent-physical-index-single-rows gerbil-ascent-refill-cleared-index!
                 gerbil-ascent-source-scalar-index-write! gerbil-ascent-source-scalar-index-rows)
        (only-in :gerbil-ascent/table/provider gerbil-ascent-canonical-hash-index-provider?
                 gerbil-ascent-curried-index-provider?)
        (rename-in (only-in :gerbil-ascent/table/funs gerbil-ascent-index-key
                           gerbil-ascent-index-row-snapshot/arity
                           gerbil-ascent-index-row-vector/arity)
                   (gerbil-ascent-index-key row-key)))
(export row-indexes provider-row-witness gerbil-ascent-make-row-indexes row-indexes-rows row-indexes-old-rows row-indexes-publish-old-tail! row-indexes-visit-parts row-indexes-advance! row-indexes-plan-atoms! row-indexes-plan-rules! row-indexes-plan-actions! row-indexes-plan-positive-rules! row-indexes-prefix-cut
        gerbil-ascent-make-source-row-indexes row-indexes-recycle-source!
        source-row-indexes-bind!)

(defstruct row-indexes (rows advance! plan! visit-parts old-rows prefix-cut publish-old-tail! recycle-source!))
(defstruct (source-row-indexes row-indexes) (bind!) final: #t)
(defstruct prefix-cut-entry (all-version delta-version cut) final: #t)

;;; Public metadata adapters feed one synchronous, owner-controlled collector.
;;; Physical state admission precedes traversal; unused metadata stays borrowed.
;; row-indexes-plan-atoms!
;; | doc m%
;;     Return the owner-bound atom registration procedure. Borrow immutable atom
;;     descriptors; detach retained requirement spines before publication.
;;
;;     # Examples
;;
;;     ```scheme
;;     ((row-indexes-plan-atoms! indexes) atoms)
;;     ```
;;   %
(def (row-indexes-plan-atoms! (indexes : row-indexes)) => :procedure
  (lambda (atoms)
    ((row-indexes-plan! indexes) (lambda (accept!) (for-each accept! atoms)))))

(def (visit-action-atoms! (actions : :list) (accept! : :procedure))
  (for-each (lambda (action)
              (let (atom (vector-ref action 0))
                (when (vector? atom) (accept! atom)))) actions))

;;; Sharing consumes relation/column requirements, not expression identities.
;;; Keep the first representative in source order; terms remain unevaluated.
(def (collect-sharing-atoms (visit! : :procedure) (providers : :vector))
  (let (seen (make-vector (vector-length providers) #f))
    (with-list-builder (collect!)
      (def (accept! atom)
        (let ((index (vector-ref atom 0)) (columns (vector-ref atom 2)))
          (when (and (gerbil-ascent-curried-index-provider? (vector-ref providers index))
                     (pair? columns))
            (let (table (or (vector-ref seen index)
                           (let (fresh (make-hash-table))
                             (vector-set! seen index fresh) fresh)))
              (unless (hash-get table columns)
                (hash-put! table columns #t)
                (collect! atom))))))
      (visit! accept!))))

;;; Custom indexes may overselect candidates, but each must still represent
;;; a complete relation tuple. Check the whole batch before term callbacks.
;;; Traversal is bounded by admitted arity, including improper/cyclic rows.
;;; One value-keyed admission per equal row class; transient packet counts
;;; use this version-owned member identity instead of rehashing wide rows.
(defstruct provider-row-member (ordinal key occurrences) final: #t)
(defstruct provider-row-witness (members counts single-column packed-width) final: #t)

(def (checked-provider-rows rows (terms : :list) (witness :- provider-row-witness) key packed-consumer?)
  ;; Shape admission and spine detachment share one bounded traversal. The
  ;; entire packet still precedes membership, coverage and term callbacks.
  ;; The witness belongs to this physical entry's all/delta version.
  (let* ((packed-width (provider-row-witness-packed-width witness))
         (snapshot (if packed-width
                     (map (cut gerbil-ascent-index-row-vector/arity <> packed-width) rows)
                     (gerbil-ascent-index-row-snapshot/arity rows (length terms))))
         ;; Ordinals are fixnum hash lengths from this witness version.
         ;; The specialized constructor costs more on small packets.
         (seen (if (length<=n? snapshot 32)
                 (make-hash-table)
                 (make-hash-table-immediate)))
         (key (if (provider-row-witness-single-column witness) (car key) key))
         (matched 0) (occurrences 0))
    ;; Gerbil invokes the updater synchronously. Reuse it across this packet.
    (def (count-occurrence enumerated)
      (when (>= enumerated occurrences)
        (error "ASCENT index provider returned duplicate row"))
      (+ enumerated 1))
    (for-each
     (lambda (row)
       (let (member (hash-get (provider-row-witness-members witness) row))
         (unless member
           (error "ASCENT index provider returned foreign row"))
         ;; Initial source snapshots can contain equal row occurrences.
         ;; Reject only enumeration beyond this lane/version's admitted count.
         (set! occurrences (provider-row-member-occurrences member))
         (hash-update! seen (provider-row-member-ordinal member) count-occurrence 0)
         (when (equal? (provider-row-member-key member) key) (set! matched (+ matched 1)))))
     snapshot)
    ;; Represented occurrences cover this key iff their count equals the
    ;; snapshot's key count. No second key-expression evaluation.
    (unless (= matched (or (hash-get (provider-row-witness-counts witness) key) 0))
      (error "ASCENT index provider omitted matching rows"))
    (cond
     ((not packed-width) snapshot)
     (packed-consumer? (make-compiled-provider-packet snapshot))
     (else (map vector->list snapshot)))))

;;; Extend the same value classes only after source admission. Their identity
;;; stays stable for the physical version; packet-local counters never escape.
(def (extend-provider-row-witness! (witness :- provider-row-witness) (rows : :list) (columns : :list)) => provider-row-witness
  (let ((members (provider-row-witness-members witness))
        (counts (provider-row-witness-counts witness))
        (column (provider-row-witness-single-column witness))
        (packed-width (provider-row-witness-packed-width witness)))
    (for-each
     (lambda (row)
       (let* ((row-id (if packed-width (list->vector row) row))
              (member (or (hash-get members row-id)
                         (let (fresh (make-provider-row-member
                                      (hash-length members)
                                      (if column (list-ref row column) (row-key row columns))
                                      0))
                           (hash-put! members row-id fresh) fresh)))
              (key (provider-row-member-key member)))
         (provider-row-member-occurrences-set! member
           (+ 1 (provider-row-member-occurrences member)))
         (hash-update! counts key 1+ 0))) rows))
  witness)

;;; Pack only when the initial literal lookup must cover the entire source
;;; cut. This bounds the extra witness vectors by the returned packet. A
;;; selective lookup would pay to encode every source row for few results.
(def (provider-packed-width (rows : :list) (columns : :list) (atom : :vector))
  (match (vector-ref atom 4)
    ([['literal . key]]
     (and (fixnum? key)
          (let (terms (vector-ref atom 1))
            (and (length>=n? terms 32)
                 (let (column (car columns))
                   (and (andmap (lambda (row) (eq? (list-ref row column) key)) rows)
                        (length terms)))))))
    (else #f)))

(def (build-provider-row-witness (rows : :list) (columns : :list) packed-width) => provider-row-witness
  (let (members (if (and packed-width (length>=n? rows 4096))
                  (make-hash-table size: 2048)
                  (make-hash-table)))
    (extend-provider-row-witness!
     (make-provider-row-witness members (make-hash-table)
                               (and (null? (cdr columns)) (car columns))
                               packed-width)
     rows columns)))

;;; Index ownership includes discovery of the logical lookup requirements.
;;; The three execution owners supply admitted metadata, never row snapshots
;;; or evaluated key expressions, and retain their own independent roots.
;; row-indexes-plan-rules!
;; | doc m%
;;     Register logical atoms in original rule and clause order. Negative and
;;     aggregate lookup requirements retain their admitted atom metadata.
;;
;;     # Examples
;;
;;     ```scheme
;;     (row-indexes-plan-rules! indexes rule-plans)
;;     ;; => registers engine-owned logical lookup requirements
;;     ```
;;   %
(def (row-indexes-plan-rules! (indexes : row-indexes) (rules : :list) (small-exact? #f) (empty-reuse? #f))
  ((row-indexes-plan! indexes)
   (lambda (accept!)
     (for-each (lambda (rule)
                 (for-each (lambda (clause)
                             (when (memq (vector-ref clause 0) '(atom negation aggregate))
                               (accept! (vector-ref clause 1))))
                           (vector-ref rule 1))) rules)) small-exact? empty-reuse?))

;; row-indexes-plan-actions!
;; | doc m%
;;     Register immutable compiled lookup atoms for a private worker. Do not
;;     evaluate callbacks, reorder actions or share the worker's physical roots.
;;
;;     # Examples
;;
;;     ```scheme
;;     (row-indexes-plan-actions! indexes actions)
;;     ;; => registers worker-owned compiled lookup requirements
;;     ```
;;   %
(def (row-indexes-plan-actions! (indexes : row-indexes) (actions : :list))
  ((row-indexes-plan! indexes) (cut visit-action-atoms! actions <>)))

;;; SCC rule wrappers share admitted bodies; never flatten their action lists.
;; row-indexes-plan-positive-rules!
;; | doc m%
;;     Register lookup requirements from admitted SCC rule wrappers in rule and
;;     action order. The index owner decides whether collection is needed.
;;
;;     # Examples
;;
;;     ```scheme
;;     (row-indexes-plan-positive-rules! indexes component-rules)
;;     ```
;;   %
(def (row-indexes-plan-positive-rules! (indexes : row-indexes) (rules : :list))
  ((row-indexes-plan! indexes)
   (lambda (accept!)
     (for-each (lambda (rule)
                 (visit-action-atoms! (vector-ref (vector-ref rule 0) 1) accept!)) rules))))

;;; Stable entries belong to one engine. Column tables share them across
;;; equivalent atoms; identity tables only shortcut that structural resolution.
(def empty-row-indexes
  ;; No rule can read this immutable owner; source transactions need no cache
  ;; advancement. Reject accidental consumers instead of silently scanning.
  (make-row-indexes
   (lambda (atom environment use-delta? slot-terms)
     (error "ASCENT empty index owner has no lookup consumer"))
   (lambda (index rows (reverse-order? #f)) (void))
   (lambda (visit! (small-exact? #f) (empty-reuse? #f))
     (visit! (lambda (_) (error "ASCENT empty index owner has lookup requirements"))))
   #f #f (lambda (_) (error "empty index owner has no prefix cut"))
   (lambda (_index _rows) (error "empty index owner cannot publish an old tail")) #f))

(defstruct physical-index-entry (version lookup shared? witness))
(defstruct (source-index-entry physical-index-entry) (prior-keys) final: #t)
(defstruct (empty-bucket-entry physical-index-entry) (empty-version empty-key) final: #t)
(defstruct atom-index-view (entry permutation) final: #t)
(defstruct old-tail-cut (all-version delta-version rows) final: #t)

;; gerbil-ascent-make-row-indexes
;;   | doc m%
;;       Own all/delta physical caches for one engine. The engine updates the
;;       supplied row, size and version vectors; indexes extend only admitted rows.
;;
;;       # Examples
;;
;;       ```scheme
;;       (gerbil-ascent-make-row-indexes all delta all-size delta-size all-version delta-version providers)
;;       ;; => engine-local lookup and incremental extension procedures
;;       ```
;;     %
(def (gerbil-ascent-make-row-indexes (all : :vector) (delta : :vector)
                                     (all-size : :vector) (delta-size : :vector)
                                     (all-version : :vector) (delta-version : :vector)
                                     (index-providers : :vector) (required? #t))
  (if required?
    (make-required-row-indexes all delta all-size delta-size all-version delta-version index-providers #f)
    empty-row-indexes))

;; gerbil-ascent-make-source-row-indexes
;; | doc m%
;;     Own exactly one total lane for a single-worker Session. The owner may
;;     recycle its private canonical table storage after all workers join.
;;
;;     # Examples
;;
;;     ```scheme
;;     (gerbil-ascent-make-source-row-indexes total sizes versions provider)
;;     ;; => a native indexed reader with a cleared-table replay operation
;;     ```
;;   %
(def (gerbil-ascent-make-source-row-indexes (total : :vector) (sizes : :vector) (version : :vector) provider) => row-indexes
  (make-required-row-indexes total (vector []) sizes '#(0) version '#(0)
    (vector provider) #t))

;;; Boundary: Each engine owns the mutable cache cells created here.
;;; Invariant: Failed publication revokes versions before another reader can reuse an entry.
(def (make-required-row-indexes (all : :vector) (delta : :vector)
                                (all-size : :vector) (delta-size : :vector)
                                (all-version : :vector) (delta-version : :vector)
                                (index-providers : :vector) recycle-source?) => row-indexes
  ;; Allocate a physical lane only on demand. The ordinary route retains its
  ;; scan threshold; qualified pure plans may reuse exact bound-key indexes
  ;; below that threshold, through the same versioned entries.
  (let ((all-indexes #f) (delta-indexes #f)
        (all-atoms #f) (delta-atoms #f)
        (layouts (make-vector (vector-length all) #f)) (planned-atoms #f)
        (sharing? (for/fold (found? #f) (provider (in-vector index-providers))
                    (or found? (gerbil-ascent-curried-index-provider? provider))))
        (ordered-all #f) (ordered-delta #f)
        (prefix-owner (list 'ascent-prefix-index-owner)) (prefix-cuts #f)
        (delta-members #f) (old-tails #f) (exact-small? #f) (reuse-empty? #f))
      ;; One empty bucket certificate per existing entry, never a prefix-failure
      ;; table. Entry ownership separates all/delta lanes and column layouts.
      ;; The physical lookup has already rebuilt/extended to this version.
      (def (single-rows entry lookup value version)
        (def (probe)
          (positive-plan-cost-index! 'probe)
          (if (and recycle-source? (source-index-entry? entry))
            (gerbil-ascent-source-scalar-index-rows lookup value)
            (gerbil-ascent-physical-index-single-rows lookup value)))
        (if (not reuse-empty?) (probe)
          (begin
            (positive-plan-cost-index! 'empty-test)
            (if (and (empty-bucket-entry-empty-version entry)
                     (begin (positive-plan-cost-index! 'empty-version)
                            (= (empty-bucket-entry-empty-version entry) version))
                     (begin (positive-plan-cost-index! 'empty-key)
                            (equal? (empty-bucket-entry-empty-key entry) value)))
              (begin (positive-plan-cost-index! 'empty-hit) [])
              (let (rows (probe))
                (when (null? rows)
                  (positive-plan-cost-index! 'empty-write)
                  (positive-plan-cost-index! 'empty-store)
                  (empty-bucket-entry-empty-key-set! entry value)
                  ;; Publish only after a complete canonical empty return.
                  (positive-plan-cost-index! 'empty-store)
                  (empty-bucket-entry-empty-version-set! entry version))
                rows)))))
      ;; Readers on the same two versions share the immutable stamp. A version
      ;; change publishes a new stamp without mutating the one held by a lane.
      (def (prefix-cut index)
        (unless prefix-cuts (set! prefix-cuts (make-vector (vector-length all) #f)))
        (let ((total (vector-ref all-version index))
              (fresh (vector-ref delta-version index))
              (cached (vector-ref prefix-cuts index)))
          (if (and cached
                   (= (prefix-cut-entry-all-version cached) total)
                   (= (prefix-cut-entry-delta-version cached) fresh))
            (prefix-cut-entry-cut cached)
            (let (cut (make-positive-prefix-cut prefix-owner (cons total fresh)))
              (vector-set! prefix-cuts index (make-prefix-cut-entry total fresh cut))
              cut))))
      ;; Only a scalar Set commit publishes this suffix. Its fresh rows were
      ;; absent from the previous all membership and were prepended to it.
      (def (publish-old-tail! index rows)
        (unless old-tails (set! old-tails (make-vector (vector-length all) #f)))
        (let ((total (vector-ref all-version index))
              (fresh (vector-ref delta-version index)))
          (cond
           ((vector-ref old-tails index)
            => (lambda (cut)
                 (old-tail-cut-all-version-set! cut total)
                 (old-tail-cut-delta-version-set! cut fresh)
                 (old-tail-cut-rows-set! cut rows)))
           (else
            (vector-set! old-tails index (make-old-tail-cut total fresh rows))))))
      (def (published-old-tail index)
        (and old-tails
             (let (cut (vector-ref old-tails index))
               (and cut
                    (= (old-tail-cut-all-version cut) (vector-ref all-version index))
                    (= (old-tail-cut-delta-version cut) (vector-ref delta-version index))
                    (old-tail-cut-rows cut)))))
      ;; Only admitted pure Set rules use this lane. The first fresh occurrence
      ;; owns a witness: prefix reads exclude delta, suffix reads remain total.
      ;; Cache exact membership by the owner's delta version, never by row count.
      ;; Rejected candidates and membership construction still checkpoint.
      (def (old-rows atom environment slot-terms checkpoint!)
        (let (index (vector-ref atom 0))
          (cond
            ((zero? (vector-ref delta-size index))
             (indexed-rows atom environment #f slot-terms))
            ((= (vector-ref all-size index) (vector-ref delta-size index)) [])
            ((and (not checkpoint!) (null? (vector-ref atom 2))
                  (published-old-tail index))
             => (lambda (rows) (positive-plan-cost-index! 'old-tail) rows))
            (else
              (let* ((fresh (vector-ref delta index))
                     (version (vector-ref delta-version index))
                     (prior (and delta-members (vector-ref delta-members index)))
                     (present?
                      (cond
                        ((relation-view? fresh) (lambda (row) (gerbil-ascent-view-contains? fresh row)))
                        ((null? fresh) (lambda (_) #f))
                        (else
                         (let (members
                               (if (and prior (= (car prior) version)) (cdr prior)
                                 (let (table (make-hash-table))
                                   (positive-plan-cost-index! 'membership fresh)
                                   (for-each (lambda (row)
                                               (when checkpoint! (checkpoint!))
                                               (hash-put! table row #t)) fresh)
                                   (unless delta-members (set! delta-members (make-vector (vector-length all) #f)))
                                   (vector-set! delta-members index (cons version table)) table)))
                           (lambda (row) (hash-get members row)))))))
                (with-list-builder (collect!)
                  (gerbil-ascent-for-each-row
                   (lambda (row)
                     (when checkpoint! (checkpoint!))
                     (unless (present? row) (collect! row)))
                   (indexed-rows atom environment #f slot-terms))))))))
      (def (ordered-cut captured index use-delta?)
        (let* ((cache (if use-delta?
                        (or ordered-delta (let (v (make-vector (vector-length all) #f))
                                            (set! ordered-delta v) v))
                        (or ordered-all (let (v (make-vector (vector-length all) #f))
                                          (set! ordered-all v) v))))
               (prior (vector-ref cache index)))
          (if (and prior (eq? (car prior) captured)) (cdr prior)
            ;; Public export is chronological; legacy evaluator roots are
            ;; prepended lists, so internal callback traversal is its reverse.
            ;; Bound delta exports already carry legacy pending-list order;
            ;; total exports carry public chronological order.
            (let (rows (if (eq? (relation-view-lane captured) 'delta)
                         (gerbil-ascent-view-rows captured)
                         (reverse (gerbil-ascent-view-rows captured))))
              (vector-set! cache index (cons captured rows)) rows))))
      (def (plan! visit! (small-exact? #f) (empty-reuse? #f))
        (when (or all-indexes delta-indexes) (error "cannot replan a live physical index"))
        (when small-exact? (set! exact-small? #t))
        (when empty-reuse? (set! reuse-empty? #t))
        ;; Exact canonical indexes need no sharing-layout traversal. An
        ;; explicit curried receiver collects requirements for its first lookup.
        ;; Complete a fresh owned spine before replacing earlier requirements.
        ;; Providers that do not share chains need no metadata traversal.
        (let (fresh (and sharing? (collect-sharing-atoms visit! index-providers)))
          (set! planned-atoms (and (pair? fresh) fresh))))
      (def (ensure-layouts!)
        (when planned-atoms
          (let ((requirements (make-vector (vector-length all) []))
                (fresh (make-vector (vector-length all) #f)))
            (for-each
             (lambda (atom)
               (let ((i (vector-ref atom 0)) (columns (vector-ref atom 2)))
                 (when (and (gerbil-ascent-curried-index-provider? (vector-ref index-providers i))
                            (= (length columns) (hash-length (let (seen (make-hash-table-eq))
                              (for-each (lambda (c) (hash-put! seen c #t)) columns) seen))))
                   (vector-set! requirements i (cons columns (vector-ref requirements i)))))) planned-atoms)
            (for (i (in-range (vector-length all)))
              (let (columns (vector-ref requirements i))
                (when (pair? columns)
                  (let (layout (gerbil-ascent-index-sharing-layout columns))
                    (vector-set! fresh i (and (> (hash-length layout) 0) layout))))))
            ;; Metadata publication follows successful complete planning.
            (set! layouts fresh) (set! planned-atoms #f))))
      (def (visit-parts atom environment use-delta? slot-terms consume)
        (let (captured (vector-ref (if use-delta? delta all) (vector-ref atom 0)))
          (and (gerbil-ascent-admitted-row-parts? captured)
            (gerbil-ascent-canonical-hash-index-provider? (vector-ref index-providers (vector-ref atom 0)))
            (begin
              ((if slot-terms gerbil-ascent-visit-admitted-view-parts! gerbil-ascent-visit-view-parts!) captured (vector-ref atom 2)
                (if slot-terms
                  (gerbil-ascent-index-key (vector-ref atom 1) (vector-ref atom 2) environment slot-terms)
                  (gerbil-ascent-index-key/terms (vector-ref atom 4) environment)) consume)
              #t))))
      ;; Keep physical admission shared with ordinary indexed reads. The
      ;; retained source path resolves this only on the atom's first probe.
      (defrule (with-index (entry lookup provider permutation version)
                          atom rows index columns use-delta? packed-consumer? body ...)
        (begin
          (ensure-layouts!)
          (let* ((identities
                    (if use-delta?
                      (or delta-atoms
                          (let (fresh (make-hash-table-eq))
                            (set! delta-atoms fresh) fresh))
                      (or all-atoms
                          (let (fresh (make-hash-table-eq))
                            (set! all-atoms fresh) fresh))))
                   (version (vector-ref
                             (if use-delta? delta-version all-version) index))
                   (view
                    (or (hash-get identities atom)
                        (let* ((layout (vector-ref layouts index))
                               (permutation (and layout (hash-get layout (list-sort < columns))))
                               (physical-columns (or permutation columns))
                               (caches
                                (if use-delta?
                                  (or delta-indexes
                                      (let (fresh (make-vector (vector-length delta) #f))
                                        (set! delta-indexes fresh) fresh))
                                  (or all-indexes
                                      (let (fresh (make-vector (vector-length all) #f))
                                        (set! all-indexes fresh) fresh))))
                               (cache
                                (or (vector-ref caches index)
                                    (let (fresh (make-hash-table))
                                      (vector-set! caches index fresh) fresh)))
                               (shared (hash-get cache physical-columns))
                               (resolved
                                (or shared
                                    (let (fresh (cond
                                                  (reuse-empty?
                                                   (positive-plan-cost-index! 'empty-entry)
                                                   (make-empty-bucket-entry #f #f (and permutation #t) #f #f #f))
                                                  ((and recycle-source? (not use-delta?))
                                                   (make-source-index-entry #f #f #f #f #f))
                                                  (else (make-physical-index-entry #f #f (and permutation #t) #f))))
                                      (hash-put! cache physical-columns fresh) fresh))))
                          (let (view (make-atom-index-view resolved permutation))
                            (hash-put! identities atom view)
                            view))))
                   (entry (atom-index-view-entry view))
                   (permutation (atom-index-view-permutation view))
                   (provider (vector-ref index-providers index))
                   (lookup
                    (if (and (physical-index-entry-version entry)
                             (= (physical-index-entry-version entry) version))
                      (physical-index-entry-lookup entry)
                      (begin
                       (positive-plan-cost-index! 'build rows)
                       (gerbil-ascent-index-rebuild! entry version
                        (and (not permutation)
                             (not (gerbil-ascent-canonical-hash-index-provider? provider))
                             (build-provider-row-witness rows columns
                               (and packed-consumer? (provider-packed-width rows columns atom))))
                        (cond
                         (permutation (gerbil-ascent-shared-index-build rows permutation))
                         ((and recycle-source? (source-index-entry? entry))
                          (let* ((prior-keys (source-index-entry-prior-keys entry))
                                 (built
                                  (cond
                                   ((null? (cdr columns))
                                    (gerbil-ascent-source-scalar-index-write!
                                     (if prior-keys (physical-index-entry-lookup entry) (make-hash-table))
                                     rows (car columns) #t prior-keys))
                                   (prior-keys
                                    (gerbil-ascent-refill-cleared-index!
                                     (physical-index-entry-lookup entry) rows columns prior-keys))
                                   (else (gerbil-ascent-physical-index-build provider rows columns)))))
                            (source-index-entry-prior-keys-set! entry #f)
                            built))
                         (else (gerbil-ascent-physical-index-build provider rows columns)))
                        ;; Publish the current version after success. Recycled
                        ;; source entries have already revoked their old version.
                        physical-index-entry-lookup-set!
                        physical-index-entry-witness-set!
                        physical-index-entry-version-set!)))))
            body ...)))
      (def (bind-source! atom)
        (let ((columns (vector-ref atom 2)) (rows (vector-ref all 0)))
          (and (pair? columns) (null? (cdr columns))
               (not (relation-view? rows))
               (>= (vector-ref all-size 0) 32)
               (gerbil-ascent-canonical-hash-index-provider? (vector-ref index-providers 0))
               (with-index (entry lookup _provider _permutation version)
                 atom rows 0 columns #f #f
                 ;; Terms and frames come from the current action. Only
                 ;; the immutable key descriptor and physical lane are held.
                 (let (term (car (vector-ref atom 4)))
                   (lambda (frame terms)
                     (single-rows entry lookup
                       (gerbil-ascent-index-value term frame (and terms (car terms)))
                       version)))))))
      (def (indexed-rows atom environment use-delta? slot-terms
                           (ordered? #f) (packed-consumer? #f) (index (vector-ref atom 0)))
        (let* ((columns (vector-ref atom 2))
               (captured (vector-ref (if use-delta? delta all) index))
               ;; Observable callbacks and aggregators use the legacy list/index
               ;; ordering. Pure plans retain the descriptor access path.
               (rows (if (and ordered? (relation-view? captured))
                       (ordered-cut captured index use-delta?) captured)))
          (if (relation-view? rows)
            (gerbil-ascent-view-select rows columns
              (if slot-terms
                (gerbil-ascent-index-key (vector-ref atom 1) columns environment slot-terms)
                (gerbil-ascent-index-key/terms (vector-ref atom 4) environment)))
          (if (or (null? columns)
                  (zero? (vector-ref (if use-delta? delta-size all-size) index))
                  (and (not exact-small?)
                       (< (vector-ref (if use-delta? delta-size all-size) index) 32)))
            rows
            (with-index (entry lookup provider permutation version)
              atom rows index columns use-delta? packed-consumer?
              ;; Only this trusted representation consumes a scalar. Custom
              ;; receivers retain list keys, callbacks and their lookup order.
              (if (and (not permutation) (gerbil-ascent-canonical-hash-index-provider? provider)
                       (null? (cdr columns)))
                (single-rows entry lookup (gerbil-ascent-index-value
                         (car (vector-ref atom 4)) environment
                         (and slot-terms (car slot-terms))) version)
                (let (key (begin
                           (positive-plan-cost-index! 'probe)
                           (if slot-terms
                            (gerbil-ascent-index-key
                             (vector-ref atom 1) columns environment slot-terms)
                            (gerbil-ascent-index-key/terms
                             (vector-ref atom 4) environment))))
                  (if permutation
                    (gerbil-ascent-shared-index-rows lookup columns key)
                    (if (gerbil-ascent-canonical-hash-index-provider? provider)
                      (gerbil-ascent-physical-index-rows provider lookup key)
                      ;; Open reads may mutate private state before raising or
                      ;; returning a rejected packet. Revoke the shared entry
                      ;; so every alias rebuilds from committed rows on retry.
                      (with-catch
                       (lambda (failure)
                         (physical-index-entry-version-set! entry #f)
                         (raise failure))
                       (lambda ()
                         (checked-provider-rows
                          (gerbil-ascent-physical-index-rows provider lookup key)
                          (vector-ref atom 1)
                          (physical-index-entry-witness entry) key packed-consumer?))))))))))))
      (def (advance-all-indexes! index new-rows (reverse-order? #f))
        (let (cache (and all-indexes (vector-ref all-indexes index)))
          (when (and cache (pair? new-rows))
            (let ((rows (if reverse-order? (reverse new-rows) new-rows))
                  (version (vector-ref all-version index))
                  (provider (vector-ref index-providers index)))
              (hash-for-each
               (lambda (columns entry)
                 (when (and (physical-index-entry-version entry)
                            (= (physical-index-entry-version entry) version))
                   ;; A provider may mutate its lookup before raising. Revoke
                   ;; the old version before dispatch so failure forces rebuild
                   ;; from still-committed rows on the next read.
                   (positive-plan-cost-index! 'extend rows)
                   (gerbil-ascent-index-extend! entry (+ version 1)
                     (cond
                      ((physical-index-entry-shared? entry)
                       (gerbil-ascent-shared-index-extend! (physical-index-entry-lookup entry) rows))
                      ((and recycle-source? (source-index-entry? entry) (null? (cdr columns)))
                       (gerbil-ascent-source-scalar-index-write!
                        (physical-index-entry-lookup entry) rows (car columns)))
                      (else
                       (gerbil-ascent-physical-index-extend!
                        provider (physical-index-entry-lookup entry) rows columns)))
                     (when (physical-index-entry-witness entry)
                       (extend-provider-row-witness!
                        (physical-index-entry-witness entry) rows columns))
                     physical-index-entry-lookup-set!
                     physical-index-entry-version-set!)))
               cache)))))
    ;; This owner has exactly one source lane. Revoke all physical columns
    ;; before clearing; a column that the new traversal skips drops its rows too.
    (def (recycle-source!)
      (let (cache (and all-indexes (vector-ref all-indexes 0)))
        (when cache
          (hash-for-each
           (lambda (_columns entry)
             (if (physical-index-entry-version entry)
               (let (lookup (physical-index-entry-lookup entry))
                 (physical-index-entry-version-set! entry #f)
                 (source-index-entry-prior-keys-set! entry (hash-length lookup))
                 (hash-clear! lookup))
               ;; Release an empty table already skipped by the previous cut.
               (begin
                 (source-index-entry-prior-keys-set! entry #f)
                 (physical-index-entry-lookup-set! entry #f))))
           cache))))
    (if recycle-source?
      (make-source-row-indexes indexed-rows advance-all-indexes! plan! visit-parts old-rows
        prefix-cut publish-old-tail! recycle-source! bind-source!)
      (make-row-indexes indexed-rows advance-all-indexes! plan! visit-parts old-rows
        prefix-cut publish-old-tail! #f))))
