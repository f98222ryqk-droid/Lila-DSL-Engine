define i32 @renderTileVecCore(i32 %i, i32 %j) {
entry:
  br label %tile
tile:
  %k = phi i32 [ 0, %entry ], [ %k.next, %tile ]
  %addr = mul i32 %k, %i
  %addr2 = add i32 %addr, %j
  %acc = add i32 %acc, %addr2
  %k.next = add i32 %k, 1
  %cond = icmp ult i32 %k.next, 8
  br i1 %cond, label %tile, label %exit
exit:
  ret i32 %acc
}
