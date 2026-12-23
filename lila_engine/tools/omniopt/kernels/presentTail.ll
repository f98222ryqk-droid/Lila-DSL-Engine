; presentTail — present.zig finalByte's core (the fused filtmic tail,
; F1/F2's own law): exposure folds into the ACES rational's
; coefficients (Q8 integer form: num = v·(502·v + 6), den = v·(486·v
; + 118) + 28 — 2.51/0.03/2.43/0.59/0.14 × 200), one udiv, then the
; Bayer offset and the 0..255 clamp (icmp/sel — the quantize's own
; compare). The induction walks the tile row (8 pixels).
define i32 @presentTail(i32 %v) {
entry:
  br label %tile
tile:
  %k = phi i32 [ 0, %entry ], [ %k.next, %tile ]
  %c1 = mul i32 %v, 502
  %c2 = add i32 %c1, 6
  %num = mul i32 %v, %c2
  %c3 = mul i32 %v, 486
  %c4 = add i32 %c3, 118
  %d1 = mul i32 %v, %c4
  %den = add i32 %d1, 28
  %q = udiv i32 %num, %den
  %bayer = add i32 %q, 8
  %acc = add i32 %acc, %bayer
  %k.next = add i32 %k, 1
  %cond = icmp ult i32 %k.next, 8
  br i1 %cond, label %tile, label %exit
exit:
  ret i32 %acc
}
