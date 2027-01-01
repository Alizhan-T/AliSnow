#include <metal_stdlib>
using namespace metal;

// Weather mode constants
constant uint MODE_SNOW      = 0;
constant uint MODE_BLIZZARD  = 1;
constant uint MODE_RAIN      = 2;
constant uint MODE_STORM     = 3;
constant uint MODE_SAKURA    = 4;
constant uint MODE_AUTUMN    = 5;
constant uint MODE_FIREFLIES = 6;

constant float FIXED_SCALE = 100000.0;

struct WeatherParticle {
    float2 position;     // Pixel coordinates (top-left origin)
    float2 velocity;     // Pixels per second
    float size;          // Logical point radius (scaled by backingScale in shaders)
    float depth;
    float phase;
    float alpha;
    float rotation;
    float spinSpeed;
    float colorVariant;
    float splashTimer;
};

struct ObstacleRect {
    float4 bounds; // x, y, width, height in pixel coords (top-left origin)
    float kind;    // 0 = window, 1 = Finder folder, 2 = Dock
    float weight;  // 0..1 smooth fade weight for Reading Focus & caps
    uint capBins;
    float zOrder;  // Stacking position, smaller is in front
};

struct SnowDebris {
    float2 position;     // Pixel coordinates (top-left origin)
    float2 velocity;     // Pixels per second
    float size;          // Logical point radius
    float life;          // Seconds remaining (> 0 = active)
    float maxLife;
    float colorVariant;
    float rotation;
    float spinSpeed;
    float canRedeposit;  // 1.0 = window avalanche chunks pile onto lower windows/ground; 0.0 = cursor/plow spray
    float trailStyle;    // 0 = clump, 1 = snow, 2 = sparkle, 3 = raindrop, 4 = sakura petal, 5 = autumn leaf, 6 = firefly
};

struct WeatherUniforms {
    float2 viewportSize;
    float2 mousePosition;
    float2 prevMousePosition;
    float2 mouseVelocity;
    float deltaTime;
    float time;
    float windStrength;
    float cursorRadius;
    float cursorEnabled;
    float backingScale;
    float lightningFlash;
    float accumulationEnabled;
    float eyeComfort;           // 0..1 reduces harshness & peak alpha
    float readingFocusStrength; // 0..1 fades particles smoothly over open app windows
    float motionScale;          // 0.25..1.0 scales speed & turbulence
    float contrastSoftness;     // 0..1 softens contrast & lightning peaks
    float santaActive;          // 1.0 when Santa snowplow is driving across bottom
    float santaCenterX;         // Pixel X center of Santa's snowplow truck
    float santaDirection;       // +1.0 right, -1.0 left
    uint windowTopsEnabled;
    uint debrisCount;
    uint particleCount;
    uint weatherMode;
    uint obstacleCount;
    uint heightmapBins;
    uint capStride;
    uint capWorkWidth;
    float presence;             // 0..1 scene fade while weather arrives or leaves
};

static inline float hash11(float p) {
    p = fract(p * 0.1031);
    p *= p + 33.33;
    p *= p + p;
    return fract(p);
}

static inline float2 toNDC(float2 pixelPos, float2 viewportSize) {
    float2 ndc;
    ndc.x = (pixelPos.x / max(viewportSize.x, 1.0)) * 2.0 - 1.0;
    ndc.y = 1.0 - (pixelPos.y / max(viewportSize.y, 1.0)) * 2.0;
    return ndc;
}

static inline float crispStep(float edge, float value) {
    // Analytic 1-pixel screen-space AA ramp (no multi-pixel blur)
    float aa = max(fwidth(value), 0.0005);
    return clamp((edge - value) / aa + 0.5, 0.0, 1.0);
}

static inline float3 srgbToLinear(float3 srgb) {
    return pow(max(srgb, float3(0.0)), float3(2.2));
}

static inline float4 linearPremul(float3 srgbColor, float alpha) {
    float a = clamp(alpha, 0.0, 1.0);
    return float4(srgbToLinear(srgbColor) * a, a);
}

static inline float2 closestPointOnSegment(float2 p, float2 a, float2 b) {
    float2 ab = b - a;
    float lenSq = dot(ab, ab);
    if (lenSq < 0.0001) return b;
    float t = clamp(dot(p - a, ab) / lenSq, 0.0, 1.0);
    return a + ab * t;
}

/// Each particle arrives and leaves at its own moment, so a transition reads as snow thinning out.
static inline float particlePresence(uint id, float presence) {
    float start = hash11(float(id) * 0.73 + 2.1) * 0.65;
    return smoothstep(start, start + 0.35, presence);
}

// Shared silhouettes, so falling petals and leaves match the ones lying in piles.
// `p` spans -1...1 with +x toward the tip. The outline is where the result equals 1.
static inline float petalDistance(float2 p) {
    float taper = mix(0.50, 1.0, smoothstep(-1.0, 0.30, p.x));
    float notch = smoothstep(0.50, 1.0, p.x) * 0.30 * (1.0 - smoothstep(0.0, 0.34, abs(p.y)));
    return length(float2(p.x, p.y / taper)) + notch;
}

static inline float3 petalColor(float2 p, float variant) {
    float pale = clamp(variant * 0.50 + (p.x * 0.5 + 0.5) * 0.55, 0.0, 1.0);
    return mix(float3(0.96, 0.58, 0.74), float3(1.0, 0.91, 0.95), pale);
}

static inline float leafDistance(float2 p) {
    float x = (p.x - 0.14) / 0.84;
    float halfWidth = (1.0 - x * x) * (0.88 + 0.12 * sin(x * 9.0));
    float blade = abs(p.y) - halfWidth;
    float stem = max(abs(p.y) - 0.07, abs(p.x + 0.70) - 0.28);
    return 1.0 + min(blade, stem);
}

static inline float3 leafColor(float2 p, float variant) {
    float3 gold = float3(0.96, 0.74, 0.24), amber = float3(0.92, 0.46, 0.16), crimson = float3(0.76, 0.22, 0.18);
    float3 col = variant < 0.5 ? mix(gold, amber, variant * 2.0) : mix(amber, crimson, variant * 2.0 - 1.0);
    float rib = 1.0 - smoothstep(0.03, 0.12, abs(p.y));
    // Side veins sweep toward the tip.
    float side = smoothstep(0.80, 1.0, cos((p.x - abs(p.y) * 0.7) * 15.0)) * (1.0 - smoothstep(0.3, 0.9, abs(p.y)));
    return col * (1.0 - 0.24 * max(rib, side * 0.5));
}

/// One firefly blink cycle: quick rise, slow fade, then a dark rest. Returns 0..1.
static inline float fireflyGlow(float time, float phase, float variant, float motionScale) {
    float period = mix(3.2, 6.4, fract(variant * 7.13));
    float t = fract(time / period + phase / 6.2831853);
    float blink = smoothstep(0.0, 0.14, t) * (1.0 - smoothstep(0.26, 0.74, t));
    // Reduce Motion turns the blink into a gentle breathing glow.
    return mix(0.62, blink, smoothstep(0.35, 0.75, motionScale));
}

static inline float sdSegment(float2 p, float2 a, float2 b) {
    float2 pa = p - a;
    float2 ba = b - a;
    float h = clamp(dot(pa, ba) / max(dot(ba, ba), 0.0001), 0.0, 1.0);
    return length(pa - ba * h);
}

// Distance from a cursor stroke to the vertical column of visible snow at x.
static inline float snowBrush(float x, float top, float base, constant WeatherUniforms &u) {
    float2 a = u.prevMousePosition, b = u.mousePosition;
    float r = u.cursorRadius;
    if (r <= 0 || x < min(a.x, b.x) - r || x > max(a.x, b.x) + r ||
        base < min(a.y, b.y) - r || top > max(a.y, b.y) + r) return 0;
    float2 delta = b - a;
    if (abs(delta.x) > 0.0001) {
        float t = (x - a.x) / delta.x;
        float y = a.y + delta.y * t;
        if (t >= 0 && t <= 1 && y >= top && y <= base) return 1;
    }
    float d = min(sdSegment(float2(x, top), a, b), sdSegment(float2(x, base), a, b));
    d = min(d, distance(a, float2(x, clamp(a.y, top, base))));
    d = min(d, distance(b, float2(x, clamp(b.y, top, base))));
    return 1.0 - smoothstep(r * 0.55, r, d);
}

static inline float snowSurfaceHeight(float x, float depth, float scale) {
    float wave = 0.032 * sin(x * 26.0) + 0.016 * cos(x * 63.0) + 0.006 * sin(x * 165.0);
    return 82.0 * scale * depth * (0.72 + wave);
}

/// 6-fold dendritic snowflake crystal SDF (negative inside crystal arms, positive outside).
static inline float sdSnowflakeCrystal(float2 uv, float variant) {
    float r = length(uv);
    float angle = atan2(uv.y, uv.x);
    // Fold into 60-degree wedge (6 arms) and mirror symmetrically across arm centerline
    const float sector = 1.04719755; // pi / 3
    float folded = abs(fmod(angle + 3.14159265 + sector * 0.5, sector) - sector * 0.5);
    float2 q = float2(cos(folded), sin(folded)) * r;

    // 1. Main crystal arm from center to tip
    float armThick = mix(0.055, 0.082, variant);
    float dMain = sdSegment(q, float2(0.0, 0.0), float2(0.86, 0.0)) - armThick * (1.0 - 0.35 * q.x);

    // 2. Two angled V-branches sprouting at 55 degrees along each arm
    float2 branchDir = float2(0.57358, 0.81915);
    float b1Start = mix(0.30, 0.38, variant);
    float b1Len   = mix(0.28, 0.36, variant);
    float dBranch1 = sdSegment(q, float2(b1Start, 0.0), float2(b1Start, 0.0) + branchDir * b1Len) - armThick * 0.78;

    float b2Start = mix(0.56, 0.62, variant);
    float b2Len   = mix(0.18, 0.24, variant);
    float dBranch2 = sdSegment(q, float2(b2Start, 0.0), float2(b2Start, 0.0) + branchDir * b2Len) - armThick * 0.66;

    // 3. Delicate hexagonal center core plate
    float hexR = mix(0.18, 0.25, variant);
    float dHex = max(q.x * 0.866025 + q.y * 0.5, q.y) - hexR;

    return min(min(dMain, dHex), min(dBranch1, dBranch2));
}

/// Organic irregular cottony snow-fluff silhouette (asymmetrical multi-lobe flake, never a circle).
static inline float sdSnowFluff(float2 uv, float variant) {
    float r = length(uv);
    float a = atan2(uv.y, uv.x);
    float p = variant * 6.28318;
    // Irregular multi-harmonic contour + 6 subtle crystalline notches
    float contour = 0.64
        + 0.13 * cos(3.0 * a + p)
        + 0.09 * sin(5.0 * a - p * 1.4)
        + 0.07 * cos(6.0 * a + p * 0.7)
        + 0.04 * sin(8.0 * a + p * 2.1);
    return r - contour;
}

/// Crisp 6-sided ice hexagon for distant micro-flakes.
static inline float sdHexCrystal(float2 uv, float radius) {
    float2 p = abs(uv);
    return max(p.x * 0.866025 + p.y * 0.5, p.y) - radius;
}

static inline float computeReadingFocusFade(
    float2 pixelPos,
    const device ObstacleRect *obstacles,
    uint obstacleCount,
    float readingFocusStrength,
    float scale
) {
    if (readingFocusStrength <= 0.01 || obstacleCount == 0) {
        return 1.0;
    }

    float maxCoverage = 0.0;
    float feather = 26.0 * scale;

    for (uint i = 0; i < obstacleCount; i++) {
        if (obstacles[i].kind >= 0.5) continue; // Only fade over open windows, not Finder icons
        float w = clamp(obstacles[i].weight, 0.0, 1.0);
        if (w <= 0.005) continue;
        float4 b = obstacles[i].bounds;
        float2 minPt = b.xy;
        float2 maxPt = b.xy + b.zw;
        float2 dMin = pixelPos - minPt;
        float2 dMax = maxPt - pixelPos;
        float inset = min(min(dMin.x, dMax.x), min(dMin.y, dMax.y));
        float coverage = smoothstep(-feather * 0.35, feather, inset) * w;
        maxCoverage = max(maxCoverage, coverage);
    }

    float minOpacity = mix(1.0, 0.32, clamp(readingFocusStrength, 0.0, 1.0));
    return mix(1.0, minOpacity, maxCoverage);
}

static inline float3 applyComfortColor(float3 col, float eyeComfort, float contrastSoftness) {
    // Keep highlights gentle and reduce glare when eye comfort / contrast softness is active
    float luma = dot(col, float3(0.2126, 0.7152, 0.0722));
    float desat = clamp(eyeComfort * 0.25 + contrastSoftness * 0.18, 0.0, 0.45);
    float3 softened = mix(col, float3(luma), desat);
    float peakScale = 1.0 - clamp(eyeComfort * 0.22 + contrastSoftness * 0.18, 0.0, 0.42);
    return softened * peakScale;
}

