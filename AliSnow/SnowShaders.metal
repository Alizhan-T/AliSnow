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
    float kind;    // 0 = window, 1 = Finder folder
    float weight;  // 0..1 smooth fade weight for Reading Focus & caps
    float pad2;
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

    // Handle active splash burst (for foreground rain/storm surface impacts, 0.20..0.35s)
    if (p.splashTimer > 0.0) {
        float decayRate = (p.spinSpeed > 1.0) ? p.spinSpeed : 3.6;
        p.splashTimer -= dt * decayRate;
        if (p.splashTimer <= 0.0) {
            float seed = float(id) * 1.73 + u.time * 19.3;
            float depthT = clamp((p.depth - 0.18) / 0.82, 0.0, 1.0);
            float stormBoost = (mode == MODE_STORM) ? 1.22 : 1.0;
            float speedVar = mix(0.88, 1.12, p.colorVariant);
            p.position.x = hash11(seed) * u.viewportSize.x;
            p.position.y = -20.0 * s - hash11(seed + 4.1) * 90.0 * s;
            p.splashTimer = 0.0;
            p.velocity = float2(
                u.windStrength * mix(36.0, 128.0, depthT) * s * stormBoost * mScale,
                mix(320.0, 860.0, depthT) * speedVar * s * stormBoost * mScale
            );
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
    } else if (mode == MODE_RAIN || mode == MODE_STORM) {
        float depthT = clamp((p.depth - 0.18) / 0.82, 0.0, 1.0);
        float stormBoost = (mode == MODE_STORM) ? 1.22 : 1.0;
        float gust = (mode == MODE_STORM) ? (1.0 + 0.26 * sin(u.time * 1.7 + p.phase * 0.25)) : 1.0;
        float speedVar = mix(0.88, 1.12, p.colorVariant);
        float driftVar = (hash11(p.phase * 7.3 + p.colorVariant * 13.1) - 0.5) * 18.0 * s;
        targetVx = (u.windStrength * gust * mix(36.0, 128.0, depthT) * s + driftVar) * stormBoost * mScale;
        targetVy = mix(320.0, 860.0, depthT) * speedVar * s * stormBoost * mScale;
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
        float radius = (mode == MODE_RAIN || mode == MODE_STORM) ? u.cursorRadius * 0.82 : u.cursorRadius * 1.15;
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

    // Obstacle top-edge collision (Finder folders & window tops)
    if (u.accumulationEnabled > 0.5 && mode != MODE_FIREFLIES && u.obstacleCount > 0 && p.velocity.y > 0.0) {
        float hitThreshold = (mode == MODE_RAIN || mode == MODE_STORM) ? 24.0 * s : 12.0 * s;
        for (uint i = 0; i < u.obstacleCount; i++) {
            if (u.windowTopsEnabled == 0 && obstacles[i].kind < 0.5) continue;
            if ((mode == MODE_RAIN || mode == MODE_STORM) && (obstacles[i].kind >= 0.5 || obstacles[i].weight < 0.5)) continue;
            float4 b = obstacles[i].bounds;
            if (p.position.x >= b.x && p.position.x <= (b.x + b.z)) {
                float topY = b.y;
                if (prevPos.y <= topY + 4.0 * s && p.position.y >= topY - 2.0 * s && p.position.y <= topY + hitThreshold) {
                    if (mode == MODE_RAIN || mode == MODE_STORM) {
                        if (p.depth > 0.72) {
                            atomic_fetch_add_explicit(&obstacleCaps[i], uint(0.006 * FIXED_SCALE), memory_order_relaxed);
                            float seed = float(id) * 3.1 + u.time * 17.3;
                            float splashChance = (mode == MODE_STORM) ? 0.20 : 0.14;
                            if (hash11(seed) < splashChance) {
                                float splashLife = mix(0.20, 0.35, hash11(seed + 13.7));
                                p.position.y = topY - 1.0 * s;
                                p.splashTimer = 1.0;
                                p.spinSpeed = 1.0 / splashLife;
                                p.rotation = hash11(seed + 29.3);
                                p.velocity = float2(0.0);
                            } else {
                                p.position.x = hash11(seed + 5.1) * u.viewportSize.x;
                                p.position.y = -20.0 * s - hash11(seed + 9.7) * 80.0 * s;
                                p.velocity = float2(targetVx, targetVy);
                            }
                            particles[id] = p;
                            return;
                        }
                    } else if (p.depth > 0.42) {
                        atomic_fetch_add_explicit(&obstacleCaps[i], uint(0.0095 * FIXED_SCALE), memory_order_relaxed);
                        float seed = float(id) * 1.91 + u.time * 15.7;
                        p.position.x = hash11(seed) * u.viewportSize.x;
                        p.position.y = -24.0 * s - hash11(seed + 5.7) * 50.0 * s;
                        p.velocity = float2(targetVx, targetVy);
                        particles[id] = p;
                        return;
                    }
                }
            }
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
        float maxDriftPx = (mode == MODE_SNOW || mode == MODE_BLIZZARD)
            ? 54.0 * s
            : ((mode == MODE_RAIN || mode == MODE_STORM) ? 0.0 : 24.0 * s);
        float groundOffset = (u.accumulationEnabled > 0.5) ? smoothedBottom[bin] * maxDriftPx : 0.0;
        float floorY = u.viewportSize.y - groundOffset;

        if (p.position.y >= floorY) {
            if (u.accumulationEnabled > 0.5) {
                float depositAmt = (mode == MODE_SNOW || mode == MODE_BLIZZARD)
                    ? 0.0055
                    : ((mode == MODE_RAIN || mode == MODE_STORM) ? 0.005 : 0.0075);
                depositHeight(bottomHeightmap, u.heightmapBins, normX, depositAmt);
            }

            if (mode == MODE_RAIN || mode == MODE_STORM) {
                float seed = float(id) * 2.3 + u.time * 23.7;
                float splashChance = (mode == MODE_STORM) ? 0.20 : 0.14;
                if (u.accumulationEnabled > 0.5 && p.depth > 0.72 && hash11(seed) < splashChance) {
                    float splashLife = mix(0.20, 0.35, hash11(seed + 11.9));
                    p.position.y = u.viewportSize.y - 1.0 * s;
                    p.splashTimer = 1.0;
                    p.spinSpeed = 1.0 / splashLife;
                    p.rotation = hash11(seed + 27.1);
                    p.velocity = float2(0.0);
                } else {
                    p.position.x = hash11(seed + 3.7) * u.viewportSize.x;
                    p.position.y = -20.0 * s - hash11(seed + 8.3) * 85.0 * s;
                    p.velocity = float2(targetVx, targetVy);
                }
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
        if (u.cursorEnabled > 0.5) {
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

    if (id < u.obstacleCount) {
        if (u.windowTopsEnabled == 0 && obstacles[id].kind < 0.5) {
            atomic_store_explicit(&obstacleCaps[id], 0u, memory_order_relaxed);
            smoothedCaps[id] = 0.0;
            return;
        }
        uint raw = atomic_load_explicit(&obstacleCaps[id], memory_order_relaxed);
        float cap = min(float(raw) / FIXED_SCALE, 1.0);

        float decayRate = (mode == MODE_RAIN || mode == MODE_STORM)
            ? 2.2
            : ((u.accumulationEnabled > 0.5 && mode != MODE_FIREFLIES) ? 0.016 : 2.0);
        cap *= exp(-decayRate * dt);

        if (u.cursorEnabled > 0.5 && cap > 0.005) {
            float4 b = obstacles[id].bounds;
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
        atomic_store_explicit(&obstacleCaps[id], uint(cap * FIXED_SCALE), memory_order_relaxed);
        float capFollow = (cap < smoothedCaps[id]) ? 30.0 : 10.0;
        smoothedCaps[id] = mix(smoothedCaps[id], cap, clamp(capFollow * dt, 0.0, 1.0));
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
                    atomic_fetch_add_explicit(&obstacleCaps[i], uint(0.018 * FIXED_SCALE), memory_order_relaxed);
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
    float2 centerPos = p.position;
    float angle = p.rotation;
    float widthCoverage = 1.0;

    if (p.splashTimer > 0.0) {
        float depthT = clamp((p.depth - 0.18) / 0.82, 0.0, 1.0);
        float halfW = mix(10.0, 15.0, depthT) * s;
        float halfH = mix(5.5, 8.5, depthT) * s;
        centerPos = p.position + float2(0.0, -halfH + 1.0 * s);
        halfExtent = float2(halfW, halfH);
        angle = 0.0;
    } else if (mode == MODE_RAIN || mode == MODE_STORM) {
        float depthT = clamp((p.depth - 0.18) / 0.82, 0.0, 1.0);
        float speed = length(p.velocity);
        float lenRand = mix(0.74, 1.28, hash11(p.phase * 3.17 + p.colorVariant * 11.3));
        float thickRand = mix(0.78, 1.22, hash11(p.colorVariant * 19.7 + p.phase * 1.9));
        float baseLen = mix(7.5, 25.0, pow(depthT, 1.15)) * s * lenRand;
        float speedFactor = clamp(speed / (640.0 * s), 0.72, 1.32);
        float streakLen = clamp(baseLen * speedFactor, 6.0 * s, 34.0 * s);
        // Clamp minimum physical half-width >= 0.95 px to prevent subpixel shimmering while conserving energy
        float desiredHalfW = mix(0.36, 0.92, pow(depthT, 1.15)) * s * thickRand;
        float clampedHalfW = max(desiredHalfW, 0.95);
        widthCoverage = clamp(desiredHalfW / clampedHalfW, 0.30, 1.0);
        halfExtent = float2(clampedHalfW, streakLen * 0.5);
        float baseAngle = atan2(-p.velocity.x, p.velocity.y);
        float tiltMax = (mode == MODE_STORM) ? 0.095 : 0.065;
        float tiltJitter = (hash11(p.phase * 17.3 + p.colorVariant * 5.9) - 0.5) * 2.0 * tiltMax;
        angle = baseAngle + tiltJitter;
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

    float c = cos(angle);
    float sn = sin(angle);
    float2 scaled = local * halfExtent;
    float2 rotated = float2(scaled.x * c - scaled.y * sn, scaled.x * sn + scaled.y * c);
    float2 worldPos = centerPos + rotated;

    ParticleVertexOut out;
    out.position = float4(toNDC(worldPos, u.viewportSize), 0.0, 1.0);
    out.uv = local;
    out.alpha = p.alpha;
    out.depth = p.depth;
    out.colorVariant = p.colorVariant;
    out.splashTimer = p.splashTimer;
    out.flutterPhase = (p.splashTimer > 0.0) ? p.rotation : (u.time * 2.2 + p.phase);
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

    // Rain / Storm Splash Burst: 2-3 tiny ballistic droplets springing upward and sideways (no expanding rings)
    if (in.splashTimer > 0.0) {
        float age = clamp(1.0 - in.splashTimer, 0.0, 1.0);
        float seed = in.flutterPhase;
        int dropletCount = (seed > 0.42) ? 3 : 2;
        float2 origin = float2(0.0, 0.82);
        float2 aspect = float2(1.75, 1.0);
        float gravity = 2.6;

        float shape = 0.0;
        for (int k = 0; k < 3; k++) {
            if (k >= dropletCount) break;
            float vx;
            float vy;
            if (k == 0) {
                vx = -mix(0.32, 0.78, hash11(seed * 11.3 + 1.7));
                vy = -mix(1.45, 2.20, hash11(seed * 17.9 + 2.3));
            } else if (k == 1) {
                vx = mix(0.32, 0.78, hash11(seed * 23.1 + 3.1));
                vy = -mix(1.45, 2.20, hash11(seed * 29.7 + 4.7));
            } else {
                vx = (hash11(seed * 37.3 + 5.9) - 0.5) * 0.55;
                vy = -mix(1.85, 2.55, hash11(seed * 41.1 + 6.7));
            }

            float2 pos = origin + float2(vx * age, vy * age + 0.5 * gravity * age * age);
            float2 velIso = float2(vx, vy + gravity * age) * aspect;
            float velLen = max(length(velIso), 0.001);
            float2 dirIso = velIso / velLen;
            float segHalfLen = clamp(velLen * 0.042, 0.028, 0.105);
            float dropRadius = mix(0.052, 0.082, hash11(seed * 53.7 + float(k) * 7.1)) * (0.65 + 0.35 * in.splashTimer);
            float2 pIso = (uv - pos) * aspect;
            float d = sdSegment(pIso, -dirIso * segHalfLen, dirIso * segHalfLen) - dropRadius;
            shape = max(shape, crispStep(0.0, d));
        }

        if (shape < 0.01) discard_fragment();
        float depthT = clamp((in.depth - 0.18) / 0.82, 0.0, 1.0);
        float lifeFade = smoothstep(0.0, 0.12, age) * pow(clamp(in.splashTimer, 0.0, 1.0), 1.35);
        float3 col = mix(float3(0.54, 0.65, 0.78), float3(0.72, 0.81, 0.90), depthT);
        col = applyComfortColor(col, u.eyeComfort, u.contrastSoftness);
        float a = clamp(shape * lifeFade * mix(0.24, 0.38, depthT) * combinedFade, 0.0, 0.40);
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

    // 2. Rain & Storm drops — slender teardrop with sharp head, tapering fading tail, cool soft tint
    if (in.mode == MODE_RAIN || in.mode == MODE_STORM) {
        float t = clamp((uv.y + 0.92) / 1.78, 0.0, 1.0);
        // Teardrop width envelope: razor-thin tail -> gently fuller body -> pointed leading head (uv.y -> +0.86)
        float tailTaper = pow(clamp(t / 0.80, 0.0, 1.0), 0.78);
        float headTaper = sqrt(clamp(1.0 - pow(max((t - 0.76) / 0.24, 0.0), 1.85), 0.0, 1.0));
        float halfWidth = mix(0.06, 0.78, tailTaper) * headTaper;

        float radialMask = crispStep(0.0, abs(uv.x) - halfWidth);
        float endMask = smoothstep(-0.96, -0.82, uv.y) * crispStep(0.86, uv.y);
        float silhouette = radialMask * endMask;
        if (silhouette < 0.005) discard_fragment();

        float tailFade = pow(t, 1.55);
        float headFocus = 0.78 + 0.28 * exp(-pow((t - 0.84) / 0.14, 2.0));
        float coreRelief = 0.78 + 0.22 * (1.0 - clamp(abs(uv.x) / max(halfWidth, 0.05), 0.0, 1.0));
        float shape = silhouette * tailFade * headFocus * coreRelief;
        if (shape < 0.008) discard_fragment();

        float depthT = clamp((in.depth - 0.18) / 0.82, 0.0, 1.0);
        float3 baseCol = (in.mode == MODE_STORM)
            ? mix(float3(0.46, 0.56, 0.70), float3(0.68, 0.77, 0.88), depthT)
            : mix(float3(0.50, 0.61, 0.74), float3(0.72, 0.81, 0.90), depthT);
        baseCol += float3(0.05, 0.06, 0.07) * smoothstep(0.65, 0.92, t) * depthT;
        float3 col = applyComfortColor(baseCol, u.eyeComfort, u.contrastSoftness);

        float alphaVar = mix(0.82, 1.06, in.colorVariant);
        float depthAlpha = mix(0.09, 0.40, pow(depthT, 1.25));
        float a = clamp(shape * depthAlpha * alphaVar * in.widthCoverage * combinedFade, 0.0, 0.44);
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
        float wave = 0.032 * sin(in.uv.x * 26.0) + 0.016 * cos(in.uv.x * 63.0) + 0.006 * sin(in.uv.x * 165.0);
        float surface = clamp(h * 0.72 + wave * h, 0.0, 0.92);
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
        // Barely perceptible damp tint along the bottom edge with rare tiny micro-glints (no bright blue glow)
        float dampHeight = clamp(h * 0.032, 0.008, 0.032);
        if (in.uv.y > dampHeight) discard_fragment();
        float edgeFade = 1.0 - smoothstep(0.0, dampHeight, in.uv.y);
        float wetness = smoothstep(0.01, 0.14, h);

        float cell = floor(in.uv.x * 420.0);
        float cellHash = hash11(cell * 17.3 + 3.1);
        float glintWave = pow(max(0.0, sin(u.time * (1.8 + cellHash * 2.2) + cellHash * 31.4)), 14.0);
        float glint = smoothstep(0.975, 1.0, cellHash) * glintWave * smoothstep(dampHeight * 0.75, 0.0, in.uv.y);

        float3 dampCol = mix(float3(0.48, 0.54, 0.62), float3(0.68, 0.74, 0.82), glint);
        dampCol = applyComfortColor(dampCol, u.eyeComfort, u.contrastSoftness);
        float a = clamp((edgeFade * 0.055 + glint * 0.075) * wetness * comfortAlpha, 0.0, 0.11);
        if (a < 0.004) discard_fragment();
        return linearPremul(dampCol, a);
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
    const float2 corners[6] = {
        float2(0.0, 0.0), float2(1.0, 0.0), float2(0.0, 1.0),
        float2(0.0, 1.0), float2(1.0, 0.0), float2(1.0, 1.0)
    };

    ObstacleRect obs = obstacles[iid];
    bool isRainMode = (u.weatherMode == MODE_RAIN || u.weatherMode == MODE_STORM);
    float capFullness = ((obs.kind < 0.5 && u.windowTopsEnabled == 0) || (isRainMode && obs.kind >= 0.5)) ? 0.0 : smoothedCaps[iid];
    float2 uv = corners[vid];
    float s = max(u.backingScale, 1.0);

    float maxCapH = isRainMode ? (2.5 * s) : ((obs.kind > 0.5 ? 16.0 : 14.0) * s);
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
        float cell = floor(in.uv.x * 180.0);
        float cellHash = hash11(cell * 23.7 + 1.9);
        float glint = smoothstep(0.978, 1.0, cellHash)
            * pow(max(0.0, sin(u.time * (1.6 + cellHash * 2.0) + cellHash * 29.0)), 14.0);
        col = mix(float3(0.50, 0.56, 0.64), float3(0.70, 0.76, 0.84), glint);
        baseAlpha = 0.06 + glint * 0.06;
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

    float topSky = smoothstep(0.22, 1.0, in.uv.y);
    float edgeDist = length((in.uv - float2(0.5, 0.45)) * float2(1.1, 1.0));
    float vignette = smoothstep(0.35, 0.98, edgeDist);
    float comfortFlashScale = 1.0 - clamp(u.eyeComfort * 0.72 + u.contrastSoftness * 0.35, 0.0, 0.88);
    float glow = mix(vignette * 0.65, topSky, 0.62) * u.lightningFlash * comfortFlashScale;

    float3 col = applyComfortColor(float3(0.72, 0.79, 0.90), u.eyeComfort, u.contrastSoftness);
    float a = clamp(glow * 0.10, 0.0, 0.10);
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
