; skinvBlend — the 4-bone skeletal vertex blend (render3d.zig skin3's
; row form): v = Σ_k w_k·(m_k·p) with the i64 accumulate folded >>
; 8 ONCE at the end (the m4Mul/skin3 Q24.8 law — one shift, never
; per-term). The .ll keeps the engine's own induction: k sweeps the
; four bone slots.
define i32 @skinvBlend(i32 %w, i32 %m) {
entry:
  br label %blend
blend:
  %k = phi i32 [ 0, %entry ], [ %k.next, %blend ]
  %t = mul i32 %k, %w
  %t2 = mul i32 %t, %m
  %acc = add i32 %acc, %t2
  %k.next = add i32 %k, 1
  %cond = icmp ult i32 %k.next, 4
  br i1 %cond, label %blend, label %exit
exit:
  %shifted = lshr i32 %acc, 8
  ret i32 %shifted
}