/// True when a window in front of stacking position `zOrder` covers the point.
static inline bool isCovered(float2 pt, float zOrder, const device ObstacleRect *obstacles, uint count) {
    for (uint i = 0; i < count; i++) {
        if (obstacles[i].kind >= 0.5 || obstacles[i].weight <= 0.5 || obstacles[i].zOrder >= zOrder - 0.5) continue;
        float4 b = obstacles[i].bounds;
        if (pt.x > b.x && pt.x < b.x + b.z && pt.y > b.y + 1.0 && pt.y < b.y + b.w) return true;
    }
    return false;
}

/// Decides which particles a ledge may catch. Every ledge draws its own share, so an upper window
/// (such as a maximized one in the background) never starves the windows below it. A fixed part of the
/// particles (60% of flakes, 25% of drops) lands on no ledge at all, so the weather never runs dry
/// beneath a stack of windows.
static inline bool particleCanLandOnObstacle(uint id, uint obstacleIndex, bool waterMode) {
    if (waterMode ? (id % 4u == 3u) : (id % 5u > 1u)) return false;
    if (obstacleIndex == 0u) return waterMode ? (id % 2u == 0u) : (id % 5u == 0u);
    // Full avalanche mix: a plain multiply and xor leaves the choices of different ledges correlated.
    uint h = id * 2654435761u + obstacleIndex * 2246822519u;
    h ^= h >> 16; h *= 0x85ebca6bu;
    h ^= h >> 13; h *= 0xc2b2ae35u;
    h ^= h >> 16;
    return (h & 1u) == 0u;
}

static inline void depositHeight(
    device atomic_uint *heightmap,
    uint bins,
    float normalizedX,
    float amount
) {
    if (bins == 0 || amount <= 0.0) return;
    int center = clamp(int(normalizedX * float(bins)), 0, int(bins) - 1);
    uint centerAdd = uint(amount * FIXED_SCALE);
    uint sideAdd = uint(amount * 0.52 * FIXED_SCALE);

    atomic_fetch_add_explicit(&heightmap[center], centerAdd, memory_order_relaxed);
    if (center > 0) {
        atomic_fetch_add_explicit(&heightmap[center - 1], sideAdd, memory_order_relaxed);
    }
    if (center + 1 < int(bins)) {
        atomic_fetch_add_explicit(&heightmap[center + 1], sideAdd, memory_order_relaxed);
    }
}

static inline void depositOnCap(device atomic_uint *caps, uint slot, ObstacleRect obstacle,
                                float x, float amount, constant WeatherUniforms &u) {
    uint bins = min(obstacle.capBins, u.capStride);
    if (bins == 1) {
        atomic_fetch_add_explicit(&caps[slot * u.capStride], uint(amount * FIXED_SCALE), memory_order_relaxed);
    } else {
        float t = clamp((x - obstacle.bounds.x) / obstacle.bounds.z, 0.0, 1.0);
        depositHeight(caps + slot * u.capStride, bins, t, min(0.3, amount * float(bins) / 2.04));
    }
}

// MARK: - Compute Kernel 1: Particle Simulation

kernel void updateWeather(
    device WeatherParticle *particles [[buffer(0)]],
    constant WeatherUniforms &u [[buffer(1)]],
    const device ObstacleRect *obstacles [[buffer(2)]],
    device atomic_uint *bottomHeightmap [[buffer(3)]],
    device atomic_uint *obstacleCaps [[buffer(4)]],
    const device float *smoothedBottom [[buffer(5)]],
    uint id [[thread_position_in_grid]]
) {
    if (id >= u.particleCount) return;

    WeatherParticle p = particles[id];
    float dt = clamp(u.deltaTime, 0.0001, 0.05);
    float s = max(u.backingScale, 1.0);
    float mScale = clamp(u.motionScale, 0.25, 1.0);
    uint mode = u.weatherMode;

    // Handle active splash burst (for rain/storm droplets)
    if (p.splashTimer > 0.0) {
        p.splashTimer -= dt * (mode == MODE_RAIN ? 5.5 : 4.2);
        if (mode != MODE_RAIN) {
            p.position += p.velocity * dt;
            p.velocity.y += 420.0 * s * dt;
        }
        if (p.splashTimer <= 0.0) {
            float seed = float(id) * 1.73 + u.time * 19.3;
            p.position.x = hash11(seed) * u.viewportSize.x;
            p.position.y = -20.0 * s - hash11(seed + 4.1) * 90.0 * s;
            p.splashTimer = 0.0;
            float fall = mode == MODE_RAIN ? mix(270.0, 790.0, p.depth * p.depth) : mix(520.0, 980.0, p.depth);
            p.velocity = float2(u.windStrength * 95.0, fall) * s * mScale;
        }
        particles[id] = p;
        return;
    }

    // Target physics per weather mode (DPI-independent point speeds * backingScale)
    float targetVx = 0.0;
    float targetVy = 0.0;
    float relaxRate = 2.4;

    if (mode == MODE_SNOW) {
        float sway = sin(u.time * mix(0.8, 1.9, p.depth) + p.phase) * mix(16.0, 42.0, p.depth) * s;
        targetVx = (sway + u.windStrength * mix(26.0, 88.0, p.depth) * s) * mScale;
        targetVy = mix(30.0, 98.0, p.depth) * s * mScale;
        p.rotation += p.spinSpeed * 0.4 * mScale * dt;
    } else if (mode == MODE_BLIZZARD) {
        float gust = 1.0 + 0.32 * sin(u.time * 1.25 + p.position.y * 0.0025);
        float sway = sin(u.time * mix(1.8, 3.4, p.depth) + p.phase) * mix(32.0, 74.0, p.depth) * s;
        // The base push follows the chosen direction, so a light left wind never blows right.
        float push = 0.48 * clamp(u.windStrength * 4.0, -1.0, 1.0);
        targetVx = (sway + (u.windStrength * gust + push) * mix(72.0, 178.0, p.depth) * s) * mScale;
        targetVy = mix(68.0, 175.0, p.depth) * s * mScale;
        relaxRate = 3.0;
        p.rotation += p.spinSpeed * 0.95 * mScale * dt;
    } else if (mode == MODE_RAIN) {
        float layer = p.depth * p.depth;
        targetVx = u.windStrength * mix(35.0, 150.0, layer) * s * mScale;
        targetVy = mix(270.0, 790.0, layer) * mix(0.94, 1.06, p.colorVariant) * s * mScale;
        relaxRate = 7.0;
    } else if (mode == MODE_STORM) {
        float gust = 1.0 + 0.28 * sin(u.time * 1.9);
        targetVx = u.windStrength * gust * mix(52.0, 132.0, p.depth) * s * 1.24 * mScale;
        targetVy = mix(480.0, 920.0, p.depth) * s * 1.24 * mScale;
        relaxRate = 6.2;
    } else if (mode == MODE_SAKURA) {
        float flutter = sin(u.time * mix(1.4, 2.6, p.depth) + p.phase);
        float drift = cos(u.time * 0.85 + p.phase * 1.7);
        targetVx = (flutter * 48.0 + u.windStrength * mix(36.0, 102.0, p.depth)) * s * mScale;
        targetVy = (mix(22.0, 66.0, p.depth) + drift * 10.0) * s * mScale;
        relaxRate = 2.0;
        p.rotation += (p.spinSpeed + flutter * 1.2) * mScale * dt;
    } else if (mode == MODE_AUTUMN) {
        float glide = sin(u.time * mix(1.0, 2.0, p.depth) + p.phase);
        float dip = abs(cos(u.time * 1.3 + p.phase));
        targetVx = (glide * 64.0 + u.windStrength * mix(40.0, 108.0, p.depth)) * s * mScale;
        targetVy = (mix(26.0, 74.0, p.depth) * (0.65 + 0.50 * dip)) * s * mScale;
        relaxRate = 1.9;
        p.rotation += (p.spinSpeed * 1.15 + glide * 1.4) * mScale * dt;
    } else {
        // MODE_FIREFLIES
        float wanderX = sin(u.time * mix(0.42, 0.95, p.depth) + p.phase) * 30.0 * s;
        float wanderY = cos(u.time * mix(0.36, 0.85, p.depth) + p.phase * 1.37) * 22.0 * s;
        // Hover while lit, then dart to a new spot in the dark.
        float pace = mix(1.9, 0.45, fireflyGlow(u.time, p.phase, p.colorVariant, mScale)) * mScale;
        targetVx = (wanderX + u.windStrength * 16.0 * s) * pace;
        targetVy = (wanderY - mix(5.0, 18.0, p.depth) * s) * pace;
        relaxRate = 1.6;
        p.rotation += p.spinSpeed * 0.25 * mScale * dt;
    }

    // Leaving weather drops away a little faster; arriving weather settles into its normal pace.
    if (mode != MODE_FIREFLIES) targetVy *= 1.0 + 1.2 * (1.0 - u.presence) * mScale;

    float relax = 1.0 - exp(-relaxRate * dt);
    p.velocity.x = mix(p.velocity.x, targetVx, relax);
    p.velocity.y = mix(p.velocity.y, targetVy, relax);

    // Cursor interaction along continuous segment [prevMousePosition, mousePosition]
    if (u.cursorEnabled > 0.5 && u.cursorRadius > 1.0) {
        float2 closest = closestPointOnSegment(p.position, u.prevMousePosition, u.mousePosition);
        float2 toP = p.position - closest;
        float distSq = dot(toP, toP);
        float radius = u.cursorRadius;
        if (mode == MODE_RAIN || mode == MODE_STORM) radius *= 0.82;
        else if (mode != MODE_SNOW && mode != MODE_BLIZZARD) radius *= 1.15;
        float radiusSq = radius * radius;

        if (distSq < radiusSq && distSq > 0.0001) {
            float dist = sqrt(distSq);
            float influence = 1.0 - (dist / radius);
            float falloff = influence * influence;
            float2 dir = toP / dist;
            float depthScale = mix(0.60, 1.30, p.depth);

            if (mode == MODE_RAIN || mode == MODE_STORM) {
                if (toP.y < radius * 0.35) {
                    float sideSign = (toP.x >= 0.0) ? 1.0 : -1.0;
                    p.velocity.x += (dir.x * 860.0 + sideSign * 360.0) * falloff * s * dt;
                    p.velocity.y *= (1.0 - 0.52 * falloff);
                    if (dist < radius * 0.50 && hash11(float(id) + u.time * 47.0) > 0.74) {
                        p.splashTimer = 1.0;
                        p.velocity = float2(dir.x * 150.0 * s, -110.0 * s);
                        if (mode == MODE_RAIN) { particles[id] = p; return; }
                    }
                }
            } else if (mode == MODE_FIREFLIES) {
                float2 tangent = float2(-dir.y, dir.x);
                p.velocity += (tangent * 165.0 * falloff + dir * 82.0 * falloff) * s * dt;
                p.velocity += u.mouseVelocity * (0.22 * falloff);
            } else {
                p.velocity += dir * (1150.0 * falloff * depthScale * s) * dt;
                p.velocity += u.mouseVelocity * (0.68 * falloff * depthScale);
                p.rotation += length(u.mouseVelocity) * 0.0022 * falloff * dt;
            }
        }
    }

    float2 prevPos = p.position;
    p.position += p.velocity * dt;

    // Sweep the full step so a fast drop at 30 FPS hits the first surface it crosses.
    // Each ledge catches an independent depth-plane fraction so snowfall stays uniform
    // beneath open windows and upper windows never starve lower ledges of accumulation.
    bool waterMode = (mode == MODE_RAIN || mode == MODE_STORM);
    bool canConsiderLedge = waterMode || (p.depth > 0.42);
    if (u.accumulationEnabled > 0.5 && mode != MODE_FIREFLIES && canConsiderLedge && p.velocity.y > 0.0) {
        uint hit = u.obstacleCount;
        float firstT = 2.0;
        float2 travel = p.position - prevPos;
        for (uint i = 0; i < u.obstacleCount; i++) {
            if (obstacles[i].weight < 0.5) continue;
            if (u.windowTopsEnabled == 0 && obstacles[i].kind < 0.5) continue;
            float4 b = obstacles[i].bounds;
            if (prevPos.y > b.y || p.position.y < b.y) continue;
            if (!particleCanLandOnObstacle(id, i, waterMode)) continue;
            float t = (b.y - prevPos.y) / max(travel.y, 0.0001);
            float x = prevPos.x + t * travel.x;
            if (t < firstT && x >= b.x && x <= b.x + b.z
                && !isCovered(float2(x, b.y), obstacles[i].zOrder, obstacles, u.obstacleCount)) {
                firstT = t;
                hit = i;
            }
        }
        if (hit < u.obstacleCount) {
            float x = prevPos.x + firstT * travel.x;
            depositOnCap(obstacleCaps, hit, obstacles[hit], x, waterMode ? 0.024 : 0.034, u);
            if (waterMode) {
                p.position = float2(x, obstacles[hit].bounds.y - s);
                p.splashTimer = 1.0;
                float spread = hash11(float(id) * 3.1 + u.time * 17.0) * 2.0 - 1.0;
                p.velocity = float2(spread * 135.0, -mix(75.0, 165.0, p.depth)) * s;
            } else {
                float seed = float(id) * 1.91 + u.time * 15.7;
                p.position = float2(hash11(seed) * u.viewportSize.x, -(24.0 + hash11(seed + 5.7) * 50.0) * s);
                p.velocity = float2(targetVx, targetVy);
            }
            particles[id] = p;
            return;
        }
    }

    // Horizontal wrap-around
    float margin = max(p.size * s * 3.0, 24.0 * s);
    if (p.position.x < -margin) {
        p.position.x = u.viewportSize.x + margin;
    } else if (p.position.x > u.viewportSize.x + margin) {
        p.position.x = -margin;
    }

    // Bottom boundary & accumulation
    if (mode == MODE_FIREFLIES) {
        if (p.position.y < -margin) {
            p.position.y = u.viewportSize.y + margin * 0.5;
        } else if (p.position.y > u.viewportSize.y + margin) {
            p.position.y = -margin * 0.5;
        }
    } else {
        float normX = clamp(p.position.x / max(u.viewportSize.x, 1.0), 0.0, 0.9999);
        uint bin = min(uint(normX * float(u.heightmapBins)), max(u.heightmapBins, 1u) - 1u);
        float maxDriftPx = (mode == MODE_SNOW || mode == MODE_BLIZZARD) ? 54.0 * s : (mode == MODE_RAIN ? 2.95 * s : 24.0 * s);
        float groundOffset = (u.accumulationEnabled > 0.5) ? smoothedBottom[bin] * maxDriftPx : 0.0;
        float floorY = u.viewportSize.y - groundOffset;

        if (p.position.y >= floorY) {
            if (u.accumulationEnabled > 0.5) {
                float depositAmt = (mode == MODE_SNOW || mode == MODE_BLIZZARD)
                    ? 0.0055
                    : ((mode == MODE_RAIN || mode == MODE_STORM) ? 0.012 : 0.0075);
                depositHeight(bottomHeightmap, u.heightmapBins, normX, depositAmt);
            }

            if (mode == MODE_RAIN || mode == MODE_STORM) {
                p.position.y = (mode == MODE_RAIN ? floorY : u.viewportSize.y) - 2.0 * s;
                p.splashTimer = 1.0;
                float spread = (hash11(float(id) * 2.3 + u.time * 23.0) - 0.5) * 2.0;
                p.velocity = float2(spread * 155.0 * s, -mix(85.0, 185.0, p.depth) * s);
            } else {
                float seed = float(id) * 1.37 + u.time * 13.7;
                p.position.x = hash11(seed) * u.viewportSize.x;
                p.position.y = -margin - hash11(seed + 7.13) * 45.0 * s;
                p.velocity = float2(targetVx, targetVy);
            }
        } else if (p.position.y < -margin * 4.5) {
            p.position.y = -margin;
            p.velocity.y = abs(p.velocity.y) * 0.25;
        }
    }

    particles[id] = p;
}

