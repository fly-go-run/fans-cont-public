#include "CSMC.h"

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <mach/mach.h>
#include <os/lock.h>
#include <stdbool.h>
#include <stdarg.h>
#include <stdio.h>
#include <string.h>

enum {
  CSMC_KERNEL_INDEX = 2,
  CSMC_CMD_READ_BYTES = 5,
  CSMC_CMD_WRITE_BYTES = 6,
  CSMC_CMD_READ_INDEX = 8,
  CSMC_CMD_READ_KEYINFO = 9
};

typedef struct {
  uint8_t major;
  uint8_t minor;
  uint8_t build;
  uint8_t reserved;
  uint16_t release;
} SMCVersion;

typedef struct {
  uint16_t version;
  uint16_t length;
  uint32_t cpuPLimit;
  uint32_t gpuPLimit;
  uint32_t memPLimit;
} SMCPLimitData;

typedef struct {
  uint32_t dataSize;
  uint32_t dataType;
  uint8_t dataAttributes;
} SMCKeyInfoData;

typedef struct {
  uint32_t key;
  SMCVersion vers;
  SMCPLimitData pLimitData;
  SMCKeyInfoData keyInfo;
  uint8_t result;
  uint8_t status;
  uint8_t data8;
  uint32_t data32;
  uint8_t bytes[CSMC_MAX_BYTES];
} SMCKeyData;

static io_connect_t g_connection = IO_OBJECT_NULL;

static CSMCStatus set_error(
  CSMCError *error,
  CSMCStatus status,
  kern_return_t kern_result,
  uint8_t smc_result,
  const char *format,
  ...
) {
  if (error == NULL) {
    return status;
  }

  csmc_clear_error(error);
  error->status = status;
  error->kern_result = kern_result;
  error->smc_result = smc_result;

  if (format != NULL) {
    va_list args;
    va_start(args, format);
    vsnprintf(error->message, sizeof(error->message), format, args);
    va_end(args);
  }

  return status;
}

void csmc_clear_error(CSMCError *error) {
  if (error == NULL) {
    return;
  }

  error->status = CSMC_STATUS_OK;
  error->kern_result = 0;
  error->smc_result = 0;
  memset(error->message, 0, sizeof(error->message));
}

uint32_t csmc_fourcc_from_key(const char *key) {
  if (key == NULL || strlen(key) != 4) {
    return 0;
  }

  return ((uint32_t)(uint8_t)key[0] << 24) |
         ((uint32_t)(uint8_t)key[1] << 16) |
         ((uint32_t)(uint8_t)key[2] << 8) |
         ((uint32_t)(uint8_t)key[3]);
}

void csmc_key_from_fourcc(uint32_t code, char out_key[5]) {
  if (out_key == NULL) {
    return;
  }

  out_key[0] = (char)((code >> 24) & 0xff);
  out_key[1] = (char)((code >> 16) & 0xff);
  out_key[2] = (char)((code >> 8) & 0xff);
  out_key[3] = (char)(code & 0xff);
  out_key[4] = '\0';
}

static CSMCStatus ensure_open(CSMCError *error) {
  if (g_connection != IO_OBJECT_NULL) {
    return CSMC_STATUS_OK;
  }

  return csmc_open(error);
}

CSMCStatus csmc_open(CSMCError *error) {
  csmc_clear_error(error);

  if (g_connection != IO_OBJECT_NULL) {
    return CSMC_STATUS_OK;
  }

  CFMutableDictionaryRef matching = IOServiceMatching("AppleSMC");
  if (matching == NULL) {
    return set_error(
      error,
      CSMC_STATUS_CONNECTION_FAILED,
      0,
      0,
      "failed to create AppleSMC matching dictionary"
    );
  }

  io_service_t service = IOServiceGetMatchingService(kIOMainPortDefault, matching);
  if (service == IO_OBJECT_NULL) {
    return set_error(
      error,
      CSMC_STATUS_CONNECTION_FAILED,
      0,
      0,
      "AppleSMC service was not found"
    );
  }

  io_connect_t connection = IO_OBJECT_NULL;
  kern_return_t result = IOServiceOpen(service, mach_task_self(), 0, &connection);
  IOObjectRelease(service);

  if (result != kIOReturnSuccess) {
    return set_error(
      error,
      CSMC_STATUS_CONNECTION_FAILED,
      result,
      0,
      "failed to open AppleSMC: 0x%x",
      result
    );
  }

  g_connection = connection;
  return CSMC_STATUS_OK;
}

