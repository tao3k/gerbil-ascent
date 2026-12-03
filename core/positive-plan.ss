;;; -*- Gerbil -*-
;;; SPDX-FileCopyrightText: 2026 tao3k team and Contributors
;;; SPDX-License-Identifier: Apache-2.0 AND LGPL-2.1-or-later

;;; Private positive-rule execution plans. Plans are immutable and shared;
;;; each engine owns its variable frames, including nested/concurrent solves.
(import (only-in "positive-lowering.ss" gerbil-ascent-positive-plan
                 gerbil-ascent-compile-positive-plan gerbil-ascent-positive-plan-with-outputs
                 gerbil-ascent-pure-positive-plan? match-row! match-vector-row! vector-match-width match-parts! term-value)
        (only-in :gerbil-ascent/table/access gerbil-ascent-physical-index-build
                 gerbil-ascent-physical-index-single-rows)
        (only-in :gerbil-ascent/table/provider gerbil-ascent-hash-index-provider)
        (only-in "ordered-call.ss" dispatch-ordered-call)
        (only-in "positive-certificate.ss" gerbil-ascent-positive-certificate?)
        (only-in "execution-policy.ss" gerbil-ascent-old-lane gerbil-ascent-delta-lane)
        (only-in "relation-view.ss" relation-view? gerbil-ascent-for-each-row
                 gerbil-ascent-row-parts? gerbil-ascent-for-each-row-parts)
        (only-in "expression-plan.ss" gerbil-ascent-compile-frame-call gerbil-ascent-compile-frame-sequence
                 gerbil-ascent-compile-input-guard)
        (only-in "rule-bindings.ss" gerbil-ascent-expression-value gerbil-ascent-head-row gerbil-ascent-call-with-bindings))
(export native-plan-cost static-prefix-cache static-prefix-entry prefix-lane native-prefix-state gerbil-ascent-prepare-rule-activations gerbil-ascent-positive-plan gerbil-ascent-compile-positive-plan gerbil-ascent-run-positive-plan!
        gerbil-ascent-positive-plan-with-outputs gerbil-ascent-pure-positive-plan?
        make-compiled-provider-packet
        make-positive-prefix-state make-positive-prefix-cut current-positive-prefix-budget
        positive-prefix-state-used positive-prefix-state-node-count
        gerbil-ascent-index-key gerbil-ascent-index-key/terms
        gerbil-ascent-index-value gerbil-ascent-emit-heads!
        make-positive-plan-cost positive-plan-cost-snapshot positive-plan-cost-visits
        call-with-positive-plan-cost current-positive-plan-cost
        current-retained-positive-plan-cost
        make-bounded-static-prefix-cache static-prefix-cache-sources
        current-static-prefix-cache current-static-prefix-relation? current-static-prefix-single-delta
        positive-plan-cost-admit! positive-plan-cost-begin! positive-plan-cost-index!)

