# SPDX-FileCopyrightText: 2026 ReelMend contributors
# SPDX-License-Identifier: GPL-3.0-only
"""Build-time only. Run with Python 3.12, torch 2.8 and coremltools 9."""
from pathlib import Path
from urllib.request import urlopen
from hashlib import sha256
from io import BytesIO
import sys
import numpy as np
import torch
import torch.nn as nn
import coremltools as ct

URL = 'https://github.com/xinntao/Real-ESRGAN/releases/download/v0.2.5.0/realesr-general-x4v3.pth'
DIGEST = '8dc7edb9ac80ccdc30c3a5dca6616509367f05fbc184ad95b731f05bece96292'
raw = Path(sys.argv[1]).read_bytes() if len(sys.argv)>1 else urlopen(URL,timeout=120).read()
if sha256(raw).hexdigest()!=DIGEST:
    raise SystemExit('Unexpected checkpoint digest')
weights = torch.load(BytesIO(raw),map_location='cpu',weights_only=True)['params']
# Xintao Wang's compact Real-ESRGAN. The pretrained trunk runs at camera
# resolution. Project the 48 output features onto four 2x2 luma residuals per
# pixel, equivalent to pixel shuffle + luma + 2:1 area reduction. No RGB recoloring.
luma = torch.tensor([.2126,.7152,.0722],dtype=torch.float32)
def reduce_head(tensor):
    groups=tensor.float().reshape(3,2,2,2,2,-1).mean(dim=(2,4)).reshape(3,4,-1)
    return torch.einsum('c,csn->sn',luma,groups).reshape(4,*tensor.shape[1:])
class Detail(nn.Module):
    def __init__(self):
        super().__init__()
        layers=[]
        for n in range(33):
            layers.extend([nn.Conv2d(3 if n==0 else 64,64,3,padding=1),nn.PReLU(64)])
        self.body=nn.Sequential(*layers,nn.Conv2d(64,4,3,padding=1))
        for key in ['body.66.weight','body.66.bias']:
            weights[key]=reduce_head(weights[key])
        self.load_state_dict(weights, strict=True)
        self.register_buffer("luma",luma.reshape(1,3,1,1))
    def forward(self,x):
        value=torch.nn.functional.pixel_shuffle(self.body(x),2)
        # The trained residual assumes a nearest-neighbor skip connection.
        # Rebase it onto smooth resampling before blending into original pixels.
        y=(x*self.luma).sum(dim=1,keepdim=True)
        nearest=torch.nn.functional.interpolate(y,scale_factor=2,mode='nearest')
        smooth=torch.nn.functional.interpolate(y,scale_factor=2,mode='bilinear',align_corners=False)
        detail=value+(nearest-smooth)
        return torch.clamp(detail*510+128,0,255)
model=Detail().eval()
side=384
torch.set_num_threads(4)
x=torch.rand(1,3,side,side)
with torch.inference_mode():
    traced=torch.jit.trace(model,x,check_trace=False)
net=ct.convert(traced,convert_to='mlprogram',minimum_deployment_target=ct.target.macOS15,
               inputs=[ct.ImageType(name='image',shape=x.shape,scale=1/255.,color_layout=ct.colorlayout.RGB)],
               outputs=[ct.ImageType(name='residual',color_layout=ct.colorlayout.GRAYSCALE)],
               compute_precision=ct.precision.FLOAT16,skip_model_load=True)
net.author='Xintao Wang (Real-ESRGAN), adapted for ReelMend'
net.license='BSD-3-Clause. See RealESRGAN-LICENSE.txt.'
net.short_description='Luminance detail residual adapted from realesr-general-x4v3'
net.user_defined_metadata['sourceURL']=URL
net.user_defined_metadata['sha256']=DIGEST
net.save(str(Path(__file__).resolve().parent/'Models'/'Detail.mlpackage'))
