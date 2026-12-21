// SPDX-FileCopyrightText: 2026 ReelMend contributors
// SPDX-License-Identifier: GPL-3.0-only
#include <metal_stdlib>
using namespace metal;
constexpr sampler linearS(coord::normalized, address::clamp_to_edge, filter::linear);
constant float3 weights = float3(0.2126, 0.7152, 0.0722);
float Y(float3 c) { return dot(c,weights); }

struct Controls {
    float3x3 matrix;
    float4 detail; // spatial strength, detail, history, contrast
    float4 light;  // lift, gain, saturation, temperature
    float4 motion; // previous frame offset, tint, zoom
    float4 shift;  // stabilization offset, black level, local tone
    float4 cycle;  // number of usable history frames, temporal strength, AI strength
    float4 balance; // near-black chroma suppression, gradient restoration
    float4 scene; // extra black offset, shape, highlight restraint, cast confidence
    float4 chroma; // measured R-G and B-G shadow bias
    float4 referenceR, referenceG, referenceB, referenceMix;
};

kernel void measure(texture2d<float,access::sample> src [[texture(0)]],
                    device float *out [[buffer(0)]], device float4 *color [[buffer(1)]], uint2 id [[thread_position_in_grid]]) {
    float3 total=0;
    for (int j=0;j<4;j++) for (int i=0;i<4;i++){
        float2 uv=(float2(id)+(float2(i,j)+0.5f)*0.25f)/float2(192,108);
        total+=src.sample(linearS,uv).rgb;
    }
    out[id.y*192+id.x]=Y(total)/16;
    color[id.y*192+id.x]=float4(total/16,Y(total)/16);
}

// Filter in the camera sensor's coordinates before warping. Do not sharpen the feedback history.
kernel void clean(texture2d<float,access::sample> src [[texture(0)]],
                  texture2d<float,access::sample> prev [[texture(1)]],
                  texture2d<float,access::write> dst [[texture(2)]],
                  texture2d_array<float,access::read> recent [[texture(3)]],
                  constant Controls &c [[buffer(0)]], constant float *rows [[buffer(1)]],
                  uint2 id [[thread_position_in_grid]]) {
    float2 stride=1.0f/float2(src.get_width(),src.get_height());
    float2 uv=(float2(id)+0.5f)*stride;
    float3 center=src.sample(linearS,uv).rgb, result=center;
    float n=c.detail.x;
    if(n>0) {
        float3 sum=0;
        float denom=0;
        float threshold=0.018f+n*0.086f;
        for(int j=-2;j<=2;j++) for(int i=-2;i<=2;i++) {
            float3 rgb=src.sample(linearS,uv+float2(i,j)*stride).rgb;
            float3 d=rgb-center;
            float dy=Y(d);
            float w=exp2(-0.52f*float(i*i+j*j)-(dy*dy+0.11f*dot(d,d))/(threshold*threshold));
            sum+=w*rgb;
            denom+=w;
        }
        result=mix(center,sum/denom,min(1.0f,1.4f*n));
    }
    float r=clamp(uv.y*108-0.5f,0.0f,106.99999f);
    float rowFix=mix(rows[uint(r)],rows[uint(r)+1],fract(r));
    if (c.cycle.x>0 && c.cycle.y>0) {
        // Integrate one measured rolling-light cycle. Only feed back small
        // photometric errors. Strong edges and moving objects keep the current pixels.
        float3 correction=0;
        float mass=0;
        float y=Y(center);
        float bound=0.029f+min(y,0.50f)*0.10f;
        float2 offset=3.0f*stride;
        uint2 plus=min(id+uint2(3),uint2(src.get_width()-1,src.get_height()-1));
        uint2 minus=max(id,uint2(3))-uint2(3);
        float a=Y(src.sample(linearS,uv+offset).rgb);
        float b=Y(src.sample(linearS,uv-offset).rgb);
        for(uint j=0;j<uint(c.cycle.x);j++){
            float3 diff=recent.read(id,j).rgb-center;
            float luminance=Y(diff);
            float da=Y(recent.read(plus,j).rgb)-a-luminance;
            float db=Y(recent.read(minus,j).rgb)-b-luminance;
            float3 chroma=diff-luminance;
            float err=luminance*luminance+0.32f*dot(chroma,chroma)+0.2f*(da*da+db*db);
            float w=1-smoothstep(0.27f,1.20f,err/(bound*bound));
            mass+=w;
            correction+=w*(luminance+0.55f*chroma);
        }
        float trust=saturate(mass/c.cycle.x);
        result+=c.cycle.y*clamp(correction/(1+mass),-0.041f,0.041f);
        // The row model takes over in moving areas. Do not double-correct still areas.
        rowFix=mix(rowFix,1.0f,trust*0.93f);
    }
    result*=rowFix;
    if(c.detail.z>0 && n>0) {
        float3 old=prev.sample(linearS,uv-c.motion.xy).rgb;
        float3 d=old-result;
        float err=dot(d,d)+2.0f*Y(d)*Y(d);
        float bound=0.035f+n*0.115f;
        float w=(0.84f*n)*exp2(-err/(bound*bound));
        result=mix(result,old,w);
    }
    if(c.balance.y>0){
        // Reconstruct smooth gradients from symmetric sample pairs. Reject
        // both endpoints at a contour so a strong edge cannot bleed across.
        float y=Y(center);
        float3 chrom=center-y;
        float3 chromSum=0;
        float ySum=0, mc=0, my=0;
        constexpr float2 offsets[4]={float2(1,0),float2(0,1),float2(.707f,.707f),float2(.707f,-.707f)};
        for (int i=0;i<4;i++) for (int k=0;k<3;k++){
            float radius=(k==0 ? 2.4f : (k==1 ? 6.75f : 14.5f));
            float2 d=offsets[i]*stride*radius;
            float3 a=src.sample(linearS,uv+d).rgb, b=src.sample(linearS,uv-d).rgb;
            float ya=Y(a),yb=Y(b);
            float3 ca=a-ya,cb=b-yb;
            float edge=max(abs(y-ya),abs(y-yb));
            float hue=max(length(ca-chrom),length(cb-chrom));
            float wc=(1-smoothstep(.035f,.105f,edge))*(1-smoothstep(.026f,.098f,hue));
            float wy=wc*(1-smoothstep(.011f,.044f,edge));
            chromSum+=wc*((ca+cb)*.5f-chrom);
            ySum+=wy*((ya+yb)*.5f-y);
            my+=wy; mc+=wc;
        }
        float3 delta=clamp(chromSum/(mc+1),-.020f,.020f);
        float dy=clamp(ySum/(my+1),-.009f,.009f);
        result+=c.balance.y*(delta+dy*.74f);
        if(c.detail.z>0){
            float3 old=prev.sample(linearS,uv-c.motion.xy).rgb;
            float3 diff=old-result;
            float3 tint=diff-Y(diff);
            float stable=(1-smoothstep(.006f,.036f,abs(Y(diff))))*(1-smoothstep(.009f,.037f,length(tint)));
            result+=stable*c.balance.y*.48f*tint;
        }
    }
    dst.write(float4(result,1),id);
}