// MARK: - Compute Kernel 2: Smooth Snowdrifts, Melt & Cursor Brush

kernel void smoothAccumulation(
    device atomic_uint *bottomHeightmap [[buffer(0)]],
    device float *smoothedBottom [[buffer(1)]],
    device atomic_uint *obstacleCaps [[buffer(2)]],
    device float *smoothedCaps [[buffer(3)]],
    const device ObstacleRect *obstacles [[buffer(4)]],
    constant WeatherUniforms &u [[buffer(5)]],
    uint id [[thread_position_in_grid]]
) {
    float dt = clamp(u.deltaTime, 0.0001, 0.05);
    float s = max(u.backingScale, 1.0);
    uint mode = u.weatherMode;

    if (id < u.heightmapBins) {
        uint raw = atomic_load_explicit(&bottomHeightmap[id], memory_order_relaxed);
        float val = min(float(raw) / FIXED_SCALE, 1.0);

        uint leftRaw = atomic_load_explicit(&bottomHeightmap[id > 0 ? id - 1 : id], memory_order_relaxed);
        uint rightRaw = atomic_load_explicit(&bottomHeightmap[id + 1 < u.heightmapBins ? id + 1 : id], memory_order_relaxed);
        float avgNeighbors = (float(leftRaw) + float(rightRaw)) * 0.5 / FIXED_SCALE;

        float diffuseRate = (mode == MODE_RAIN || mode == MODE_STORM) ? 2.5 : 0.75;
        val = mix(val, avgNeighbors, clamp(diffuseRate * dt, 0.0, 0.45));

        float decayRate = (mode == MODE_RAIN || mode == MODE_STORM)
            ? 1.9
            : ((u.accumulationEnabled > 0.5 && mode != MODE_FIREFLIES) ? 0.012 : 1.8);
        val *= exp(-decayRate * dt);

        // Instant continuous-segment cursor snow carving along bottom drift!
        // Uses [prevMousePosition, mousePosition] so even a fast swipe cuts a clean trench in 1 pass.
        if (u.cursorEnabled > 0.5 && (mode == MODE_SNOW || mode == MODE_BLIZZARD)) {
            float x = (float(id) + 0.5) / float(u.heightmapBins);
            float top = u.viewportSize.y - snowSurfaceHeight(x, smoothedBottom[id], s);
            val *= 1.0 - snowBrush(x * u.viewportSize.x, top, u.viewportSize.y, u);
        } else if (u.cursorEnabled > 0.5) {
            float maxDriftPx = 24.0 * s;
            float binX = (float(id) + 0.5) / float(u.heightmapBins) * u.viewportSize.x;
            float surfaceY = u.viewportSize.y - max(val * maxDriftPx, 10.0 * s);
            float2 binPoint = float2(binX, surfaceY);
            float2 closest = closestPointOnSegment(binPoint, u.prevMousePosition, u.mousePosition);

            float brushRadius = u.cursorRadius * 0.75;
            float segDist = length(binPoint - closest);
            bool inBottomZone = max(u.mousePosition.y, u.prevMousePosition.y) > u.viewportSize.y - 160.0 * s;

            if (inBottomZone && segDist < brushRadius) {
                float brush = 1.0 - (segDist / brushRadius);
                float moveSpeed = length(u.mousePosition - u.prevMousePosition) / max(dt, 0.001);
                float activeSwipe = clamp(moveSpeed / (90.0 * s), 0.35, 2.5);
                // Direct per-pass carving: 1 clean swipe visibly clears the carpet down to 0
                float carveAmount = min(val, brush * (0.42 + 0.48 * clamp(activeSwipe, 0.0, 1.5)));
                val = max(0.0, val - carveAmount);
            }
        }

        // Santa's snowplow blade cleanly scoops the bottom snowdrift as he drives across!
        if (u.santaActive > 0.5) {
            float binX = (float(id) + 0.5) / float(u.heightmapBins) * u.viewportSize.x;
            float bladeFront = u.santaCenterX + u.santaDirection * 70.0 * s;
            float bladeBack  = u.santaCenterX + u.santaDirection * 24.0 * s;
            float minX = min(bladeFront, bladeBack);
            float maxX = max(bladeFront, bladeBack);
            if (binX >= minX && binX <= maxX) {
                val = 0.0;
            }
        }

        val = clamp(val, 0.0, 1.0);
        atomic_store_explicit(&bottomHeightmap[id], uint(val * FIXED_SCALE), memory_order_relaxed);
        // Fast visual response when carving down, smooth build-up when snow accumulates
        float followRate = (val < smoothedBottom[id]) ? 32.0 : 12.0;
        smoothedBottom[id] = mix(smoothedBottom[id], val, clamp(followRate * dt, 0.0, 1.0));
    }

    uint slot = id / u.capWorkWidth;
    if (slot < u.obstacleCount) {
        uint bin = id % u.capWorkWidth;
        uint capIndex = slot * u.capStride + bin;
        ObstacleRect obs = obstacles[slot];
        uint bins = min(obs.capBins, u.capStride);
        if (bin >= bins) return;
        if ((u.windowTopsEnabled == 0 && obs.kind < 0.5) || obs.weight < 0.5) {
            atomic_store_explicit(&obstacleCaps[capIndex], 0u, memory_order_relaxed);
            smoothedCaps[capIndex] = 0.0;
            return;
        }
        uint raw = atomic_load_explicit(&obstacleCaps[capIndex], memory_order_relaxed);
        float cap = min(float(raw) / FIXED_SCALE, 1.0);

        float decayRate = (mode == MODE_RAIN || mode == MODE_STORM)
            ? 2.2
            : ((u.accumulationEnabled > 0.5 && mode != MODE_FIREFLIES) ? 0.016 : 2.0);
        cap *= exp(-decayRate * dt);

        if (u.cursorEnabled > 0.5 && (mode == MODE_SNOW || mode == MODE_BLIZZARD)) {
            float t = (float(bin) + 0.5) / float(bins);
            float x = obs.bounds.x + t * obs.bounds.z;
            float base = obs.bounds.y + 2.0 * s;
            float height = ((obs.kind > 0.5 ? 16.0 : 14.0) * smoothedCaps[capIndex] + 3.0) * s;
            if (!isCovered(float2(x, obs.bounds.y), obs.zOrder, obstacles, u.obstacleCount)) {
                cap *= 1.0 - snowBrush(x, base - height, base, u);
            }
        } else if (u.cursorEnabled > 0.5 && cap > 0.005) {
            float4 b = obs.bounds;
            float2 midPt = closestPointOnSegment(float2(b.x + b.z * 0.5, b.y), u.prevMousePosition, u.mousePosition);
            float dx = max(abs(midPt.x - (b.x + b.z * 0.5)) - b.z * 0.5, 0.0);
            float dy = abs(midPt.y - b.y);
            float dist = sqrt(dx * dx + dy * dy);
            float hitRadius = u.cursorRadius * 0.62;
            if (dist < hitRadius) {
                float brush = 1.0 - (dist / hitRadius);
                float moveSpeed = length(u.mousePosition - u.prevMousePosition) / max(dt, 0.001);
                if (moveSpeed > 35.0 * s) {
                    // Instant crisp sweep across a window/folder cap!
                    cap = max(0.0, cap - brush * 0.72);
                } else {
                    cap = max(0.0, cap - brush * 2.2 * dt);
                }
            }
        }

        cap = clamp(cap, 0.0, 1.0);
        atomic_store_explicit(&obstacleCaps[capIndex], uint(cap * FIXED_SCALE), memory_order_relaxed);
        float capFollow = (cap < smoothedCaps[capIndex]) ? 30.0 : 10.0;
        smoothedCaps[capIndex] = mix(smoothedCaps[capIndex], cap, clamp(capFollow * dt, 0.0, 1.0));
    }
}

// MARK: - Compute Kernel 3: Physical Snow Clumps / Avalanche / Sweep / Plow Debris

