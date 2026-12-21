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
    float4 recovery; // detail, highlights, shadows, temporal
    float4 availability; // previous, following, aligned guide, fitted blur
    float4 sharedLight,sharedTint;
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

// Motion fields are estimated in the recording's sensor coordinates. Each
// 12-pixel cell refines a broad alignment down to fractions of a pixel.
kernel void projectReference(texture2d<float,access::sample> reference [[texture(0)]],
                             texture2d<float,access::write> canvas [[texture(1)]],
                             constant float3x3 &warp [[buffer(0)]], uint2 id [[thread_position_in_grid]]) {
    float2 p=(float2(id)+.5f)/float2(canvas.get_width(),canvas.get_height());
    float3 a=warp*float3(p,1);
    float2 uv=a.xy/a.z;
    bool inside=all(uv>0.f)&&all(uv<1.f);
    canvas.write(float4(reference.sample(linearS,saturate(uv)).rgb,inside?1.f:0.f),id);
}

using InputImage=texture2d<float,access::sample>;
float gray(InputImage a,float2 p){return Y(a.sample(linearS,p).rgb);}
float3 medium(InputImage a,float2 p,float2 step) {
    float2 t=float2(step.x,-step.y);
    return (a.sample(linearS,p+step).rgb+a.sample(linearS,p-step).rgb+
            a.sample(linearS,p+t).rgb+a.sample(linearS,p-t).rgb)*.25f;
}

// Normalized patch cost is insensitive to a brightness or gain discrepancy.
// Also constrain absolute differences for neighbors from the same camera.
float patchCost(InputImage a,InputImage b,float2 p,float2 q,float2 pitch,bool nearby) {
    float sa=0,sb=0,aa=0,bb=0,ab=0;
    for(int j=-2;j<=2;j++) for(int i=-2;i<=2;i++) {
        float2 offset=pitch*float2(i,j);
        float x=gray(a,p+offset), y=gray(b,q+offset);
        sa+=x;sb+=y;aa+=x*x;bb+=y*y;ab+=x*y;
    }
    float va=max(0.f,aa-sa*sa*.04f),vb=max(0.f,bb-sb*sb*.04f);
    float epsilon=nearby?.0012f:.0001f;
    float ncc=clamp((ab-sa*sb*.04f+epsilon)*rsqrt((va+epsilon)*(vb+epsilon)),-1.f,1.f);
    float diff=abs(sa-sb)*.04f;
    return 1-ncc+(nearby ? min(.8f,diff*2.5f):max(0.f,diff-.18f)*.55f);
}

kernel void blockFlow(InputImage a [[texture(0)]], InputImage b [[texture(1)]],
                      texture2d<float,access::write> field [[texture(2)]],
                      device float2 *vote [[buffer(0)]], constant uint &neighbor [[buffer(1)]],
                      uint2 id [[thread_position_in_grid]]) {
    float2 step=1.f/float2(a.get_width(),a.get_height());
    float2 pos=(float2(id)*12.f+6.f)*step;
    bool nearFrame=neighbor!=0;
    float2 delta=0;
    int levels=nearFrame?3:4;
    for(int k=0;k<levels;k++){
        float stride=nearFrame ? (k==0?3.f:(k==1?1.f:.4f)) : (k==0?7.f:(k==1?2.5f:(k==2?1.f:.4f)));
        float2 pitch=step*max(1.65f,stride*1.28f);
        int radius=k==0?2:1;
        float2 base=delta;
        float best=10.f;
        for(int j=-radius;j<=radius;j++) for(int i=-radius;i<=radius;i++){
            float2 candidate=base+float2(i,j)*stride;
            float cost=patchCost(a,b,pos,pos+step*candidate,pitch,nearFrame);
            // Favor continuity on ambiguous patterns and featureless regions.
            cost+=dot(candidate,candidate)*(nearFrame?.0007f:.00009f);
            if(cost<best){delta=candidate;best=cost;}
        }
    }
    float2 q=pos+step*delta;
    float fine=patchCost(a,b,pos,q,step*2.f,nearFrame);
    float wide=patchCost(a,b,pos,q,step*5.f,nearFrame);
    float alt=fine;
    // Reject matches whose return search favors a different structure.
    for(int j=-1;j<=1;j++)for(int i=-1;i<=1;i++){
        if(i!=0||j!=0) alt=min(alt,patchCost(b,a,q,pos+float2(i,j)*step*2,step*2.f,nearFrame));
    }
    float reverse=1-smoothstep(.045f,.19f,fine-alt);
    float conf=(1-smoothstep(.08f,.43f,fine))*reverse*(1-smoothstep(.14f,.54f,wide));
    float border=all(q>step*3)&&all(q<1-step*3) ? 1.f:0.f;
    if(!nearFrame){
        float ax=gray(a,pos+step*float2(6,0))-gray(a,pos-step*float2(6,0));
        float ay=gray(a,pos+step*float2(0,6))-gray(a,pos-step*float2(0,6));
        float edge=smoothstep(.004f,.035f,abs(ax)+abs(ay));
        conf*=.18f+.82f*edge;
        if(b.sample(linearS,q).a<.99f)border=0;
    }
    conf*=border;
    field.write(float4(delta,conf,1-wide),id);
    vote[id.y*field.get_width()+id.x]=float2(conf,abs(gray(a,pos)-gray(b,pos)));
}

