#import <math.h>
#import <stdlib.h>
#import <errno.h>

static inline float DSRumbleStrength(const char *text) {
    if (!text || !*text) return 1;
    char *end = NULL;
    errno = 0;
    double value = strtod(text, &end);
    return end != text && !*end && errno != ERANGE && isfinite(value) && value >= 0 && value <= 2
        ? (float)value : 1;
}

static inline float DSRumbleIntensity(float requested, float strength) {
    float accepted = fminf(2 * sqrtf(fmaxf(requested, 0)), 1);
    return fminf(accepted * strength, 1);
}