kernel void updateDebris(
    device SnowDebris *debris [[buffer(0)]],
    constant WeatherUniforms &u [[buffer(1)]],
    const device ObstacleRect *obstacles [[buffer(2)]],
    device atomic_uint *bottomHeightmap [[buffer(3)]],
    device atomic_uint *obstacleCaps [[buffer(4)]],
    const device float *smoothedBottom [[buffer(5)]],
    uint id [[thread_position_in_grid]]
) {
    if (id >= u.debrisCount) return;

    SnowDebris d = debris[id];
    if (d.life <= 0.0) return;

    float dt = clamp(u.deltaTime, 0.0001, 0.05);
    float s = max(u.backingScale, 1.0);

    // Physics tuned by debris style: seasonal cursor trails vs. heavier physical clumps
    if (d.trailStyle > 5.5) {
        // Floating firefly motes: gently rise and wander
        d.velocity.y += (-18.0 + cos(u.time * 2.8 + d.colorVariant * 17.0 + float(id)) * 22.0) * s * dt;
        d.velocity.x += (u.windStrength * 14.0 + sin(u.time * 2.6 + d.colorVariant * 21.0 + float(id) * 0.9) * 34.0) * s * dt;
        d.velocity *= exp(-2.6 * dt);
    } else if (d.trailStyle > 4.5) {
        // Gliding autumn leaves
        d.velocity.y += 64.0 * s * dt;
        float glide = sin(u.time * 2.8 + d.colorVariant * 19.0 + float(id) * 0.7) * 60.0;
        d.velocity.x += (u.windStrength * 44.0 + glide) * s * dt;
        d.velocity *= exp(-2.0 * dt);
    } else if (d.trailStyle > 3.5) {
        // Fluttering cherry blossom petals
        d.velocity.y += 52.0 * s * dt;
        float flutter = sin(u.time * 3.3 + d.colorVariant * 23.0 + float(id) * 0.8) * 56.0;
        d.velocity.x += (u.windStrength * 42.0 + flutter) * s * dt;
        d.velocity *= exp(-2.4 * dt);
    } else if (d.trailStyle > 2.5) {
        // Rain & storm droplets dripping off the mini umbrella
        d.velocity.y += 260.0 * s * dt;
        d.velocity.x += u.windStrength * 52.0 * s * dt;
        d.velocity *= exp(-1.1 * dt);
    } else if (d.trailStyle > 1.5) {
        // Seasonal twinkling star glints
        d.velocity.y += 38.0 * s * dt;
        d.velocity.x += (u.windStrength * 24.0 + sin(u.time * 4.5 + d.colorVariant * 23.0 + float(id)) * 26.0) * s * dt;
        d.velocity *= exp(-2.8 * dt);
    } else if (d.trailStyle > 0.5) {
        // Delicate floating cursor snowflakes
        d.velocity.y += 82.0 * s * dt;
        float flutter = sin(u.time * 3.4 + d.colorVariant * 19.0 + float(id) * 0.73) * 44.0;
        d.velocity.x += (u.windStrength * 38.0 + flutter) * s * dt;
        d.velocity *= exp(-2.1 * dt);
    } else {
        float gravity = (u.weatherMode == MODE_SAKURA || u.weatherMode == MODE_AUTUMN) ? 340.0 * s : 760.0 * s;
        d.velocity.y += gravity * dt;
        d.velocity.x += u.windStrength * 65.0 * s * dt;
        d.velocity *= exp(-0.95 * dt);
    }

    float2 prevPos = d.position;
    d.position += d.velocity * dt;
    d.rotation += d.spinSpeed * dt;
    d.life -= dt;

    // Off-screen kill
    if (d.position.x < -80.0 * s || d.position.x > u.viewportSize.x + 80.0 * s || d.position.y > u.viewportSize.y + 40.0 * s) {
        d.life = 0.0;
        debris[id] = d;
        return;
    }

    // Falling window snow chunks collide & redeposit onto lower windows and the bottom snowdrift!
    if (d.canRedeposit > 0.5 && d.velocity.y > 0.0 && u.accumulationEnabled > 0.5) {
        for (uint i = 0; i < u.obstacleCount; i++) {
            if (obstacles[i].weight < 0.5) continue;
            if (u.windowTopsEnabled == 0 && obstacles[i].kind < 0.5) continue;
            float4 b = obstacles[i].bounds;
            if (d.position.x >= b.x && d.position.x <= (b.x + b.z)
                && !isCovered(float2(d.position.x, b.y), obstacles[i].zOrder, obstacles, u.obstacleCount)) {
                float topY = b.y;
                if (prevPos.y <= topY + 6.0 * s && d.position.y >= topY - 2.0 * s && d.position.y <= topY + 26.0 * s) {
                    depositOnCap(obstacleCaps, i, obstacles[i], d.position.x, 0.018, u);
                    // Small bounce/shatter on 30% of chunks, rest stick cleanly
                    if (hash11(float(id) * 5.7 + u.time * 11.3) > 0.70 && d.size > 2.4) {
                        d.position.y = topY - 2.0 * s;
                        d.velocity.y = -abs(d.velocity.y) * 0.24;
                        d.velocity.x += (hash11(float(id) + u.time * 19.0) - 0.5) * 140.0 * s;
                        d.size *= 0.65;
                        d.canRedeposit = 0.0;
                        d.life = min(d.life, 0.45);
                    } else {
                        d.life = 0.0;
                    }
                    debris[id] = d;
                    return;
                }
            }
        }

        // Bottom snowdrift landing & redeposit
        float normX = clamp(d.position.x / max(u.viewportSize.x, 1.0), 0.0, 0.9999);
        uint bin = min(uint(normX * float(u.heightmapBins)), max(u.heightmapBins, 1u) - 1u);
        float maxDriftPx = (u.weatherMode == MODE_SNOW || u.weatherMode == MODE_BLIZZARD) ? 54.0 * s : 24.0 * s;
        float floorY = u.viewportSize.y - smoothedBottom[bin] * maxDriftPx;
        if (d.position.y >= floorY) {
            float amt = clamp(d.size * 0.0038, 0.005, 0.022);
            depositHeight(bottomHeightmap, u.heightmapBins, normX, amt);
            d.life = 0.0;
        }
    } else if (d.position.y >= u.viewportSize.y) {
        d.life = 0.0;
    }

    debris[id] = d;
}

// MARK: - Render Pass 1: Instanced Weather Particles (Crisp fwidth AA + Reading Focus)

struct ParticleVertexOut {
    float4 position [[position]];
    float2 uv;
    float alpha;
    float depth;
    float colorVariant;
    float splashTimer;
    float flutterPhase;
    float focusFade;
    float widthCoverage;
    uint mode;
};

vertex ParticleVertexOut particleVertex(
    const device WeatherParticle *particles [[buffer(0)]],
    constant WeatherUniforms &u [[buffer(1)]],
    const device ObstacleRect *obstacles [[buffer(2)]],
    uint vid [[vertex_id]],
    uint iid [[instance_id]]
) {
    const float2 quadOffsets[6] = {
        float2(-1.0, -1.0), float2( 1.0, -1.0), float2(-1.0,  1.0),
        float2(-1.0,  1.0), float2( 1.0, -1.0), float2( 1.0,  1.0)
    };

    WeatherParticle p = particles[iid];
    float2 local = quadOffsets[vid];
    uint mode = u.weatherMode;
    float s = max(u.backingScale, 1.0);
    float pxSize = p.size * s;

    float2 halfExtent;
    float angle = p.rotation;
    float widthCoverage = 1.0;

    float2 rainDirection = float2(0.0, 1.0);
    if (p.splashTimer > 0.0 && mode == MODE_RAIN) {
        halfExtent = float2(mix(4.0, 9.0, p.depth), mix(2.5, 6.0, p.depth)) * s;
        angle = 0.0;
    } else if (p.splashTimer > 0.0) {
        float expand = (1.0 - p.splashTimer) * 1.25 + 0.55;
        halfExtent = float2(max(pxSize * 1.35 * expand, 2.0));
        angle = 0.0;
    } else if (mode == MODE_RAIN) {
        float speed = length(p.velocity);
        if (speed > 0.01) rainDirection = p.velocity / speed;
        float width = mix(0.36, 0.85, p.depth * p.depth) * s;
        float lengthPx = clamp(speed * mix(0.012, 0.021, p.colorVariant), 3.0 * s, 18.0 * s);
        halfExtent = float2(max(width, 0.9), lengthPx * 0.5);
        widthCoverage = width / halfExtent.x;
    } else if (mode == MODE_STORM) {
        float speed = length(p.velocity);
        float streakLen = clamp(speed * 0.018, 9.0 * s, 28.0 * s) * mix(0.65, 1.15, p.depth);
        // Clamp minimum physical half-width >= 1.0 px to prevent subpixel shimmering on 1x and Retina displays
        float desiredHalfW = mix(0.65, 1.15, p.depth) * s;
        float clampedHalfW = max(desiredHalfW, 1.0);
        widthCoverage = clamp(desiredHalfW / clampedHalfW, 0.45, 1.0);
        halfExtent = float2(clampedHalfW, streakLen * 0.5);
        angle = atan2(-p.velocity.x, p.velocity.y); // +y of the quad is the bright head, leading the fall
    } else if (mode == MODE_BLIZZARD) {
        // Energy-conserving velocity stretch eliminates temporal strobing at high blizzard speeds
        float speed = length(p.velocity);
        float baseR = max(pxSize * 1.15, 1.5);
        float frameStep = speed * clamp(u.deltaTime, 1.0 / 120.0, 1.0 / 30.0);
        float stretchAdd = min(frameStep * 0.36, baseR * 1.75);
        float stretchedHalfY = baseR + stretchAdd;
        widthCoverage = clamp(baseR / stretchedHalfY, 0.52, 1.0);
        halfExtent = float2(baseR, stretchedHalfY);
        angle = atan2(p.velocity.x, -p.velocity.y);
    } else if (mode == MODE_SAKURA) {
        float flip = 0.42 + 0.58 * abs(cos(u.time * 2.1 + p.phase));
        halfExtent = float2(max(pxSize * 2.0, 2.2), max(pxSize * 1.3 * flip, 1.5));
    } else if (mode == MODE_AUTUMN) {
        float flip = 0.45 + 0.55 * abs(cos(u.time * 1.65 + p.phase));
        halfExtent = float2(max(pxSize * 2.5, 2.8), max(pxSize * 1.55 * flip, 1.8));
    } else if (mode == MODE_FIREFLIES) {
        // The quad holds the soft halo; the bright body fills only its center.
        halfExtent = float2(max(pxSize * mix(3.6, 6.2, hash11(p.colorVariant * 91.7)), 5.0));
        angle = 0.0;
    } else {
        // Snow: slightly larger bounding quad so 6-branch dendritic crystals & organic fluff read crisply
        float crystalScale = (p.colorVariant < 0.58 && p.depth > 0.36) ? 1.75 : 1.30;
        halfExtent = float2(max(pxSize * crystalScale, 1.6));
        angle = p.rotation;
    }

    // Pad quad slightly (+0.75 px) so fwidth AA never clips against the quad border
    halfExtent += float2(0.75);

    float2 scaled = local * halfExtent;
    float2 rotated;
    if (mode == MODE_RAIN) {
        rotated = scaled.x * float2(rainDirection.y, -rainDirection.x) + scaled.y * rainDirection;
    } else {
        float c = cos(angle), sn = sin(angle);
        rotated = float2(scaled.x * c - scaled.y * sn, scaled.x * sn + scaled.y * c);
    }
    float visible = particlePresence(iid, u.presence);
    float2 worldPos = p.position + rotated * step(0.001, visible);

    ParticleVertexOut out;
    out.position = float4(toNDC(worldPos, u.viewportSize), 0.0, 1.0);
    out.uv = local;
    out.alpha = p.alpha;
    out.depth = p.depth;
    out.colorVariant = p.colorVariant;
    out.splashTimer = p.splashTimer;
    out.flutterPhase = (mode == MODE_FIREFLIES)
        ? fireflyGlow(u.time, p.phase, p.colorVariant, clamp(u.motionScale, 0.25, 1.0))
        : u.time * 2.2 + p.phase;
    out.focusFade = visible * computeReadingFocusFade(p.position, obstacles, u.obstacleCount, u.readingFocusStrength, s);
    out.widthCoverage = widthCoverage;
    out.mode = mode;
    return out;
}