// Stabilize motion over neighboring texture without dragging vectors across
// an object boundary. A flat clipped cell can borrow a displacement only
// when several surrounding cells agree and its wider structure still matches.
kernel void regularizeField(texture2d<float,access::read> src [[texture(0)]],
                            texture2d<float,access::write> dst [[texture(1)]],
                            uint2 id [[thread_position_in_grid]]) {
    int2 last=int2(src.get_width()-1,src.get_height()-1);
    float4 point=src.read(id);
    float2 sum=0;
    float weight=0,sq=0;
    for(int j=-1;j<=1;j++)for(int i=-1;i<=1;i++){
        float4 v=src.read(uint2(clamp(int2(id)+int2(i,j),int2(0),last)));
        float2 d=v.xy-point.xy;
        float w=v.z*v.z/(1.f+point.z*dot(d,d)*.4f);
        sum+=w*v.xy;weight+=w;sq+=w*dot(v.xy,v.xy);
    }
    float2 average=sum/max(weight,.001f);
    float variance=max(0.f,sq/max(weight,.001f)-dot(average,average));
    float consistency=(1-smoothstep(1.f,7.f,variance))*smoothstep(.8f,3.8f,weight);
    point.xy=mix(point.xy,average,consistency*(1-.8f*point.z));
    point.z=max(point.z,.42f*consistency*smoothstep(.32f,.8f,point.w));
    dst.write(point,id);
}

// Compare the aligned recording with a family of degraded reference patches.
// Solve for the least-squares mixture of sharp and low-pass detail after
// normalizing local contrast. Keep evidence for bright and dark repairs apart.
kernel void captureProbe(InputImage a [[texture(0)]],InputImage b [[texture(1)]],
                         texture2d<float,access::read> field [[texture(2)]],
                         device float4 *values [[buffer(0)]],uint2 id [[thread_position_in_grid]]) {
    float4 flow=field.read(id);
    uint idx=id.y*field.get_width()+id.x;
    values[idx]=0;
    if(flow.z<.18f)return;
    float2 step=1.f/float2(a.get_width(),a.get_height());
    float2 p=(float2(id)*12+6)*step;
    if(p.x<.05f||p.x>.95f||p.y<.05f||p.y>.85f)return;
    float3 sum=0;
    float3 sq=0;
    float xy=0, xz=0, yz=0, hi=0, lo=0;
    for(int j=-3;j<=3;j++)for(int i=-3;i<=3;i++){
        float2 u=p+step*float2(i,j)*1.7f, v=u+step*flow.xy;
        float3 input=a.sample(linearS,u).rgb;
        float x=Y(input), y=gray(b,v), z=Y(medium(b,v,step*1.8f));
        float3 obs=float3(x,y,z);
        sum+=obs;sq+=obs*obs;
        xy+=x*y;xz+=x*z;yz+=y*z;
        float limit=max(input.r,max(input.g,input.b));
        float difference=smoothstep(.02f,.14f,abs(x-y));
        hi+=smoothstep(.80f,.98f,limit)*(1-smoothstep(.87f,.995f,y))*difference;
        lo+=(1-smoothstep(.06f,.22f,x))*smoothstep(.01f,.09f,y)*difference;
    }
    float3 var=max(sq-sum*sum/49.f,0.f);
    xy-=sum.x*sum.y/49.f;xz-=sum.x*sum.z/49.f;yz-=sum.y*sum.z/49.f;
    float residual=max(.0001f,var.y+var.z-2*yz);
    float gain=clamp(sqrt((var.y+.0001f)/(var.x+.0001f)),.4f,3.f);
    float fit=(var.y-yz-gain*(xy-xz))/(residual+.001f);
    float texture=smoothstep(.001f,.022f,var.y);
    float detail=texture*smoothstep(.00025f,.009f,residual);
    float deficit=smoothstep(.05f,.50f,1.f-sqrt((var.x+.0001f)/(var.y+.0001f)));
    float usable=texture*(.4f+.6f*deficit);
    values[idx]=float4(saturate(fit),detail,hi*usable/49,lo*usable/49);
}

