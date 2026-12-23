; ggxSpec — present.zig's v86.4 RATIONAL GGX (the exact D_GGX, zero
; pow() calls): d = nh2·(a2−1) + 1; spec = (a2·82) / (d·d) —
; a2_over_pi as Q8 (0.31831·256 ≈ 82). The per-tile loop accumulates
; the specular across 8 samples (the workgroup(8,8) row walk).
define i32 @ggxSpec(i32 %nh2, i32 %a2) {
entry:
  br label %spec
spec:
  %k = phi i32 [ 0, %entry ], [ %k.next, %spec ]
  %d1 = sub i32 %a2, 1
  %d2 = mul i32 %nh2, %d1
  %d = add i32 %d2, 1
  %dd = mul i32 %d, %d
  %num = mul i32 %a2, 82
  %s = udiv i32 %num, %dd
  %t = mul i32 %k, %s
  %acc = add i32 %acc, %t
  %k.next = add i32 %k, 1
  %cond = icmp ult i32 %k.next, 8
  br i1 %cond, label %spec, label %exit
exit:
  ret i32 %acc
}