fragment float4 particleFragment(
    ParticleVertexOut in [[stage_in]],
    constant WeatherUniforms &u [[buffer(0)]]
) {
    float2 uv = in.uv;
    float r = length(uv);
    float comfortAlpha = 1.0 - clamp(u.eyeComfort * 0.48 + u.contrastSoftness * 0.22, 0.0, 0.65);
    float combinedFade = in.focusFade * comfortAlpha;

    // Each ordinary drop stays anchored at impact. Two beads lift and settle over a small ripple.
    if (in.splashTimer > 0.0 && in.mode == MODE_RAIN) {
        float age = 1.0 - in.splashTimer;
        float side = uv.x < 0.0 ? -1.0 : 1.0;
        float spread = age * mix(0.57, 0.88, in.depth);
        float lift = 3.2 * age * (1.0 - age) * (side < 0.0 ? 0.72 : 1.0);
        float2 bead = uv - float2(side * spread, -lift);
        float beads = crispStep(mix(0.16, 0.08, age), length(bead * float2(1.4, 1.0)));
        float ripple = crispStep(0.09, abs(length(uv * float2(1.0, 3.6)) - spread)) * 0.45;
        float a = max(beads, ripple) * in.splashTimer * 0.70 * combinedFade;
        if (a < 0.01) discard_fragment();
        return linearPremul(applyComfortColor(float3(0.75, 0.84, 0.89), u.eyeComfort, u.contrastSoftness), a);
    }

    // Storm splash burst
    if (in.splashTimer > 0.0) {
        float ringRadius = (1.0 - in.splashTimer) * 0.78 + 0.10;
        float ringDist = abs(r - ringRadius);
        float ring = crispStep(0.10, ringDist);
        float dotCore = crispStep(0.26, r) * in.splashTimer;
        float shape = max(ring * 0.85, dotCore);
        if (shape < 0.01) discard_fragment();
        float3 col = applyComfortColor(float3(0.76, 0.90, 1.0), u.eyeComfort, u.contrastSoftness);
        float a = shape * in.splashTimer * 0.66 * combinedFade;
        return linearPremul(col, a);
    }

    // 1. Snow & Blizzard — authentic multi-variety snowflake structure (6-branch crystals, irregular fluff & hex ice prisms)
    if (in.mode == MODE_SNOW || in.mode == MODE_BLIZZARD) {
        float sdf;
        float crystalSparkle = 0.0;
        if (in.mode == MODE_SNOW && in.colorVariant < 0.58 && in.depth > 0.36) {
            // Detailed 6-arm dendritic snowflake crystal!
            sdf = sdSnowflakeCrystal(uv, in.colorVariant / 0.58);
            crystalSparkle = 0.16 * (0.5 + 0.5 * sin(in.flutterPhase * 1.4));
        } else if (in.depth > 0.30) {
            // Irregular organic cottony snow fluff (never a round dot!)
            sdf = sdSnowFluff(uv, in.colorVariant);
        } else {
            // Distant delicate 6-sided ice crystal prism
            sdf = sdHexCrystal(uv, 0.72);
        }

        float shape = crispStep(0.0, sdf);
        if (shape < 0.005) discard_fragment();

        // Subtle internal crystalline depth shading (brighter center & arm ridges, cool ice edges)
        float innerLift = clamp(-sdf * 3.2, 0.0, 1.0);
        float3 iceBlue = float3(0.82, 0.91, 1.0);
        float3 pureSnow = float3(0.99, 0.995, 1.0);
        float3 col = mix(iceBlue, pureSnow, clamp(in.depth * 0.55 + innerLift * 0.45 + crystalSparkle, 0.0, 1.0));
        col = applyComfortColor(col, u.eyeComfort, u.contrastSoftness);

        float blizzardSoft = (in.mode == MODE_BLIZZARD) ? (0.86 * in.widthCoverage) : 1.0;
        float a = shape * in.alpha * blizzardSoft * combinedFade;
        return linearPremul(col, a);
    }

    // A fine tail leads into a rounded, brighter head in the actual direction of travel.
    if (in.mode == MODE_RAIN) {
        float along = saturate(uv.y * 0.5 + 0.5);
        float radius = mix(0.12, 0.55, along);
        float d = length(float2(uv.x, max(uv.y - 0.54, 0.0) * 2.1)) - radius;
        float mask = crispStep(0.0, d) * smoothstep(0.0, 0.62, along);
        float a = mask * mix(0.27, 0.70, in.depth * in.depth) * in.widthCoverage * combinedFade;
        if (a < 0.005) discard_fragment();
        float3 silver = mix(float3(0.46, 0.58, 0.65), float3(0.90, 0.95, 0.96), along * along);
        return linearPremul(applyComfortColor(silver, u.eyeComfort, u.contrastSoftness), a);
    }

    if (in.mode == MODE_STORM) {
        float xMask = crispStep(0.76, abs(uv.x));
        float yTop = smoothstep(-0.92, 0.62, uv.y);
        float yBot = crispStep(0.86, uv.y);
        float shape = xMask * yTop * yBot;
        if (shape < 0.01) discard_fragment();
        float3 baseCol = mix(float3(0.64, 0.76, 0.95), float3(0.88, 0.94, 1.0), in.depth);
        float3 col = applyComfortColor(baseCol, u.eyeComfort, u.contrastSoftness);
        float a = shape * mix(0.28, 0.68, in.depth) * in.widthCoverage * combinedFade;
        return linearPremul(col, a);
    }

    // 3. Sakura petals
    if (in.mode == MODE_SAKURA) {
        float edge = crispStep(0.94, petalDistance(uv));
        if (edge < 0.005) discard_fragment();
        float3 col = applyComfortColor(petalColor(uv, in.colorVariant), u.eyeComfort, u.contrastSoftness);
        return linearPremul(col, edge * mix(0.58, 0.90, in.depth) * combinedFade);
    }

    // 4. Autumn leaves
    if (in.mode == MODE_AUTUMN) {
        float edge = crispStep(0.98, leafDistance(uv));
        if (edge < 0.005) discard_fragment();
        float3 col = applyComfortColor(leafColor(uv, in.colorVariant), u.eyeComfort, u.contrastSoftness);
        return linearPremul(col, edge * mix(0.62, 0.92, in.depth) * combinedFade);
    }

    // 5. Fireflies — small hot body inside a soft halo that reaches exactly zero at the quad edge
    float glow = in.flutterPhase;
    float core = 1.0 - smoothstep(0.05, 0.15, r);
    float halo = exp(-r * r * 9.0) * (1.0 - smoothstep(0.50, 1.0, r));
    // The body stays faintly visible in the dark phase so a firefly never pops out of existence.
    float baseLight = max(core * mix(0.10, 1.0, glow), halo * 0.72 * glow) * mix(0.60, 1.0, in.depth);
    float light = baseLight * combinedFade;
    if (light < 0.002) discard_fragment();
    // One 8-bit step of dither hides banding in the faint outer halo.
    baseLight = max(baseLight + (hash11(dot(in.position.xy, float2(0.129898, 0.78233))) - 0.5) / 255.0, 0.0);
    float3 warmGold = float3(1.0, 0.82, 0.34);
    float3 softMint = float3(0.60, 0.96, 0.56);
    float3 col = mix(warmGold, softMint, smoothstep(0.68, 1.0, in.colorVariant));
    col = mix(col, float3(1.0, 0.99, 0.90), core * glow * 0.85);
    col = applyComfortColor(col, u.eyeComfort, u.contrastSoftness);
    // Shape the halo before sRGB conversion so it stays soft instead of flattening into a disc,
    // then apply Reading Focus / comfort fade linearly like every other mode so fireflies stay visible over windows.
    return float4(srgbToLinear(col * baseLight) * combinedFade, light * 0.5);
}

// MARK: - Fallen Petals & Leaves

constant float2 LITTER_CELL = float2(8.0, 4.6); // Logical points between neighbouring petals

/// Draws a pile of individual petals or leaves. `pt` is in logical points with y up from the ledge,
/// `surface` is the pile height at the centers of the previous, current and next columns.
/// Returns premultiplied sRGB-space color, later rows lying on top of earlier ones.
static inline float4 litterPile(float2 pt, float3 surface, uint mode, float scale) {
    float2 cell = floor(pt / LITTER_CELL);
    float4 pile = float4(0.0);

    for (int row = -1; row <= 1; row++) {
        for (int column = -1; column <= 1; column++) {
            float2 id = cell + float2(column, row);
            if (id.y < -1.0) continue;
            float seed = id.x * 17.31 + id.y * 59.17;
            float r0 = hash11(seed + 0.7), r1 = hash11(seed + 11.3), r2 = hash11(seed + 23.9);

            float2 center = (id + 0.5 + (float2(r0, r1) - 0.5) * float2(0.7, 0.6)) * LITTER_CELL;
            float depth = surface[column + 1] - center.y - r2 * 2.6;
            float grow = smoothstep(-0.5, 2.2, depth) * smoothstep(0.1, 1.2, surface[column + 1]);
            if (grow <= 0.0) continue;

            float angle = (r1 - 0.5) * 2.4 + (r0 > 0.5 ? 3.14159265 : 0.0);
            float c = cos(angle), sn = sin(angle);
            float2 q = pt - center;
            q = float2(q.x * c + q.y * sn, -q.x * sn + q.y * c);

            // Petals fade in at a readable size instead of starting as specks.
            bool petal = mode == MODE_SAKURA;
            float2 halfSize = (petal ? float2(5.8, 3.4) : float2(6.8, 3.4)) * mix(0.85, 1.14, r2) * (0.6 + 0.4 * grow);
            float2 p = q / halfSize;
            float d = petal ? petalDistance(p) : leafDistance(p);
            float3 col = petal ? petalColor(p, r0) : leafColor(p, r0);

            // Cell-local coordinates jump between cells, so edges use a known pixel size instead of fwidth.
            float mask = clamp((1.0 - d) * min(halfSize.x, halfSize.y) * scale + 0.5, 0.0, 1.0) * grow;
            float rim = smoothstep(0.55, 1.0, d);
            float buried = 1.0 - exp(-max(depth - 2.0, 0.0) / 7.0);
            col *= (1.0 - 0.13 * rim) * (1.0 - 0.34 * buried);
            pile = float4(col * mask, mask) + pile * (1.0 - mask);
        }
    }
    return pile;
}

static inline float4 litterColor(float4 pile, float alpha, constant WeatherUniforms &u) {
    float3 col = applyComfortColor(pile.rgb / max(pile.a, 0.001), u.eyeComfort, u.contrastSoftness);
    return linearPremul(col, pile.a * alpha);
}

// MARK: - Render Pass 2: Bottom Screen Drifts / Petal Carpet / Rain Mist

struct BottomDriftOut {
    float4 position [[position]];
    float2 uv;
};

vertex BottomDriftOut bottomDriftVertex(
    constant WeatherUniforms &u [[buffer(0)]],
    uint vid [[vertex_id]]
) {
    const float2 corners[6] = {
        float2(0.0, 0.0), float2(1.0, 0.0), float2(0.0, 1.0),
        float2(0.0, 1.0), float2(1.0, 0.0), float2(1.0, 1.0)
    };
    float2 uv = corners[vid];
    float stripHeight = 82.0 * max(u.backingScale, 1.0);

    float2 pixelPos;
    pixelPos.x = uv.x * u.viewportSize.x;
    pixelPos.y = u.viewportSize.y - uv.y * stripHeight;

    BottomDriftOut out;
    out.position = float4(toNDC(pixelPos, u.viewportSize), 0.0, 1.0);
    out.uv = uv;
    return out;
}

fragment float4 bottomDriftFragment(
    BottomDriftOut in [[stage_in]],
    const device float *smoothedBottom [[buffer(0)]],
    constant WeatherUniforms &u [[buffer(1)]]
) {
    if (u.accumulationEnabled < 0.5 || u.weatherMode == MODE_FIREFLIES || u.heightmapBins == 0) {
        discard_fragment();
    }

    float fBin = clamp(in.uv.x, 0.0, 0.9999) * float(u.heightmapBins - 1);
    uint b0 = uint(floor(fBin));
    uint b1 = min(b0 + 1, u.heightmapBins - 1);
    float t = fract(fBin);
    uint mode = u.weatherMode;
    float comfortAlpha = 1.0 - clamp(u.eyeComfort * 0.35 + u.contrastSoftness * 0.18, 0.0, 0.52);

    if (mode == MODE_SAKURA || mode == MODE_AUTUMN) {
        float s = max(u.backingScale, 1.0);
        float2 pt = float2(in.uv.x * u.viewportSize.x / s, in.uv.y * 82.0);
        // A full pile is 28 pt; leave room for one petal above it and skip the empty strip.
        if (pt.y > 36.0) discard_fragment();
        float3 surface;
        for (int i = 0; i < 3; i++) {
            float x = (floor(pt.x / LITTER_CELL.x) + float(i) - 0.5) * LITTER_CELL.x * s / max(u.viewportSize.x, 1.0);
            float bin = clamp(x, 0.0, 0.9999) * float(u.heightmapBins - 1);
            uint left = uint(bin);
            surface[i] = mix(smoothedBottom[left], smoothedBottom[min(left + 1, u.heightmapBins - 1)], fract(bin)) * 28.0;
        }
        surface = surface * u.presence - 1.5 * (1.0 - u.presence);
        float4 pile = litterPile(pt, surface, mode, s);
        if (pile.a < 0.005) discard_fragment();
        return litterColor(pile, 0.92 * comfortAlpha, u);
    }

    float h = mix(smoothedBottom[b0], smoothedBottom[b1], t) * u.presence;
    if (h < 0.008) discard_fragment();

    if (mode == MODE_SNOW || mode == MODE_BLIZZARD) {
        float surface = snowSurfaceHeight(in.uv.x, h, 1.0) / 82.0;
        float signedDist = in.uv.y - surface;
        float mask = crispStep(0.0, signedDist);
        if (mask < 0.005) discard_fragment();

        float depthBelowTop = max(surface - in.uv.y, 0.0);
        float topRim = 1.0 - smoothstep(0.0, 0.11, depthBelowTop);
        // Subtle crisp crystalline snow-powder grain + occasional tiny ice glint
        float grain = hash11(floor(in.uv.x * 620.0) * 17.3 + floor(in.uv.y * 52.0) * 31.7);
        float sparkle = smoothstep(0.965, 1.0, grain) * (0.4 + 0.6 * sin(u.time * 3.0 + grain * 50.0));
        float3 shadowSnow = float3(0.77, 0.87, 0.97);
        float3 brightSnow = float3(0.98, 0.99, 1.0);
        float3 col = mix(shadowSnow, brightSnow, clamp(topRim * 0.68 + 0.24 + (grain - 0.5) * 0.07 + sparkle * 0.35, 0.0, 1.0));
        col = applyComfortColor(col, u.eyeComfort, u.contrastSoftness);
        float a = mask * 0.88 * smoothstep(0.0, 0.08, h) * comfortAlpha;
        return linearPremul(col, a);
    }

    if (mode == MODE_RAIN || mode == MODE_STORM) {
        // Crisp specular water-line sheen along bottom edge (no blurry fog)
        float waterHeight = mode == MODE_RAIN ? 0.012 + h * 0.024 : clamp(h * 0.085, 0.015, 0.085);
        float waterMask = crispStep(waterHeight, in.uv.y);
        if (waterMask < 0.005) discard_fragment();
        float ripple = 0.78 + 0.22 * sin(in.uv.x * 110.0 + u.time * 5.2);
        float3 col = applyComfortColor(float3(0.74, 0.88, 1.0), u.eyeComfort, u.contrastSoftness);
        float a = clamp(waterMask * h * ripple * 0.42 * comfortAlpha, 0.0, 0.36);
        return linearPremul(col, a);
    }

    discard_fragment();
    return float4(0.0);
}

