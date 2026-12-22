"""Interval check of every lazily reduced step in gen_verifier_fast.py, and its rounding formulas on
every residue modulo q. Needs numpy."""
import sys, numpy as np
sys.path.insert(0, __file__.rsplit('/', 1)[0]); import gen_verifier_fast as G
Q=G.Q; LIM=1<<31
def sh(b): assert 0<=b<LIM,('shoup input',b/Q); return max(( (b*z) - ((b*G.zp(z))>>32)*Q for z in (1,Q-1)), default=0) and (Q + (b*Q>>32) + 1)
# forward: start < q + 2^17, two radix-4 passes x3 then one radix-2
def fwd(v):
    for _ in range(3):
        u=sh(v); assert u<=2*Q; c=v+2*Q; d=v+2*Q; e=sh(d); f=sh(v+u); assert max(e,f)<=2*Q
        v=max(c+e, c+2*Q, v+u+f, v+u+2*Q)
    b=sh(v); assert b<=2*Q; return v+2*Q
m=max(fwd(Q+(1<<17)), fwd((1023<<13)))
print('ntt output < %.1f q'%(m/Q))
for A,name in ((Q-1,'canonical key'),((1<<25)-1,'any key bytes')):
    lane=5*(A*m+Q*A*m); print(name,'lane < 2^%.1f'%np.log2(float(lane))); assert lane<(1<<80)
K=((1<<80)//Q+1)*Q; assert K>=lane and lane+K<1<<81
mm=(1<<86)//Q
def barrett(v): return v-((((v>>22)*mm)>>64)*Q)
import random
hi=max(barrett(v) for v in [lane+K,K,lane]+[random.randrange((lane+K)) for _ in range(300000)])
# analytic: v - floor(floor(v/2^22)*mm/2^64)*q < q + 2^22 + (v/2^86)*q + 1
an=Q+(1<<22)+((lane+K)*Q>>86)+Q//2**20+1; print('barrett analytic < %.3f q'%(an/Q)); assert an<=2*Q
a=max(an,sh(an))
for k1,k2 in ((2,4),(8,16),(32,64)):
    assert a<=k1*Q; t=a+k1*Q; r=sh(t); two=2*a; assert max(two,2*r)<=k2*Q; o=sh(two+k2*Q); a=max(2*two,2*r,o)
print('intt output < %.1f q'%(a/Q))
mb=(1<<55)//Q+1; Y=a+95232; assert Y*(mb*Q-(1<<55))<1<<55 and Y*mb<1<<64 and Y//Q<512
r=np.arange(Q,dtype=np.int64); y=(r+95232)%Q; r1=(y*((1<<41)//190464))>>41
# FIPS 204 Decompose
g=95232; r0=r%(2*g); r0=np.where(r0>g,r0-2*g,r0); e=(r-r0)==Q-1; w1=np.where(e,0,(r-r0)//(2*g)); w0=np.where(e,r0-1,r0)
assert (r1==w1).all()
want=np.where(w0>0,(w1+1)%44,(w1-1)%44); got=np.where(y>95232+190464*r1, np.where(r1==43,0,r1+1), r1+44*(r1==0)-1)
print('hint mismatches over all residues:', int((want!=got).sum())); assert (want==got).all()
print('ALL BOUNDS OK')