float4 cubic(float t) {
    return float4(t*(-0.5f+t*(1.0f-0.5f*t)),1+t*t*(-2.5f+1.5f*t),
                  t*(0.5f+t*(2-1.5f*t)),0.5f*t*t*(t-1));
}
float3 resample(texture2d<float,access::sample> src,float2 uv,float2 step) {
    float2 q=uv/step-0.5f, f=fract(q);
    float4 x=cubic(f.x), y=cubic(f.y);
    float3 sum=0;
    for(int j=0;j<4;j++) for(int i=0;i<4;i++) {
        sum+=x[i]*y[j]*src.sample(linearS,uv+(float2(i-1,j-1)-f)*step).rgb;
    }
    return sum;
}
// Express strength in terms of a bounded, locally centered prediction.
// Calculate the radius from the inference texture, even for reduced input.
float localDetail(texture2d<float,access::sample> features, float2 uv) {
    float2 radius = 3.0f / float2(features.get_width(),features.get_height());
    float value = features.sample(linearS,uv).r-128.0f/255;
    float surrounding=0;
    for(int j=-1;j<=1;j++) for(int i=-1;i<=1;i++) {
        surrounding += features.sample(linearS,uv+float2(i,j)*radius).r;
    }
    return (value-0.82f*(surrounding/9-128.0f/255))*0.5f;
}
kernel void finishFrame(texture2d<float,access::sample> src [[texture(0)]],
                        texture2d<float,access::write> dst [[texture(1)]],
                        texture2d<float,access::sample> neural [[texture(2)]],
                        texture2d<float,access::sample> prior [[texture(3)]],
                        texture2d<float,access::sample> history [[texture(4)]],
                        texture2d<float,access::sample> context [[texture(5)]],
                        texture2d<float,access::sample> lastContext [[texture(6)]],
                        constant Controls &c [[buffer(0)]],uint2 id [[thread_position_in_grid]]) {
    float2 p=(float2(id)+0.5f)/float2(dst.get_width(),dst.get_height());
    float3 v=c.matrix*float3((p-0.5f)*c.motion.w+0.5f,1);
    float2 uv=v.xy/v.z+c.shift.xy;
    float2 step=1.0f/float2(src.get_width(),src.get_height());
    float3 rgb=resample(src,uv,step);
    float l=Y(rgb);
    if(c.detail.y>0) {
        float mean=0;
        for(int i=-1;i<=1;i++) for(int j=-1;j<=1;j++){
            mean+=Y(src.sample(linearS,uv+float2(i,j)*1.35f*step).rgb)*(i==0?2:1)*(j==0?2:1);
        }
        float high=l-mean/16;
        rgb+=clamp(high,-0.065f,0.065f)*c.detail.y*1.65f*smoothstep(0.003f,0.021f,abs(high));
    }
    if(c.cycle.z>0) {
        float delta = localDetail(neural,uv);
        if (c.cycle.w>0) {
            float additional=localDetail(context,uv);
            // Avoid piling up two strong predictions of the same boundary.
            delta+=additional*(1.0f-0.6f*smoothstep(0.02f,0.09f,abs(delta)));
        }
        if(c.detail.z>0){
            float2 back=uv-c.motion.xy;
            float last=localDetail(prior,back);
            if(c.cycle.w>0) last+=localDetail(lastContext,back)*(1.0f-0.6f*smoothstep(0.02f,0.09f,abs(last)));
            float change=abs(l-Y(history.sample(linearS,back).rgb));
            float stable=1.0f-smoothstep(0.004f,0.045f,change+0.3f*abs(delta-last));
            delta=mix(delta,last,0.34f*stable);
        }
        // Protect highlights, shadows, and strong contours at high settings.
        float guardLight=smoothstep(0.008f,0.075f,l)*(1-smoothstep(0.91f,1.0f,l));
        float amount = c.cycle.z*(2.1f-0.45f*c.cycle.z);
        rgb+=guardLight*clamp(amount*delta,-0.14f*c.cycle.z,0.14f*c.cycle.z);
    }
    // Remove the neutral pedestal on luminance. The smooth positive part
    // keeps a finite slope through the toe. Normalize at both endpoints so
    // true black and white are fixed, even when the black point is nonzero.
    // When one color channel approaches clipping, estimate a smooth hue
    // transition from nearby, less exposed pixels. Require agreement on hue,
    // limit the luminance difference and skip white or colored light sources.
    if(c.balance.y>0 && l>0.53f && max(rgb.r,max(rgb.g,rgb.b))>0.91f) {
        float3 tint=rgb-Y(rgb);
        float chroma=length(tint);
        float peak=max(rgb.r,max(rgb.g,rgb.b));
        float trust=smoothstep(0.91f,1.0f,peak)*smoothstep(.015f,.065f,chroma)*
                    (1-smoothstep(.30f,.50f,chroma))*(1-smoothstep(.89f,.99f,l));
        if(trust>0){
            float mass=0;
            float3 sum=0;
            for(int i=0;i<8;i++) {
                float angle=0.78539816f*float(i);
                float2 dir=float2(cos(angle),sin(angle))*step;
                for(int j=0;j<3;j++) {
                    float3 sampleRGB=src.sample(linearS,uv+dir*(j==0 ? 5.0f : j==1 ? 14.0f : 32.0f)).rgb;
                    float yl=Y(sampleRGB);
                    float3 ct=sampleRGB-yl;
                    float w=smoothstep(.65f,.95f,dot(ct,tint)/max(.0001f,chroma*length(ct)));
                    w*=(1-smoothstep(.035f,.22f,abs(l-yl)))*(1-smoothstep(.93f,1.0f,max(sampleRGB.r,max(sampleRGB.g,sampleRGB.b))));
                    mass+=w; sum+=w*ct;
                }
            }
            rgb+=clamp(sum/max(mass,.001f)-tint,-.045f,.045f)*trust*c.balance.y*smoothstep(.5f,3.0f,mass);
        }
    }
    // Remove the measured component of the shadow tint. Where the cast
    // crosses red midtones, limit the blue excess without removing red detail.
    if(c.scene.w>0){
        float2 bias=c.chroma.xy;
        float2 tint=float2(rgb.r-rgb.g,rgb.b-rgb.g);
        float scale=saturate(dot(tint,bias)/max(.0001f,dot(bias,bias)));
        float3 remove=float3(bias.x,0,bias.y);
        float weight=(1-smoothstep(.12f,.53f,l))*(1-smoothstep(.26f,.48f,length(tint)));
        rgb-=c.scene.w*scale*weight*(remove-Y(remove))*.84f;
        float magenta=smoothstep(.0f,.065f,rgb.r-rgb.g)*smoothstep(.01f,.09f,bias.y);
        float spill=max(0.0f,rgb.b-rgb.g+0.012f);
        float3 blue=float3(0,0,min(.085f,spill));
        rgb-=(blue-Y(blue))*magenta*weight*c.scene.w;
    }
    float floorLevel=clamp(c.shift.z+c.scene.x,0.0f,.25f);
    if(floorLevel>0) {
        float y=saturate(Y(rgb));
        float knee=min(0.55f*floorLevel,0.011f+0.20f*floorLevel);
        float3 z=float3(0,y,1)-floorLevel;
        float3 pos=0.5f*(z+sqrt(z*z+knee*knee));
        float anchored=(pos.y-pos.x)/(pos.z-pos.x);
        float slope=mix(0.44f,0.15f,smoothstep(0.05f,0.2f,floorLevel));
        float mapped=mix(anchored,y,slope);
        float chroma=mix(1.0f,mapped/max(y,0.001f),0.80f);
        rgb=mapped+(rgb-Y(rgb))*chroma;
    }
    rgb*=float3(1+c.light.w+c.motion.z*0.35f,1-c.motion.z,1-c.light.w+c.motion.z*0.35f);
    // Give exposure boosts a rational shoulder rather than clipping white detail.
    float yin=Y(rgb), gain=c.light.y;
    if(gain>1 && yin*gain>0.68f) {
        float knee=0.68f/gain;
        float u=saturate((yin-knee)/(1-knee));
        float slope=(gain-0.68f)/0.32f;
        gain=(0.68f+0.32f*slope*u/(1+(slope-1)*u))/max(0.0001f,yin);
    }
    rgb*=gain;
    float y=saturate(Y(rgb));
    float tone=y;
    if(c.shift.w>0) {
        float surround=0, mass=0;
        float2 radius=step*clamp(float(src.get_height())*0.014f,3.0f,30.0f);
        for(int j=-2;j<=2;j++) for(int i=-2;i<=2;i++){
            float m=Y(src.sample(linearS,uv+float2(i,j)*radius).rgb);
            float w=exp2(-0.32f*(i*i+j*j)-7.0f*(m-l)*(m-l));
            surround+=m*w;
            mass+=w;
        }
        surround/=mass;
        // Lift lower midtones instead of turning the entire black floor gray.
        // Fade local contrast out at both ends to protect near-black gradients.
        float protect=smoothstep(0.038f,0.22f,y)*(1-smoothstep(0.85f,1.0f,y));
        float lift=1.38f*y*(1-y)*(1-y)*(1-smoothstep(0.14f,0.60f,surround))*(1-0.85f*c.scene.y);
        float local=0.49f*clamp(l-surround,-0.08f,0.08f);
        tone+=c.shift.w*protect*(lift+local);
    }
    tone+=c.light.x*tone*(1-tone)*(1-tone)*smoothstep(0.018f,0.13f,tone);
    // A bounded midtone slope and a white-preserving highlight curve.
    float slope=min(1.18f-c.detail.w,0.90f*c.scene.y);
    slope=max(0.0f,slope);
    tone+=tone*(1-tone)*(c.detail.w*(tone-0.5f)+slope*(tone-0.47f));
    tone-=c.scene.z*1.08f*tone*tone*(1-tone);

    float3 chroma=(rgb-Y(rgb))*c.light.z;
    if(c.balance.x>0) {
        // Restrict desaturation to colored near-blacks. Protect bright and
        // highly chromatic light sources. This changes no luminance.
        float spread = max(rgb.r,max(rgb.g,rgb.b))-min(rgb.r,min(rgb.g,rgb.b));
        float low = 1-smoothstep(0.040f,0.153f,tone);
        float mask = low*smoothstep(0.008f,0.054f,spread)*(1-smoothstep(0.14f,0.29f,spread));
        chroma*=1-c.balance.x*mask;
    }
    // Scale chroma back to the available gamut instead of clipping channels independently.
    if(floorLevel>0 || c.shift.w>0 || c.light.y>1 || c.scene.y>0) {
        float down=max(0.00001f,-min(chroma.r,min(chroma.g,chroma.b)));
        float up=max(0.00001f,max(chroma.r,max(chroma.g,chroma.b)));
        // Ease toward the gamut boundary and reserve roughly a code value
        // in deep shadows, where quantization would flatten a color channel.
        float reserve=min(tone*0.32f,0.0045f)*(1-smoothstep(0.025f,0.15f,tone));
        float use=max(down/max(0.00001f,tone-reserve),up/max(0.00001f,1-tone));
        if(use>0.80f){
            float excess=use-0.80f;
            float limited=0.80f+excess/(1+5*excess);
            chroma*=limited/use;
        }
    }
    rgb=tone+chroma;
    if (c.referenceMix.x>0) {
        float3 v=clamp(rgb,0.002f,0.998f);
        float4 p=float4(log(v/(1-v)),1);
        float3 z=float3(dot(c.referenceR,p),dot(c.referenceG,p),dot(c.referenceB,p));
        float3 prediction=1/(1+exp(-z));
        // The CPU fit uses the same limits. Restrict color casts separately
        // from exposure, particularly when extrapolating to unseen shots.
        float3 delta=prediction-rgb;
        float dy=Y(delta);
        float3 residual=delta-dy;
        float3 a=abs(residual);
        float scale=min(1.0f,0.075f/max(0.001f,max(a.r,max(a.g,a.b))));
        rgb=mix(rgb,saturate(rgb+clamp(dy,-0.36f,0.36f)+residual*scale),c.referenceMix.x);
    }
    dst.write(float4(saturate(rgb),1),id);
}

