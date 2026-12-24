module numbers;

public static const float PI = 3.14159265;

// For complex numbers: x is the real part.
public float2 multiply(float2 a, float2 b) { return float2(a.x * b.x - a.y * b.y, a.x * b.y + a.y * b.x); }

/*
Memory is often slower than calculating. So where 3 digits are enough, large buffers have numbers of 16 bits: a sign, 5 bits that say how
large it is, and 10 for the digits. They go from 0.00000006 to 65504.
*/
public uint2  pack_halves(float4 v)  { return uint2(pack_two(v.xy), pack_two(v.zw)); }
public float4 unpack_halves(uint2 v) { return float4(unpack_two(v.x), unpack_two(v.y)); }

// Slang has f32tof16 for this, but it makes code for cards that can also calculate with 16 bits, and not all can. These work everywhere.
uint   pack_two(float2 v) { return spirv_asm { result: $$uint   = OpExtInst glsl450 PackHalf2x16 $v }; }
float2 unpack_two(uint v) { return spirv_asm { result: $$float2 = OpExtInst glsl450 UnpackHalf2x16 $v }; }
