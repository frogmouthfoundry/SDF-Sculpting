//
//  ShaderTypes.h
//  SDF-Sculpting
//
//  Created by Derrick Hsu on 1/30/26.
//

#ifndef ShaderTypes_h
#define ShaderTypes_h

#ifdef __METAL_VERSION__
#define NS_ENUM(_type, _name) enum _name : _type _name; enum _name : _type
typedef metal::int32_t EnumBackingType;
#else

#import <Foundation/Foundation.h>
typedef NSInteger EnumBackingType;
#endif

#include <simd/simd.h>

typedef NS_ENUM(EnumBackingType, BufferIndex)
{
    BufferIndexMeshPositions = 0,
    BufferIndexMeshGenerics  = 1,
    BufferIndexUniforms      = 2
};

typedef NS_ENUM(EnumBackingType, VertexAttribute)
{
    VertexAttributePosition  = 0,
    VertexAttributeTexcoord  = 1,
};

typedef NS_ENUM(EnumBackingType, TextureIndex)
{
    TextureIndexColor    = 0,
};

typedef struct {
    simd_float3 resolution;
    float  _pad;
    matrix_float4x4 originFromEye;
    simd_float3 minBounds;
    float _pad2;
    simd_float3 maxBounds;
    float _pad3;
    simd_float3 position;
    float _pad4;
    matrix_float4x4 viewProj;
    matrix_float4x4 model;
    matrix_float4x4 invModel;
} Uniforms;

typedef struct
{
    Uniforms uniforms[2];
} UniformsArray;

typedef struct {
    simd_uint3 dimensions;
    simd_float3 voxelSize;
    simd_float3 voxelStartPosition;
} VolumeParams;

typedef  struct {
    simd_float3 position;
} Vertex;

#endif /* ShaderTypes_h */