// MARK: - Render Pass 3: Obstacle Caps (Finder Folders & Window Tops)

struct ObstacleCapOut {
    float4 position [[position]];
    float2 uv;
    float2 local;   // Logical points from the ledge's top-left corner, y up
    float width;    // Ledge width in logical points
    float fullness;
    float kind;
    float zOrder;
    uint mode;
};

vertex ObstacleCapOut obstacleCapVertex(
    const device ObstacleRect *obstacles [[buffer(0)]],
    const device float *smoothedCaps [[buffer(1)]],
    constant WeatherUniforms &u [[buffer(2)]],
    uint vid [[vertex_id]],
    uint iid [[instance_id]]
) {
    ObstacleRect obs = obstacles[iid];
    uint bins = min(obs.capBins, u.capStride);
    uint edge = min(vid / 2, bins);
    uint row = iid * u.capStride;
    float left = smoothedCaps[row + (edge > 0 ? edge - 1 : 0)];
    float right = smoothedCaps[row + min(edge, bins - 1)];
    float capWeight = smoothstep(0.5, 0.95, clamp(obs.weight, 0.0, 1.0));
    float capFullness = (obs.kind < 0.5 && u.windowTopsEnabled == 0) ? 0.0 : (left + right) * 0.5 * capWeight * u.presence;
    float2 uv = float2(float(edge) / float(bins), float(vid % 2));
    float s = max(u.backingScale, 1.0);

    float maxCapH = (u.weatherMode == MODE_RAIN ? 1.6 : (obs.kind > 0.5 ? 16.0 : 14.0)) * s;
    float capH = maxCapH * clamp(capFullness, 0.0, 1.0);

    float2 pixelPos;
    pixelPos.x = obs.bounds.x + uv.x * obs.bounds.z;
    bool litter = u.weatherMode == MODE_SAKURA || u.weatherMode == MODE_AUTUMN;
    // Petals poke out above the pile, so their quad needs headroom.
    pixelPos.y = (obs.bounds.y + 2.0 * s) - uv.y * (capH + (litter ? 9.0 : 3.0) * s);

    ObstacleCapOut out;
    out.local = float2(pixelPos.x - obs.bounds.x, obs.bounds.y - pixelPos.y) / s;
    out.width = obs.bounds.z / s;
    out.position = float4(toNDC(pixelPos, u.viewportSize), 0.0, 1.0);
    out.uv = uv;
    out.fullness = capFullness;
    out.kind = obs.kind;
    out.zOrder = obs.zOrder;
    out.mode = u.weatherMode;
    return out;
}

fragment float4 obstacleCapFragment(
    ObstacleCapOut in [[stage_in]],
    constant WeatherUniforms &u [[buffer(0)]],
    const device ObstacleRect *obstacles [[buffer(1)]]
) {
    if (in.fullness < 0.02 || in.mode == MODE_FIREFLIES) discard_fragment();
    if (isCovered(in.position.xy, in.zOrder, obstacles, u.obstacleCount)) discard_fragment();

    if (in.mode == MODE_SAKURA || in.mode == MODE_AUTUMN) {
        float3 surface;
        for (int i = 0; i < 3; i++) {
            float x = (floor(in.local.x / LITTER_CELL.x) + float(i) - 0.5) * LITTER_CELL.x / max(in.width, 1.0);
            float inset = step(5.0 / max(in.width, 1.0), min(x, 1.0 - x)); // keep petals off the cut ends
            surface[i] = inset * pow(max(sin(clamp(x, 0.0, 1.0) * 3.14159265), 0.0), 0.52)
                * (in.kind > 0.5 ? 16.0 : 14.0) * min(in.fullness, 1.0);
        }
        float4 pile = litterPile(in.local, surface, in.mode, max(u.backingScale, 1.0));
        if (pile.a < 0.005) discard_fragment();
        float fade = 1.0 - clamp(u.eyeComfort * 0.35 + u.contrastSoftness * 0.18, 0.0, 0.52);
        return litterColor(pile, 0.92 * smoothstep(0.02, 0.10, in.fullness) * fade, u);
    }

    float arch = sin(clamp(in.uv.x, 0.0, 1.0) * 3.14159265);
    float dome = pow(max(arch, 0.0), 0.52);
    float signedDist = in.uv.y - dome;
    float mask = crispStep(0.0, signedDist);
    if (mask < 0.005) discard_fragment();

    float bottomAA = max(fwidth(in.uv.y), 0.02);
    float bottomEdge = smoothstep(0.0, bottomAA * 2.0, in.uv.y);
    float comfortAlpha = 1.0 - clamp(u.eyeComfort * 0.35 + u.contrastSoftness * 0.18, 0.0, 0.52);

    float3 col;
    float baseAlpha;
    if (in.mode == MODE_SNOW || in.mode == MODE_BLIZZARD) {
        float topRim = 1.0 - smoothstep(0.0, 0.25, max(dome - in.uv.y, 0.0));
        col = mix(float3(0.82, 0.90, 0.98), float3(1.0, 1.0, 1.0), 0.45 + 0.55 * topRim);
        baseAlpha = 0.88;
    } else {
        col = float3(0.76, 0.90, 1.0);
        baseAlpha = 0.38;
    }

    col = applyComfortColor(col, u.eyeComfort, u.contrastSoftness);
    float a = mask * bottomEdge * baseAlpha * smoothstep(0.02, 0.15, in.fullness) * comfortAlpha;
    return linearPremul(col, a);
}

// MARK: - Render Pass 4: Atmospheric Storm Lightning Glow

struct FullscreenOut {
    float4 position [[position]];
    float2 uv;
};

vertex FullscreenOut fullscreenVertex(uint vid [[vertex_id]]) {
    const float2 pos[6] = {
        float2(-1.0, -1.0), float2( 1.0, -1.0), float2(-1.0,  1.0),
        float2(-1.0,  1.0), float2( 1.0, -1.0), float2( 1.0,  1.0)
    };
    FullscreenOut out;
    out.position = float4(pos[vid], 0.0, 1.0);
    out.uv = pos[vid] * 0.5 + 0.5;
    return out;
}

fragment float4 atmosphereFragment(
    FullscreenOut in [[stage_in]],
    constant WeatherUniforms &u [[buffer(0)]]
) {
    if (u.lightningFlash < 0.005) discard_fragment();

    float topSky = smoothstep(0.18, 1.0, in.uv.y);
    float edgeDist = length((in.uv - float2(0.5, 0.45)) * float2(1.1, 1.0));
    float vignette = smoothstep(0.28, 0.95, edgeDist);
    float comfortFlashScale = 1.0 - clamp(u.eyeComfort * 0.65 + u.contrastSoftness * 0.35, 0.0, 0.85);
    float glow = mix(vignette, topSky, 0.55) * u.lightningFlash * comfortFlashScale;

    float3 col = applyComfortColor(float3(0.82, 0.88, 1.0), u.eyeComfort, u.contrastSoftness);
    float a = clamp(glow * 0.24, 0.0, 0.24);
    return linearPremul(col, a);
}

// MARK: - Render Pass 5: Physical Snow Debris Clumps & Powder Spray

struct DebrisVertexOut {
    float4 position [[position]];
    float2 uv;
    float lifeFrac;
    float colorVariant;
    float trailStyle;
    float twinklePhase;
    uint mode;
};

vertex DebrisVertexOut debrisVertex(
    const device SnowDebris *debris [[buffer(0)]],
    constant WeatherUniforms &u [[buffer(1)]],
    uint vid [[vertex_id]],
    uint iid [[instance_id]]
) {
    const float2 quadOffsets[6] = {
        float2(-1.0, -1.0), float2( 1.0, -1.0), float2(-1.0,  1.0),
        float2(-1.0,  1.0), float2( 1.0, -1.0), float2( 1.0,  1.0)
    };

    SnowDebris d = debris[iid];
    DebrisVertexOut out;
    if (d.life <= 0.0) {
        out.position = float4(-2.0, -2.0, 0.0, 1.0);
        out.uv = float2(0.0);
        out.lifeFrac = 0.0;
        out.colorVariant = 0.0;
        out.trailStyle = 0.0;
        out.twinklePhase = 0.0;
        out.mode = u.weatherMode;
        return out;
    }

    float s = max(u.backingScale, 1.0);
    float pxSize = max(d.size * s, 1.5) + 0.75;
    float2 local = quadOffsets[vid];
    float angle = d.rotation;
    float2 extent;
    if (d.trailStyle > 5.5) {
        extent = float2(pxSize * 3.20);
        angle = 0.0;
    } else if (d.trailStyle > 4.5) {
        float flip = 0.48 + 0.52 * abs(cos(u.time * 2.0 + d.colorVariant * 12.0));
        extent = float2(pxSize * 2.00, pxSize * 1.25 * flip);
    } else if (d.trailStyle > 3.5) {
        float flip = 0.45 + 0.55 * abs(cos(u.time * 2.4 + d.colorVariant * 14.0));
        extent = float2(pxSize * 1.75, pxSize * 1.12 * flip);
    } else if (d.trailStyle > 2.5) {
        extent = float2(max(pxSize * 0.58, 1.4), pxSize * 1.55);
        angle = atan2(d.velocity.x, max(d.velocity.y, 1.0)) * -0.5;
    } else if (d.trailStyle > 1.5) {
        extent = float2(pxSize * 1.65);
    } else if (d.trailStyle > 0.5) {
        float crystalBoost = (d.colorVariant < 0.62) ? 1.55 : 1.20;
        extent = float2(pxSize * crystalBoost);
    } else if (u.weatherMode == MODE_SAKURA || u.weatherMode == MODE_AUTUMN) {
        extent = float2(pxSize * 1.60, pxSize * 1.00);
    } else {
        // Slightly irregular organic snow clump aspect ratio
        extent = float2(pxSize * 1.12, pxSize * 0.88);
    }
    float c = cos(angle);
    float sn = sin(angle);
    float2 scaled = local * extent;
    float2 rotated = float2(scaled.x * c - scaled.y * sn, scaled.x * sn + scaled.y * c);

    out.position = float4(toNDC(d.position + rotated, u.viewportSize), 0.0, 1.0);
    out.uv = local;
    out.lifeFrac = clamp(d.life / max(d.maxLife, 0.001), 0.0, 1.0);
    out.colorVariant = d.colorVariant;
    out.trailStyle = d.trailStyle;
    out.twinklePhase = u.time * 7.5 + d.colorVariant * 25.0 + float(iid) * 1.37;
    out.mode = u.weatherMode;
    return out;
}

