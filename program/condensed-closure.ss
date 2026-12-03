;;; -*- Gerbil -*-
;;; SPDX-FileCopyrightText: 2026 tao3k team and Contributors
;;; SPDX-License-Identifier: Apache-2.0 AND LGPL-2.1-or-later

(import (only-in :std/iter for in-range)
        (only-in :gerbil-ascent/core/dependency-graph
                 gerbil-ascent-graph-components/packed gerbil-ascent-graph-components/packed-boundary)
        (only-in :gerbil-ascent/core/view-value make-relation-view make-paged-binary-visitors))
(export condensed-closure condensed-merge-undo condensed-order condensed-run condensed-witness gerbil-ascent-condense-closure gerbil-ascent-extend-condensed-closure
        gerbil-ascent-remove-condensed-edge
        condensed-closure? condensed-closure-source condensed-closure-size
        gerbil-ascent-condensed-same-partition?
        gerbil-ascent-condensed-closure-view gerbil-ascent-condensed-witness-index
        gerbil-ascent-condensed-witness
        gerbil-ascent-verify-condensed-witness condensed-witness-vertices)

;; Construction owns the ordinal map and adjacency, and publishes only after
;; every source row is admitted. A delta copies only the changing vectors.
(defstruct condensed-closure
  (source size positions labels adjacent members owner direct incoming reach order cross merge-undo)
  final: #t)
;; Store only the immutable partition payload. Keeping a predecessor cut
;; here would also keep its source journal, adjacency and any earlier undo.
(defstruct condensed-merge-undo (from to members owner direct incoming reach order cross) final: #t)
(defstruct condensed-order (labels runs count) final: #t)
(defstruct condensed-run (group start stop) final: #t)

;; This route bounds the dense bit sets by the number of admitted endpoints.
;; Wider graphs and unsupported inputs use the general positive evaluator.
(def dense-limit 8192)

(defrule (slot-bit i) (arithmetic-shift 1 i))
(def (fold-members (bits : :integer) (consume : :procedure) state)
  (let loop ((remaining bits) (acc state))
    (if (zero? remaining) acc
      (let* ((other (bitwise-and remaining (- remaining 1)))
             (i (- (integer-length (bitwise-xor other remaining)) 1)))
        (loop other (consume i acc))))))

;; Incoming masks exclude self arcs. The direct diagonal still records
;; the existence of a nonempty internal path.
(def (record-incoming! (incoming : :vector) (target : :fixnum) (source-bit : :integer))
  (vector-set! incoming target (bitwise-ior (vector-ref incoming target) source-bit)))

(def (edit-incoming (incoming : :vector) (source : :fixnum) (target : :fixnum) insert?)
  (let ((next (vector-copy incoming)) (bit (slot-bit source)))
    (if insert?
      (record-incoming! next target bit)
      (vector-set! next target (bitwise-and (vector-ref next target) (bitwise-not bit))))
    next))

(def (reverse-quotient-mask (incoming : :vector) (direct : :vector) (target : :fixnum))
  (let (root (slot-bit target))
    (let walk ((pending root) (settled 0))
      (if (zero? pending)
        (if (bit-set? target (vector-ref direct target)) settled (bitwise-xor settled root))
        (let* ((remaining (bitwise-and pending (- pending 1)))
               (bit (bitwise-xor pending remaining))
               (group (- (integer-length bit) 1))
               (done (bitwise-ior settled bit)))
          (walk (bitwise-and (bitwise-ior remaining (vector-ref incoming group))
                             (bitwise-not done))
                done))))))

(def (build-condensed-order (ordered : :list) (positions :~ hash-table?) (owner : :vector) (checkpoint! : :procedure))
  ;; Run boundaries share the immutable ordered label spine.
  (let scan ((rest ordered) (start ordered) (group #f) (runs []) (count 0))
    (checkpoint!)
    (if (null? rest)
      (if group
        (make-condensed-order ordered (reverse! (cons (make-condensed-run group start rest) runs))
          (+ count 1))
        (make-condensed-order ordered [] 0))
      (let (next (vector-ref owner (hash-get positions (car rest))))
        (cond ((not group) (scan (cdr rest) rest next runs count))
              ((= next group) (scan (cdr rest) start group runs count))
              (else (scan (cdr rest) rest next
                      (cons (make-condensed-run group start rest) runs) (+ count 1))))))))

(def (visit-condensed-runs (order :- condensed-order) (mask : :integer) (consume : :procedure))
  (for-each
    (lambda ((run :- condensed-run))
      (when (bit-set? run.group mask)
        (let walk ((rest run.start))
          (unless (eq? rest run.stop)
            (consume (car rest))
            (walk (cdr rest))))))
    order.runs))

(defrule (for-neighbor (target row) body ...)
  (let* ((edges row) (end (u16vector-length edges)))
    (let loop ((i 0))
      (unless (fx= i end)
        (let (target (u16vector-ref edges i)) body ...)
        (loop (fx+ i 1))))))

;; A cold capture checks the complete source once. Its validation table
;; and temporary encoded arcs are released before component traversal.
(def (capture-adjacency size (visit-source : :procedure) (checkpoint! : :procedure))
  (let/cc decline
    (unless (and (exact-integer? size) (<= 0 size (* dense-limit dense-limit)))
      (decline #f))
    (let ((positions (make-hash-table-eqv)) (pairs (make-hash-table-eqv))
          (degrees (make-u16vector dense-limit 0))
          (vertices []) (edges (make-u32vector size))
          (width 0) (count 0))
      (def (position! key)
        (unless (fixnum? key) (decline #f))
        (or (hash-get positions key)
            (let (i width)
              (when (= i dense-limit) (decline #f))
              (hash-put! positions key i)
              (set! vertices (cons key vertices))
              (set! width (+ width 1))
              i)))
      (visit-source
       (lambda (left right)
         (checkpoint!)
         (when (= count size) (decline #f))
         (let* ((from (position! left)) (to (position! right))
                (pair (+ (* dense-limit from) to)))
           (when (hash-get pairs pair) (decline #f))
           (hash-put! pairs pair #t)
           (u32vector-set! edges count pair)
           (u16vector-set! degrees from (fx+ (u16vector-ref degrees from) 1))
           (set! count (+ count 1)))))
      (unless (= count size) (decline #f))
      (let (adjacent (make-vector width))
        (for (v (in-range width))
          (checkpoint!)
          (vector-set! adjacent v (make-u16vector (u16vector-ref degrees v)))
          (u16vector-set! degrees v 0))
        ;; The second pass visits our encoded arcs, in original source order.
        (let fill ((i 0))
          (unless (fx= i count)
            (checkpoint!)
            (let* ((pair (u32vector-ref edges i))
                   (from (fxquotient pair dense-limit)) (to (fxremainder pair dense-limit))
                   (offset (u16vector-ref degrees from)))
              (u16vector-set! (vector-ref adjacent from) offset to)
              (u16vector-set! degrees from (fx+ offset 1)))
            (fill (fx+ i 1))))
        (vector positions (list->vector (reverse! vertices)) adjacent)))))

(def (gerbil-ascent-condense-closure source size (visit-source : :procedure) (checkpoint! : :procedure))
  (alet (capture (capture-adjacency size visit-source checkpoint!))
    (condense-adjacent source size (vector-ref capture 0) (vector-ref capture 1)
      (vector-ref capture 2) #f gerbil-ascent-graph-components/packed checkpoint!)))

;; Consume the admitted adjacency directly. The partitioner returns each
;; component before its quotient successors.
(def (condense-adjacent source (size : :fixnum) (positions :~ hash-table?) (labels : :vector)
                        (adjacent : :vector) ordered (partition : :procedure) (checkpoint! : :procedure))
  (let* ((members (list->vector (partition adjacent checkpoint!)))
         (groups (vector-length members))
         (owner (make-vector (vector-length adjacent) #f))
         (direct (make-vector groups 0))
         (width (vector-length adjacent))
         (cross (make-vector groups [])) (cross-count 0)
         (single? (= groups 1))
         (cyclic? (and single? (> size 0))))
    ;; A nonempty graph with one SCC has just the self bit.
    (when cyclic? (vector-set! direct 0 1))
    (for (g (in-range groups))
      (let (vertices (vector-ref members g))
        ;; Each nontrivial SCC already witnesses a nonempty internal path.
        (when (and (not single?) (pair? (cdr vertices)))
          (vector-set! direct g (slot-bit g))
          (set! cyclic? #t))
        (for-each (lambda (v) (checkpoint!) (vector-set! owner v g)) vertices)))
    (unless single?
      (for (v (in-range (vector-length adjacent)))
        (let* ((g (vector-ref owner v))
               (nontrivial? (pair? (cdr (vector-ref members g)))))
          (let* ((row (vector-ref adjacent v)) (end (u16vector-length row)))
            (let walk ((offset 0) (mask (vector-ref direct g)))
              (if (fx= offset end)
                (vector-set! direct g mask)
                (begin
                  (checkpoint!)
                  (let* ((w (u16vector-ref row offset)) (h (vector-ref owner w)))
                    (cond
                     ((fx= g h)
                      (unless nontrivial? (set! cyclic? #t))
                      (walk (fx+ offset 1) (if nontrivial? mask (bitwise-ior (slot-bit g) mask))))
                     (else
                      (when cross
                        (if (fx< cross-count width)
                          (begin
                            (set! cross-count (fx+ cross-count 1))
                            (vector-set! cross h (cons (fx+ (fx* v width) w) (vector-ref cross h))))
                          (set! cross #f)))
                      (walk (fx+ offset 1)
                        (if (bit-set? h mask) mask (bitwise-ior (slot-bit h) mask)))))))))))))
    (and cyclic?
         (let ((reach (vector-copy direct)) (incoming (make-vector groups 0)))
           (let close ((g (- groups 1)))
             (when (>= g 0)
               (checkpoint!)
               (let ((mask (vector-ref direct g)) (bit (slot-bit g)))
                 (vector-set! reach g
                   (fold-members mask
                     (lambda (h out)
                       (checkpoint!)
                       (unless (= g h) (record-incoming! incoming h bit))
                       (bitwise-ior out (vector-ref reach h)))
                     mask)))
               (close (- g 1))))
           (make-condensed-closure source size positions labels
             adjacent members owner direct incoming reach
             (build-condensed-order (or ordered (list-sort < (vector->list labels)))
               positions owner checkpoint!)
             cross #f)))))

(def (repair-partition (prior :- condensed-closure) source (size : :fixnum)
                       (adjacent : :vector) (checkpoint! : :procedure))
  (condense-adjacent source size prior.positions prior.labels adjacent
    (condensed-order-labels prior.order)
    gerbil-ascent-graph-components/packed checkpoint!))

;; Local partitions may assign dense ordinals in a different order.
;; Traverse the quotient dependencies before closing each mask.
(def (close-edited-quotient (direct : :vector) (incoming : :vector) (checkpoint! : :procedure))
  (let* ((groups (vector-length direct))
         (reach (make-vector groups 0))
         (status (make-vector groups #f)))
    (def (close! (g : :fixnum))
      (checkpoint!)
      (case (vector-ref status g)
        ((done) (vector-ref reach g))
        ((active) (error "ASCENT edited quotient has a cycle"))
        (else
         (vector-set! status g 'active)
         (let* ((mask (vector-ref direct g)) (bit (slot-bit g))
                (closed
                 (fold-members mask
                   (lambda (h out)
                     (checkpoint!)
                     (if (= g h) out
                       (begin
                         (record-incoming! incoming h bit)
                         (bitwise-ior out (close! h)))))
                   mask)))
           (vector-set! reach g closed)
           (vector-set! status g 'done)
           closed))))
    (for (g (in-range groups)) (close! g))
    reach))

;; Keep the member spines for unchanged SCCs. Translate their old mask
;; bits; only a destination that split needs concrete target endpoints.
(def (repair-local (prior :- condensed-closure) source (size : :fixnum) (adjacent : :vector)
                   (affected : :integer) (replacements : :list) split? (checkpoint! : :procedure)
                   (undo #f) (boundary #f)) => condensed-closure
  (let* ((old-groups (vector-length prior.members))
         (translate (make-vector old-groups #f))
         (unchanged
          (foldl (lambda (g out)
                   (checkpoint!)
                   (if (bit-set? g affected) out (cons g out)))
                 [] (iota old-groups)))
         (old-order (reverse! unchanged))
         (fresh-at (length old-order))
         (members (list->vector
                   (append (map (lambda (g) (vector-ref prior.members g)) old-order)
                           replacements)))
         (groups (vector-length members))
         (owner (make-vector (vector-length adjacent) #f))
         (direct (make-vector groups 0))
         (cross (and boundary prior.cross))
         (vertex-count (vector-length adjacent)))
    (for-each (lambda (old g) (vector-set! translate old g)) old-order (iota fresh-at))
    (unless split?
      (fold-members affected (lambda (old _) (vector-set! translate old fresh-at)) #f))
    (for (g (in-range groups))
      (for-each (lambda (v) (checkpoint!) (vector-set! owner v g)) (vector-ref members g)))
    (def (remap old bits)
      (fold-members (vector-ref prior.direct old)
        (lambda (h out)
          (checkpoint!)
          (let (next (vector-ref translate h))
            (if next (bitwise-ior out (slot-bit next)) out))) bits))
    (defrule (scan vertices initial (w include?) (h already-set?))
      (let (mask initial)
        (for-each
         (lambda (v)
           (checkpoint!)
           (for-neighbor (w (vector-ref adjacent v))
             (checkpoint!)
             (when include?
               (let (h (vector-ref owner w))
                 (unless (or already-set? (bit-set? h mask))
                   (set! mask (bitwise-ior mask (slot-bit h))))))))
         vertices)
        mask))
    (def (project-cross! edge)
      (checkpoint!)
      (let* ((from (vector-ref owner (fxquotient edge vertex-count)))
             (to (vector-ref owner (fxremainder edge vertex-count))))
        (vector-set! direct from (bitwise-ior (slot-bit to) (vector-ref direct from)))))
    (def (quotient-split! first minimum maximum arcs)
      (let (count vertex-count)
        (def (component-span vertices group)
          (let ((low count) (high 0) (width 0))
            (for-each
              (lambda (v)
                (checkpoint!)
                (when (fx< v low) (set! low v))
                (when (fx> v high) (set! high v))
                (set! width (fx+ width 1)))
              vertices)
            (and (fx= width (fx+ (fx- high low) 1))
                 (let verify ((v low))
                   (or (fx> v high)
                       (begin
                         (checkpoint!)
                         (and (fx= (vector-ref owner v) group) (verify (fx+ v 1))))))
                 (cons low high))))
        (for (g (in-range fresh-at groups))
          (let* ((vertices (vector-ref members g))
                 (internal? (pair? (cdr vertices)))
                 (span (component-span vertices g))
                 (self (slot-bit g)))
            (let project ((remaining vertices) (mask (if internal? self 0)))
              (if (null? remaining)
                (vector-set! direct g mask)
                (let* ((v (car remaining)) (at (fx- v first)) (lo (u16vector-ref minimum at)))
                  (checkpoint!)
                  (let (next
                        (cond
                         ((fx= lo count) mask)
                         ((and span (fx< lo count) (fx<= (car span) lo)
                               (fx<= (u16vector-ref maximum at) (cdr span)))
                          (if internal? mask (bitwise-ior mask self)))
                         (else (scan (list v) mask (w #t) (h (and internal? (fx= h g)))))))
                    (project (cdr remaining) next))))))))
      ;; Rows that fell back may also have recorded edges. A repeated
      ;; concrete witness sets the same destination bit.
      (for-each project-cross! arcs))
    (for-each
     (lambda (old g)
       (let (mask (remap old 0))
         (vector-set! direct g
           (if (and split? (not cross)
                    (not (zero? (bitwise-and affected (vector-ref prior.direct old)))))
             (scan (vector-ref prior.members old) mask
               (w (bit-set? (vector-ref prior.owner w) affected)) (h #f))
             mask))))
     old-order (iota fresh-at))
    (cond
     (boundary
      (quotient-split! (vector-ref boundary 0) (vector-ref boundary 1)
        (vector-ref boundary 2) (vector-ref boundary 3))
      (when cross
        (fold-members affected
          (lambda (g _) (for-each project-cross! (vector-ref cross g))) #f)))
     (split?
      (for (g (in-range fresh-at groups))
        (let* ((vertices (vector-ref members g))
               ;; A nontrivial SCC already has an internal arc.
               (internal? (pair? (cdr vertices)))
               (initial (if internal? (slot-bit g) 0)))
          (vector-set! direct g
            (scan vertices initial (w #t) (h (and internal? (fx= h g))))))))
     ;; The new internal edge supplies a self bit for merged groups.
     (else (vector-set! direct fresh-at (fold-members affected remap (slot-bit fresh-at)))))
    (let* ((incoming (make-vector groups 0))
           (reach (close-edited-quotient direct incoming checkpoint!)))
      (make-condensed-closure source size prior.positions prior.labels
        adjacent members owner direct incoming reach
        (build-condensed-order (condensed-order-labels prior.order)
          prior.positions owner checkpoint!)
        #f undo))))

(def (merge-local (prior :- condensed-closure) source (size : :fixnum) (adjacent : :vector)
                  (a : :fixnum) (b : :fixnum) (checkpoint! : :procedure) undo) => condensed-closure
  (let* ((forward (bitwise-ior (slot-bit b) (vector-ref prior.reach b)))
         (affected
          (fold-members forward
            (lambda (g out)
              (checkpoint!)
              (if (or (= g a) (bit-set? a (vector-ref prior.reach g)))
                (bitwise-ior out (slot-bit g)) out)) 0))
         (vertices
          (fold-members affected
            (lambda (g out)
              (foldl (lambda (v tail) (checkpoint!) (cons v tail)) out (vector-ref prior.members g)))
            [])))
    (repair-local prior source size adjacent affected (list vertices) #f checkpoint! undo)))

(def (split-local (prior :- condensed-closure) source (size : :fixnum) (adjacent : :vector)
                  (group : :fixnum) (checkpoint! : :procedure) fused?) => condensed-closure
  (let*-values (((selected) (vector-ref prior.members group))
                ((parts boundary)
                 (if fused?
                   (gerbil-ascent-graph-components/packed-boundary adjacent checkpoint! selected)
                   (values (gerbil-ascent-graph-components/packed adjacent checkpoint! selected) #f))))
    (if (null? (cdr parts))
      (make-condensed-closure source size prior.positions prior.labels
        adjacent prior.members prior.owner prior.direct prior.incoming prior.reach prior.order prior.cross #f)
      (repair-local prior source size adjacent (slot-bit group) parts #t checkpoint! #f boundary))))

(def (gerbil-ascent-condensed-same-partition? (prior :- condensed-closure)
                                             (next :- condensed-closure)) => :boolean
  (if (eq? prior.owner next.owner) #t #f))

(def (neighbor-offset row target (checkpoint! #f))
  (and target
       (let (end (u16vector-length row))
         (let scan ((i 0))
           (and (fx< i end)
                (begin
                  (when checkpoint! (checkpoint!))
                  (if (fx= (u16vector-ref row i) target) i (scan (fx+ i 1)))))))))

(def (splice-neighbor row (at : :fixnum) (skip : :fixnum) replacement)
  (let* ((added (if replacement 1 0))
         (next (make-u16vector (+ (- (u16vector-length row) skip) added))))
    (u16vector-copy! next 0 row 0 at)
    (when replacement (u16vector-set! next at replacement))
    (u16vector-copy! next (+ at added) row (+ at skip))
    next))

;; Appends share the exact previous source spine. A packed replacement
;; instead supplies the next target of this origin to preserve witness order.
;; An edge that can merge components must rebuild the quotient.
(def (gerbil-ascent-extend-condensed-closure (prior :- condensed-closure) source (size : :fixnum)
                                             (row : :pair) (checkpoint! : :procedure)
                                             (packed-edit? #f) (local? #f) (reuse-merge? #f))
  (let* ((left (car row)) (right (cadr row))
         (x (and (fixnum? left) (hash-get prior.positions left)))
         (y (and (fixnum? right) (hash-get prior.positions right))))
    (and x y (not (neighbor-offset (vector-ref prior.adjacent x) y))
         (let* ((a (vector-ref prior.owner x)) (b (vector-ref prior.owner y))
                (adjacent (vector-copy prior.adjacent)) (edges (vector-ref adjacent x)))
           (let (offset
                 (if packed-edit?
                   (let (next (caddr row))
                     (or (neighbor-offset edges (and next (hash-get prior.positions next)) checkpoint!)
                         (u16vector-length edges)))
                   0))
             (vector-set! adjacent x (splice-neighbor edges offset 0 y)))
           (if (and (not (= a b)) (bit-set? a (vector-ref prior.reach b)))
             (if local?
               (let (undo (and reuse-merge? (not packed-edit?)
                                (make-condensed-merge-undo x y prior.members prior.owner
                                  prior.direct prior.incoming prior.reach prior.order prior.cross)))
                 (merge-local prior source size adjacent a b checkpoint! undo))
               (repair-partition prior source size adjacent checkpoint!))
             (let* ((direct (vector-copy prior.direct)) (reach (vector-copy prior.reach))
                    (incoming (if (or (= a b) (bit-set? b (vector-ref direct a)))
                                prior.incoming (edit-incoming prior.incoming a b #t)))
                    (suffix (bitwise-ior (slot-bit b) (vector-ref reach b))))
               (vector-set! direct a (bitwise-ior (slot-bit b) (vector-ref direct a)))
               (for (g (in-range (vector-length reach)))
                 (checkpoint!)
                 (when (or (= g a) (bit-set? a (vector-ref prior.reach g)))
                   (vector-set! reach g (bitwise-ior (vector-ref prior.reach g) suffix))))
               (make-condensed-closure source size prior.positions prior.labels
                 adjacent prior.members prior.owner direct incoming reach prior.order
                 (and (= a b) prior.cross) #f)))))))

(def (has-cross-edge? (adjacent : :vector) (members : :vector) (owner : :vector)
                      (a : :fixnum) (b : :fixnum) (checkpoint! : :procedure))
  (let/cc found
    (for-each
      (lambda (v)
        (for-neighbor (target (vector-ref adjacent v))
          (checkpoint!)
          (when (= (vector-ref owner target) b) (found #t))))
      (vector-ref members a))
    #f))

(def (withdrawal-reach (direct : :vector) (prior-reach : :vector) (origin : :fixnum) (checkpoint! : :procedure))
  (let ((reach (vector-copy prior-reach))
        (ready (make-vector (vector-length direct) #f)))
    (def (affected? g) => :boolean
      (using (g :- :fixnum)
        (if (or (= g origin) (bit-set? origin (vector-ref prior-reach g))) #t #f)))
    (def (refresh! (g : :fixnum))
      (checkpoint!)
      (unless (or (vector-ref ready g) (not (affected? g)))
        (let (mask (vector-ref direct g))
          (vector-set! reach g
            (fold-members mask
              (lambda (h bits)
                ;; SCC self bits represent nonempty internal paths. The
                ;; remaining edges form a DAG, in any ordinal order.
                (unless (= g h) (refresh! h))
                (if (= g h) bits (bitwise-ior bits (vector-ref reach h))))
              mask))
          (vector-set! ready g #t))))
    (for (g (in-range (vector-length reach))) (refresh! g))
    reach))

(def (restore-merge-partition (prior :- condensed-closure) (undo :- condensed-merge-undo)
                              source (size : :fixnum) (adjacent : :vector)
                              (checkpoint! : :procedure)) => condensed-closure
  (checkpoint!)
  (make-condensed-closure source size prior.positions prior.labels
    adjacent undo.members undo.owner undo.direct undo.incoming undo.reach undo.order undo.cross #f))

;; A non-self edge inside a component may split it, but both endpoints
;; remain incident. A cross-edge edit retains both cyclic owner domains.
(def (gerbil-ascent-remove-condensed-edge (prior :- condensed-closure) source (size : :fixnum)
                                          (row : :pair) (checkpoint! : :procedure)
                                          (local? #f) (unmetered-edit? #f))
  (let ((x (hash-get prior.positions (car row))) (y (hash-get prior.positions (cadr row))))
    (and x y
         (alet (at (neighbor-offset (vector-ref prior.adjacent x) y checkpoint!))
           (let ((a (vector-ref prior.owner x)) (b (vector-ref prior.owner y)))
             (cond
              ((and (= a b) (not (= x y)))
               (let ((adjacent (vector-copy prior.adjacent))
                     (undo prior.merge-undo))
                 (vector-set! adjacent x (splice-neighbor (vector-ref prior.adjacent x) at 1 #f))
                 (cond
                  ((and local? unmetered-edit? undo (fx= at 0)
                        (fx= x (condensed-merge-undo-from undo))
                        (fx= y (condensed-merge-undo-to undo)))
                   (restore-merge-partition prior undo source size adjacent checkpoint!))
                  (local? (split-local prior source size adjacent a checkpoint! unmetered-edit?))
                  (else (repair-partition prior source size adjacent checkpoint!)))))
              ((and local? (= x y))
               (let ((adjacent (vector-copy prior.adjacent))
                     (direct prior.direct)
                     (reach prior.reach))
                 (vector-set! adjacent x (splice-neighbor (vector-ref adjacent x) at 1 #f))
                 (when (null? (cdr (vector-ref prior.members a)))
                   (set! direct (vector-copy direct))
                   (vector-set! direct a (bitwise-and (vector-ref direct a) (bitwise-not (slot-bit a))))
                   (set! reach (withdrawal-reach direct reach a checkpoint!)))
                 (make-condensed-closure source size prior.positions prior.labels
                   adjacent prior.members prior.owner direct prior.incoming reach prior.order prior.cross #f)))
              ((and (not (= a b))
                    (or local? (and (bit-set? a (vector-ref prior.direct a))
                                    (bit-set? b (vector-ref prior.direct b)))))
               (let ((adjacent (vector-copy prior.adjacent))
                     (direct prior.direct)
                     (reach prior.reach)
                     (incoming prior.incoming))
                 (vector-set! adjacent x (splice-neighbor (vector-ref adjacent x) at 1 #f))
                 (unless (has-cross-edge? adjacent prior.members prior.owner a b checkpoint!)
                   (set! direct (vector-copy direct))
                   (vector-set! direct a (bitwise-and (vector-ref direct a) (bitwise-not (slot-bit b))))
                   (set! incoming (edit-incoming incoming a b #f))
                   (set! reach (withdrawal-reach direct reach a checkpoint!)))
                 (make-condensed-closure source size prior.positions prior.labels
                   adjacent prior.members prior.owner direct incoming reach prior.order #f #f)))
             (else #f)))))))

;; Group masks are exact, including the self bit only for a nonempty path.
(def (gerbil-ascent-condensed-closure-view (index :- condensed-closure) (version : :fixnum)
                                           (room : :real) (checkpoint! : :procedure)
                                           (count-by-size? #f))
  (let/cc decline
    (let* ((labels index.labels) (positions index.positions) (owner index.owner)
           (members index.members) (reach index.reach) (groups (vector-length members))
           (order index.order) (incoming index.incoming) (direct index.direct)
           (sizes (vector-map length members)) (target-counts (make-vector groups 0))
           (common (and count-by-size? (> groups 0) (vector-ref sizes 0)))
           (deviations []) (deviation-count 0) (count 0))
      (when common
        (for (g (in-range 1 groups))
          (checkpoint!)
          (let (delta (- (vector-ref sizes g) common))
            (unless (= delta 0)
              (set! deviations (cons (cons g delta) deviations))
              (set! deviation-count (+ deviation-count 1))))))
      (def (count-targets mask)
        (let (selected (and common (bit-count mask)))
          (if (and selected (<= deviation-count selected))
            (foldl
              (lambda (change n)
                (checkpoint!)
                (if (bit-set? (car change) mask) (+ n (cdr change)) n))
              (* selected common) deviations)
            (fold-members mask (lambda (h n) (checkpoint!) (+ n (vector-ref sizes h))) 0))))
      (for (g (in-range groups))
        (checkpoint!)
        (let (targets (count-targets (vector-ref reach g)))
          (vector-set! target-counts g targets)
          (set! count (+ count (* (vector-ref sizes g) targets)))
          (when (> count room) (decline #f))))
      (let ((targets (vector-map
                       (lambda (mask)
                         (delay-atomic
                           (list-sort <
                             (fold-members mask
                               (lambda (h out)
                                 (foldl (lambda (v rest) (cons (vector-ref labels v) rest))
                                        out (vector-ref members h)))
                               []))))
                       reach)))
        (def (reachable? left right)
          (and (fixnum? left) (fixnum? right)
               (let ((x (hash-get positions left)) (y (hash-get positions right)))
                 (and x y (bit-set? (vector-ref owner y) (vector-ref reach (vector-ref owner x)))))))
        (def (contains? row)
          (and (pair? row) (pair? (cdr row)) (null? (cddr row))
               (reachable? (car row) (cadr row))))
        (def (parts columns key consume)
          (def (matches? columns key left right)
            (or (null? columns)
                (and (equal? (if (= (car columns) 0) left right) (car key))
                     (matches? (cdr columns) (cdr key) left right))))
          (def (visit left (after #f) (single-origin? #f))
            (when (fixnum? left)
              (let (ordinal (hash-get positions left))
                (when ordinal
                  (let (group (vector-ref owner ordinal))
                    (def (emit right)
                      (when (matches? columns key left right) (consume [] left right)))
                    (if (and single-origin? (<= (condensed-order-count order)
                                              (vector-ref target-counts group)))
                      (visit-condensed-runs order (vector-ref reach group) emit)
                      (let skip ((remaining (force (vector-ref targets group))))
                        (if (and after (pair? remaining) (<= (car remaining) after))
                          (skip (cdr remaining))
                          (for-each emit remaining)))))))))
          (def (scan)
            (let (origin (memv 0 columns))
              (if origin (visit (list-ref key (- (length columns) (length origin)))
                                #f (null? (cdr columns)))
                (for-each visit (condensed-order-labels order)))))
          (def (visit-target right)
            (alet (vertex (hash-get positions right))
              (let (mask (reverse-quotient-mask incoming direct (vector-ref owner vertex)))
                (let/cc finish
                  (for-each
                    (lambda ((run :- condensed-run))
                      (when (bit-set? run.group mask)
                        (let walk ((rest run.start))
                          (unless (eq? rest run.stop)
                            (let (left (car rest))
                              (consume [] left right)
                              ;; An observable binding change resumes the original
                              ;; scan at the next row in the same ordered suffix.
                              (unless (and (eq? (car columns) 1) (null? (cdr columns))
                                           (eq? (car key) right) (null? (cdr key)))
                                (visit left right)
                                (for-each visit (cdr rest))
                                (finish (void))))
                            (walk (cdr rest))))))
                    (condensed-order-runs order))))))
          (def (visit-pair left right order first second)
            (when (reachable? left right)
              (consume [] left right)
              ;; The callback may edit either caller-owned binding list.
              ;; In that case the old visitor would keep reading the suffix.
              (unless (and (equal? columns order)
                           (match key
                             ([a b] (and (eq? a first) (eq? b second)))
                             (else #f)))
                (visit left right)))
            (void))
          (match columns
            ([0 1] (match key
                     ([left right] (visit-pair left right '(0 1) left right))
                     (else (scan))))
            ([1 0] (match key
                     ([right left] (visit-pair left right '(1 0) right left))
                     (else (scan))))
            ([1] (match key
                   ([right] (if (fixnum? right) (visit-target right) (scan)))
                   (else (scan))))
            (else (scan))))
        (def (stage destination state length)
          (let (end (fx* 2 length))
            (let fill ((origins (car state)) (rights (cdr state)) (write 0))
              (cond ((fx= write end) (cons origins rights))
                    ((null? origins) (error "ASCENT condensed page incomplete"))
                    ((not rights)
                     (let* ((vertex (hash-get positions (car origins)))
                            (group (vector-ref owner vertex)))
                       (fill origins (force (vector-ref targets group)) write)))
                    ((null? rights) (fill (cdr origins) #f write))
                    (else
                     (##s64vector-set! destination write (car origins))
                     (##s64vector-set! destination (fx+ write 1) (car rights))
                     (fill origins (cdr rights) (fx+ write 2)))))))
        (make-relation-view index.source version 0 'total count groups
          (lambda (columns key consume) (parts columns key (lambda (_ a b) (consume (list a b)))))
          contains? #f (make-paged-binary-visitors parts parts #f #f
                          (cons (condensed-order-labels order) #f) stage))))))

;; A held Result keeps witness inputs but cannot retain the Session's
;; preceding partition purely because it published a merging edit.
(def (gerbil-ascent-condensed-witness-index (index :- condensed-closure)) => condensed-closure
  (if (or index.merge-undo index.cross)
    (make-condensed-closure index.source index.size index.positions index.labels
      index.adjacent index.members index.owner index.direct index.incoming index.reach index.order #f #f)
    index))

(defstruct condensed-witness (identity version path) final: #t)

(def (condensed-witness-vertices (proof :- condensed-witness))
  (map values proof.path))

;; This read-only search records one nonempty path from the captured graph.
;; It charges every inspected edge and never returns a partial witness.
(def (gerbil-ascent-condensed-witness (index :- condensed-closure) (version : :fixnum) from to budget)
  (unless (and (exact-integer? budget) (>= budget 0))
    (error "invalid ASCENT closure witness budget" budget))
  (let ((x (and (fixnum? from) (hash-get index.positions from)))
        (y (and (fixnum? to) (hash-get index.positions to))))
    (and x y (bit-set? (vector-ref index.owner y) (vector-ref index.reach (vector-ref index.owner x)))
         (let/cc finish
           (let* ((width (vector-length index.labels))
                  (parents (make-vector width #f)) (queue (make-vector width)) (after 1))
             (vector-set! parents x x)
             (vector-set! queue 0 x)
             (let search ((head 0))
               (when (< head after)
                 (let (v (vector-ref queue head))
                   (for-neighbor (next (vector-ref index.adjacent v))
                    (when (zero? budget) (finish #f))
                    (set! budget (- budget 1))
                    (when (= next y)
                      (let trace ((at v) (path (list to)))
                        (let (path (cons (vector-ref index.labels at) path))
                          (if (= at x) (finish (make-condensed-witness index.source version path))
                            (trace (vector-ref parents at) path)))))
                    (unless (vector-ref parents next)
                      (vector-set! parents next v)
                      (vector-set! queue after next)
                      (set! after (+ after 1)))))
                 (search (+ head 1))))
             #f)))))

(def (gerbil-ascent-verify-condensed-witness (index :- condensed-closure) (version : :fixnum) proof) => :boolean
  (if (and (condensed-witness? proof)
           (eq? index.source (condensed-witness-identity proof))
           (= version (condensed-witness-version proof))
           (let (path (condensed-witness-path proof))
             (and (pair? (cdr path))
                  (let check ((left (hash-get index.positions (car path))) (rest (cdr path)))
                    (and left
                         (or (null? rest)
                             (let (right (hash-get index.positions (car rest)))
                               (and (neighbor-offset (vector-ref index.adjacent left) right)
                                    (check right (cdr rest))))))))))
    #t #f))