void csmc_close(void) {
  if (g_connection != IO_OBJECT_NULL) {
    IOServiceClose(g_connection);
    g_connection = IO_OBJECT_NULL;
  }
}

static CSMCStatus call_smc(const SMCKeyData *input, SMCKeyData *output, CSMCError *error) {
  if (ensure_open(error) != CSMC_STATUS_OK) {
    return error == NULL ? CSMC_STATUS_CONNECTION_FAILED : (CSMCStatus)error->status;
  }

  memset(output, 0, sizeof(*output));
  size_t output_size = sizeof(*output);
  kern_return_t result = IOConnectCallStructMethod(
    g_connection,
    CSMC_KERNEL_INDEX,
    input,
    sizeof(*input),
    output,
    &output_size
  );

  if (result != kIOReturnSuccess) {
    return set_error(
      error,
      CSMC_STATUS_IOKIT_ERROR,
      result,
      0,
      "IOConnectCallStructMethod failed: 0x%x",
      result
    );
  }

  return CSMC_STATUS_OK;
}

// Key info (type and size) never changes while the machine is up, and fetching it is a full
// SMC round trip. Cache it so polling a key costs one call instead of two.
enum { KEYINFO_CACHE_SLOTS = 4096 };
static struct {
  uint32_t code;
  SMCKeyInfoData info;
} g_keyinfo_cache[KEYINFO_CACHE_SLOTS];
static os_unfair_lock g_keyinfo_lock = OS_UNFAIR_LOCK_INIT;

static bool keyinfo_cache_get(uint32_t code, SMCKeyInfoData *info) {
  bool found = false;
  os_unfair_lock_lock(&g_keyinfo_lock);
  for (uint32_t i = 0; i < KEYINFO_CACHE_SLOTS; i++) {
    uint32_t slot = (code * 2654435761u + i) % KEYINFO_CACHE_SLOTS;
    if (g_keyinfo_cache[slot].code == 0) {
      break;
    }
    if (g_keyinfo_cache[slot].code == code) {
      *info = g_keyinfo_cache[slot].info;
      found = true;
      break;
    }
  }
  os_unfair_lock_unlock(&g_keyinfo_lock);
  return found;
}

static void keyinfo_cache_put(uint32_t code, const SMCKeyInfoData *info) {
  os_unfair_lock_lock(&g_keyinfo_lock);
  for (uint32_t i = 0; i < KEYINFO_CACHE_SLOTS; i++) {
    uint32_t slot = (code * 2654435761u + i) % KEYINFO_CACHE_SLOTS;
    if (g_keyinfo_cache[slot].code == 0 || g_keyinfo_cache[slot].code == code) {
      g_keyinfo_cache[slot].code = code;
      g_keyinfo_cache[slot].info = *info;
      break;
    }
  }
  os_unfair_lock_unlock(&g_keyinfo_lock);
}

static CSMCStatus read_key_info(const char *key, SMCKeyInfoData *info, CSMCError *error) {
  uint32_t code = csmc_fourcc_from_key(key);
  if (code == 0) {
    return set_error(error, CSMC_STATUS_BAD_KEY, 0, 0, "SMC keys must be exactly 4 bytes");
  }
  if (keyinfo_cache_get(code, info)) {
    return CSMC_STATUS_OK;
  }

  SMCKeyData input;
  SMCKeyData output;
  memset(&input, 0, sizeof(input));

  input.key = code;
  input.data8 = CSMC_CMD_READ_KEYINFO;

  CSMCStatus status = call_smc(&input, &output, error);
  if (status != CSMC_STATUS_OK) {
    return status;
  }

  if (output.result != 0) {
    CSMCStatus mapped = output.result == 0x84 ? CSMC_STATUS_NOT_FOUND : CSMC_STATUS_FIRMWARE_ERROR;
    return set_error(
      error,
      mapped,
      0,
      output.result,
      "SMC rejected key info read for %.4s: 0x%02x",
      key,
      output.result
    );
  }

  *info = output.keyInfo;
  keyinfo_cache_put(code, info);
  return CSMC_STATUS_OK;
}