fragment float4 debrisFragment(
    DebrisVertexOut in [[stage_in]],
    constant WeatherUniforms &u [[buffer(0)]]
) {
    if (in.lifeFrac <= 0.005) discard_fragment();

    float comfortAlpha = u.presence * (1.0 - clamp(u.eyeComfort * 0.32 + u.contrastSoftness * 0.16, 0.0, 0.48));

    // 1. Dreamy firefly orbs drifting from crescent moon cursor
    if (in.trailStyle > 5.5) {
        float r = length(in.uv);
        float pulse = 0.55 + 0.45 * sin(in.twinklePhase * 0.55);
        float core = 1.0 - smoothstep(0.08, 0.20, r);
        float halo = exp(-r * r * 9.0) * (1.0 - smoothstep(0.50, 1.0, r));
        float fadeIn = smoothstep(1.0, 0.82, in.lifeFrac);
        float fadeOut = smoothstep(0.0, 0.35, in.lifeFrac);
        float baseLight = max(core, halo * 0.72) * pulse * fadeIn * fadeOut * 0.90;
        float light = baseLight * comfortAlpha;
        if (light < 0.004) discard_fragment();
        float3 col = mix(float3(1.0, 0.82, 0.34), float3(0.60, 0.96, 0.56), smoothstep(0.55, 0.95, in.colorVariant));
        col = applyComfortColor(mix(col, float3(1.0, 0.99, 0.90), core * 0.8), u.eyeComfort, u.contrastSoftness);
        return float4(srgbToLinear(col * baseLight) * comfortAlpha, light * 0.5);
    }

    // 2. Mini autumn leaves gliding from the maple leaf cursor
    if (in.trailStyle > 4.5) {
        float edge = crispStep(0.98, leafDistance(in.uv));
        if (edge < 0.005) discard_fragment();
        float3 col = applyComfortColor(leafColor(in.uv, in.colorVariant), u.eyeComfort, u.contrastSoftness);
        float fadeIn = smoothstep(1.0, 0.88, in.lifeFrac);
        float fadeOut = smoothstep(0.0, 0.32, in.lifeFrac);
        return linearPremul(col, edge * fadeIn * fadeOut * 0.90 * comfortAlpha);
    }

    // 3. Cherry blossom petals fluttering from the sakura cursor
    if (in.trailStyle > 3.5) {
        float edge = crispStep(0.94, petalDistance(in.uv));
        if (edge < 0.005) discard_fragment();
        float3 col = applyComfortColor(petalColor(in.uv, in.colorVariant), u.eyeComfort, u.contrastSoftness);
        float fadeIn = smoothstep(1.0, 0.88, in.lifeFrac);
        float fadeOut = smoothstep(0.0, 0.32, in.lifeFrac);
        return linearPremul(col, edge * fadeIn * fadeOut * 0.88 * comfortAlpha);
    }

    // 4. Crisp rain / storm teardrops dripping off the mini umbrella
    if (in.trailStyle > 2.5) {
        float along = saturate(in.uv.y * 0.5 + 0.5);
        float radius = mix(0.14, 0.62, along);
        float d = length(float2(in.uv.x, max(in.uv.y - 0.42, 0.0) * 1.9)) - radius;
        float mask = crispStep(0.0, d) * smoothstep(0.0, 0.45, along);
        if (mask < 0.008) discard_fragment();
        float fadeIn = smoothstep(1.0, 0.90, in.lifeFrac);
        float fadeOut = smoothstep(0.0, 0.35, in.lifeFrac);
        float3 baseCol = (in.mode == MODE_STORM)
            ? mix(float3(0.56, 0.68, 0.98), float3(0.92, 0.96, 1.0), along * along)
            : mix(float3(0.48, 0.78, 0.98), float3(0.92, 0.97, 1.0), along * along);
        baseCol = applyComfortColor(baseCol, u.eyeComfort, u.contrastSoftness);
        return linearPremul(baseCol, mask * fadeIn * fadeOut * 0.80 * comfortAlpha);
    }

    // 5. Seasonal twinkling 4-point star sparkle
    if (in.trailStyle > 1.5) {
        float2 p = abs(in.uv);
        float armH = exp(-p.y * 12.0) * exp(-p.x * 2.6);
        float armV = exp(-p.x * 12.0) * exp(-p.y * 2.6);
        float core = exp(-dot(p, p) * 18.0);
        float star = clamp(max(max(armH, armV), core), 0.0, 1.0);
        float twinkle = 0.55 + 0.45 * sin(in.twinklePhase);
        float fadeIn = smoothstep(1.0, 0.85, in.lifeFrac);
        float fadeOut = smoothstep(0.0, 0.35, in.lifeFrac);
        float a = star * twinkle * fadeIn * fadeOut * 0.92 * comfortAlpha;
        if (a < 0.008) discard_fragment();

        float3 col;
        if (in.mode == MODE_RAIN) {
            col = mix(float3(0.68, 0.88, 1.0), float3(1.0, 1.0, 1.0), core);
        } else if (in.mode == MODE_STORM) {
            col = (in.colorVariant < 0.55)
                ? mix(float3(1.0, 0.92, 0.42), float3(1.0, 1.0, 0.94), core)
                : mix(float3(0.62, 0.82, 1.0), float3(1.0, 1.0, 1.0), core);
        } else if (in.mode == MODE_SAKURA) {
            col = mix(float3(1.0, 0.76, 0.88), float3(1.0, 0.97, 0.98), core);
        } else if (in.mode == MODE_AUTUMN) {
            col = mix(float3(1.0, 0.76, 0.28), float3(1.0, 0.95, 0.76), core);
        } else if (in.mode == MODE_FIREFLIES) {
            col = (in.colorVariant < 0.6)
                ? mix(float3(1.0, 0.90, 0.44), float3(1.0, 0.99, 0.90), core)
                : mix(float3(0.68, 0.96, 0.62), float3(0.96, 1.0, 0.94), core);
        } else if (in.colorVariant < 0.58) {
            col = mix(float3(1.0, 0.82, 0.32), float3(1.0, 0.96, 0.78), core);
        } else if (in.colorVariant < 0.82) {
            col = mix(float3(0.76, 0.92, 1.0), float3(1.0, 1.0, 1.0), core);
        } else {
            col = mix(float3(1.0, 0.28, 0.32), float3(1.0, 0.84, 0.64), core);
        }
        col = applyComfortColor(col, u.eyeComfort, u.contrastSoftness);
        return linearPremul(col, a);
    }

    // 2. Delicate floating cursor snowfall (crisp 6-arm dendritic crystals & soft snow fluff)
    if (in.trailStyle > 0.5) {
        float sdf = (in.colorVariant < 0.62)
            ? sdSnowflakeCrystal(in.uv, in.colorVariant / 0.62)
            : sdSnowFluff(in.uv, in.colorVariant);
        float mask = crispStep(0.0, sdf);
        float softGlow = exp(-max(sdf, 0.0) * 6.5) * 0.22;
        float shape = max(mask, softGlow);
        if (shape < 0.006) discard_fragment();

        float fadeIn = smoothstep(1.0, 0.88, in.lifeFrac);
        float fadeOut = smoothstep(0.0, 0.32, in.lifeFrac);
        float glint = 0.14 * (0.5 + 0.5 * sin(in.twinklePhase * 0.6));
        float innerLift = clamp(-sdf * 3.0, 0.0, 1.0);
        float3 col = mix(float3(0.80, 0.91, 1.0), float3(1.0, 1.0, 1.0), clamp(0.45 + innerLift * 0.45 + glint, 0.0, 1.0));
        col = applyComfortColor(col, u.eyeComfort, u.contrastSoftness);
        float a = shape * fadeIn * fadeOut * 0.88 * comfortAlpha;
        return linearPremul(col, a);
    }

    // 3. Irregular faceted snow clump / flake silhouette (avalanche, plow & brush debris)
    float sdf;
    if (in.mode == MODE_SNOW || in.mode == MODE_BLIZZARD) {
        sdf = (in.colorVariant < 0.30)
            ? sdSnowflakeCrystal(in.uv, in.colorVariant / 0.30)
            : sdSnowFluff(in.uv, in.colorVariant);
    } else if (in.mode == MODE_SAKURA) {
        sdf = petalDistance(in.uv) - 0.94;
    } else if (in.mode == MODE_AUTUMN) {
        sdf = leafDistance(in.uv) - 0.98;
    } else {
        sdf = sdSnowFluff(in.uv, in.colorVariant);
    }
    float mask = crispStep(0.0, sdf);
    if (mask < 0.005) discard_fragment();

    float fade = smoothstep(0.0, 0.22, in.lifeFrac);

    float3 col;
    if (in.mode == MODE_SAKURA) {
        col = petalColor(in.uv, in.colorVariant);
    } else if (in.mode == MODE_AUTUMN) {
        col = leafColor(in.uv, in.colorVariant);
    } else if (in.mode == MODE_RAIN || in.mode == MODE_STORM) {
        col = mix(float3(0.70, 0.86, 1.0), float3(0.92, 0.97, 1.0), in.colorVariant);
    } else {
        float shade = clamp(0.65 - in.uv.y * 0.35 + (-sdf) * 0.6, 0.0, 1.0);
        col = mix(float3(0.79, 0.89, 0.98), float3(1.0, 1.0, 1.0), shade);
    }

    col = applyComfortColor(col, u.eyeComfort, u.contrastSoftness);
    float a = mask * fade * 0.92 * comfortAlpha;
    return linearPremul(col, a);
}

// MARK: - Render Pass 6: Santa's Snowplow Truck

struct SantaVertexOut {
    float4 position [[position]];
    float2 uv; // Sprite space 0..1 (flipped horizontally when driving left), extended right for headlight cone
};

vertex SantaVertexOut santaVertex(
    constant WeatherUniforms &u [[buffer(0)]],
    uint vid [[vertex_id]]
) {
    const float2 corners[6] = {
        float2(0.0, 0.0), float2(1.0, 0.0), float2(0.0, 1.0),
        float2(0.0, 1.0), float2(1.0, 0.0), float2(1.0, 1.0)
    };

    SantaVertexOut out;
    if (u.santaActive < 0.5) {
        out.position = float4(-2.0, -2.0, 0.0, 1.0);
        out.uv = float2(0.0);
        return out;
    }

    float s = max(u.backingScale, 1.0);
    float truckW = 152.0 * s;
    float truckH = 76.0 * s;
    float beamExtra = 96.0 * s; // Extra space in front of the truck for warm headlight cone
    float bounce = sin(u.time * 16.0) * 1.15 * s;

    float2 c = corners[vid];
    float localX;
    float spriteU;
    if (u.santaDirection >= 0.0) {
        // Facing right: quad spans [centerX - truckW/2, centerX + truckW/2 + beamExtra]
        float totalW = truckW + beamExtra;
        localX = (u.santaCenterX - truckW * 0.5) + c.x * totalW;
        spriteU = (c.x * totalW) / truckW; // 0..1 on truck, 1..1.63 in headlight zone ahead
    } else {
        // Facing left: quad spans [centerX - truckW/2 - beamExtra, centerX + truckW/2]
        float totalW = truckW + beamExtra;
        localX = (u.santaCenterX + truckW * 0.5) - c.x * totalW;
        spriteU = (c.x * totalW) / truckW;
    }

    float localY = (u.viewportSize.y + 3.0 * s) - c.y * truckH - abs(bounce);

    out.position = float4(toNDC(float2(localX, localY), u.viewportSize), 0.0, 1.0);
    out.uv = float2(spriteU, 1.0 - c.y); // Metal texture V=0 at top, V=1 at bottom
    return out;
}

fragment float4 santaFragment(
    SantaVertexOut in [[stage_in]],
    texture2d<float> santaTexture [[texture(0)]],
    constant WeatherUniforms &u [[buffer(0)]]
) {
    if (u.santaActive < 0.5) discard_fragment();

    constexpr sampler texSampler(mag_filter::linear, min_filter::linear, address::clamp_to_edge);

    float4 texCol = float4(0.0);
    if (in.uv.x >= 0.0 && in.uv.x <= 1.0 && in.uv.y >= 0.0 && in.uv.y <= 1.0) {
        // santaTexture is bgra8Unorm_srgb (already linear premultiplied when sampled)
        texCol = santaTexture.sample(texSampler, in.uv);
    }

    // Warm headlight cone projecting forward from the front headlight (u ~ 0.83, v ~ 0.58)
    float2 lightOrigin = float2(0.83, 0.58);
    float2 rel = in.uv - lightOrigin;
    float beamAlpha = 0.0;
    if (rel.x > 0.0 && rel.x < 0.78) {
        float spread = 0.055 + rel.x * 0.34;
        float distY = abs(rel.y - rel.x * 0.14);
        float cone = 1.0 - smoothstep(spread * 0.35, spread, distY);
        float falloff = pow(1.0 - (rel.x / 0.78), 1.65);
        beamAlpha = cone * falloff * 0.26;
    }

    // Blinking amber snowplow roof beacon glow (u ~ 0.515, v ~ 0.12)
    float beaconPulse = 0.35 + 0.65 * pow(0.5 + 0.5 * sin(u.time * 9.5), 2.0);
    float beaconDist = length((in.uv - float2(0.515, 0.12)) * float2(2.0, 1.0));
    float beaconGlow = exp(-beaconDist * beaconDist * 38.0) * 0.45 * beaconPulse;

    float4 beamCol = linearPremul(float3(1.0, 0.94, 0.70), beamAlpha);
    float4 beaconCol = linearPremul(float3(1.0, 0.74, 0.16), beaconGlow);

    // Composite: headlight beam behind truck, truck body in middle, amber beacon glow on top
    float4 combined = texCol + beamCol * (1.0 - texCol.a);
    combined = beaconCol + combined * (1.0 - beaconCol.a * 0.45);

    combined *= u.presence;
    if (combined.a < 0.005) discard_fragment();
    return combined;
}

// MARK: - Cursor Snowflake

// Layout must match `SnowflakeUniforms` in CursorSnowflake.swift.
struct SnowflakeUniforms {
    float4 bodyFromView0;     // Columns of the view -> flake body rotation (xyz), w unused
    float4 bodyFromView1;
    float4 bodyFromView2;
    float2 viewportSize;
    float2 center;            // Flake center in pixels (top-left origin)
    float2 velocity;          // Pixels per second
    float radius;             // Arm tip distance in pixels
    float visibility;         // 0..1 fade
    float speedFactor;        // 0 at rest .. 1 at full speed
    float contrastSoftness;   // Comfort mode softening
    float time;
    float seed;               // Per-flake shape seed
};

struct SnowflakeVertexOut {
    float4 position [[position]];
    float2 local; // Position relative to the flake center in radius units (y down)
};

// Distance to segment a-b; `along` returns the 0..1 position of the closest point.
static inline float cursorFlakeSegment(float2 p, float2 a, float2 b, thread float &along) {
    float2 pa = p - a;
    float2 ba = b - a;
    along = clamp(dot(pa, ba) / dot(ba, ba), 0.0, 1.0);
    return length(pa - ba * along);
}

