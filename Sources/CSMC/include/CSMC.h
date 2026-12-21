#pragma once

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define CSMC_MAX_BYTES 32

typedef enum {
  CSMC_STATUS_OK = 0,
  CSMC_STATUS_CONNECTION_FAILED = 1,
  CSMC_STATUS_NOT_FOUND = 2,
  CSMC_STATUS_IOKIT_ERROR = 3,
  CSMC_STATUS_FIRMWARE_ERROR = 4,
  CSMC_STATUS_BAD_KEY = 5,
  CSMC_STATUS_BAD_SIZE = 6
} CSMCStatus;

typedef struct {
  int32_t status;
  int32_t kern_result;
  uint8_t smc_result;
  char message[256];
} CSMCError;

typedef struct {
  char key[5];
  char type[5];
  uint32_t size;
  uint8_t attributes;
  uint8_t bytes[CSMC_MAX_BYTES];
  uint8_t result;
} CSMCValue;

void csmc_clear_error(CSMCError *error);
CSMCStatus csmc_open(CSMCError *error);
void csmc_close(void);

CSMCStatus csmc_read_key(const char *key, CSMCValue *out_value, CSMCError *error);
CSMCStatus csmc_write_key(const char *key, const uint8_t *bytes, uint32_t size, CSMCError *error);
CSMCStatus csmc_key_count(uint32_t *out_count, CSMCError *error);
CSMCStatus csmc_key_at_index(uint32_t index, char out_key[5], CSMCError *error);

uint32_t csmc_fourcc_from_key(const char *key);
void csmc_key_from_fourcc(uint32_t code, char out_key[5]);

#ifdef __cplusplus
}
#endif
