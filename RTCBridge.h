#include <stdint.h>

uint64_t LanRTCStart(uint32_t target);
void LanRTCStop(uint64_t handle);
void LanRTCWrite(uint64_t handle, const uint8_t *bytes, int length, double capturedMS, uint64_t probe);
uint64_t LanRTCOffer(uint64_t handle, const char *request, const char *remote, const char *device,
                     const char *label, double route, char **answer);
void LanRTCRemove(uint64_t handle, uint64_t id, const char *remote);
int LanRTCCount(uint64_t handle);
char *LanRTCDevices(uint64_t handle);
int LanRTCProbeStart(uint64_t handle, uint64_t id);
void LanRTCProbeEnd(uint64_t handle, uint64_t id);
int LanRTCAlign(uint64_t handle, uint64_t id, double route, int target);
char *LanRTCTiming(uint64_t handle, uint64_t id, const char *remote, double path, int kind, int correction, double output);
