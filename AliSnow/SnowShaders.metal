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
    float pad3;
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
    float pad;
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

    float minOpacity = mix(1.0, 0.14, clamp(readingFocusStrength, 0.0, 1.0));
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
        targetVx = (sway + (u.windStrength * gust + 0.48) * mix(72.0, 178.0, p.depth) * s) * mScale;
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
        targetVx = (wanderX + u.windStrength * 16.0 * s) * mScale;
        targetVy = (wanderY - mix(5.0, 18.0, p.depth) * s) * mScale;
        relaxRate = 1.6;
        p.rotation += p.spinSpeed * 0.25 * mScale * dt;
    }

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
    if (u.accumulationEnabled > 0.5 && mode != MODE_FIREFLIES && (mode == MODE_RAIN || p.depth > 0.42) && p.velocity.y > 0.0) {
        uint hit = u.obstacleCount;
        float firstT = 2.0;
        float2 travel = p.position - prevPos;
        for (uint i = 0; i < u.obstacleCount; i++) {
            if (u.windowTopsEnabled == 0 && obstacles[i].kind < 0.5) continue;
            float4 b = obstacles[i].bounds;
            if (prevPos.y > b.y || p.position.y < b.y) continue;
            float t = (b.y - prevPos.y) / max(travel.y, 0.0001);
            float x = prevPos.x + t * travel.x;
            if (t < firstT && x >= b.x && x <= b.x + b.z) {
                firstT = t;
                hit = i;
            }
        }
        if (hit < u.obstacleCount) {
            float x = prevPos.x + firstT * travel.x;
            bool water = mode == MODE_RAIN || mode == MODE_STORM;
            depositOnCap(obstacleCaps, hit, obstacles[hit], x, water ? 0.014 : 0.0095, u);
            if (water) {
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
            float maxDriftPx = (mode == MODE_SNOW || mode == MODE_BLIZZARD) ? 54.0 * s : 24.0 * s;
            float binX = (float(id) + 0.5) / float(u.heightmapBins) * u.viewportSize.x;
            float surfaceY = u.viewportSize.y - max(val * maxDriftPx, 10.0 * s);
            float2 binPoint = float2(binX, surfaceY);
            float2 closest = closestPointOnSegment(binPoint, u.prevMousePosition, u.mousePosition);

            float brushRadius = u.cursorRadius * 0.75;
            float segDist = length(binPoint - closest);
            bool inBottomZone = min(u.mousePosition.y, u.prevMousePosition.y) > u.viewportSize.y - 160.0 * s
                || max(u.mousePosition.y, u.prevMousePosition.y) > u.viewportSize.y - 160.0 * s;

            if (inBottomZone && segDist < brushRadius) {
                float brush = 1.0 - (segDist / brushRadius);
                float moveSpeed = length(u.mousePosition - u.prevMousePosition) / max(dt, 0.001);
                float activeSwipe = clamp(moveSpeed / (90.0 * s), 0.35, 2.5);
                // Direct per-pass carving: 1 clean swipe visibly clears the snowdrift down to 0
                float carveAmount = min(val, brush * (0.42 + 0.48 * clamp(activeSwipe, 0.0, 1.5)));
                val = max(0.0, val - carveAmount);

                // Push a tactile displaced snow ridge slightly ahead of horizontal swipe
                if (carveAmount > 0.015 && abs(u.mouseVelocity.x) > 120.0 * s) {
                    int pushDir = (u.mouseVelocity.x > 0.0) ? 1 : -1;
                    int pushBin = clamp(int(id) + pushDir * 4, 0, int(u.heightmapBins) - 1);
                    atomic_fetch_add_explicit(&bottomHeightmap[pushBin], uint(carveAmount * 0.16 * FIXED_SCALE), memory_order_relaxed);
                }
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
        if (u.windowTopsEnabled == 0 && obs.kind < 0.5) {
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
            cap *= 1.0 - snowBrush(x, base - height, base, u);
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

    // Real gravity, gentle air drag, wind push & tumbling spin
    float gravity = (u.weatherMode == MODE_SAKURA || u.weatherMode == MODE_AUTUMN) ? 340.0 * s : 760.0 * s;
    d.velocity.y += gravity * dt;
    d.velocity.x += u.windStrength * 65.0 * s * dt;
    d.velocity *= exp(-0.95 * dt);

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
            if (d.position.x >= b.x && d.position.x <= (b.x + b.z)) {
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
        angle = atan2(p.velocity.x, -p.velocity.y);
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
        halfExtent = float2(max(pxSize * 1.7, 2.0), max(pxSize * 1.3 * flip, 1.5));
    } else if (mode == MODE_AUTUMN) {
        float flip = 0.45 + 0.55 * abs(cos(u.time * 1.65 + p.phase));
        halfExtent = float2(max(pxSize * 2.05, 2.4), max(pxSize * 1.65 * flip, 1.8));
    } else if (mode == MODE_FIREFLIES) {
        float pulse = 0.72 + 0.35 * sin(u.time * mix(1.5, 2.9, p.colorVariant) + p.phase);
        halfExtent = float2(max(pxSize * 2.1 * pulse, 2.5));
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
    float2 worldPos = p.position + rotated;

    ParticleVertexOut out;
    out.position = float4(toNDC(worldPos, u.viewportSize), 0.0, 1.0);
    out.uv = local;
    out.alpha = p.alpha;
    out.depth = p.depth;
    out.colorVariant = p.colorVariant;
    out.splashTimer = p.splashTimer;
    out.flutterPhase = u.time * 2.2 + p.phase;
    out.focusFade = computeReadingFocusFade(p.position, obstacles, u.obstacleCount, u.readingFocusStrength, s);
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

    // 3. Sakura Cherry Blossom Petals — crisp 1px edge silhouette
    if (in.mode == MODE_SAKURA) {
        float2 p = uv;
        p.x *= 1.16;
        float notch = smoothstep(0.32, 0.95, p.y) * 0.22 * (1.0 - smoothstep(0.0, 0.30, abs(p.x)));
        float d = length(float2(p.x, (p.y + 0.08) * 0.92)) + notch;
        float edge = crispStep(0.84, d);
        if (edge < 0.005) discard_fragment();
        float innerShade = 1.0 - clamp(d / 0.84, 0.0, 1.0);
        float3 palePink = float3(1.0, 0.92, 0.95);
        float3 deepBlush = float3(0.98, 0.66, 0.79);
        float3 col = mix(deepBlush, palePink, clamp(in.colorVariant * 0.52 + innerShade * 0.48, 0.0, 1.0));
        col = applyComfortColor(col, u.eyeComfort, u.contrastSoftness);
        float a = edge * mix(0.58, 0.90, in.depth) * combinedFade;
        return linearPremul(col, a);
    }

    // 4. Autumn Leaves — crisp 1px edge with crisp central vein
    if (in.mode == MODE_AUTUMN) {
        float2 p = uv;
        float widthProfile = max(0.05, 1.0 - p.y * p.y);
        float lobe = 1.0 + 0.16 * sin(p.y * 7.5);
        float normX = abs(p.x) / (widthProfile * 0.68 * lobe);
        float dist = max(normX, abs(p.y));
        float edge = crispStep(0.88, dist);
        if (edge < 0.005) discard_fragment();

        float vein = crispStep(0.035, abs(p.x));

        float3 gold = float3(0.96, 0.74, 0.24);
        float3 amber = float3(0.92, 0.46, 0.16);
        float3 crimson = float3(0.76, 0.22, 0.18);
        float3 col = (in.colorVariant < 0.5)
            ? mix(gold, amber, in.colorVariant * 2.0)
            : mix(amber, crimson, (in.colorVariant - 0.5) * 2.0);
        col = mix(col, col * 0.74, vein * 0.35);
        col = applyComfortColor(col, u.eyeComfort, u.contrastSoftness);

        float a = edge * mix(0.62, 0.92, in.depth) * combinedFade;
        return linearPremul(col, a);
    }

    // 5. Fireflies — crisp bright core with clean tight luminous rim (zero muddy fog)
    float pulse = 0.55 + 0.45 * sin(in.flutterPhase);
    float core = crispStep(0.36, r);
    float tightAura = crispStep(0.74, r) * 0.34;
    float shape = clamp(max(core, tightAura), 0.0, 1.0) * pulse;
    if (shape < 0.01) discard_fragment();
    float3 warmGold = float3(0.98, 0.88, 0.44);
    float3 softMint = float3(0.66, 0.94, 0.58);
    float3 col = mix(warmGold, softMint, smoothstep(0.68, 1.0, in.colorVariant));
    col = mix(col, float3(1.0, 0.99, 0.92), core * 0.65);
    col = applyComfortColor(col, u.eyeComfort, u.contrastSoftness);
    float a = clamp(shape * mix(0.45, 0.88, in.depth) * combinedFade, 0.0, 1.0);
    return linearPremul(col, a);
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
    float h = mix(smoothedBottom[b0], smoothedBottom[b1], t);

    if (h < 0.008) discard_fragment();

    uint mode = u.weatherMode;
    float comfortAlpha = 1.0 - clamp(u.eyeComfort * 0.35 + u.contrastSoftness * 0.18, 0.0, 0.52);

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

    // Sakura petals or Autumn leaves carpet (crisp top edge)
    float surface = h * 0.34;
    float signedDist = in.uv.y - surface;
    float mask = crispStep(0.0, signedDist);
    if (mask < 0.005) discard_fragment();

    float dapple = 0.5 + 0.5 * sin(in.uv.x * 140.0 + in.uv.y * 42.0);
    float3 col = (mode == MODE_SAKURA)
        ? mix(float3(0.98, 0.66, 0.80), float3(1.0, 0.90, 0.95), dapple)
        : mix(float3(0.86, 0.36, 0.16), float3(0.98, 0.74, 0.24), dapple);
    col = applyComfortColor(col, u.eyeComfort, u.contrastSoftness);
    float a = mask * 0.78 * smoothstep(0.0, 0.06, h) * comfortAlpha;
    return linearPremul(col, a);
}

// MARK: - Render Pass 3: Obstacle Caps (Finder Folders & Window Tops)

struct ObstacleCapOut {
    float4 position [[position]];
    float2 uv;
    float fullness;
    float kind;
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
    float capFullness = (obs.kind < 0.5 && u.windowTopsEnabled == 0) ? 0.0 : (left + right) * 0.5;
    float2 uv = float2(float(edge) / float(bins), float(vid % 2));
    float s = max(u.backingScale, 1.0);

    float maxCapH = (u.weatherMode == MODE_RAIN ? 1.6 : (obs.kind > 0.5 ? 16.0 : 14.0)) * s;
    float capH = maxCapH * clamp(capFullness, 0.0, 1.0);

    float2 pixelPos;
    pixelPos.x = obs.bounds.x + uv.x * obs.bounds.z;
    pixelPos.y = (obs.bounds.y + 2.0 * s) - uv.y * (capH + 3.0 * s);

    ObstacleCapOut out;
    out.position = float4(toNDC(pixelPos, u.viewportSize), 0.0, 1.0);
    out.uv = uv;
    out.fullness = capFullness;
    out.kind = obs.kind;
    out.mode = u.weatherMode;
    return out;
}

fragment float4 obstacleCapFragment(
    ObstacleCapOut in [[stage_in]],
    constant WeatherUniforms &u [[buffer(0)]]
) {
    if (in.fullness < 0.02 || in.mode == MODE_FIREFLIES) discard_fragment();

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
    } else if (in.mode == MODE_RAIN || in.mode == MODE_STORM) {
        col = float3(0.76, 0.90, 1.0);
        baseAlpha = 0.38;
    } else if (in.mode == MODE_SAKURA) {
        col = mix(float3(0.99, 0.68, 0.82), float3(1.0, 0.92, 0.96), in.uv.y);
        baseAlpha = 0.80;
    } else {
        col = mix(float3(0.88, 0.38, 0.16), float3(0.98, 0.74, 0.24), in.uv.y);
        baseAlpha = 0.80;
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
        out.mode = u.weatherMode;
        return out;
    }

    float s = max(u.backingScale, 1.0);
    float pxSize = max(d.size * s, 1.5) + 0.75;
    float2 local = quadOffsets[vid];
    float c = cos(d.rotation);
    float sn = sin(d.rotation);
    // Slightly irregular organic snow clump aspect ratio
    float2 extent = float2(pxSize * 1.12, pxSize * 0.88);
    float2 scaled = local * extent;
    float2 rotated = float2(scaled.x * c - scaled.y * sn, scaled.x * sn + scaled.y * c);

    out.position = float4(toNDC(d.position + rotated, u.viewportSize), 0.0, 1.0);
    out.uv = local;
    out.lifeFrac = clamp(d.life / max(d.maxLife, 0.001), 0.0, 1.0);
    out.colorVariant = d.colorVariant;
    out.mode = u.weatherMode;
    return out;
}

fragment float4 debrisFragment(
    DebrisVertexOut in [[stage_in]],
    constant WeatherUniforms &u [[buffer(0)]]
) {
    if (in.lifeFrac <= 0.005) discard_fragment();

    // Irregular faceted snow clump / flake silhouette (never a uniform round dot)
    float sdf;
    if (in.mode == MODE_SNOW || in.mode == MODE_BLIZZARD) {
        sdf = (in.colorVariant < 0.30)
            ? sdSnowflakeCrystal(in.uv, in.colorVariant / 0.30)
            : sdSnowFluff(in.uv, in.colorVariant);
    } else {
        sdf = sdSnowFluff(in.uv, in.colorVariant);
    }
    float mask = crispStep(0.0, sdf);
    if (mask < 0.005) discard_fragment();

    float fade = smoothstep(0.0, 0.22, in.lifeFrac);
    float comfortAlpha = 1.0 - clamp(u.eyeComfort * 0.32 + u.contrastSoftness * 0.16, 0.0, 0.48);

    float3 col;
    if (in.mode == MODE_SAKURA) {
        col = mix(float3(0.98, 0.68, 0.82), float3(1.0, 0.92, 0.96), in.colorVariant);
    } else if (in.mode == MODE_AUTUMN) {
        col = mix(float3(0.88, 0.38, 0.16), float3(0.98, 0.76, 0.24), in.colorVariant);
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

    if (combined.a < 0.005) discard_fragment();
    return combined;
}

// MARK: - Cursor Snowball

// Layout must match `SnowballUniforms` in CursorSnowball.swift.
struct SnowballUniforms {
    float4 bodyFromView0;     // Columns of the view -> body rotation (xyz), w unused
    float4 bodyFromView1;
    float4 bodyFromView2;
    float2 viewportSize;
    float2 center;            // Ball center in pixels (top-left origin)
    float2 velocity;          // Pixels per second
    float radius;             // Pixels
    float visibility;         // 0..1 fade
    float squash;             // 0 at rest .. 1 at full speed
    float contrastSoftness;   // Comfort mode softening
    float time;
    float seed;               // Per-ball texture seed
};

struct SnowballVertexOut {
    float4 position [[position]];
    float2 local; // Position relative to the ball center in radius units (y down)
};

static inline float snowballHash(float3 p) {
    p = fract(p * float3(0.1031, 0.1030, 0.0973));
    p += dot(p, p.yxz + 33.33);
    return fract((p.x + p.y) * p.z);
}

static inline float snowballNoise(float3 p) {
    float3 i = floor(p);
    float3 f = fract(p);
    float3 w = f * f * (3.0 - 2.0 * f);
    float n000 = snowballHash(i);
    float n100 = snowballHash(i + float3(1, 0, 0));
    float n010 = snowballHash(i + float3(0, 1, 0));
    float n110 = snowballHash(i + float3(1, 1, 0));
    float n001 = snowballHash(i + float3(0, 0, 1));
    float n101 = snowballHash(i + float3(1, 0, 1));
    float n011 = snowballHash(i + float3(0, 1, 1));
    float n111 = snowballHash(i + float3(1, 1, 1));
    float x00 = mix(n000, n100, w.x);
    float x10 = mix(n010, n110, w.x);
    float x01 = mix(n001, n101, w.x);
    float x11 = mix(n011, n111, w.x);
    return mix(mix(x00, x10, w.y), mix(x01, x11, w.y), w.z);
}

static inline float snowballFbm(float3 p) {
    float sum = 0.0;
    float amp = 0.5;
    for (int octave = 0; octave < 4; octave++) {
        sum += snowballNoise(p) * amp;
        p = p * 2.03 + float3(17.1, 9.2, 5.7);
        amp *= 0.5;
    }
    return sum / 0.9375;
}

vertex SnowballVertexOut snowballVertex(
    constant SnowballUniforms &u [[buffer(0)]],
    uint vid [[vertex_id]]
) {
    const float2 corners[6] = {
        float2(0.0, 0.0), float2(1.0, 0.0), float2(0.0, 1.0),
        float2(0.0, 1.0), float2(1.0, 0.0), float2(1.0, 1.0)
    };

    SnowballVertexOut out;
    if (u.visibility <= 0.003) {
        out.position = float4(-2.0, -2.0, 0.0, 1.0);
        out.local = float2(0.0);
        return out;
    }

    // Quad covers the stretched, lumpy ball plus its contact shadow underneath.
    float2 local = (corners[vid] * 2.0 - 1.0) * 2.0 + float2(0.0, 0.45);
    float2 pixel = u.center + local * u.radius;
    out.position = float4(toNDC(pixel, u.viewportSize), 0.0, 1.0);
    out.local = local;
    return out;
}

fragment float4 snowballFragment(
    SnowballVertexOut in [[stage_in]],
    constant SnowballUniforms &u [[buffer(0)]]
) {
    float2 p = in.local;
    float3x3 bodyFromView = float3x3(u.bodyFromView0.xyz, u.bodyFromView1.xyz, u.bodyFromView2.xyz);
    float3 seed3 = float3(u.seed, u.seed * 1.37, u.seed * 0.71);

    // Stretch along the direction of travel, thinner across it.
    float speed = length(u.velocity);
    float2 dir = speed > 0.001 ? u.velocity / speed : float2(1.0, 0.0);
    float2 perp = float2(-dir.y, dir.x);
    float stretch = 1.0 + 0.18 * u.squash;
    float2 q = dir * (dot(p, dir) / stretch) + perp * (dot(p, perp) * stretch);

    // Lumpy hand-packed silhouette. Lumps live on the ball, so they turn as it rolls.
    float d = length(q);
    float2 edgeDir = d > 0.0001 ? q / d : float2(1.0, 0.0);
    float3 edgeBody = bodyFromView * float3(edgeDir, 0.0);
    float lump = snowballFbm(edgeBody * 1.6 + seed3) - 0.5;
    float crumb = snowballNoise(edgeBody * 6.0 + seed3 * 1.9) - 0.5;
    float edgeRadius = 1.0 + lump * 0.17 + crumb * 0.06;
    float de = d / edgeRadius;
    float aa = max(fwidth(de), 0.001);
    float ballA = 1.0 - smoothstep(1.0 - aa, 1.0 + aa, de);

    // Contact shadow: soft halo plus a darker core right under the ball.
    float2 sp = (p - float2(0.0, 1.0)) / float2(1.0, 0.28);
    float2 spCore = (p - float2(0.0, 0.96)) / float2(0.55, 0.12);
    float shadowA = (exp(-dot(sp, sp) * 2.0) * 0.16 + exp(-dot(spCore, spCore) * 2.5) * 0.20) * (1.0 - ballA);

    float3 color = float3(1.0);
    if (ballA > 0.0) {
        float dc = min(de, 1.0);
        float z = sqrt(max(0.0, 1.0 - dc * dc));
        float3 n = normalize(float3(q / edgeRadius, z));
        float3 body = bodyFromView * n; // Point on the ball's own surface (moves with the roll)

        // Packed-snow relief: bump the normal with the gradient of the surface noise.
        const float freq = 2.6;
        const float eps = 0.07;
        float h = snowballFbm(body * freq + seed3);
        float hx = snowballFbm((body + float3(eps, 0.0, 0.0)) * freq + seed3);
        float hy = snowballFbm((body + float3(0.0, eps, 0.0)) * freq + seed3);
        float hz = snowballFbm((body + float3(0.0, 0.0, eps)) * freq + seed3);
        float3 gradView = transpose(bodyFromView) * (float3(hx - h, hy - h, hz - h) / eps);
        float3 nb = normalize(n - (gradView - dot(gradView, n) * n) * 0.11);

        float3 lightDir = normalize(float3(-0.45, -0.62, 0.64)); // From the top-left (y is down)
        float ndl = dot(nb, lightDir);
        float diffuse = clamp((ndl + 0.3) / 1.3, 0.0, 1.0); // Wrapped light: snow scatters into the shade

        // Crevices between packed clumps, and smoother icy patches.
        float crevice = smoothstep(0.22, 0.62, h);
        float icy = smoothstep(0.58, 0.74, snowballFbm(body * 1.2 + seed3 * 0.5 + 40.0));

        float3 litColor = float3(1.0, 0.995, 0.975);
        float3 shadeColor = float3(0.56, 0.67, 0.86);
        color = mix(shadeColor, litColor, diffuse);
        color *= mix(0.84, 1.0, crevice);
        color = mix(color, color * float3(0.90, 0.95, 1.03), icy * 0.6);

        // Light leaking through the snow near the shadow line.
        float subsurface = exp(-ndl * ndl * 9.0) * 0.10;
        color += float3(0.55, 0.72, 1.0) * subsurface;

        // Fine grain speckles.
        float grain = snowballNoise(body * 13.0 + seed3 * 2.3);
        color *= 1.0 - 0.07 * smoothstep(0.70, 0.86, grain);

        // Cool sky rim light around the edge.
        float fresnel = pow(1.0 - z, 3.0);
        color += float3(0.72, 0.84, 1.0) * fresnel * 0.20;

        // Broad sheen plus a tight glint, sharper on icy patches.
        float3 halfVec = normalize(lightDir + float3(0.0, 0.0, 1.0));
        float ndh = clamp(dot(nb, halfVec), 0.0, 1.0);
        color += pow(ndh, 8.0) * 0.06 + pow(ndh, mix(36.0, 90.0, icy)) * mix(0.45, 0.75, icy);

        // Ice crystal sparkles: fixed to the ball, twinkling as it turns and over time.
        float3 cellPos = body * 7.0 + seed3 * 3.0;
        float3 cell = floor(cellPos);
        float rnd = snowballHash(cell);
        if (rnd > 0.86) {
            float3 jitter = float3(snowballHash(cell + 11.0), snowballHash(cell + 23.0), snowballHash(cell + 37.0)) - 0.5;
            float dist = length(fract(cellPos) - 0.5 - jitter * 0.6);
            float twinkle = pow(0.5 + 0.5 * sin(u.time * (2.5 + rnd * 5.0) + rnd * 61.0), 6.0);
            float sparkle = smoothstep(0.24, 0.0, dist) * twinkle * smoothstep(0.15, 0.6, diffuse);
            color += float3(1.0, 0.98, 0.92) * sparkle * 1.1;
        }

        color = mix(min(color, float3(1.0)), float3(0.90, 0.92, 0.95), u.contrastSoftness * 0.3);
    }

    float fade = clamp(u.visibility, 0.0, 1.0) * mix(1.0, 0.82, clamp(u.contrastSoftness, 0.0, 1.0));
    float4 ball = linearPremul(color, ballA * fade);
    float4 shadow = linearPremul(float3(0.10, 0.13, 0.20), shadowA * fade);
    float4 combined = ball + shadow * (1.0 - ball.a);
    if (combined.a < 0.003) discard_fragment();
    return combined;
}
