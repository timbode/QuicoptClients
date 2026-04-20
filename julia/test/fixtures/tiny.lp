\ Tiny feasible LP with known optimum
\ max  x1 + 2 x2
\ s.t. x1 + x2 <= 4
\      x1, x2 <= 3
\      x1, x2 >= 0
\ Optimum: x1=1, x2=3, objective = 7

maximize
  obj: x1 + 2 x2

subject to
  c1: x1 + x2 <= 4

bounds
  0 <= x1 <= 3
  0 <= x2 <= 3

end