CSMCStatus csmc_read_key(const char *key, CSMCValue *out_value, CSMCError *error) {
  csmc_clear_error(error);

  if (out_value == NULL) {
    return set_error(error, CSMC_STATUS_BAD_SIZE, 0, 0, "out_value is NULL");
  }

  SMCKeyInfoData info;
  CSMCStatus status = read_key_info(key, &info, error);
  if (status != CSMC_STATUS_OK) {
    return status;
  }

  if (info.dataSize > CSMC_MAX_BYTES) {
    return set_error(
      error,
      CSMC_STATUS_BAD_SIZE,
      0,
      0,
      "SMC key %.4s is too large: %u bytes",
      key,
      info.dataSize
    );
  }

  SMCKeyData input;
  SMCKeyData output;
  memset(&input, 0, sizeof(input));

  input.key = csmc_fourcc_from_key(key);
  input.keyInfo.dataSize = info.dataSize;
  input.data8 = CSMC_CMD_READ_BYTES;

  status = call_smc(&input, &output, error);
  if (status != CSMC_STATUS_OK) {
    return status;
  }

  if (output.result != 0) {
    return set_error(
      error,
      CSMC_STATUS_FIRMWARE_ERROR,
      0,
      output.result,
      "SMC rejected key read for %.4s: 0x%02x",
      key,
      output.result
    );
  }

  memset(out_value, 0, sizeof(*out_value));
  strncpy(out_value->key, key, 4);
  out_value->key[4] = '\0';
  csmc_key_from_fourcc(info.dataType, out_value->type);
  out_value->size = info.dataSize;
  out_value->attributes = info.dataAttributes;
  memcpy(out_value->bytes, output.bytes, info.dataSize);
  out_value->result = output.result;

  return CSMC_STATUS_OK;
}

CSMCStatus csmc_write_key(const char *key, const uint8_t *bytes, uint32_t size, CSMCError *error) {
  csmc_clear_error(error);

  if (bytes == NULL || size == 0 || size > CSMC_MAX_BYTES) {
    return set_error(error, CSMC_STATUS_BAD_SIZE, 0, 0, "invalid write size: %u", size);
  }

  SMCKeyInfoData info;
  CSMCStatus status = read_key_info(key, &info, error);
  if (status != CSMC_STATUS_OK) {
    return status;
  }

  if (size != info.dataSize) {
    return set_error(
      error,
      CSMC_STATUS_BAD_SIZE,
      0,
      0,
      "write size for %.4s is %u bytes, expected %u",
      key,
      size,
      info.dataSize
    );
  }

  SMCKeyData input;
  SMCKeyData output;
  memset(&input, 0, sizeof(input));

  input.key = csmc_fourcc_from_key(key);
  input.keyInfo.dataSize = info.dataSize;
  input.data8 = CSMC_CMD_WRITE_BYTES;
  memcpy(input.bytes, bytes, size);

  status = call_smc(&input, &output, error);
  if (status != CSMC_STATUS_OK) {
    return status;
  }

  if (output.result != 0) {
    CSMCStatus mapped = output.result == 0x86 ? CSMC_STATUS_FIRMWARE_ERROR : CSMC_STATUS_FIRMWARE_ERROR;
    return set_error(
      error,
      mapped,
      0,
      output.result,
      "SMC rejected key write for %.4s: 0x%02x",
      key,
      output.result
    );
  }

  return CSMC_STATUS_OK;
}

CSMCStatus csmc_key_count(uint32_t *out_count, CSMCError *error) {
  if (out_count == NULL) {
    return set_error(error, CSMC_STATUS_BAD_SIZE, 0, 0, "out_count is NULL");
  }

  CSMCValue value;
  CSMCStatus status = csmc_read_key("#KEY", &value, error);
  if (status != CSMC_STATUS_OK) {
    return status;
  }

  if (value.size < 4) {
    return set_error(error, CSMC_STATUS_BAD_SIZE, 0, 0, "#KEY returned less than 4 bytes");
  }

  *out_count = ((uint32_t)value.bytes[0] << 24) |
               ((uint32_t)value.bytes[1] << 16) |
               ((uint32_t)value.bytes[2] << 8) |
               ((uint32_t)value.bytes[3]);
  return CSMC_STATUS_OK;
}

CSMCStatus csmc_key_at_index(uint32_t index, char out_key[5], CSMCError *error) {
  if (out_key == NULL) {
    return set_error(error, CSMC_STATUS_BAD_SIZE, 0, 0, "out_key is NULL");
  }

  SMCKeyData input;
  SMCKeyData output;
  memset(&input, 0, sizeof(input));

  input.data8 = CSMC_CMD_READ_INDEX;
  input.data32 = index;

  CSMCStatus status = call_smc(&input, &output, error);
  if (status != CSMC_STATUS_OK) {
    return status;
  }

  if (output.result != 0) {
    return set_error(
      error,
      CSMC_STATUS_FIRMWARE_ERROR,
      0,
      output.result,
      "SMC rejected key index read for %u: 0x%02x",
      index,
      output.result
    );
  }

  csmc_key_from_fourcc(output.key, out_key);
  return CSMC_STATUS_OK;
}