float4 localFlow(InputImage field,float2 pixel) {
    return field.sample(linearS,pixel/(12.f*float2(field.get_width(),field.get_height())));
}

float3 temporalResidual(InputImage image,InputImage field,float2 p,float2 step,
                         float3 center,float3 mean,float active) {
    if(active<=0)return 0;
    float4 f=localFlow(field,p/step);
    float2 q=p+f.xy*step;
    float3 value=image.sample(linearS,q).rgb;
    float3 avg=medium(image,q,step*1.5f);
    float3 d=value-center, bias=avg-mean;
    float trust=f.z*active*(1-smoothstep(.024f,.11f,length(bias)));
    trust*=1-smoothstep(.025f,.105f,abs(Y(d-bias)));
    // Remove slow brightness differences and retain a measured fine residual.
    return trust*clamp(d-.72f*bias,-.050f,.050f);
}

// Store only recovery signals, never replacement frames. Reproject prior
// evidence over a verified single shot with a rapidly decaying confidence.
kernel void recoverSignal(InputImage raw [[texture(0)]],InputImage ref [[texture(1)]],
                          InputImage field [[texture(2)]],InputImage back [[texture(3)]],
                          InputImage older [[texture(4)]],texture2d<float,access::write> signal [[texture(5)]],
                          constant float4 &params [[buffer(0)]],constant float4 &levels [[buffer(1)]],uint2 id [[thread_position_in_grid]]) {
    float2 step=1.f/float2(raw.get_width(),raw.get_height()), p=(float2(id)+.5f)*step;
    float4 f=localFlow(field,p/step);
    float2 q=p+f.xy*step;
    float3 a=raw.sample(linearS,p).rgb;
    float4 sample=ref.sample(linearS,q);
    float3 b=sample.rgb;
    float x=Y(a),y=Y(b);
    float s1=x-Y(medium(raw,p,step*1.55f));
    float r1=y-Y(medium(ref,q,step*1.55f));
    float s2=x-Y(medium(raw,p,step*3.25f));
    float r2=y-Y(medium(ref,q,step*3.25f));
    float agree=1-smoothstep(.04f,.18f,abs(r2-s2));
    float conf=f.z*params.x*sample.a;
    float footprint=smoothstep(.0025f,.018f,abs(r1)+abs(r2));
    float detail=clamp(1.1f*(r1-s1)+.48f*(r2-s2),-.10f,.10f);
    float3 base=medium(raw,p,step*2.f);
    float3 soft=mix(b,medium(ref,q,step*1.2f),.40f);
    float3 local=mix(a,base,.48f);
    float high=smoothstep(.78f,.98f,max(local.r,max(local.g,local.b)))*(1-smoothstep(.91f,.999f,y));
    float low=(1-smoothstep(.055f,.23f,Y(local)))*smoothstep(.008f,.07f,y);
    float protectedArea=1-smoothstep(.25f,.46f,abs(y-x));
    float visible=.42f+.58f*smoothstep(.004f,.040f,abs(y-Y(medium(ref,q,step*4.f))));
    float opacity=conf*visible*min(1.f,levels.y*high+levels.z*low);
    float fine=conf*agree*footprint*detail*protectedArea*levels.x*(1-.45f*params.z);
    float4 value=float4(soft*opacity+fine,opacity);
    if(params.y>0){
        float4 motion=localFlow(back,p/step);
        float4 history=older.sample(linearS,p+motion.xy*step);
        float weight=params.y*motion.z*(1-smoothstep(.025f,.085f,abs(Y(history.rgb-value.rgb))));
        value=mix(value,history,weight);
    }
    signal.write(value,id);
}

