define i32 @shadeHitBaked(i32 %unused) {
entry:
  br label %s
s:
  %k = phi i32 [ 0, %entry ], [ %k.next, %s ]
  %v = mul i32 %k, 8
  %nl = add i32 %v, 4
  %q = udiv i32 %nl, 4
  %acc = add i32 %acc, %q
  %k.next = add i32 %k, 1
  %cond = icmp ult i32 %k.next, 6
  br i1 %cond, label %s, label %exit
exit:
  ret i32 %acc
}