// Stellar dendrite crystal: six fern-like arms with side branches and twigs around a hexagonal plate.
// Returns the signed distance (negative inside); `spine` and `facets` light the inner ridges.
static inline float cursorFlakeShape(float2 p, float variant, thread float &spine, thread float &facets) {
    const float sector = M_PI_F / 3.0;
    float r = length(p);
    float a = atan2(p.y, p.x);
    a -= floor((a + sector * 0.5) / sector) * sector;
    a = abs(a); // Fold into one mirrored half-arm (0..30 degrees)
    float2 q = r * float2(cos(a), sin(a));

    float along;
    float armDist = cursorFlakeSegment(q, float2(0.0), float2(0.94, 0.0), along);
    float d = armDist - mix(0.050, 0.020, along);
    spine = exp(-(armDist * armDist) / (0.012 * 0.012));

    const float2 branchDir = float2(0.5, 0.8660254);
    float lengthScale = 0.85 + 0.30 * variant;
    for (int i = 0; i < 5; i++) {
        float t = 0.30 + float(i) * 0.135;
        float branchLength = (i < 4) ? (0.30 - 0.05 * float(i)) * lengthScale : 0.08;
        float2 base = float2(t, 0.0);
        float hb;
        float branchDist = cursorFlakeSegment(q, base, base + branchDir * branchLength, hb);
        d = min(d, branchDist - mix(0.026, 0.014, hb));
        spine = max(spine, exp(-(branchDist * branchDist) / (0.010 * 0.010)) * 0.8);

        // Twigs parallel to the arm, growing outward from each branch.
        for (int j = 0; j < 3; j++) {
            float u = 0.30 + float(j) * 0.24;
            if (u * branchLength < 0.05) { continue; }
            float2 twigBase = base + branchDir * (branchLength * u);
            float twigLength = branchLength * (0.34 - 0.08 * float(j));
            float ht;
            float twigDist = cursorFlakeSegment(q, twigBase, twigBase + float2(twigLength, 0.0), ht);
            d = min(d, twigDist - mix(0.013, 0.008, ht));
        }
    }

    // Hexagonal center plate with an inner ring and star facets.
    float hexDist = dot(q, float2(0.8660254, 0.5)) - 0.17;
    d = min(d, hexDist);
    float ringDist = (hexDist + 0.07) / 0.012;
    facets = (hexDist < 0.0 ? exp(-ringDist * ringDist) : 0.0)
        + (r < 0.17 ? exp(-(q.y * q.y) / (0.012 * 0.012)) : 0.0);
    return d;
}

vertex SnowflakeVertexOut cursorSnowflakeVertex(
    constant SnowflakeUniforms &u [[buffer(0)]],
    uint vid [[vertex_id]]
) {
    const float2 corners[6] = {
        float2(0.0, 0.0), float2(1.0, 0.0), float2(0.0, 1.0),
        float2(0.0, 1.0), float2(1.0, 0.0), float2(1.0, 1.0)
    };

    SnowflakeVertexOut out;
    if (u.visibility <= 0.003) {
        out.position = float4(-2.0, -2.0, 0.0, 1.0);
        out.local = float2(0.0);
        return out;
    }

    // Quad covers the flake plus its glow.
    float2 local = (corners[vid] * 2.0 - 1.0) * 1.3;
    float2 pixel = u.center + local * u.radius;
    out.position = float4(toNDC(pixel, u.viewportSize), 0.0, 1.0);
    out.local = local;
    return out;
}

fragment float4 cursorSnowflakeFragment(
    SnowflakeVertexOut in [[stage_in]],
    constant SnowflakeUniforms &u [[buffer(0)]]
) {
    float3x3 bodyFromView = float3x3(u.bodyFromView0.xyz, u.bodyFromView1.xyz, u.bodyFromView2.xyz);
    // Flake normal in view space (third row of bodyFromView = third column of its transpose).
    float3 normal = transpose(bodyFromView) * float3(0.0, 0.0, 1.0);
    float facing = max(abs(normal.z), 0.2);

    // Project this pixel onto the tilted flake plane (orthographic view) and into flake space.
    float2 v = in.local;
    float planeZ = -(normal.x * v.x + normal.y * v.y) / (normal.z >= 0.0 ? facing : -facing);
    float2 p = (bodyFromView * float3(v, planeZ)).xy;

    float variant = 0.5 + 0.5 * sin(u.seed * 3.1);
    float spine;
    float facets;
    float d = cursorFlakeShape(p, variant, spine, facets);

    float aa = max(fwidth(d), 0.002);
    float shape = 1.0 - smoothstep(-aa, aa, d);

    // Ice look: bright light-catching edges, deeper translucent blue core, glowing ridges.
    float inner = clamp(-d / 0.035, 0.0, 1.0);
    float3 color = mix(float3(0.88, 0.95, 1.0), float3(0.58, 0.74, 0.95), inner * 0.65);
    color += spine * 0.45 + facets * 0.35;

    // Flash of reflected light when the tilting flake catches the light.
    float3 lightDir = normalize(float3(-0.45, -0.62, 0.64));
    float3 halfVec = normalize(lightDir + float3(0.0, 0.0, 1.0));
    color += pow(max(dot(normal, halfVec), 0.0), 30.0) * 0.55;
    color = mix(min(color, float3(1.0)), float3(0.90, 0.92, 0.95), u.contrastSoftness * 0.3);
    float crystalA = shape * (0.95 - 0.25 * inner);

    // Cold blue glow around the crystal.
    float glowA = (exp(-max(d, 0.0) / 0.07) * 0.40 * (1.0 + 0.4 * u.speedFactor)
        + exp(-dot(p, p) * 2.5) * 0.12) * (1.0 - shape);

    // Twinkling sparkles at the six arm tips.
    float sparkle = 0.0;
    for (int k = 0; k < 6; k++) {
        float angle = float(k) * M_PI_F / 3.0;
        float2 tip = 0.94 * float2(cos(angle), sin(angle));
        float2 dt = p - tip;
        float twinkle = pow(0.5 + 0.5 * sin(u.time * 2.3 + float(k) * 1.7 + u.seed), 8.0);
        sparkle += exp(-dot(dt, dt) / 0.0012) * twinkle;
    }

    float fade = clamp(u.visibility, 0.0, 1.0) * mix(1.0, 0.82, clamp(u.contrastSoftness, 0.0, 1.0));
    float4 glow = linearPremul(float3(0.50, 0.70, 1.0), glowA * fade);
    float4 crystal = linearPremul(color, crystalA * fade);
    float4 combined = crystal + glow * (1.0 - crystal.a);
    // Sparkles add light on top (premultiplied additive).
    combined.rgb += linearPremul(float3(1.0, 0.98, 0.92), min(sparkle, 1.0) * fade).rgb;
    combined.a = max(combined.a, min(sparkle, 1.0) * fade);
    if (combined.a < 0.003) discard_fragment();
    return combined;
}

// MARK: - Seasonal Cursor Charm (Santa Hat, Mini Umbrella, Sakura, Maple Leaf, Crescent Moon)

// Layout must match `FestiveCursorUniforms` in CursorSnowflake.swift.
struct FestiveCursorUniforms {
    float2 viewportSize;
    float2 pointer;          // Live cursor tip in pixels (top-left origin)
    float2 hatSize;          // Charm quad dimensions in pixels
    float tiltAngle;         // Dynamic sway tilt in radians
    float visibility;        // 0..1 smooth fade
    float time;
    float contrastSoftness;
    float backingScale;
    float speedFactor;
    uint weatherMode;
    uint pad;
};

struct FestiveCursorVertexOut {
    float4 position [[position]];
    float2 relPt; // Position relative to cursor tip in logical points (x right, y down)
};

vertex FestiveCursorVertexOut festiveCursorVertex(
    constant FestiveCursorUniforms &u [[buffer(0)]],
    uint vid [[vertex_id]]
) {
    const float2 corners[6] = {
        float2(-1.0, -1.0), float2( 1.0, -1.0), float2(-1.0,  1.0),
        float2(-1.0,  1.0), float2( 1.0, -1.0), float2( 1.0,  1.0)
    };

    FestiveCursorVertexOut out;
    if (u.visibility <= 0.003) {
        out.position = float4(-2.0, -2.0, 0.0, 1.0);
        out.relPt = float2(0.0);
        return out;
    }

    float s = max(u.backingScale, 1.0);
    float2 relPt = float2(6.5, -7.5) + corners[vid] * float2(25.0, 25.0);
    float2 pixel = u.pointer + relPt * s;
    out.position = float4(toNDC(pixel, u.viewportSize), 0.0, 1.0);
    out.relPt = relPt;
    return out;
}

static inline float holidayStar4(float2 p, float scale) {
    float2 q = abs(p) / max(scale, 0.001);
    float h = exp(-q.y * 9.5) * exp(-q.x * 2.2);
    float v = exp(-q.x * 9.5) * exp(-q.y * 2.2);
    float c = exp(-dot(q, q) * 8.5);
    return clamp(max(max(h, v), c), 0.0, 1.0);
}

fragment float4 festiveCursorFragment(
    FestiveCursorVertexOut in [[stage_in]],
    texture2d<float> hatTexture [[texture(0)]],
    constant FestiveCursorUniforms &u [[buffer(0)]]
) {
    float fade = clamp(u.visibility, 0.0, 1.0) * mix(1.0, 0.86, clamp(u.contrastSoftness, 0.0, 1.0));
    if (fade < 0.003) discard_fragment();

    float s = max(u.backingScale, 1.0);
    float2 hatSizePt = u.hatSize / s;
    float2 rel = in.relPt;

    // Mode-tailored anchor so every seasonal charm crowns the pointer without covering the (0,0) click tip
    float2 hatPivot;
    float2 uvAnchor;
    float2 starPos1;
    float2 starPos2;
    float3 glintColor;
    if (u.weatherMode == MODE_RAIN || u.weatherMode == MODE_STORM) {
        hatPivot = float2(6.5, -1.0);
        uvAnchor = float2(0.46, 0.80);
        starPos1 = float2(0.76, 0.32);
        starPos2 = float2(0.28, 0.26);
        glintColor = (u.weatherMode == MODE_STORM) ? float3(1.0, 0.94, 0.56) : float3(0.76, 0.92, 1.0);
    } else if (u.weatherMode == MODE_SAKURA) {
        hatPivot = float2(6.2, -3.2);
        uvAnchor = float2(0.46, 0.70);
        starPos1 = float2(0.74, 0.28);
        starPos2 = float2(0.26, 0.34);
        glintColor = float3(1.0, 0.86, 0.94);
    } else if (u.weatherMode == MODE_AUTUMN) {
        hatPivot = float2(5.6, -2.8);
        uvAnchor = float2(0.44, 0.74);
        starPos1 = float2(0.50, 0.14);
        starPos2 = float2(0.78, 0.42);
        glintColor = float3(1.0, 0.88, 0.48);
    } else if (u.weatherMode == MODE_FIREFLIES) {
        hatPivot = float2(6.2, -3.5);
        uvAnchor = float2(0.46, 0.70);
        starPos1 = float2(0.62, 0.39);
        starPos2 = float2(0.73, 0.53);
        glintColor = float3(0.84, 1.0, 0.74);
    } else {
        hatPivot = float2(4.2, -1.6);
        uvAnchor = float2(0.40, 0.74);
        starPos1 = float2(0.86, 0.44);
        starPos2 = float2(0.24, 0.30);
        glintColor = float3(1.0, 0.94, 0.68);
    }

    float2 delta = rel - hatPivot;
    float cs = cos(-u.tiltAngle);
    float sn = sin(-u.tiltAngle);
    float2 rotated = float2(delta.x * cs - delta.y * sn, delta.x * sn + delta.y * cs);
    float2 hatUV = uvAnchor + rotated / max(hatSizePt, float2(1.0));

    constexpr sampler hatSampler(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
    float4 hatCol = float4(0.0);
    if (hatUV.x >= 0.0 && hatUV.x <= 1.0 && hatUV.y >= 0.0 && hatUV.y <= 1.0) {
        hatCol = hatTexture.sample(hatSampler, hatUV) * fade;
    }

    // Two subtle crisp twinkling accent glints matched to the current season
    float twinkle1 = pow(0.5 + 0.5 * sin(u.time * 3.4 + 0.4), 4.0);
    float twinkle2 = pow(0.5 + 0.5 * sin(u.time * 2.7 + 2.8), 4.0);
    float star1 = holidayStar4((hatUV - starPos1) * hatSizePt, 3.4) * (0.25 + 0.75 * twinkle1);
    float star2 = holidayStar4((hatUV - starPos2) * hatSizePt, 2.6) * (0.20 + 0.80 * twinkle2);
    float starIntensity = min(1.0, star1 + star2 * 0.85);
    float4 starCol = linearPremul(glintColor, starIntensity * 0.85 * fade);

    float4 combined = hatCol;
    combined.rgb += starCol.rgb;
    combined.a = max(combined.a, starCol.a);
    if (combined.a < 0.004) discard_fragment();
    return combined;
}