// Filter in the camera sensor's coordinates before warping. Do not sharpen the feedback history.
kernel void clean(texture2d<float,access::sample> src [[texture(0)]],
                  texture2d<float,access::sample> prev [[texture(1)]],
                  texture2d<float,access::write> dst [[texture(2)]],
                  texture2d_array<float,access::read> recent [[texture(3)]],
                  InputImage past [[texture(4)]],InputImage future [[texture(5)]],
                  InputImage pastMotion [[texture(6)]],InputImage futureMotion [[texture(7)]],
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
    if(c.recovery.w>0 && c.availability.x+c.availability.y>0){
        float3 mean=medium(src,uv,stride*1.5f);
        float3 sum=temporalResidual(past,pastMotion,uv,stride,center,mean,c.availability.x)
                  +temporalResidual(future,futureMotion,uv,stride,center,mean,c.availability.y);
        result+=sum*c.recovery.w*.38f;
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
float responseAt(float4 v,float y) {
    float g=mix(v.x,v.y,smoothstep(.040f,.117f,y));
    g=mix(g,v.z,smoothstep(.12f,.25f,y));
    return mix(g,v.w,smoothstep(.5f,.78f,y));
}
kernel void finishFrame(texture2d<float,access::sample> src [[texture(0)]],
                        texture2d<float,access::write> dst [[texture(1)]],
                        texture2d<float,access::sample> neural [[texture(2)]],
                        texture2d<float,access::sample> prior [[texture(3)]],
                        texture2d<float,access::sample> history [[texture(4)]],
                        texture2d<float,access::sample> context [[texture(5)]],
                        texture2d<float,access::sample> lastContext [[texture(6)]],
                        InputImage recoverySignal [[texture(7)]],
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
        float amount=c.referenceMix.y;
        float lightMix=mix(1.f,responseAt(c.sharedLight,Y(rgb)),amount);
        float chromaMix=mix(1.f,responseAt(c.sharedTint,Y(rgb)),amount);
        rgb=mix(rgb,saturate(rgb+clamp(dy,-0.36f,0.36f)*lightMix+residual*scale*chromaMix),c.referenceMix.x);
    }
    if(c.availability.z>0){
        float4 recovered=recoverySignal.sample(linearS,uv);
        float3 difference=recovered.rgb-recovered.w*rgb;
        float dy=Y(difference);
        float limit=.046f+.30f*recovered.w;
        rgb+=clamp(dy,-limit,limit)+clamp(difference-dy,-.055f,.055f)*.72f;
    } else if(c.availability.w>0 && c.recovery.x>0){
        // Approximate inverse of the measured low-pass process on unseen
        // shots. Suppress tiny noisy responses and strong edge overshoot.
        float residual=Y(src.sample(linearS,uv).rgb-medium(src,uv,step*1.8f));
        float trust=smoothstep(.006f,.025f,abs(residual))*(1-smoothstep(.10f,.24f,abs(residual)));
        float inverse=min(1.f,c.availability.w/max(.20f,1.f-c.availability.w));
        float headroom=smoothstep(.01f,.075f,Y(rgb))*(1-smoothstep(.9f,.99f,Y(rgb)));
        rgb+=clamp(residual*trust,-.045f,.045f)*inverse*c.recovery.x*1.55f*(1-c.cycle.z*.6f)*headroom;
    }
    if(c.referenceMix.y>0 && c.availability.z==0){
        // A global curve cannot distinguish a dim subject from an elevated
        // black level. Retain a few codes of real shadow variation, fading
        // smoothly to zero for true black, letterboxing and normal midtones.
        float original=Y(src.sample(linearS,uv).rgb);
        float yNow=Y(rgb);
        float fade=(1-smoothstep(.008f,.078f,yNow))*smoothstep(.009f,.063f,original);
        float retained=min(.023f,original*.36f);
        float amount=c.referenceMix.x*c.referenceMix.y;
        float floorSignal=min(.018f,original*.84f);
        rgb+=amount*max(fade*retained,max(0.f,floorSignal-yNow));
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

// Measure the remaining low-frequency error AFTER the normal grade. A single
// curve cannot separately correct a warm face and a cool background at the
// same brightness. This grid transfers only robust patch means, never edges.
kernel void measureLocalColor(InputImage base [[texture(0)]],InputImage guide [[texture(1)]],
                              InputImage field [[texture(2)]],texture2d<float,access::write> grid [[texture(3)]],
                              constant Controls &c [[buffer(0)]],uint2 id [[thread_position_in_grid]]) {
    float2 step=1.f/float2(guide.get_width(),guide.get_height());
    float2 size=float2(grid.get_width(),grid.get_height());
    float3 sum=0;
    float total=0,support=0,mean=0;
    for(int j=-3;j<=3;j++) for(int i=-3;i<=3;i++){
        float2 p=(float2(id)+.5f+float2(i,j)*.18f)/size;
        float3 v=c.matrix*float3((p-.5f)*c.motion.w+.5f,1);
        float2 sensor=v.xy/v.z+c.shift.xy;
        float4 flow=localFlow(field,sensor/step);
        float2 q=sensor+flow.xy*step;
        float4 ref=guide.sample(linearS,q);
        float3 actual=base.sample(linearS,p).rgb;
        float3 delta=ref.rgb-actual;
        float residual=abs(Y(delta));
        float trust=ref.a*flow.z*(1-smoothstep(.19f,.40f,residual));
        float weight=trust/(1+10*dot(delta,delta));
        sum+=delta*weight;
        mean+=Y(actual)*weight;
        total+=weight;
        support+=trust;
    }
    float strength=smoothstep(.035f,.56f,support/49.f)*c.availability.z;
    float3 change=sum/max(.001f,total);
    float dy=Y(change);
    float3 chroma=change-dy;
    float limit=max(.095f,max(abs(chroma.r),max(abs(chroma.g),abs(chroma.b))));
    float3 adjustment=clamp(dy,-.185f,.185f)+chroma*(.095f/limit);
    grid.write(float4(adjustment*strength,mean/max(.001f,total)),id);
}

// Edge-aware interpolation keeps the corrections soft inside a surface and
// reduces cross-contamination at boundaries. Only use locally supported shifts.
kernel void applyLocalColor(InputImage base [[texture(0)]],InputImage grid [[texture(1)]],
                            texture2d<float,access::write> out [[texture(2)]],
                            constant float &blend [[buffer(0)]],uint2 id [[thread_position_in_grid]]) {
    float2 p=(float2(id)+.5f)/float2(out.get_width(),out.get_height());
    float2 step=1.f/float2(grid.get_width(),grid.get_height());
    float3 color=base.sample(linearS,p).rgb;
    float y=Y(color),total=0;
    float3 sum=0;
    for(int j=-1;j<=1;j++)for(int i=-1;i<=1;i++){
        float4 patch=grid.sample(linearS,p+float2(i,j)*step);
        float weight=(i==0?2.f:1.f)*(j==0?2.f:1.f)/(1+56*(y-patch.a)*(y-patch.a));
        sum+=patch.rgb*weight;total+=weight;
    }
    float reserve=smoothstep(.002f,.04f,y)*(1-smoothstep(.96f,1.f,y));
    out.write(float4(saturate(color+blend*reserve*sum/max(1.f,total)),1),id);
}
