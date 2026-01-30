//
//  Shaders.metal
//  SDF-Sculpting
//
//  Created by Derrick Hsu on 1/30/26.
//

#include <metal_stdlib>
#include <simd/simd.h>

// Including header shared between this Metal shader code and Swift/C code executing Metal API commands
#import "ShaderTypes.h"

using namespace metal;

constant simd_float4 BASE_COLOR = {1.0, 0.0, 0.0, 0.8};
constant simd_float4 BACKGROUND_COLOR {0.0, 0.0, 0.0, 0.0};

struct VertexIn {
    float3 pos [[attribute(0)]];
};

struct VertexOut {
    float4 clipPos [[position]];
    float3 worldPos;
};

// Vertex Shader for SDF
vertex VertexOut SDFVertexShader(
    VertexIn input [[stage_in]],
    constant Uniforms& uniforms [[buffer(1)]]
){
    VertexOut output;
    float4 worldPos4 = uniforms.model * float4(input.pos, 1.0);
    output.clipPos = uniforms.viewProj * worldPos4;
    output.worldPos = worldPos4.xyz;
    
    return output;
};

//convert world coordinates into Uvw coordinates for texture3D
static inline float3 worldToUvw(
    float3 pos,
    constant Uniforms& uniforms
){
    float3 uvw = (pos - uniforms.minBounds) / (uniforms.maxBounds - uniforms.minBounds);
    return clamp(uvw, 0.0, 1.0);
};

//sample texture for SDF - texture returns 0 at surface
static inline float sampleSDF(
    float3 pos,
    constant Uniforms& uniforms,
    texture3d<float> SDFTex,
    sampler SDFSamp
){
    float3 uvw = worldToUvw(pos, uniforms);
    return SDFTex.sample(SDFSamp, uvw).r; //same value throughout volume, r is red channel
};


//Shade the surface with lighting
static inline float3 shadeSurface(float3 pos, float3 normal, float3 cameraPos) {
    float3 baseColor = float3(BASE_COLOR.xyz);;
    
    float3 lightDir = normalize(float3(0.5, 1.0, 0.3));
    float3 lightColor = float3(1.0, 1.0, 1.0);
    
    float diffuse = max(dot(normal, lightDir), 0.0);
    float ambient = 0.3;
    
    float3 viewDir = normalize(cameraPos - pos);
    float3 reflectDir = reflect(-lightDir, normal);
    float3 specular = pow(max(dot(viewDir, reflectDir), 0.0), 32.0) * 0.3;
    
    float3 finalColor = baseColor * (ambient + diffuse * 0.7) * lightColor + specular;
    
    return finalColor;
}


/// HELPER FUNCTIONS FOR  RAY MARCHING
//calculate normal using small episilon in multiple directions
static inline float3 calculateNormal(
     float3 pos,
     constant Uniforms& uniforms,
     texture3d<float> SDFTex,
     sampler SDFSamp
){
    float eps = 0.001;
    float gradX = sampleSDF(pos + float3(eps, 0.0, 0.0), uniforms, SDFTex, SDFSamp)
    - sampleSDF(pos - float3(eps, 0.0, 0.0), uniforms, SDFTex, SDFSamp);
    float gradY = sampleSDF(pos + float3(0.0, eps, 0.0), uniforms, SDFTex, SDFSamp)
    - sampleSDF(pos - float3(0.0, eps, 0.0), uniforms, SDFTex, SDFSamp);
    float gradZ = sampleSDF(pos + float3(0.0, 0.0, eps), uniforms, SDFTex, SDFSamp)
    - sampleSDF(pos - float3(0.0, 0.0, eps), uniforms, SDFTex, SDFSamp);
                
    return normalize(float3(gradX, gradY, gradZ));
};