;;; Diagnostic ownership is one fresh serial solve over canonical pure Set
;;; rules. Never share this mutable collector between engines or revisions.
;;; Prefix observations count repeated successful visits, not avoidable work:
;;; a new suffix can legitimately revisit an unchanged prefix.
;;; The index owner has admitted the complete detached packet before it reaches
;;; this consumer. Packed rows are never published as provider or result rows.
(defstruct compiled-provider-packet (rows) final: #t)

(defstruct native-plan-cost (counts prefixes started? visits) final: #t)
(def (make-positive-plan-cost (record-prefixes? #t) (record-visits? #f))
  (make-native-plan-cost (make-vector 36 0)
                        (and record-prefixes? (make-hash-table)) #f (and record-visits? [])))
;;; Diagnostic values are detached on read; no callback observes a live frame.
(def (positive-plan-cost-visits cost)
  (unless (native-plan-cost? cost) (error "invalid native visit snapshot"))
  (using (cost :- native-plan-cost)
    (def (copy value)
      (cond ((pair? value) (cons (copy (car value)) (copy (cdr value))))
            ((vector? value) (list->vector (map copy (vector->list value))))
            (else value)))
    (alet (visits cost.visits) (map copy (reverse visits)))))
(def (positive-plan-cost-begin! cost)
  (when cost
    (using (cost : native-plan-cost)
      (when cost.started?
        (error "native plan cost collector already belongs to a solve"))
      (set! cost.started? #t))))
(def current-positive-plan-cost (make-parameter #f))
;; The private retained choice measurement aggregates matcher events across
;; successive completed cuts. Fresh-solve admission remains separate.
(def current-retained-positive-plan-cost (make-parameter #f))
(defstruct static-prefix-cache (sources entries remaining) final: #t)
(defstruct static-prefix-entry (rows slots records charge) final: #t)
(def current-static-prefix-cache (make-parameter #f))
(def current-static-prefix-relation? (make-parameter #f))
;; The engine supplies a fresh row only when the static prefix has no
;; delta and the second relation has one explicit delta row.
(def current-static-prefix-single-delta (make-parameter #f))
(defstruct static-prefix-bucket (rows index charge) final: #t)

(def (make-bounded-static-prefix-cache sources (budget : :integer)) => static-prefix-cache
  (make-static-prefix-cache sources (make-hash-table-eq) budget))
(def (call-with-positive-plan-cost cost thunk)
  (unless (and (native-plan-cost? cost) (procedure? thunk))
    (error "invalid native positive-plan cost collector"))
  (using ((cost :- native-plan-cost) (thunk :- :procedure))
    (parameterize ((current-positive-plan-cost cost)) (thunk))))
(def (cost-add! cost index (amount 1))
  (when cost
    (using ((cost :- native-plan-cost) (index :- :fixnum) (amount :- :fixnum))
      (let (counts cost.counts)
        (vector-set! counts index (+ amount (vector-ref counts index)))))))
(def (positive-plan-cost-admit! cost) (cost-add! cost 4))
(def (positive-plan-cost-index! kind (rows []))
  (alet (cost (current-positive-plan-cost))
    (case kind
      ((build)
       (cost-add! cost 14 (length rows))
       (cost-add! cost 31))
      ((extend) (cost-add! cost 15 (length rows)))
      ((probe) (cost-add! cost 16))
      ((membership) (cost-add! cost 17 (length rows)))
      ((old-tail) (cost-add! cost 30))
      ((empty-test) (cost-add! cost 18))
      ((empty-key) (cost-add! cost 19))
      ((empty-hit) (cost-add! cost 20))
      ((empty-write) (cost-add! cost 21))
      ((empty-entry) (cost-add! cost 22))
      ((empty-version) (cost-add! cost 23))
      ((empty-store) (cost-add! cost 24))
      (else (error "invalid native index cost event" kind)))))
(def (positive-plan-cost-snapshot cost)
  (unless (native-plan-cost? cost) (error "invalid native cost snapshot"))
  (using (cost :- native-plan-cost)
    (map (lambda (name index)
           (cons name (if (and (<= 5 index 13) (not cost.prefixes))
                        #f (vector-ref cost.counts index))))
         '(candidate-rows partial-matches complete-witnesses head-proposals
           admitted-rows repeated-prefixes repeated-candidate-visits
           same-plan-prefix-revisits cross-plan-prefix-revisits
           same-plan-candidate-revisits cross-plan-candidate-revisits
           repeated-complete-witnesses same-plan-complete-revisits cross-plan-complete-revisits
           index-build-input-rows index-extend-input-rows physical-index-probes old-membership-input-rows
           empty-cell-tests empty-key-comparisons empty-cell-hits empty-cell-writes empty-cell-entries
           empty-version-comparisons empty-field-stores
           prefix-state-tests prefix-build-input-rows prefix-slot-stores prefix-state-replays prefix-slot-restores old-tail-hits
           index-builds single-delta-probes single-delta-build-rows single-delta-prefix-visits
           single-delta-cut-rechecks)
         (iota 36))))
(def (cost-prefix! (cost :- native-plan-cost) (kind :- :symbol) (index :- :fixnum) (signature :- :list) (rows :- :list) owner)
  (alet (seen cost.prefixes)
    (let* ((key (list kind signature rows))
           (owners (hash-get seen key))
           (repeat (and owners (if (hash-get owners owner) 'same-plan 'cross-plan))))
      ;; Partition repeats by compiled plan identity, not by projected head.
      ;; A first visit from a different plan is a sharing candidate, not proof
      ;; that its suffix or its head/provenance work may be skipped.
      (when owners
        (cost-add! cost index)
        (cost-add! cost (+ (case kind ((partial) 7) ((candidate) 9) ((complete) 12))
                          (if (hash-get owners owner) 0 1))))
      (unless owners
        (set! owners (make-hash-table-eq))
        (hash-put! seen key owners))
      (hash-put! owners owner #t)
      repeat)))

(def (emit-parts-heads! heads frame emit-row! (cost #f))
  (using ((heads :- :list) (frame :- :vector) (emit-row! :- :procedure))
    (unless (null? heads)
      (let (head (car heads))
        (cost-add! cost 3)
        (emit-row! (vector-ref head 0)
          (if (> (vector-length head) 2) ((vector-ref head 2) frame)
              (map (lambda (term) (term-value term frame)) (vector-ref head 1)))))
      (emit-parts-heads! (cdr heads) frame emit-row! cost))))

;;; The engine supplies row/index access and the authoritative output admission
;;; function. This runner changes binding representation, not fact admission.
;; gerbil-ascent-run-positive-plan!
;;   | doc m%
;;       Execute one positive traversal using the engine-local reusable frame. The engine supplies index access and output admission.
;;
;;       # Examples
;;
;;       ```scheme
;;       (gerbil-ascent-run-positive-plan! plan frame -1 rows-access emit-row!)
;;       ;; => void after admitting the matching heads
;;       ```
;;     %
;;; A checked execution DAG is shared by plans inside one engine. Slot numbering
;;; is canonical by first occurrence; each plan is independently revalidated
;;; before its ordered prefix signatures are interned. No source-name equality.
(defstruct prefix-node (id action reads fresh uses) final: #t)
(defstruct prefix-lane (cut reader entries charged) final: #t)
(defstruct positive-prefix-cut (owner versions) final: #t)
(defstruct native-prefix-state (paths nodes lanes cut budget used) final: #t)
(def current-positive-prefix-budget
  (make-parameter 0 (lambda (value)
    (unless (and (exact-integer? value) (>= value 0))
      (error "invalid prefix retention budget" value)) value)))
(def (positive-prefix-state-used (state : native-prefix-state)) state.used)
(def (positive-prefix-state-node-count (state : native-prefix-state)) (vector-length state.nodes))

;;; A later occurrence of a variable introduced by this atom reads the local
;;; write. Only reads preceding a write to the same slot depend on the caller.
(def (prefix-incoming-slots (terms :- :list))
  (match terms
    ([] [])
    ([[kind . slot] . rest]
     (let (reads (prefix-incoming-slots rest))
       (case kind
         ((bound) (cons slot reads))
         ((fresh) (filter (lambda (read) (not (= read slot))) reads))
         (else reads))))))

(def (prefix-key (frame :- :vector) (reads :- :list))
  (match reads
    ([] [])
    ([slot] (vector-ref frame slot))
    (else (map (lambda (slot) (vector-ref frame slot)) reads))))

;;; Intentional raw data record: engine-private native-prefix-state fields hold membership and path lookup tables; they do not implement a public object protocol.
(def (make-positive-prefix-state plans cut budget) => native-prefix-state
  (unless (and (list? plans) (procedure? cut) (exact-integer? budget) (>= budget 0))
    (error "invalid prefix DAG construction"))
  (using ((plans :- :list) (cut :- :procedure) (budget :- :integer))
    (let ((paths (make-hash-table-eq)) (interned (make-hash-table)) (nodes []))
      (for-each (lambda (plan)
        (unless (and (gerbil-ascent-pure-positive-plan? plan)
                     (gerbil-ascent-positive-certificate?
                      (map (lambda (head) (vector-ref head 0)) (vector-ref plan 0))
                      (map (lambda (action) (vector 'atom (vector-ref action 0))) (vector-ref plan 1)) plan))
          (error "prefix DAG requires an independently checked positive plan"))
        (let ((parent -1) (depth 0) (path []))
          (for-each (lambda (action)
            (set! depth (+ depth 1))
            (let* ((atom (vector-ref action 0))
                   (terms (vector-ref action 1))
                   (key (list parent (vector-ref atom 0) terms
                              (vector-ref atom 2) (vector-ref action 2)))
                   (node (or (hash-get interned key)
                             (let* ((fresh (filter-map (lambda (term)
                                                        (and (eq? (car term) 'fresh) (cdr term))) terms))
                                    (node (make-prefix-node (length nodes) action
                                            (prefix-incoming-slots terms) fresh 0)))
                               (hash-put! interned key node) (set! nodes (cons node nodes)) node))))
              (prefix-node-uses-set! node (+ (prefix-node-uses node) (- (vector-ref plan 4) depth)))
              (set! parent (prefix-node-id node)) (set! path (cons node path)))) (vector-ref plan 1))
          (hash-put! paths plan (list->vector (reverse path))))) plans)
      (let (ordered (list->vector (reverse nodes)))
        (make-native-prefix-state paths ordered
          (vector-map (lambda (_) (make-prefix-lane #f #f (make-hash-table) 0)) ordered)
          cut budget 0)))))
;;; Logical retention units, not allocator bytes: an entry charges six fixed
;;; fields plus every incoming slot; each row charges its row reference, spine
;;; cell and newly written slots. Borrowed immutable scalar values are not copied.
(def (prefix-reserve! (state :- native-prefix-state) (lane :- prefix-lane) (units :- :integer)) => :boolean
  (if (<= (+ state.used units) state.budget)
    (begin (set! state.used (+ state.used units))
           (set! lane.charged (+ lane.charged units))
           #t)
    #f))
(def (prefix-release! (state :- native-prefix-state) (lane :- prefix-lane) (units :- :integer))
  (set! state.used (- state.used units))
  (set! lane.charged (- lane.charged units)))
(def (prefix-node-for state (plan :- :vector) (depth :- :fixnum))
  (and state
       (using (state :- native-prefix-state)
         (and (> state.budget 0)
              (vector-ref (hash-get state.paths plan) depth)))))

;; Both routes consume the same stable ordered prefix. The provider's
;; canonical one-column builder retains each bucket's input order.
(def (ordered-static-bucket! (cache :- static-prefix-cache) (actions :- :list) (rows :- :list) (column :- :fixnum) cost)
  (let (saved (hash-get cache.entries actions))
    (cond
     ((and saved (eq? rows (static-prefix-bucket-rows saved)))
      (static-prefix-bucket-index saved))
     ((and saved (begin (cost-add! cost 35)
                        (equal? rows (static-prefix-bucket-rows saved))))
      (static-prefix-bucket-rows-set! saved rows)
      (static-prefix-bucket-index saved))
     (else
      (let* ((count (length rows))
             ;; Own a row reference, bucket cell and possible key per row.
             (charge (+ 6 (* 3 count)))
             (space (+ cache.remaining (if saved (static-prefix-bucket-charge saved) 0))))
        (and (<= charge space)
             (let (index (gerbil-ascent-physical-index-build
                           gerbil-ascent-hash-index-provider rows (list column)))
               (cost-add! cost 33 count)
               (hash-put! cache.entries actions (make-static-prefix-bucket rows index charge))
               (set! cache.remaining (- space charge))
               index)))))))

;; The physical bucket has the same order as filtering the prefix list.
;; Restore exactly the slots written by the two original positive atoms.
(def (emit-static-delta-bucket! (cache :- static-prefix-cache) (actions :- :list) rows (column :- :fixnum) (frame :- :vector) (left :- :fixnum) (right :- :fixnum) (value :- :fixnum) (fresh :- :list) (heads :- :list) (emit-row! :- :procedure) cost) => :boolean
  (if (and (not (relation-view? rows))
           (alet (index (ordered-static-bucket! cache actions rows column cost))
             (cost-add! cost 32)
             (for-each
              (lambda (row)
                (cost-add! cost 34)
                (vector-set! frame left (car row))
                (vector-set! frame right (cadr row))
                (vector-set! frame value (cadr fresh))
                (emit-complete-heads! heads frame emit-row! cost [] [] #f))
              (gerbil-ascent-physical-index-single-rows index (car fresh)))
             #t))
    #t #f))

(def (visit-single-static-delta! (cache :- static-prefix-cache) (actions :- :list) (frame :- :vector) (rows-access :- :procedure) (heads :- :list) (emit-row! :- :procedure) cost) => :boolean
  (if (let ((static? (current-static-prefix-relation?))
            (single-delta (current-static-prefix-single-delta)))
        (and static? single-delta
             (match actions
               ([first second]
                (let ((prefix (vector-ref first 0)) (suffix (vector-ref second 0)))
                  (and (vector? prefix) (vector? suffix)
                       (null? (vector-ref prefix 2))
                       (static? (vector-ref prefix 0))
                       (match [(vector-ref first 1) (vector-ref second 1)]
                         ([[['fresh . left] ['fresh . right]] [['bound . key] ['fresh . value]]]
                          (and (or (= key left) (= key right))
                               (alet (fresh (single-delta (vector-ref prefix 0) (vector-ref suffix 0)))
                                 (emit-static-delta-bucket! cache actions
                                   (rows-access prefix frame #f (vector-ref first 2))
                                   (if (= key left) 0 1) frame left right value fresh heads emit-row! cost))))
                         (else #f)))))
               (else #f))))
    #t #f))

(def (gerbil-ascent-run-positive-plan! plan frame delta-at rows-access emit-row! (checkpoint! #f) (parts-access #f) (old-rows-access #f) (scope #f) (prefix-state #f))
  (when prefix-state
    (unless (and (native-prefix-state? prefix-state)
                 (hash-get (native-prefix-state-paths prefix-state) plan) (not checkpoint!))
      (error "prefix state requires its owning plan and an uninterrupted traversal")))
  ;; The compiled extent covers every read/write, including failed candidates.
  ;; Reject an invalid caller frame before lookup, callbacks or partial writes.
  (unless (and (vector? frame) (>= (vector-length frame) (vector-ref plan 2)))
    (error "ASCENT positive plan frame is smaller than compiled extent"))
  ;; Delta ordinals count relation atoms, not callback segments. An invalid
  ;; selector must not silently become a total traversal or invoke host code.
  (unless (and (exact-integer? delta-at)
               (or (= delta-at -1)
                   (and (<= 0 delta-at) (< delta-at (vector-ref plan 4)))))
    (error "ASCENT positive plan delta selector outside compiled atom extent"))
  (using ((plan :- :vector) (frame :- :vector) (delta-at :- :integer) (rows-access :- :procedure) (emit-row! :- :procedure))
    ;; Decode Option<Nat> once for the entire traversal, not at every join
    ;; continuation. Generated policies retain primitive hot loops.
    (let* ((has-pivot? (>= delta-at 0))
           (cost (or (current-positive-plan-cost) (current-retained-positive-plan-cost)))
           (trace-owner (and cost (or (native-plan-cost-prefixes cost)
                                      (native-plan-cost-visits cost)) plan))
           (cache (and (= delta-at 1) (not checkpoint!) (not trace-owner)
                       (current-static-prefix-cache))))
      (when (and cost (not (gerbil-ascent-pure-positive-plan? plan)))
        (error "native plan cost requires a pure positive plan"))
      (unless (and cache (gerbil-ascent-pure-positive-plan? plan)
                   (visit-single-static-delta! cache (vector-ref plan 1) frame rows-access
                     (vector-ref plan 0) emit-row! cost))
        (visit-positive-atoms! (vector-ref plan 1) (vector-ref plan 0)
                              frame (if has-pivot? delta-at 0) has-pivot?
                              0 rows-access emit-row! checkpoint! parts-access old-rows-access
                              cost [] [] trace-owner scope prefix-state plan)))))

(def (emit-complete-heads! (heads :- :list) (frame :- :vector) (emit-row! :- :procedure) cost (signature :- :list) (witness :- :list) trace-owner)
  (when trace-owner (cost-prefix! cost 'complete 11 signature witness trace-owner))
  (cost-add! cost 2)
  (emit-parts-heads! heads frame emit-row! cost))

;; The caller admits only the first atom of a pure plan on a static
;; relation. Check the actual ordered row list used by the native reader
;; before replaying across evaluator instances.
(def (visit-static-prefix! (cache :- static-prefix-cache) (action :- :vector) (rows :- :list) (frame :- :vector) (accept! :- :procedure) cost)
  (let (saved (hash-get cache.entries action))
    (if (and saved (or (eq? rows (static-prefix-entry-rows saved))
                       (equal? rows (static-prefix-entry-rows saved))))
      (using (saved :- static-prefix-entry)
        (set! saved.rows rows)
        (if saved.records
          (for-each
           (lambda (record)
             (cost-add! cost 28)
             (for-each (lambda (slot value) (vector-set! frame slot value))
                       saved.slots (cdr record))
             (accept! #t (car record) #t))
           saved.records)
          (let ((left (car saved.slots)) (right (cadr saved.slots)))
            (for-each
             (lambda (row)
               (cost-add! cost 28)
               (vector-set! frame left (car row))
               (vector-set! frame right (cadr row))
               (accept! #t row #t))
             rows))))
      (let* ((terms (vector-ref action 1))
             (slots (filter-map (lambda (term) (and (eq? 'fresh (car term)) (cdr term))) terms))
             (direct-pair? (and (= (length terms) 2) (= (length slots) 2)))
             (space (+ cache.remaining (if saved (static-prefix-entry-charge saved) 0)))
             (charge (+ 4 (length slots))) (record-charge (if direct-pair? 0 (+ 2 (length slots))))
             (records []))
        (for-each
         (lambda (row)
           (let (matched (match-row! terms row frame))
             (when (and direct-pair? (not matched)) (set! charge (+ space 1)))
             (set! charge (+ charge 1 (if matched record-charge 0)))
             (if (<= charge space)
               (when (and matched (not direct-pair?))
                 (set! records
                   (cons (cons row (map (lambda (slot) (vector-ref frame slot)) slots)) records)))
               (set! records []))
             (accept! matched row #f))) rows)
        (when (<= charge space)
          (set! cache.remaining (- space charge))
          (hash-put! cache.entries action
            (make-static-prefix-entry rows slots (and (not direct-pair?) (reverse! records)) charge)))))))

;;; PartsAccess is private exact canonical selection, synchronous and complete.
;;; A false return must invoke no consumer; custom/overselecting providers use RowsAccess.
;;; Explicit rows keep the direct list loop; frozen views invoke a local visitor.
(def (visit-positive-atoms! (atoms :- :list) (heads :- :list) (frame :- :vector) (pivot :- :fixnum) (has-pivot? :- :boolean) (depth :- :fixnum) (rows-access :- :procedure) (emit-row! :- :procedure) checkpoint! parts-access old-rows-access cost (signature :- :list) (witness :- :list) trace-owner scope prefix-state (plan :- :vector))
  ;; Syntax owns the candidate protocol; no continuation closure per row.
  ;; Observe the remaining action tail after user code, at the original boundary.
  (defrule (resume next-depth next-signature next-witness)
    (visit-positive-atoms! (cdr atoms) heads frame pivot has-pivot? next-depth
                          rows-access emit-row! checkpoint! parts-access old-rows-access
                          cost next-signature next-witness trace-owner scope prefix-state plan))
  (defrule (accept matched? row action reused?)
    (let ((matched matched?) (next-signature signature) (next-witness witness))
      (unless reused? (cost-add! cost 0))
      ;; Numeric counters do not need a support spine. Prefix attribution
      ;; and ordered visit traces still retain the original rows and slots.
      (when trace-owner
        ;; Slot identities alpha-normalize variables by first occurrence.
        ;; Include full supporting rows, not stale suffix frame contents.
        (set! next-signature
          (cons (list (vector-ref (vector-ref action 0) 0)
                      (vector-ref action 1)) signature))
        (set! next-witness (cons row witness))
        (unless reused?
          (let (repeat (cost-prefix! cost 'candidate 6 next-signature next-witness trace-owner))
            (when (native-plan-cost-visits cost)
              (native-plan-cost-visits-set! cost
                (cons (list scope (if has-pivot? pivot -1) depth (and matched #t)
                            (if (native-plan-cost-prefixes cost) repeat 'unrecorded)
                            (reverse next-witness)) (native-plan-cost-visits cost)))))))
      (when (and matched (not reused?))
        (cost-add! cost 1)
        (when trace-owner
          (cost-prefix! cost 'partial 5 next-signature next-witness trace-owner)))
      (when checkpoint! (checkpoint!))
      (when matched
        (if (null? (cdr atoms))
          (emit-complete-heads! heads frame emit-row! cost next-signature next-witness trace-owner)
          (resume (+ depth 1) next-signature next-witness)))))
  (defrule (match-parts action matcher prefix left right)
    (let (specialized matcher)
      (if specialized
        (specialized prefix left right frame)
        (match-parts! (vector-ref action 1) prefix left right frame))))
  (match atoms
    ([] (emit-complete-heads! heads frame emit-row! cost signature witness trace-owner))
    ([action . _]
     (case (vector-ref action 0)
       ((callbacks) (when ((vector-ref action 1) frame) (resume depth signature witness)))
       (else
        (let* ((delta? (gerbil-ascent-delta-lane depth pivot has-pivot?))
               (old? (gerbil-ascent-old-lane depth pivot has-pivot? (and old-rows-access #t))))
        (let (node (and old? (prefix-node-for prefix-state plan depth)))
        (if (and node (> (prefix-node-uses node) 1))
          (let* ((lane (vector-ref (native-prefix-state-lanes prefix-state) (prefix-node-id node)))
                 (cut ((native-prefix-state-cut prefix-state) (vector-ref (vector-ref action 0) 0)))
                 (versions (and (positive-prefix-cut? cut) (positive-prefix-cut-versions cut)))
                 (slots (prefix-node-fresh node))
                 (reads (prefix-node-reads node))
                 (key (prefix-key frame reads)))
            (cost-add! cost 25)
            (unless (and (pair? versions)
                         (exact-integer? (car versions)) (>= (car versions) 0)
                         (exact-integer? (cdr versions)) (>= (cdr versions) 0))
              (error "prefix DAG requires an owned index cut"))
            (unless (let (saved (prefix-lane-cut lane))
                      (and saved
                           (eq? old-rows-access (prefix-lane-reader lane))
                           (or (eq? cut saved)
                               (and (eq? (positive-prefix-cut-owner cut) (positive-prefix-cut-owner saved))
                                    (equal? versions (positive-prefix-cut-versions saved))))))
              (prefix-release! prefix-state lane (prefix-lane-charged lane))
              (prefix-lane-entries-set! lane (make-hash-table))
              (prefix-lane-cut-set! lane cut) (prefix-lane-reader-set! lane old-rows-access))
            (let (entry (hash-get (prefix-lane-entries lane) key))
              (if entry
                (for-each
                 (lambda (record)
                   (cost-add! cost 28)
                   (for-each (lambda (slot value) (cost-add! cost 29)
                               (vector-set! frame slot value)) slots (cdr record))
                   ;; Incoming support is never cached or substituted. Replay
                   ;; appends this row to each caller's original support spine.
                   (accept #t (car record) action #t)) (cdr entry))
                (let* ((base (+ 6 (length reads))) (charged 0) (records [])
                       (retaining? (prefix-reserve! prefix-state lane base)) (published? #f))
                  (when retaining? (set! charged base))
                  (try
                    (begin
                      (for-each
                       (lambda (row)
                         (cost-add! cost 26)
                         (let (matched (match-row! (vector-ref action 1) row frame))
                           (when (and matched retaining?)
                             (let (units (+ 2 (length slots)))
                               (if (prefix-reserve! prefix-state lane units)
                                 (begin (set! charged (+ charged units))
                                   (set! records (cons (cons row (map (lambda (slot)
                                     (cost-add! cost 27) (vector-ref frame slot)) slots)) records)))
                                 (begin (prefix-release! prefix-state lane charged)
                                   (set! charged 0) (set! retaining? #f) (set! records [])))))
                           ;; Streaming never stops at the retention boundary:
                           ;; no restart, lost continuation or query-budget change.
                           (accept matched (and trace-owner row) action #f)))
                       (old-rows-access (vector-ref action 0) frame (vector-ref action 2) #f))
                      (when retaining?
                        (hash-put! (prefix-lane-entries lane) key (cons #t (reverse records)))
                        (set! published? #t)))
                    (finally (unless published?
                               (prefix-release! prefix-state lane charged))))))))
        (unless (and (not old?) parts-access
                  (parts-access (vector-ref action 0) frame delta? (vector-ref action 2)
                    (lambda (prefix left right)
                      (accept (match-parts action (or (vector-ref action 4) (vector-ref action 3))
                                prefix left right)
                              (and trace-owner (append prefix (list left right))) action #f))))
          (let (rows (if old?
                      (old-rows-access (vector-ref action 0) frame (vector-ref action 2) checkpoint!)
                      (rows-access (vector-ref action 0) frame
                                   delta? (vector-ref action 2))))
            (cond
              ((or (pair? rows) (null? rows))
               (let* ((static? (and (= depth 0) (not delta?) (current-static-prefix-relation?)))
                      (cache (and static? (static? (vector-ref (vector-ref action 0) 0))
                                  (current-static-prefix-cache))))
                 (if cache
                   (visit-static-prefix! cache action rows frame
                     (lambda (matched row replayed?) (accept matched (and trace-owner row) action replayed?)) cost)
                   (let candidates ((remaining rows))
                     (unless (null? remaining)
                       (accept (match-row! (vector-ref action 1) (car remaining) frame)
                               (and trace-owner (car remaining)) action #f)
                       (candidates (cdr remaining)))))))
              ((compiled-provider-packet? rows)
               (let* ((terms (vector-ref action 1))
                      (width (vector-match-width terms)))
                 (for-each
                  (lambda (fields)
                    (accept (match-vector-row! terms fields frame width)
                            (and trace-owner (vector->list fields)) action #f))
                  (compiled-provider-packet-rows rows))))
              ((gerbil-ascent-row-parts? rows)
               (gerbil-ascent-for-each-row-parts
                (lambda (prefix left right)
                  (accept (match-parts action (vector-ref action 3) prefix left right)
                          (and trace-owner (append prefix (list left right))) action #f)) rows))
              (else
               (gerbil-ascent-for-each-row
                (lambda (row)
                  (accept (match-row! (vector-ref action 1) row frame)
                          (and trace-owner row) action #f)) rows)))))))))))))

;;; Build the provider's ordered key after index construction. Compiled terms
;;; read proved frame slots; the general path preserves expression callbacks.
;; gerbil-ascent-index-key
;;   | doc m%
;;       Build an ordered provider key using compiled slots or the general expression environment. Called after index construction.
;;
;;       # Examples
;;
;;       ```scheme
;;       (gerbil-ascent-index-key '((literal . 1)) '(0) '() #f)
;;       ;; => '(1)
;;       ```
;;     %
(def (gerbil-ascent-index-key (terms : :list) (columns : :list) environment slot-terms)
  (if slot-terms
    (using ((slot-terms :- :list) (environment :- :vector))
      (map (lambda (term) (term-value term environment)) slot-terms))
    (using (environment :- :list)
      (map (lambda (column)
             (index-term-value (list-ref terms column) environment))
           columns))))

;;; Prepared atom plans already select terms in physical column order.
;;; Evaluate their values only after index construction, preserving expression
;;; callbacks and the same missing-variable diagnostic as dynamic column keys.
(def (gerbil-ascent-index-key/terms (key-terms : :list) (environment : :list))
  (map (lambda (term) (index-term-value term environment)) key-terms))

;;; A canonical single-column index consumes the value directly. Keep both
;;; slot frames and general expression/variable environments on their existing
;;; value paths, after index construction and once per candidate lookup.
(def (gerbil-ascent-index-value term environment slot-term)
  (if slot-term
    (using ((slot-term :- :pair) (environment :- :vector))
      (term-value slot-term environment))
    (using ((term :- :pair) (environment :- :list))
      (index-term-value term environment))))

;;; Both key interfaces share value semantics; selection must not evaluate an
;;; expression or retain its result across row candidates or source updates.
(def (index-term-value (term :- :pair) (environment :- :list))
  (case (car term)
    ((literal) (cdr term))
    ((expression) (gerbil-ascent-expression-value (cdr term) environment))
    (else
     (let (bound (assq (cdr term) environment))
       (unless bound (error "unbound ASCENT index variable" (cdr term)))
       (cdr bound)))))

;;; Keep the general interpreter's head order and expression evaluation while
;;; sharing one admission boundary with slot-based positive execution.
;; gerbil-ascent-emit-heads!
;;   | doc m%
;;       Emit general rule heads in declaration order through the same engine admission function used by positive slot plans.
;;
;;       # Examples
;;
;;       ```scheme
;;       (gerbil-ascent-emit-heads! '() '() emit-row!)
;;       ;; => void; no heads emitted
;;       ```
;;     %
(def (gerbil-ascent-emit-heads! (heads : :list) (environment : :list) (emit-row! : :procedure))
  (let emit ((remaining heads))
    (unless (null? remaining)
      (let (head (car remaining))
        (emit-row! head (gerbil-ascent-head-row (vector-ref head 1) environment)))
      (emit (cdr remaining)))))

;; gerbil-ascent-prepare-rule-activations
;; | doc m%
;;     Lower immutable activation metadata once with its admitted Analysis.
;;     Prefix vectors and positive plans contain no engine-owned variable frames.
;;
;;     # Examples
;;
;;     ```scheme
;;     (gerbil-ascent-prepare-rule-activations '#(()))
;;     ;; => '#(())
;;     ```
;;   %
(def (gerbil-ascent-prepare-rule-activations (active : :vector))
  (vector-map
   (lambda (rules)
     (map (lambda (rule)
            (vector (vector-ref rule 0) (vector-ref rule 1)
                    (vector-ref rule 2) (vector-ref rule 3)
                    (list->vector (active-prefix (vector-ref rule 1)))
                    (gerbil-ascent-positive-plan rule)))
          rules))
   active))

;; active-prefix
;; | doc m%
;;     Only a pure variable-only atom extends the prunable prefix. Computed
;;     bindings retain the evaluator's complete traversal and cannot be skipped.
;;
;;     # Examples
;;
;;     ```scheme
;;     (active-prefix [])
;;     ;; => []
;;     ```
;;   %
(def (active-prefix (body : :list))
        (if (and (pair? body) (eq? (vector-ref (car body) 0) 'atom))
          (let (atom (vector-ref (car body) 1))
            (cons (vector-ref atom 0)
                  (if (and (null? (vector-ref atom 2))
                           (andmap (lambda (term)
                                     (eq? (car term) 'variable))
                                   (vector-ref atom 1)))
                    (active-prefix (cdr body)) [])))
          []))
