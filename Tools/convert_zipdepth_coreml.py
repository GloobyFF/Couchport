# Rebuilds Resources-visionOS/ZipDepth.mlpackage from github.com/fabiotosi92/ZipDepth (MIT).
# Run on a Mac: pip install torch coremltools; clone ZipDepth; edit the two paths below; python3 this.py

import sys, types, numpy as np, torch, torch.nn.functional as F
sys.path.insert(0, 'ZipDepth'); sys.path.insert(0, 'ZipDepth/scripts')
from export import load_model
import coremltools as ct
H, W = 288, 512
m = load_model('checkpoints/zipdepth_base_npu.pth', 'base', 'balanced', 'cpu', upsample_unfold=False)
s16 = (H // 16, W // 16)
for mod in m.modules():
    n = type(mod).__name__
    if n == 'GlobalContextBlock':
        def f(self_m, x, _h=s16[0], _w=s16[1]):
            return x + self_m.transform(F.avg_pool2d(x, kernel_size=(_h, _w)))
        mod.forward = types.MethodType(f, mod)
    elif n == 'StripPoolingAttention':
        def f(self_m, x):
            B, C, h, w = x.shape
            return x * self_m.gate_conv(F.adaptive_avg_pool2d(x, (h, 1)) + F.adaptive_avg_pool2d(x, (1, w)))
        mod.forward = types.MethodType(f, mod)
cs = m.encoder.cross_scale
def csf(self_cs, xh, xl, _s=s16):
    lo = F.interpolate(self_cs.low_to_high(xl), size=_s, mode='nearest')
    hi = F.avg_pool2d(self_cs.high_to_low(xh), 2, 2)
    return xh + lo * 0.3, xl + hi * 0.3
cs.forward = types.MethodType(csf, cs)
x = torch.rand(1, 3, H, W)
with torch.no_grad():
    ref = m(x)
print('torch out', tuple(ref.shape))
tr = torch.jit.trace(m, x)
ml = ct.convert(tr, inputs=[ct.ImageType(name='image', shape=(1, 3, H, W), scale=1/255.0, color_layout=ct.colorlayout.RGB)],
                outputs=[ct.TensorType(name='depth')],
                convert_to='mlprogram', minimum_deployment_target=ct.target.iOS17,
                compute_precision=ct.precision.FLOAT16)
ml.short_description = 'ZipDepth-base (MIT, Fabio Tosi et al.) monocular relative inverse depth, 512x288. Larger = nearer.'
ml.author = 'ZipDepth authors (MIT); converted for Couchport'
ml.license = 'MIT'
ml.save('Resources-visionOS/ZipDepth.mlpackage')
print('saved')
