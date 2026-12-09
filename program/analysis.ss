;;; -*- Gerbil -*-
;;; SPDX-FileCopyrightText: 2026 tao3k team and Contributors
;;; SPDX-License-Identifier: Apache-2.0 AND LGPL-2.1-or-later

;;; Immutable declaration schema and rule-plan cache shared by evaluation engines.
(import (only-in :gerbil/runtime/hash HashTable Locker make-locked-hash-table)
        (only-in :clan/poo/object .ref)
        (only-in "scheme-checked.ss" relational-scalar?)
        (only-in "update-selection.ss" gerbil-ascent-update-eligible?)
        (only-in :gerbil-ascent/core/positive-plan gerbil-ascent-pure-positive-plan?)
        (only-in :gerbil-ascent/core/dependency-graph gerbil-ascent-graph-close!)
        (only-in :gerbil-ascent/table/provider gerbil-ascent-canonical-hash-index-provider?)
        (only-in :gerbil-ascent/table/storage gerbil-ascent-storage-engine-extension
                 gerbil-ascent-canonical-set-storage-provider?))

(export gerbil-ascent-program-analysis gerbil-ascent-program-schema
        gerbil-ascent-stable-scalar-schema? gerbil-ascent-scalar-set-plans?
        gerbil-ascent-positive-rule-plans? gerbil-ascent-static-prefix-affected)

;; Program declarations are POO values. Their lowered rule plan is immutable
;; and can be shared; each evaluation still creates its own relation state.
(def +program-analysis-cache+
  (HashTable
   (make-locked-hash-table
    (HashTable (make-table test: eq? weak-keys: #t))
    (Locker (make-mutex 'ascent-program-analysis)))))
(def +program-schema-cache+
  (HashTable
   (make-locked-hash-table
    (HashTable (make-table test: eq? weak-keys: #t))
    (Locker (make-mutex 'ascent-program-schema)))))

;;; Omit a custom hash so Gambit selects its GC-aware identity backend.
;;; Keep the SDK HashTable adapter and the same lock on primitive operations.
;;; Primitive table access owns its lock. Declaration inspection and caller
;;; builders stay outside critical sections; failed builds publish nothing.
(def (gerbil-ascent-program-analysis program (relations : :list) (rules : :list) (build : :procedure))
  (let (cached (hash-get +program-analysis-cache+ program))
    (if (and cached
             (eq? relations (vector-ref cached 0))
             (eq? rules (vector-ref cached 1)))
      cached
      (let (fresh (build))
        (hash-put! +program-analysis-cache+ program fresh)
        fresh))))

;;; Schema cache keys include declaration identity, so replacing relations
;;; cannot reuse old names, arities, or provider dispatch slots.
(def (gerbil-ascent-program-schema program (relations : :list))
  (let (cached (hash-get +program-schema-cache+ program))
    (if (and cached (eq? relations (vector-ref cached 0)))
      cached
      (let* ((count (length relations))
             (names (make-vector count #f))
             (arity (make-vector count #f))
             (field-checkers (make-vector count #f))
             (field-predicates (make-vector count []))
             (positions (make-hash-table-eq))
             (index-providers (make-vector count #f))
             (storage-extensions (make-vector count #f))
             (lattice-joins (make-vector count #f))
             (kinds (make-vector count #f))
             (storage-providers (make-vector count #f)))
        (for-each
         (lambda (relation index)
           (let* ((name (.ref relation 'name))
                  (width (.ref relation 'arity))
                  (kind (.ref relation 'storage-kind))
                  (predicates (.ref relation 'field-predicates)))
             (unless (and (symbol? name) (not (hash-get positions name))
                          (exact-integer? width) (<= 0 width)
                          (memq kind '(relation lattice))
                          (or (eq? kind 'relation) (> width 0))
                          (list? predicates)
                          (or (null? predicates)
                              (= (length predicates) width))
                          (andmap procedure? predicates))
               (error "invalid or duplicate ASCENT relation" name))
             (vector-set! names index name)
             (vector-set! arity index width)
             (vector-set! kinds index kind)
             (hash-put! positions name (+ index 1))
             (when (pair? predicates)
               (vector-set! field-predicates index predicates)
               (vector-set! field-checkers index
                 (lambda (row)
                   (for-each
                    (lambda (predicate value)
                      (unless (predicate value)
                        (error "ASCENT relation field type mismatch"
                               name row)))
                    predicates row))))
             (vector-set! index-providers index
               (.ref relation 'index-provider))
             (if (eq? kind 'lattice)
               (let (join (.ref relation 'join))
                 (unless (procedure? join)
                   (error "invalid ASCENT lattice join" name))
                 (vector-set! lattice-joins index join))
               (let (provider (.ref relation 'storage-provider))
                 (vector-set! storage-providers index provider)
                 (vector-set! storage-extensions index
                   (gerbil-ascent-storage-engine-extension provider width))))))
         relations (iota count))
        (let (fresh (vector relations names arity field-checkers positions
                            index-providers storage-extensions lattice-joins
                            kinds storage-providers field-predicates))
          (hash-put! +program-schema-cache+ program fresh)
          fresh)))))


(def (gerbil-ascent-stable-scalar-schema? relations) => :boolean
  ;; Only trusted scalar field predicates certify stable equality without
  ;; scanning unchecked source values or invoking user code.
  (using (relations :- :list)
    (if (andmap
         (lambda (relation)
           (let (predicates (.ref relation 'field-predicates))
             (and (or (zero? (.ref relation 'arity)) (pair? predicates))
                  (andmap (lambda (predicate)
                            (or (eq? predicate relational-scalar?) (eq? predicate exact-integer?)))
                          predicates))))
         relations)
      #t #f)))

(def (gerbil-ascent-scalar-set-plans? program analysis storage-providers index-providers lattice-joins) => :boolean
  (using ((analysis :- :vector) (storage-providers :- :vector)
          (index-providers :- :vector) (lattice-joins :- :vector))
    (if (and (gerbil-ascent-update-eligible? program)
             (andmap (lambda (plans)
                       (andmap (lambda (rule) (gerbil-ascent-pure-positive-plan? (vector-ref rule 5)))
                               plans))
                     (vector->list (vector-ref analysis 5)))
             (andmap gerbil-ascent-canonical-set-storage-provider? (vector->list storage-providers))
             (andmap gerbil-ascent-canonical-hash-index-provider? (vector->list index-providers))
             (andmap not (vector->list lattice-joins)))
      #t #f)))

(def (gerbil-ascent-positive-rule-plans? rule-plans) => :boolean
  (using (rule-plans :- :list)
    (if (andmap (lambda (rule)
                  (andmap (lambda (clause) (eq? (vector-ref clause 0) 'atom))
                          (vector-ref rule 1)))
                rule-plans)
      #t #f)))


(def (gerbil-ascent-static-prefix-affected (analysis : :vector) (count : :fixnum)
                                           (position-of : :procedure) (sources : :list))
  (let (affected (make-vector count #f))
    (for-each (lambda (name) (vector-set! affected (position-of name) #t)) sources)
    (gerbil-ascent-graph-close! (vector-ref analysis 6) affected)
    affected))
