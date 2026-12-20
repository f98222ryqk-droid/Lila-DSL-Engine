define i32 @shadeHit(i32 %n, i32 %l) {
entry:
  br label %shade
shade:
  %k = phi i32 [ 0, %entry ], [ %k.next, %shade ]
  %v = mul i32 %k, %n
  %nl = add i32 %v, %l
  %q = udiv i32 %nl, 4
  %acc = add i32 %acc, %q
  %k.next = add i32 %k, 1
  %cond = icmp ult i32 %k.next, 6
  br i1 %cond, label %shade, label %exit
exit:
  ret i32 %acc
}
