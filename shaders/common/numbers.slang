module numbers;

public static const float PI = 3.14159265;

// Complex numbers, x is the real part.
public float2 multiply(float2 a, float2 b) { return float2(a.x * b.x - a.y * b.y, a.x * b.y + a.y * b.x); }

/*
Half-float packing. Memory bandwidth is often the bottleneck, so large buffers use 16-bit floats where 3 decimal digits are sufficient: 1 sign, 5
exponent and 10 mantissa bits, with a range from 0.00000006 to 65504.
*/
public uint2  pack_halves(float4 v)  { return uint2(pack_two(v.xy), pack_two(v.zw)); }
public float4 unpack_halves(uint2 v) { return float4(unpack_two(v.x), unpack_two(v.y)); }

// Slang's f32tof16 requires shader support for 16-bit floats, which is not available on all GPUs.
uint   pack_two(float2 v) { return spirv_asm { result: $$uint   = OpExtInst glsl450 PackHalf2x16 $v }; }
float2 unpack_two(uint v) { return spirv_asm { result: $$float2 = OpExtInst glsl450 UnpackHalf2x16 $v }; }
