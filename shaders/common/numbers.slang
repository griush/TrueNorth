module numbers;

public static const float PI = 3.14159265;

// For complex numbers: x is the real part.
public float2 multiply(float2 a, float2 b) { return float2(a.x * b.x - a.y * b.y, a.x * b.y + a.y * b.x); }