//Size of voxels in relation to worldsize
static inline float voxelSizeWorld(constant Uniforms& uniforms, texture3d<float> SDFTex) {
    
    float3 dims = float3(SDFTex.get_width(), SDFTex.get_height(), SDFTex.get_depth());
    float3 worldSize = uniforms.maxBounds - uniforms.minBounds;
    float3 voxelSize = worldSize / dims;
    return min(voxelSize.x, min(voxelSize.y, voxelSize.z));
}

//Checks to see if point is inside volume
static inline bool isInsideVolume(float3 pos, constant Uniforms& uniforms) {
    return all(pos >= uniforms.minBounds) && all(pos <= uniforms.maxBounds);
}

//Looks for intersection of ray
static inline float rayBoxIntersect(
    float3 ro, //ray origin
    float3 rd, //ray direction
    constant Uniforms& uniforms
){
    float3 invDir = 1.0 / rd;
    float3 tMin = (uniforms.minBounds - ro) * invDir;
    float3 tMax = (uniforms.maxBounds - ro) * invDir;
    
    float3 t1 = min(tMin, tMax);
    float3 t2 = max(tMin, tMax);
    
    float tNear = max(max(t1.x, t1.y), t1.z);
    float tFar = min(min(t2.x, t2.y), t2.z);
    
    if (tNear > tFar || tFar < 0.0) {
        return -1.0;
    }
    
    return max(tNear, 0.0);
}

//Ray Marching function
static inline float4 raymarch(
    float3 ro,
    float3 rd,
    constant Uniforms& uniforms,
    texture3d<float> SDFTex,
    sampler SDFSamp
) {
    uint maxSteps = 512;
    
    float vox = voxelSizeWorld(uniforms, SDFTex);
    float eps = 0.2 * vox;
    float minStep = 0.02 * vox;
    float stepSafety = 0.7;
    
    float t = 0.0;
    float tPrev = 0.0;
    float dPrev = 1e9;
    
    float tMin = rayBoxIntersect(ro, rd, uniforms);
    if (tMin < 0.0) {
        return BACKGROUND_COLOR;
    }
    t = tMin + 0.5 * eps;
    
    for (uint i = 0; i < maxSteps; i++) {
        
        float3 p = ro + rd * t; //t is the step on the ray
        
        if (!isInsideVolume(p, uniforms)) {
            break;
        }
        
        float dist = sampleSDF(p, uniforms, SDFTex, SDFSamp);
        if (abs(dist) < eps) {
            float3 normal = calculateNormal(p, uniforms, SDFTex, SDFSamp);
            float3 color = shadeSurface(p, normal, ro);
            return float4(color, 0.3);
        }
        
        // Handle overshoot - first looks at larger steps then narrows in on smaller steps
        if (dist < 0.0 && dPrev > 0.0) {
            float a = tPrev;
            float b = t;
            for (uint j = 0; j < 8; j++) {
                float m = 0.5 * (a + b);
                float dm = sampleSDF(m, uniforms, SDFTex, SDFSamp);
                if (dm > 0.0) { a = m; } else { b = m; }
            }
            return BASE_COLOR;
        }
        
        tPrev = t;
        dPrev = dist;
        
        float stepD = max(dist, 0.0);
        t += max(stepD * stepSafety, minStep);
    }
    
    return BACKGROUND_COLOR;
}


//Fragment Shader
fragment float4 SDFFragmentShader(
    VertexOut input [[stage_in]],
    constant Uniforms& uniforms [[buffer(1)]],
    texture3d<float> SDFTex [[texture(0)]],
    sampler SDFSamp [[sampler(0)]])
{
    float3 cameraPosW = uniforms.originFromEye[3].xyz;              // world-space eye position
    float3 roW = cameraPosW;
    float3 rdW = normalize(input.worldPos - cameraPosW);   // ray through cube surface
    
    float3 roO = (uniforms.invModel * float4(roW, 1.0)).xyz;
    float3 rdO = normalize((uniforms.invModel * float4(rdW, 0.0)).xyz);

    return raymarch(roO, rdO, uniforms, SDFTex, SDFSamp);
}