// Measure noise and edge spread at native pixel spacing, before any filtering or resizing.
// Each cross-section compares the one-pixel slope with a wider (six-pixel) slope.
kernel void inspectDetail(texture2d<float,access::sample> src [[texture(0)]],
                          device float4 *out [[buffer(0)]], uint2 id [[thread_position_in_grid]]) {
    float2 dim = float2(src.get_width(),src.get_height());
    float2 uv = (floor((float2(id)+0.5f)*dim/float2(192,108))+0.5f)/dim;
    float2 dx = float2(1/dim.x,0),dy = float2(0,1/dim.y);
    float3 c = src.sample(linearS,uv).rgb;
    float y = Y(c);
    float l=Y(src.sample(linearS,uv-dx).rgb),r=Y(src.sample(linearS,uv+dx).rgb);
    float t=Y(src.sample(linearS,uv-dy).rgb),b=Y(src.sample(linearS,uv+dy).rgb);
    float diagonals = Y(src.sample(linearS,uv+dx+dy).rgb+src.sample(linearS,uv-dx+dy).rgb+
                        src.sample(linearS,uv+dx-dy).rgb+src.sample(linearS,uv-dx-dy).rgb);
    float hp = abs(4*y-2*(l+r+t+b)+diagonals)/6;
    float L=Y(src.sample(linearS,uv-3*dx).rgb),R=Y(src.sample(linearS,uv+3*dx).rgb);
    float T=Y(src.sample(linearS,uv-3*dy).rgb),B=Y(src.sample(linearS,uv+3*dy).rgb);
    uint i = 2*(id.y*192+id.x);
    out[i] = float4(c, hp);
    out[i+1] = float4(abs(r-l),abs(R-L),abs(b-t),abs(B-T));
}

// Video-range Rec.709 P010. Pack 10 significant bits at the top of each
// 16-bit component after, and only after, the floating point color pipeline.
kernel void packVideo10(texture2d<float,access::read> src [[texture(0)]],
                        texture2d<float,access::write> planeY [[texture(1)]],
                        texture2d<float,access::write> planeUV [[texture(2)]],
                        uint2 block [[thread_position_in_grid]]) {
    float2 cbcr=0;
    for(uint j=0;j<2;j++) for(uint i=0;i<2;i++) {
        uint2 p=block*2+uint2(i,j);
        float3 rgb=src.read(p).rgb;
        float luma=Y(rgb);
        float code=round(64+876*saturate(luma));
        planeY.write(float4(code*64.0f/65535.0f),p);
        cbcr+=float2((rgb.b-luma)/1.8556f,(rgb.r-luma)/1.5748f);
    }
    float2 codes=round(clamp(512.0f+224.0f*cbcr,64.0f,960.0f));
    planeUV.write(float4(codes*(64.0f/65535.0f),0,1),block);
}
